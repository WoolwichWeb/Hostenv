{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PackageImports #-}

module Hostenv.Provider.Handoff
  ( beginHandoff
  , allowDroppedWebhookHosts
  , publishHandoff
  , transferHandoff
  , confirmHandoffDestination
  , takeOverHandoff
  , checkHandoffDestination
  , checkHandoffOwner
  , stageHandoffData
  , Trigger(..)
  , provisionQueuedHandoff
  , importHandoffCheckout
  , drainHandoff
  , receiveHandoffDelivery
  , finishHandoffDelivery
  , tokenHash
  , recoverExpiredHandoff
  , renewPublishedHandoff
  , resumeRestoredSource
  , continueHandoffCutover
  , continueHandoffRetirement
  , MoveStatus(..)
  , sourceHandoffStatus, handoffStatus
  ) where

import Hostenv.Provider.Protocol.V1.Admin (MoveStatus(..))
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (poll, wait, withAsync)
import Control.Exception (finally)
import Control.Monad (forM_, unless, void, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT, throwE, withExceptT)
import qualified "cryptonite" Crypto.Hash as Hash
import qualified "memory" Data.ByteArray as BA
import qualified Data.Aeson as A
import Data.Aeson.Types (parseEither)
import qualified Data.ByteString as BS
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Data.Text.Encoding.Error (lenientDecode)
import qualified Data.ByteString.Lazy as BL
import Data.Time (getCurrentTime,addUTCTime)
import System.Directory (createDirectoryIfMissing, doesPathExist, removeFile, renameDirectory)
import System.FilePath (normalise, takeDirectory, (</>))
import System.IO (IOMode(..), stdin, withBinaryFile)
import System.IO.Temp (withSystemTempDirectory, withTempDirectory)
import System.Exit (ExitCode(..))
import System.IO.Error (isDoesNotExistError, tryIOError)
import System.Timeout (timeout)
import qualified System.Process.Typed as Proc

import Hostenv.Provider.Command (commandErrorText, exactRemoteRef, runCommand, runProviderGit)
import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), appWorkDir)
import Hostenv.Provider.Storage (bindWebhookQueue,queueIsOpen,queuePausedMessage,databaseResult,requireDB)
import qualified Hostenv.Provider.DB.Handoff as H
import qualified Hostenv.Provider.DB.Deliveries as Delivery
import qualified Hostenv.Provider.DB.Intake as Intake
import qualified Hostenv.Provider.DB.Moves as Moves
import Hostenv.Provider.DB.Moves (MoveRef(..),Trigger(..))
import qualified Hostenv.Provider.Operation as Core
import qualified Hostenv.Provider.Publisher as Publisher
import qualified Hostenv.Provider.Reconcile as Reconcile
import qualified Hostenv.Provider.HandoffRecords as Records
import qualified Hostenv.Provider.Generation as G
import qualified Hostenv.Provider.GenerationTransfer as Transfer
import Hostenv.Provider.Repo (withProviderWorktree, webhookErrorText, providerContext, checkGitlabPinAccess, checkoutIdentity, connectRepository, ensureGitConfig, withCheckoutLock, writePrivateFile)
import Hostenv.Provider.HandoffSnapshot (writeHandoffSnapshotTo)
import Hostenv.Provider.HandoffCredentials (readHandoffCredentials)
import Hostenv.Provider.HandoffFiles (readPrivateFile)
import qualified Hostenv.Provider.HostKeys as SSH
import qualified Hostenv.Provider.Decision as D
import Hostenv.Provider.Service (WebhookError(WebhookPlanError), CommandError(..), CommandOutput(..), CommandSpec(..), serviceHostInPlan, serviceNodeInPlan, serviceServingHostsInPlan)
import Hostenv.Provider.Util (randomToken)
import Hostenv.Provider.WebhookHost (normaliseHost, registeredWebhookHosts)

type Handoff = ExceptT Text IO

-- The private response is for the caller which provisions the destination.
-- The worker also needs the private ticket to finish DNS cutover.
beginHandoff :: AppConfig -> Text -> Text -> Int -> Bool -> IO (Either Text A.Value)
beginHandoff cfg base reviewed seconds allowDropped = withSourceCheckout cfg $
  beginHandoffLocked cfg base reviewed seconds ManualMove allowDropped

allowDroppedWebhookHosts :: AppConfig -> Text -> IO (Either Text ())
allowDroppedWebhookHosts cfg revision = withSourceCheckout cfg $ do
  open <- lift (queueIsOpen cfg)
  unless open (throwE queuePausedMessage)
  approved <- ExceptT (databaseResult (H.approve cfg.appDatabase revision))
  unless approved $
    throwE ("There is no unpublished provider update for " <> revision <>
      ". Copy the full commit ID from the deployment notice on Deployments.")

-- The webhook worker already holds the checkout lock.
provisionQueuedHandoff
  :: AppConfig -> Text -> Text -> Trigger
  -> (FilePath -> IO (Either Text ())) -> IO (Either Text Text)
provisionQueuedHandoff cfg base reviewed trigger provision = runExceptT $ do
  approval <- case trigger of
    ProjectDelivery _ event _ -> ExceptT (databaseResult (H.approved cfg.appDatabase event reviewed))
    _ -> pure False
  ticket <- beginHandoffLocked cfg base reviewed 3600 trigger approval
  let fields = A.withObject "source handoff ticket" $ \o ->
        (,,) <$> o A..: "handoff" <*> o A..: "destination" <*> o A..: "token"
  (handoff, destination, token) <- either (throwE . T.pack) pure (parseEither fields ticket)
  prepared <- lift $ withSystemTempDirectory "hostenv-prepare-handoff-" $ \dir -> runExceptT $ do
    let file = dir </> "ticket.json"
        payload = TE.decodeUtf8 (BL.toStrict (A.encode ticket))
    lift (writePrivateFile file payload)
    ExceptT (provision file)
    stageHandoffDataLocked cfg handoff reviewed destination token
  case prepared of
    Right () -> pure ("Hostenv copied the provider repository and database to " <> destination <> ". The old server keeps saving GitLab notifications until the new server takes over.")
    Left err -> do
      let detail = "Hostenv could not finish setting up the provider service on " <> destination <> ". " <> err
      -- Later branch checks can fail too. Keep the preparation failure for recovery.
      ExceptT (databaseResult (H.preparationFailed cfg.appDatabase handoff detail))
      pure detail

withMoveRoots :: AppConfig -> Handoff a -> Handoff a
withMoveRoots cfg prepare = do
  open <- lift (queueIsOpen cfg)
  unless open (throwE queuePausedMessage)
  -- A failed commit can have taken effect. Only an open queue proves that
  -- the source does not need these roots for a recorded move.
  let release = Transfer.releaseTemporary (Records.checkoutRoot cfg)
      releaseIfOpen = queueIsOpen cfg >>= flip when release
  result <- lift $ tryIOError ((release >> runExceptT prepare) `finally` releaseIfOpen)
  case result of
    Left err -> throwE ("Could not finish preparing the move. Check the move notice and the generation roots in " <>
      T.pack (Records.checkoutRoot cfg) <> " before retrying. " <> T.pack (show err))
    Right outcome -> either throwE pure outcome

beginHandoffLocked :: AppConfig -> Text -> Text -> Int -> Trigger -> Bool -> Handoff A.Value
beginHandoffLocked cfg base reviewed seconds trigger allowDropped = withMoveRoots cfg $ do
  profile <- serviceProfile cfg
  current <- git cfg ["rev-parse", "HEAD"]
  unless (current == base && reviewed /= base) $
    throwE "Prepare the move in a new commit based on the current provider checkout."
  _ <- git cfg ["merge-base", "--is-ancestor", base, reviewed]
  before <- readPlanAt cfg base
  after <- readPlanAt cfg reviewed
  (source, destination) <- either throwE pure (D.handoffNodes profile before after)
  unless (Core.validProfileName profile && all Core.validNodeName [source, destination]) $
    throwE "Check the service account and both server names in generated/plan.json. Use letters, numbers, hyphens or underscores, with dots allowed between parts of server names."
  checkMoveRepository cfg profile after
  void (handoffHostnames cfg profile after)
  oldServing <- handoffServingHosts profile before
  newServing <- handoffServingHosts profile after
  registered <- lift (registeredWebhookHosts cfg)
  let dropped = Set.toAscList ((oldServing `Set.intersection` registered) `Set.difference` newServing)
      override = case trigger of
        ProjectDelivery{} -> "hostenv-provider-handoff --allow-dropped-webhook-hosts " <> reviewed
        _ -> "--allow-dropped-webhook-hosts"
  unless (allowDropped || null dropped) $
    throwE ("The move to " <> destination <> " stops serving GitLab webhooks at " <> T.intercalate ", " dropped <>
      ". Keep these hostnames in virtualHosts without a redirect and try again. " <>
      "If you have arranged for these deliveries separately, use " <> override <> " on the old server to allow this move.")
  live <- liveRevision cfg
  let preparation = case trigger of
        OperatorRequest _ _ saved -> T.unpack <$> saved
        _ -> Nothing
      expected = case trigger of
        ProjectDelivery{} -> live == base || live == reviewed
        ManualMove -> live == base || live == reviewed
        _ -> live == reviewed
  unless expected $
    throwE "The provider branch changed while Hostenv prepared the move. Prepare the move again from the latest commit on that branch."
  -- A manual move can follow a stopped worker. The checkout lock proves
  -- that its last claim has ended. Verify the live publisher afresh.
  case trigger of
    ManualMove -> do
      publisher <- withExceptT webhookErrorText $ withProviderWorktree cfg live $ \candidate ->
        withExceptT WebhookPlanError (Publisher.publisherAt (appWorkDir candidate))
      unless (publisher == Publisher.Hosted) $
        throwE "The provider branch selects local deployment. Review the publisher before moving the hosted service."
      ExceptT (Reconcile.reconcile cfg)
    _ -> pure ()
  (generations,evidence) <- Records.capture cfg reviewed preparation
  sourceConnection <- planConnection cfg base source
  handoff <- lift (randomToken 24)
  token <- lift (randomToken 32)
  proof <- lift (randomToken 32)
  void (git cfg ["update-ref", "refs/hostenv/handoffs/" <> handoff, reviewed])
  let ticket = handoffTicket handoff token proof source destination profile reviewed sourceConnection (Transfer.proposal generations)
  path <- maybe (throwE "Set handoffReservationFile on the old server so its worker can save the move ticket.") pure (sourceTicketFile cfg)
  -- Persist the ticket before pausing. If the commit reply is lost,
  -- the worker can recover without guessing whether the move started.
  saved <- lift $ tryIOError (writePrivateFile path (TE.decodeUtf8 (BL.toStrict (A.encode ticket))))
  either (\err -> throwE ("Could not save the move ticket at " <> T.pack path <>
    ". Check the directory permissions. " <> T.pack (show err))) pure saved
  deadline <- lift (addUTCTime (fromIntegral seconds) <$> getCurrentTime)
  let plan = Moves.MovePlan (MoveRef handoff reviewed) destination deadline (tokenHash token) proof evidence
  ExceptT (databaseResult (Moves.beginReviewed cfg.appDatabase trigger source base live plan generations))
  pure ticket

handoffTicket :: Text -> Text -> Text -> Text -> Text -> Text -> Text -> SSH.Connection -> FilePath -> A.Value
handoffTicket handoff token proof source destination profile reviewed sourceConnection generation = A.object
    [ "generation" A..= generation, "handoff" A..= handoff, "token" A..= token, "source" A..= source
    , "destination" A..= destination, "profile" A..= profile, "revision" A..= reviewed
    , "tokenHash" A..= tokenHash token, "ownershipHash" A..= tokenHash proof
    , "sourceAddress" A..= sourceConnection.destination, "sourceSshOptions" A..= sourceConnection.sshOpts
    ]

planConnection :: AppConfig -> Text -> Text -> Handoff SSH.Connection
planConnection cfg revision node = do
  plan <- git cfg ["show", revision <> ":" <> planPath cfg]
  connections <- either (throwE . T.pack) pure (A.eitherDecodeStrict' (TE.encodeUtf8 plan) >>= parseEither (SSH.planConnections (Just D.WholeFleet)))
  case filter (\target -> target.node == node) connections of
    [found] -> pure found
    _ -> throwE ("The plan at " <> revision <> " has no deployment SSH address for " <> node <> ". Check the server's deployment SSH settings in the provider configuration.")

-- Install the new ticket while the source deadline is still expired.
-- Only a confirmed installation can make the new credential usable.
renewPublishedHandoff :: AppConfig -> Text -> Text -> IO (Either Text ())
renewPublishedHandoff cfg handoff reviewed = withSourceCheckout cfg $ do
  rows <- ExceptT (databaseResult (H.renew cfg.appDatabase (MoveRef handoff reviewed)))
  (base, source, destination, proof, generation) <- case rows of
    [(base, source, destination, _, proof, generation)] -> pure (base,source,destination,proof,generation)
    _ -> throwE "Check the move notice on Projects. You can renew the move when its deadline has passed and the old server still has responsibility for deployments."
  live <- liveRevision cfg
  unless (live == reviewed) $
    throwE "The provider branch now points to a different commit. Compare it with the commit in the move notice on the Projects page."
  sourceConnection <- planConnection cfg base source
  (destinationConnection, profile) <- destinationTarget cfg reviewed destination
  path <- maybe (throwE "The old server cannot save the ticket for the move. Check that it is running a version of the provider service that supports moves.") pure (sourceTicketFile cfg)
  token <- lift (randomToken 32)
  generations <- Records.readMove cfg handoff reviewed
  let ticket = A.encode (handoffTicket handoff token proof source destination profile reviewed sourceConnection (Transfer.proposal generations))
      ssh = Proc.setStdin (Proc.byteStringInput ticket)
        (handoffSsh destinationConnection profile ["--install-renewed-handoff-ticket", handoff, reviewed, T.pack (show generation)])
  lift (writePrivateFile path (TE.decodeUtf8 (BL.toStrict ticket)))
  sent <- lift (tryIOError (timeout (120 * 1000000) (Proc.readProcess ssh)))
  case sent of
    Right (Just (ExitSuccess, _, _)) -> pure ()
    Right (Just (ExitFailure code, _, err)) -> throwE
      ("Hostenv could not confirm that the new server received the renewed ticket for the move. Check the deployment log on that server before renewing again. SSH exited with status " <>
        T.pack (show code) <> ". " <> T.replace token "[redacted]" (TE.decodeUtf8With lenientDecode (BL.toStrict err)))
    Right Nothing -> throwE "The new server took too long to confirm the renewed ticket. Check the deployment log on that server before renewing again."
    Left err -> throwE ("Could not send the renewed ticket over deployment SSH. " <> T.pack (show err))
  confirmed <- liveRevision cfg
  unless (confirmed == reviewed) $
    throwE "The provider branch changed while Hostenv sent the renewed ticket. Compare the latest commit on the branch with the commit in the move notice before retrying."
  ExceptT (databaseResult (H.renewed cfg.appDatabase (MoveRef handoff reviewed) generation (tokenHash token)))

publishHandoff :: AppConfig -> Text -> Text -> Text -> Text -> Maybe FilePath -> IO (Either Text A.Value)
publishHandoff cfg handoff reviewed destination token expected = withSourceCheckout cfg $ do
  (base, phase, withinDeadline) <- authenticate cfg handoff reviewed destination token
  unless withinDeadline (throwE deadlineMessage)
  manifest <- Records.manifestFor cfg handoff reviewed
  forM_ expected $ \generation -> unless (generation == Transfer.proposal manifest) $
    throwE "The new server requested a different generation. Check the original ticket and the restored move record."
  case phase of
    "published" -> pure ()
    "transferred" -> pure ()
    "preparing" | withinDeadline -> do
      live <- liveRevision cfg
      started <- lift (databaseResult (H.beginPublication cfg.appDatabase (MoveRef handoff reviewed) (tokenHash token) live))
      case started of
        Right () -> pure ()
        Left problem -> do
          let detail = "Check the destination copy and whether the provider branch changed after Hostenv prepared the move. " <> problem
          lift (saveDetail cfg handoff detail)
          throwE detail
      -- An interrupted push remains uncertain. An explicit rejection
      -- proves this push ended without publishing the reviewed commit.
      let target = branchRef cfg
          refspec = reviewed <> ":" <> target
      publication <- either throwE pure (D.reviewedPublication base reviewed live)
      result <- case publication of
        D.Confirm -> pure (Right ())
        D.Push -> lift $ fmap (fmap (const ())) $ runProviderGit cfg cfg.appDataDir
          ["push", "--porcelain", "--no-follow-tags", "--force-with-lease=" <> target <> ":" <> base, "--",
           cfg.appRepository.url, refspec]
        _ -> throwE "Review the provider branch before continuing the move."
      case result of
        Right () -> do
          confirmed <- liveRevision cfg
          either throwE pure (D.confirmPush reviewed (confirmed == reviewed))
          lift (recordPublication cfg handoff base reviewed)
        Left err -> do
          let detail = "Git could not push the commit for the move to the provider branch. " <> commandErrorText err
              rejected line = case T.splitOn "\t" line of
                ["!", ref, status] -> ref == refspec && any (`T.isPrefixOf` status) ["[rejected]", "[remote rejected]"]
                _ -> False
          when (any rejected (T.lines err.errStdout)) $
            ExceptT (databaseResult (H.rejected cfg.appDatabase handoff))
          lift (saveDetail cfg handoff detail)
          throwE detail
    "publishing" -> do
      live <- liveRevision cfg
      unless (live == reviewed) $
        throwE "Hostenv could not confirm whether Git accepted the commit for the move. Compare the latest commit on the provider branch with the one in the move notice."
      lift (recordPublication cfg handoff base reviewed)
    _ -> throwE deadlineMessage
  -- The source may have renewed its GitLab connection since the snapshot.
  -- Return the latest grants only over the private readiness callback.
  case expected of
    Nothing -> pure A.Null
    Just _ -> A.toJSON <$> ExceptT (databaseResult (Moves.credentials cfg.appDatabase))

transferHandoff :: AppConfig -> Text -> Text -> Text -> Text -> Bool -> IO (Either Text A.Value)
transferHandoff cfg handoff reviewed destination token recoverOnly = withSourceCheckout cfg $ do
  (_, phase, withinDeadline) <- authenticate cfg handoff reviewed destination token
  unless (phase == "transferred") $ do
    when recoverOnly (throwE "The old server has not transferred this move.")
    unless withinDeadline (throwE deadlineMessage)
    unless (phase == "published") $
      throwE "Hostenv is waiting to confirm the push. Check that the provider branch contains the commit in the move notice."
    live <- liveRevision cfg
    unless (live == reviewed) $
      throwE "The provider branch has changed. Compare its latest commit with the commit for the move shown on Projects."
  receipt <- ExceptT (databaseResult (Moves.issueReceipt cfg.appDatabase (MoveRef handoff reviewed) token))
  let (provider,move,epoch,proof) = Moves.receiptFields receipt
  grants <- ExceptT (databaseResult (Moves.credentials cfg.appDatabase))
  pure (A.object ["provider" A..= provider,"move" A..= move,"ownership" A..= epoch,
    "proof" A..= proof,"gitlabConnections" A..= grants])

-- Only the source has the preimage of the destination's reserved proof.
-- It releases that value after durably giving up the queue.
confirmHandoffDestination :: AppConfig -> Text -> Text -> A.Value -> IO (Either Text ())
confirmHandoffDestination cfg handoff reviewed receipt = withSourceCheckout cfg $ do
  let fields = A.withObject "handoff receipt" $ \o ->
        (,,,,) <$> o A..: "provider" <*> o A..: "move" <*> o A..: "ownership" <*> o A..: "proof" <*> o A..: "gitlabConnections"
      ref = MoveRef handoff reviewed
  (provider,move,epoch,proof,grants) <- either (const (throwE "The old server did not send the ownership proof and GitLab connections. Check the move notice on that server.")) pure
    (parseEither fields receipt)
  reservation <- ExceptT (databaseResult (H.destination cfg.appDatabase ref))
  case reservation of
    [(True, state, expected, _)] | state `elem` ["receiving", "open"], tokenMatches expected proof -> pure ()
    [(False, "closed", expected, received)] | tokenMatches expected proof -> do
      checkReviewedCheckout cfg reviewed
      generations <- Records.readMove cfg handoff reviewed
      selection <- Transfer.verifySelection (Records.checkoutRoot cfg) reviewed generations received
      ExceptT (databaseResult (Moves.rememberReceipt cfg.appDatabase ref (provider,move,epoch,proof) grants))
      Transfer.select (Records.checkoutRoot cfg) generations selection
      selected <- Transfer.selection (Records.checkoutRoot cfg) >>=
        maybe (throwE "Check the numbered generation selected on the destination before retrying takeover.") pure
      ExceptT (databaseResult (Moves.selectMove cfg.appDatabase ref (Transfer.proposal generations) (fromInteger selected)))
    _ -> throwE "The new server could not match the confirmation from the old server to this move. Check the move notice on the old server before retrying."

-- Both servers check the same Git revision. The source records its URL
-- and branch when it pauses, and checks them again on each callback.
checkMoveRepository :: AppConfig -> Text -> BL.ByteString -> Handoff ()
checkMoveRepository cfg profile plan = do
  let repo = cfg.appRepository
  either throwE pure (D.checkMoveRepository (D.Service profile repo.url repo.branch) plan)

checkHandoffDestination :: AppConfig -> Text -> Text -> IO (Either Text ())
checkHandoffDestination cfg handoff reviewed = withSourceCheckout cfg $ do
  let ref = MoveRef handoff reviewed
  ready <- ExceptT (databaseResult (H.destination cfg.appDatabase ref))
  received <- case ready of
    [(False,"closed",_,received)] -> pure received
    _ -> throwE "Restore the database for this move on the new server before it can take over deployments."
  checkReviewedCheckout cfg reviewed
  generations <- Records.readMove cfg handoff reviewed
  revisions <- Records.queuedRevisions cfg generations
  forM_ revisions $ \revision -> void (git cfg ["cat-file", "-e", revision <> "^{commit}"])
  let root = Records.checkoutRoot cfg
  void (Transfer.verifySelection root reviewed generations received)
  unless received $
    void (ExceptT (databaseResult (Moves.readyCopy cfg.appDatabase ref (Transfer.proposal generations))))

stageHandoffData :: AppConfig -> Text -> Text -> Text -> Text -> IO (Either Text ())
stageHandoffData cfg handoff reviewed destination token = withSourceCheckout cfg $ do
  stageHandoffDataLocked cfg handoff reviewed destination token

stageHandoffDataLocked :: AppConfig -> Text -> Text -> Text -> Text -> Handoff ()
stageHandoffDataLocked cfg handoff reviewed destination token = do
  (_, phase, withinDeadline) <- authenticate cfg handoff reviewed destination token
  unless (withinDeadline && phase == "preparing") $
    throwE "Hostenv could not copy the database and repository. Check Projects on the old server to see whether the move is still being prepared and has time left."
  (connection, profile) <- destinationTarget cfg reviewed destination
  ExceptT $ withSystemTempDirectory "hostenv-stage-handoff-" $ \dir -> runExceptT $ do
    let bundle = dir </> "provider.bundle"
        archive = dir </> "database.dump"
        credentialsFile = dir </> "credentials.json"
        refs = "refs/hostenv/handoffs/" <> handoff
        queuedRef revision = "refs/hostenv/handoff-commits/" <> handoff <> "/" <> revision
        args = [handoff, reviewed]
    generations <- Records.readMove cfg handoff reviewed
    Transfer.checkSource (Records.checkoutRoot cfg) generations
    revisions <- Records.queuedRevisions cfg generations
    forM_ revisions $ \revision -> void (git cfg ["update-ref", queuedRef revision, revision])
    let commitRefs = refs : map queuedRef revisions
    void (git cfg (["bundle", "create", T.pack bundle] <> commitRefs))
    credentials <- ExceptT (readHandoffCredentials cfg)
    lift (writePrivateFile credentialsFile (TE.decodeUtf8 (BL.toStrict (A.encode credentials))))
    sendFile connection profile ("--install-handoff-credentials" : args) credentialsFile
    ExceptT $ withBinaryFile archive WriteMode (writeHandoffSnapshotTo cfg handoff reviewed)
    sendFile connection profile ("--restore-handoff-snapshot" : args) archive
    Transfer.copy connection.destination (takeWhile (/= "--") (SSH.sshArgs connection)) generations
    sendFile connection profile ("--import-handoff-checkout" : args) bundle
    ExceptT (databaseResult (Moves.staged cfg.appDatabase (MoveRef handoff reviewed) token))
  where
    sendFile connection profile args path = ExceptT $ withBinaryFile path ReadMode $ \input -> do
      let process = Proc.setStdin (Proc.useHandleOpen input) (handoffSsh connection profile args)
      result <- tryIOError (timeout (600 * 1000000) (Proc.readProcess process))
      pure $ case result of
        Right (Just (ExitSuccess, _, _)) -> Right ()
        Right (Just (ExitFailure code, _, err)) ->
          Left ("The copy to " <> destination <> " failed with exit status " <> T.pack (show code) <> ". " <>
            T.replace token "[redacted]" (TE.decodeUtf8With lenientDecode (BL.toStrict err)))
        Right Nothing -> Left ("The SSH transfer to " <> destination <> " timed out. Check the deployment log on the new server before trying again.")
        Left err -> Left ("Could not send the files for the move to " <> destination <> ". " <> T.pack (show err))

importHandoffCheckout :: AppConfig -> Text -> Text -> IO (Either Text ())
importHandoffCheckout cfg handoff reviewed = runExceptT $ do
  ready <- ExceptT (databaseResult (H.destination cfg.appDatabase (MoveRef handoff reviewed)))
  case ready of
    [(False,"closed",_,False)] -> pure ()
    _ -> throwE "Restore the database for this move on the new server before copying the provider repository."
  let root = cfg.appDataDir
      parent = takeDirectory root
      repo = cfg.appRepository
  lift (createDirectoryIfMissing True parent)
  ExceptT $ withTempDirectory parent "handoff-checkout-" $ \dir -> runExceptT $ do
    let candidate = dir </> "repository"
        bundle = dir </> "provider.bundle"
        staged = cfg { appDataDir = candidate }
        reviewedRef = "refs/hostenv/handoffs/" <> handoff
        queued = "refs/hostenv/handoff-commits/" <> handoff <> "/*"
    generations <- Records.readMove cfg handoff reviewed
    revisions <- Records.queuedRevisions cfg generations
    let queuedRefs = if null revisions then [] else [queued <> ":" <> queued]
        fetchBundle target = ExceptT $ fmap (either (Left . commandErrorText) (const (Right ()))) $
          runCommand target (CommandSpec "git"
            (["fetch", "--no-tags", "--", T.pack bundle, reviewedRef <> ":" <> reviewedRef] <> queuedRefs) target.appDataDir)
    lift (BL.hGetContents stdin >>= BL.writeFile bundle)
    exists <- lift (doesPathExist root)
    if exists
      then do
        checkReviewedCheckout cfg reviewed
        fetchBundle cfg
      else do
        void (git (cfg { appDataDir = dir }) ["init", "--initial-branch=" <> repo.branch, T.pack candidate])
        fetchBundle staged
        revision <- git staged ["rev-parse", reviewedRef]
        unless (revision == reviewed) (throwE "The copy of the provider repository from the old server is missing the commit for the move. Check the commit shown in Projects on the old server.")
        void (git staged ["remote", "add", "--", "origin", repo.url])
        -- Set tracking before publication without changing the remote-tracking ref.
        let branchSetting = "branch." <> repo.branch
        void (git staged ["config", "--local", branchSetting <> ".remote", "origin"])
        void (git staged ["config", "--local", branchSetting <> ".merge", branchRef cfg])
        void (git staged ["reset", "--hard", reviewed])
        ExceptT (connectRepository staged repo)
        lift (renameDirectory candidate root)
  (installation, path) <- lift (checkoutIdentity cfg)
  ExceptT (bindWebhookQueue cfg installation path)
  provider <- lift (providerContext cfg)
  ExceptT (Core.bindProvider provider)
  lift (ensureGitConfig cfg)
  ExceptT $ withSourceCheckout cfg $ do
    generations <- Records.readMove cfg handoff reviewed
    Transfer.restore (Records.checkoutRoot cfg) reviewed generations
  ExceptT (checkHandoffDestination cfg handoff reviewed)

destinationTarget :: AppConfig -> Text -> Text -> Handoff (SSH.Connection, Text)
destinationTarget cfg reviewed destination = do
  profile <- serviceProfile cfg
  raw <- git cfg ["show", reviewed <> ":" <> planPath cfg]
  connections <- either (throwE . T.pack) pure (A.eitherDecodeStrict' (TE.encodeUtf8 raw) >>= parseEither (SSH.planConnections (Just D.WholeFleet)))
  case filter (\target -> target.node == destination) connections of
    [found] -> pure (found, profile)
    _ -> throwE "The plan for the move is missing the new server's deployment SSH address. Check that server in the provider configuration."

checkReviewedCheckout :: AppConfig -> Text -> Handoff ()
checkReviewedCheckout cfg reviewed = do
  current <- git cfg ["rev-parse", "HEAD"]
  unless (current == reviewed) $
    throwE "Restore the provider repository on the new server to the commit shown in the move notice before continuing."
  dirty <- git cfg ["status", "--porcelain=v1", "-uno"]
  unless (T.null dirty) $
    throwE ("The publishing checkout differs from " <> reviewed <> ". Restore the reviewed files before continuing.\n" <> dirty)
  profile <- serviceProfile cfg
  plan <- readPlanAt cfg reviewed
  checkMoveRepository cfg profile plan
  host <- canonicalWebhookHost profile plan
  unless (host == normaliseHost cfg.appWebhookHost) $
    throwE ("The reviewed plan lists " <> host <> " as the canonical hostname for " <> profile <>
      ", but the service on the new server uses " <> cfg.appWebhookHost <>
      ". Deploy the reviewed service environment to the new server before continuing.")
  void (handoffHostnames cfg profile plan)

canonicalWebhookHost :: Text -> BL.ByteString -> Handoff Text
canonicalWebhookHost profile plan = do
  host <- either throwE pure (serviceHostInPlan profile plan)
  maybe (throwE ("The plan omits the provider service environment " <> profile <>
    ". Restore that environment before continuing the move.")) (pure . normaliseHost) host

handoffServingHosts :: Text -> BL.ByteString -> Handoff (Set.Set Text)
handoffServingHosts profile plan =
  Set.fromList . map normaliseHost <$> either throwE pure (serviceServingHostsInPlan profile plan)

handoffHostnames :: AppConfig -> Text -> BL.ByteString -> Handoff (Set.Set Text)
handoffHostnames cfg profile plan = do
  canonical <- canonicalWebhookHost profile plan
  serving <- handoffServingHosts profile plan
  unless (Set.member canonical serving) $
    throwE ("Set " <> canonical <> " to serve requests without a redirect in virtualHosts for " <> profile <> ". Generate the plan for the move again.")
  registered <- lift (registeredWebhookHosts cfg)
  pure (Set.insert canonical (Set.intersection serving registered))

checkHandoffOwner :: AppConfig -> Text -> Text -> Text -> IO (Either Text [Text])
checkHandoffOwner cfg handoff reviewed token = withSourceCheckout cfg $ do
  restored <- ExceptT (databaseResult (H.ticket cfg.appDatabase (MoveRef handoff reviewed) (tokenHash token) Nothing))
  case restored of
    Just True -> pure ()
    _ -> throwE "The new server is still waiting to take over deployments. Check the move notice on Projects before changing DNS."
  checkReviewedCheckout cfg reviewed
  profile <- serviceProfile cfg
  destination <- planNode cfg profile reviewed
  (_, hosts) <- checkLiveHandoffPlan cfg reviewed profile destination
  let args = ["--silent", "--show-error", "--fail", "--max-time", "5", "--unix-socket", cfg.appListenSocket, "http://localhost/hostenv-handoff-ready"]
  (code, _, err) <- lift $ Proc.readProcess (Proc.proc "curl" args)
  unless (code == ExitSuccess) $
    throwE ("Hostenv could not confirm that the new server can receive webhooks. Check the provider service log on that server before changing DNS. " <>
      TE.decodeUtf8With lenientDecode (BL.toStrict err))
  pure hosts

-- The deployment puts the source SSH address in the destination's private
-- runtime ticket so callbacks continue to work during public DNS cutover.
takeOverHandoff :: AppConfig -> Text -> Text -> Text -> Text -> Text -> SSH.Connection -> FilePath -> IO (Either Text ())
takeOverHandoff cfg handoff reviewed destination token ownership source generation = runExceptT $ do
  -- Check the reserved proof before asking the source to give up ownership.
  owns <- ExceptT (databaseResult (H.ticket cfg.appDatabase (MoveRef handoff reviewed) (tokenHash token) (Just ownership)))
  case owns of
    Just True -> pure ()
    Just False -> do
      ExceptT (checkHandoffDestination cfg handoff reviewed)
      manifest <- Records.manifestFor cfg handoff reviewed
      unless (Transfer.proposal manifest == generation) $
        throwE ("The ticket names a different generation. Restore the ticket for " <> T.pack (Transfer.proposal manifest) <> " before taking over.")
      profile <- serviceProfile cfg
      let callback action purpose = do
            let args = [action, handoff, reviewed, destination]
                payload = token <> "\n" <> (if action == "--prepare-transfer" then T.pack generation <> "\n" else "")
                process = Proc.setStdin (Proc.byteStringInput (BL.fromStrict (TE.encodeUtf8 payload))) (handoffSsh source profile args)
            result <- lift (tryIOError (timeout (120 * 1000000) (Proc.readProcess process)))
            pure $ case result of
              Right (Just (ExitSuccess, out, _)) -> Right (T.strip (TE.decodeUtf8With lenientDecode (BL.toStrict out)))
              Right (Just (ExitFailure code, _, err)) ->
                Left ("The request to " <> purpose <> " failed on " <> source.node <> " with exit status " <> T.pack (show code) <> ". " <>
                  T.replace token "[redacted]" (TE.decodeUtf8With lenientDecode (BL.toStrict err)))
              Right Nothing -> Left ("The request to " <> purpose <> " timed out on " <> source.node <> ". Check the move notice on that server before trying again.")
              Left err -> Left ("Could not connect to " <> source.node <> " over SSH. " <> T.pack (show err))
          requestTransfer = callback "--transfer-handoff" "transfer responsibility for deployments"
      -- The source can return a recorded receipt after the branch advances
      -- or the deadline passes. An initial transfer still checks both.
      transferred <- callback "--recover-handoff-receipt" "recover an earlier transfer"
      receipt <- case transferred of
        Right receipt -> pure receipt
        Left _ -> do
          response <- callback "--prepare-transfer" "publish the commit for the move" >>= either throwE pure
          grants <- maybe (throwE "Check the GitLab connection on the old server and retry the transfer.") pure
            (A.decodeStrict' (TE.encodeUtf8 response))
          ExceptT (databaseResult (Moves.importCredentials cfg.appDatabase (MoveRef handoff reviewed) grants))
          live <- liveRevision cfg
          unless (live == reviewed) $
            throwE "The provider branch no longer points to the reviewed move. Check ownership and the live commit on the old server."
          requestTransfer >>= either throwE pure
      confirmation <- maybe (throwE "Could not read the transfer confirmation from the old server. Check Projects there before continuing the move.") pure
        (A.decodeStrict' (TE.encodeUtf8 receipt))
      ExceptT (confirmHandoffDestination cfg handoff reviewed confirmation)
    _ -> throwE "The new server has no restored move matching this ticket. Check the handoff ID, commit and ownership hash against the reservation before trying again."

-- The source keeps each delivery until SSH returns a committed receipt.
-- While intake is open, drain through the last ID observed at entry.
drainHandoff :: AppConfig -> Text -> Text -> Text -> Text -> Maybe (FilePath -> IO (Either Text ())) -> IO (Either Text ())
drainHandoff cfg handoff reviewed destination token verify = withSourceCheckout cfg $
  drainHandoffLocked cfg handoff reviewed destination token (checkTicket <$> verify)
  where
    checkTicket check _ _ = do
      file <- maybe (throwE "Restore the source ticket for this move before closing webhook intake.") pure (sourceTicketFile cfg)
      (_, saved) <- readSourceTicket file handoff reviewed destination
      unless (saved == token) $
        throwE "The saved ticket has changed. Use the current ticket on the old server to finish forwarding notifications."
      ExceptT (check file)

-- Only a final drain has a cutover check. Never reuse a previous DNS result.
drainHandoffLocked :: AppConfig -> Text -> Text -> Text -> Text -> Maybe (SSH.Connection -> Text -> Handoff ()) -> Handoff ()
drainHandoffLocked cfg handoff reviewed destination token finalCheck = do
  (_, phase, _) <- authenticate cfg handoff reviewed destination token
  unless (phase == "transferred") $
    throwE "The old server is still responsible for deployments. Wait for the new server to take over before forwarding GitLab notifications."
  (connection, profile) <- destinationTarget cfg reviewed destination
  forM_ finalCheck $ \verify -> do
    verify connection profile
    receipt <- ExceptT (databaseResult (Moves.issueReceipt cfg.appDatabase (MoveRef handoff reviewed) token))
    ExceptT (databaseResult (Moves.closeEndpoint cfg.appDatabase (MoveRef handoff reviewed) receipt))
  pending <- ExceptT (databaseResult (Delivery.pendingForwards cfg.appDatabase))
  forM_ pending $ \notification -> do
    let message = A.object
          [ "handoff" A..= handoff, "revision" A..= reviewed, "token" A..= token
          , "notification" A..= Intake.encodeForward notification ]
    withExceptT (("Could not confirm delivery on " <> destination <> ". The old server still has the notification. ") <>)
      (sendToDestination connection profile "--receive-handoff-delivery" token message)
    ExceptT (databaseResult (Intake.acknowledgeSent cfg.appDatabase notification))
  forM_ finalCheck $ \_ -> do
    let ref = MoveRef handoff reviewed
    source <- ExceptT (databaseResult (Moves.requireDrained cfg.appDatabase ref))
    let finish = A.object
          [ "handoff" A..= handoff, "revision" A..= reviewed, "token" A..= token
          , "source" A..= source, "destination" A..= destination ]
    withExceptT ("The old server has sent all saved notifications and stopped accepting webhooks. Check the deployment log on the new server to see why it has yet to confirm the move. " <>) $
      sendToDestination connection profile "--finish-handoff-delivery" token finish
    void (ExceptT (databaseResult (Moves.finishForwarding cfg.appDatabase ref)))

sourceTicketFile :: AppConfig -> Maybe FilePath
sourceTicketFile cfg = (<> ".source") <$> cfg.appHandoffReservationFile

readSourceTicket :: FilePath -> Text -> Text -> Text -> Handoff (BS.ByteString, Text)
readSourceTicket ticketFile handoff reviewed destination = do
  bytes <- withExceptT (<> " Restore the ticket on the old server before changing DNS or forwarding GitLab notifications.")
    (ExceptT (readPrivateFile ticketFile))
  let fields = A.withObject "source handoff ticket" $ \o ->
        (,,,) <$> o A..: "handoff" <*> o A..: "revision" <*> o A..: "destination" <*> o A..: "token"
  token <- case A.eitherDecodeStrict' bytes >>= parseEither fields of
    Right (savedId, savedRevision, savedDestination, credential)
      | (savedId, savedRevision, savedDestination) == (handoff, reviewed, destination) -> pure credential
    _ -> throwE "The ticket on the old server is for a different move. Check the handoff ID in the Projects page notice before trying again."
  pure (bytes, token)

-- The source worker holds the checkout lock. Keep forwarding while DNS
-- converges, then stop the forwarder before closing intake and draining.
continueHandoffCutover :: AppConfig -> (Text -> FilePath -> Bool -> IO (Either Text ())) -> IO ()
continueHandoffCutover cfg cutover = forM_ (sourceTicketFile cfg) $ \ticketFile -> do
  moves <- requireDB (H.due cfg.appDatabase)
  forM_ moves $ \(handoff, reviewed, destination) -> do
    result <- runExceptT $ do
      (bytes, token) <- readSourceTicket ticketFile handoff reviewed destination
      drainHandoffLocked cfg handoff reviewed destination token $ Just $ \connection profile -> do
        let reinstall = Proc.setStdin (Proc.byteStringInput (BL.fromStrict bytes))
              (handoffSsh connection profile ["--restore-private-handoff-ticket", handoff, reviewed])
        restored <- lift (tryIOError (timeout (120 * 1000000) (Proc.readProcess reinstall)))
        case restored of
          Right (Just (ExitSuccess, _, _)) -> pure ()
          Right (Just (_, _, err)) -> throwE ("Hostenv could not confirm the ticket for the move over SSH. Check the deployment log on the new server. " <>
            T.replace token "[redacted]" (TE.decodeUtf8With lenientDecode (BL.toStrict err)))
          Right Nothing -> throwE "The new server took too long to confirm the ticket for the move. Check that the old server can connect to it over SSH."
          Left err -> throwE ("Could not connect to the new server to check its ticket for the move. " <> T.pack (show err))
        state <- ExceptT (databaseResult (H.cutover cfg.appDatabase))
        case state of
          "closed" -> ExceptT (cutover reviewed ticketFile True)
          "buffering" -> do
            -- Finish the current batch before closing intake. Cancelling a
            -- forwarding subprocess here can interrupt its acknowledgement.
            let forward task = do
                  done <- poll task
                  case done of
                    Just _ -> wait task
                    Nothing -> do
                      void $ runExceptT (drainHandoffLocked cfg handoff reviewed destination token Nothing)
                      threadDelay 1000000
                      forward task
            ExceptT (withAsync (cutover reviewed ticketFile False) forward)
          _ -> throwE "Check the move notice on the old server. Its webhook queue is no longer forwarding this move."
    case result of
      Left problem -> saveDetail cfg handoff problem
      Right () -> do
        saveDetail cfg handoff "DNS points to the new server, which has saved all notifications sent by the old one. The old server has stopped accepting webhooks. Hostenv will now remove the old service account."
        removeSourceTicket cfg

removeSourceTicket :: AppConfig -> IO ()
removeSourceTicket cfg = forM_ (sourceTicketFile cfg) $ \path -> do
  result <- tryIOError (removeFile path)
  case result of
    Left err | not (isDoesNotExistError err) -> ioError err
    _ -> pure ()

sendToDestination :: SSH.Connection -> Text -> Text -> Text -> A.Value -> Handoff ()
sendToDestination connection profile action token payload = ExceptT $ do
  let ssh = Proc.setStdin (Proc.byteStringInput (A.encode payload)) (handoffSsh connection profile [action])
  sent <- tryIOError $ timeout (30 * 1000000) (Proc.readProcess ssh)
  pure $ case sent of
    Right (Just (ExitSuccess, "stored\n", _)) -> Right ()
    Right (Just (ExitSuccess, _, _)) -> Left "SSH returned without a delivery acknowledgement."
    Right (Just (ExitFailure code, _, err)) ->
      Left ("SSH exited with status " <> T.pack (show code) <> ". " <>
        T.replace token "[redacted]" (TE.decodeUtf8With lenientDecode (BL.toStrict err)))
    Right Nothing -> Left "SSH timed out before returning a delivery acknowledgement."
    Left err -> Left ("Could not run SSH. " <> T.pack (show err))

handoffSsh :: SSH.Connection -> Text -> [Text] -> Proc.ProcessConfig () () ()
handoffSsh connection profile args =
  let command = "sudo -n -H -u " <> shellQuote profile <> " -- bash -lc " <>
        shellQuote ("cd \"$HOME\" && exec hostenv-provider-handoff " <> T.unwords args)
  in Proc.proc "ssh" (map T.unpack (SSH.sshArgs connection <> [command]))

shellQuote :: Text -> Text
shellQuote value = "'" <> T.replace "'" "'\\''" value <> "'"

receiveHandoffDelivery :: AppConfig -> A.Value -> IO (Either Text ())
receiveHandoffDelivery cfg payload = runExceptT $ do
  let fields = A.withObject "forwarded delivery" $ \o ->
        (,,,) <$> o A..: "handoff" <*> o A..: "revision" <*> o A..: "token" <*> o A..: "notification"
  (handoff,reviewed,token,message) <- either (const (throwE "Could not read the GitLab notification forwarded by the old server. Check its deployment log.")) pure (parseEither fields payload)
  notification <- maybe (throwE "Check the forwarded delivery and its original identifier on the old server.") pure (Intake.decodeForward message)
  move <- ExceptT (databaseResult (H.forwarding cfg.appDatabase (MoveRef handoff reviewed) (tokenHash token)))
  unless (move == Intake.forwardMove notification) (throwE "The notification belongs to another move. Check the move ID on each server.")
  void (ExceptT (databaseResult (Delivery.acceptForward cfg.appDatabase notification)))

-- Acknowledge the drain by recording the retirement on the destination,
-- which can finish deploying after the source account stops.
finishHandoffDelivery :: AppConfig -> A.Value -> IO (Either Text ())
finishHandoffDelivery cfg payload = runExceptT $ do
  let fields = A.withObject "handoff completion" $ \o ->
        (,,,,) <$> o A..: "handoff" <*> o A..: "revision" <*> o A..: "token" <*> o A..: "source" <*> o A..: "destination"
  (handoff, reviewed, token, source, destination) <-
    either (const (throwE "Could not read the old server's confirmation that it finished forwarding notifications. Check its deployment log.")) pure (parseEither fields payload)
  ExceptT (databaseResult (H.finish cfg.appDatabase (MoveRef handoff reviewed) (tokenHash token) source destination))

-- Called under the destination checkout lock. The recorded drain is enough
-- to resume retirement after a reboot without the runtime ticket.
continueHandoffRetirement :: AppConfig -> (Text -> Text -> Text -> Text -> [Text] -> IO (Either Text ())) -> IO ()
continueHandoffRetirement cfg retire = forM_ cfg.appServiceProfile $ \profile -> do
  rows <- requireDB (H.retirement cfg.appDatabase)
  forM_ rows $ \(handoff, reviewed, source, destination) -> do
    result <- runExceptT $ do
      checkReviewedCheckout cfg reviewed
      (live, hosts) <- checkLiveHandoffPlan cfg reviewed profile destination
      ExceptT (checkGitlabPinAccess cfg (Set.fromList [reviewed, live]))
      (installation,path) <- lift (checkoutIdentity cfg)
      selected <- Transfer.selection (Records.checkoutRoot cfg) >>=
        maybe (throwE "Check the numbered generation selected on the destination before retrying retirement.") pure
      reviewedGeneration <- Transfer.proposal <$> Records.manifestFor cfg handoff reviewed
      active <- G.current (Records.checkoutRoot cfg)
      unless (active == Just reviewedGeneration) $
        throwE "Restore the selected generation for the reviewed move before retiring the old server."
      ExceptT (retire reviewed profile source destination hosts)
      ExceptT (databaseResult (Moves.retireMove cfg.appDatabase (MoveRef handoff reviewed) live (fromInteger selected) installation (T.unpack path)))
    case result of
      Left err -> requireDB (H.retirementFailed cfg.appDatabase handoff err)
      Right () -> pure ()

withSourceCheckout :: AppConfig -> Handoff a -> IO (Either Text a)
withSourceCheckout cfg action = withCheckoutLock cfg $ runExceptT $ do
  binding <- lift (checkoutIdentity cfg)
  owner <- ExceptT (databaseResult (H.bound cfg.appDatabase binding))
  unless owner $
    throwE "Run the command as the provider service account on the old server. Check that the service is using its usual copy of the provider repository."
  provider <- lift (providerContext cfg)
  ExceptT (Core.checkAuthority provider)
  action

authenticate :: AppConfig -> Text -> Text -> Text -> Text -> Handoff (Text, Text, Bool)
authenticate cfg handoff reviewed destination token = do
  let repo = cfg.appRepository
  rows <- ExceptT (databaseResult (H.authenticate cfg.appDatabase (MoveRef handoff reviewed) destination repo.url repo.branch))
  case rows of
    [(base, phase, withinDeadline, Just expected)]
      | tokenMatches expected token ->
          pure (base, phase, withinDeadline)
    _ -> throwE "The request could not be matched to the current move. Check the handoff ID and commit in the Projects page notice."

deadlineMessage :: Text
deadlineMessage = "The provider service handoff deadline expired. Open Projects on the old server to see whether you can continue the move."

tokenHash :: Text -> Text
tokenHash value = T.pack (show (Hash.hash (TE.encodeUtf8 value) :: Hash.Digest Hash.SHA256))

tokenMatches :: Text -> Text -> Bool
tokenMatches expected value = BA.constEq (TE.encodeUtf8 expected) (TE.encodeUtf8 (tokenHash value))

planNode :: AppConfig -> Text -> Text -> Handoff Text
planNode cfg profile revision =
  readPlanAt cfg revision >>= either throwE pure . serviceNodeInPlan profile

readPlanAt :: AppConfig -> Text -> Handoff BL.ByteString
readPlanAt cfg revision = BL.fromStrict . TE.encodeUtf8 <$> git cfg ["show", revision <> ":" <> planPath cfg]

serviceProfile :: AppConfig -> Handoff Text
serviceProfile cfg =
  maybe (throwE "The service configuration is missing its deployment account name. Deploy the service project using the Hostenv provider service module so it supplies the account name.") pure cfg.appServiceProfile

-- Finish the prepared move before deploying newer changes. Check the fetched
-- revision before DNS changes and again before removing the old account.
checkLiveHandoffPlan :: AppConfig -> Text -> Text -> Text -> Handoff (Text, [Text])
checkLiveHandoffPlan cfg reviewed profile destination = do
  void (git cfg ["fetch", "--no-tags", "--", cfg.appRepository.url, branchRef cfg])
  live <- git cfg ["rev-parse", "FETCH_HEAD"]
  withExceptT (("The latest provider revision " <> live <> " must contain the commit for the move " <> reviewed <>
    ". Check the provider branch history before continuing. ") <>) $
    void (git cfg ["merge-base", "--is-ancestor", reviewed, live])
  plan <- readPlanAt cfg live
  withExceptT (("The latest provider commit " <> live <> " cannot finish this move. ") <>) $
    checkMoveRepository cfg profile plan
  node <- either (throwE . (("Could not read the service placement at " <> live <> ". Check " <> planPath cfg <> ". ") <>)) pure
    (serviceNodeInPlan profile plan)
  unless (node == destination) $
    throwE ("The plan at " <> live <> " assigns " <> profile <> " to " <> node <>
      ". The move is paused. Review " <> planPath cfg <> " and publish a plan that keeps the service on " <> destination <> " to finish this move.")
  needed <- readPlanAt cfg reviewed >>= handoffHostnames cfg profile
  serving <- handoffServingHosts profile plan
  let removed = Set.toAscList (Set.difference needed serving)
  unless (null removed) $
    throwE ("The plan at " <> live <> " stops serving webhooks at " <> T.intercalate ", " removed <>
      ". Keep those hostnames in virtualHosts without a redirect until the move finishes.")
  pure (live, Set.toAscList needed)

planPath :: AppConfig -> Text
planPath cfg = T.pack (normalise (cfg.appFlakeRoot </> "generated/plan.json"))

branchRef :: AppConfig -> Text
branchRef cfg = "refs/heads/" <> cfg.appRepository.branch

git :: AppConfig -> [Text] -> Handoff Text
git cfg args = ExceptT $ do
  result <- timeout (90 * 1000000) (runProviderGit cfg cfg.appDataDir args)
  pure $ case result of
    Nothing -> Left "Git timed out during the move. Check whether the commit shown in Projects reached the provider branch before retrying."
    Just command -> either (Left . commandErrorText) (Right . T.dropWhileEnd (== '\n') . (.outStdout)) command

liveRevision :: AppConfig -> Handoff Text
liveRevision cfg = do
  let target = branchRef cfg
  output <- git cfg ["ls-remote", "--exit-code", "--refs", "--", cfg.appRepository.url, target]
  revision <- either throwE pure (exactRemoteRef target output)
  maybe (throwE "Git could not identify the live provider revision. Check the repository and branch settings.") pure revision

recordPublication :: AppConfig -> Text -> Text -> Text -> IO ()
recordPublication cfg handoff _ reviewed = requireDB (Moves.publishMove cfg.appDatabase (MoveRef handoff reviewed) reviewed)

-- Called by the worker under the checkout lock. A failed observation or
-- uncertain publication leaves the queue paused and records what to check.
recoverExpiredHandoff :: AppConfig -> IO ()
recoverExpiredHandoff cfg = do
  rows <- requireDB (H.expiry cfg.appDatabase)
  forM_ rows $ \(handoff, base, reviewed, phase) -> do
    observed <- runExceptT (liveRevision cfg)
    case observed of
      Right live | phase == ("preparing" :: Text), live == base -> do
        void (reopenSource cfg handoff reviewed base phase Nothing)
      Right live | phase == "publishing", live == reviewed -> recordPublication cfg handoff base reviewed
      Right live -> saveDetail cfg handoff
        ("When time ran out, the latest commit on the provider branch was " <> live <> ". Compare it with the commit for the move and check which server is responsible for deployments before resuming them.")
      Left problem -> saveDetail cfg handoff
        ("The deadline expired while checking the provider branch. " <> problem)

resumeRestoredSource :: AppConfig -> Text -> Text -> IO (Either Text ())
resumeRestoredSource cfg handoff restored = withSourceCheckout cfg $ do
  let repo = cfg.appRepository
  rows <- ExceptT (databaseResult (H.recovery cfg.appDatabase handoff))
  (source, base, reviewed, phase) <- case rows of
    [row] -> pure row
    _ -> throwE "Resume on the old server only after the deadline and while it is still responsible for deployments. Check the move notice on the Projects page."
  live <- liveRevision cfg
  unless (live == restored && live /= reviewed && live /= base) $
    throwE "Push a new commit that assigns the provider service to the old server. Then run this command with the full ID of that commit."
  void (git cfg ["fetch", "--no-tags", "--", repo.url, branchRef cfg])
  void (git cfg ["merge-base", "--is-ancestor", base, restored])
  profile <- serviceProfile cfg
  plan <- readPlanAt cfg restored
  checkMoveRepository cfg profile plan
  node <- either throwE pure (serviceNodeInPlan profile plan)
  unless (node == source) $
    throwE ("The live plan puts " <> profile <> " on " <> node <> ". Restore it to " <> source <> " before resuming.")
  confirmed <- liveRevision cfg
  unless (confirmed == restored) $
    throwE "The provider branch changed during recovery. Check the new commit before resuming deployments on the old server."
  resumed <- lift (reopenSource cfg handoff reviewed base phase (Just restored))
  unless resumed $
    throwE "The move record changed before deployments could resume on the old server. Check the move notice on the Projects page."

reopenSource :: AppConfig -> Text -> Text -> Text -> Text -> Maybe Text -> IO Bool
reopenSource cfg handoff reviewed base phase restored = do
  result <- databaseResult (Moves.cancelExpired cfg.appDatabase (MoveRef handoff reviewed) base phase restored)
  let cancelled = result == Right ()
  forM_ (either Just (const Nothing) result) (saveDetail cfg handoff)
  when cancelled $ do
    cleanup <- tryIOError (Transfer.releaseTemporary (Records.checkoutRoot cfg))
    case cleanup of
      Left err -> saveDetail cfg handoff ("Deployments have resumed, but Hostenv could not remove the temporary generation roots. Check the permissions in " <>
        T.pack (Records.checkoutRoot cfg) <> " before starting another move. " <> T.pack (show err))
      Right () -> pure ()
    removeSourceTicket cfg
  pure cancelled

saveDetail :: AppConfig -> Text -> Text -> IO ()
saveDetail cfg handoff message = requireDB (H.detail cfg.appDatabase handoff message)

-- A normal handover needs no administrator action. Keep its progress
-- separate from a stalled move, even when both pause deployments.
sourceHandoffStatus :: AppConfig -> IO (Maybe MoveStatus)
sourceHandoffStatus = handoffStatus False

-- Command diagnostics belong to the online report. The browser can retain
-- the ownership and recovery state when the provider cannot be reached.
handoffStatus :: Bool -> AppConfig -> IO (Maybe MoveStatus)
handoffStatus savedOnly cfg = do
  (rows,destinationRows) <- requireDB (H.status cfg.appDatabase)
  pure $ case rows of
    [(handoff, source, destination, reviewed, phase, detail, preparationError, expired)] ->
      let state
            | phase `elem` ["cancelled","transferred"] = Finished
            | expired || not (T.null preparationError) = Stalled
            | otherwise = Moving
      in Just $ state ("Moving the provider service from " <> source <> " to " <> destination <> ". Handoff ID " <> handoff <> ". Commit for the move " <> reviewed <> ". " <>
        stage phase expired <> T.concat [" " <> message | message <- [detail, preparationError], not savedOnly, not (T.null message)])
    _ -> case destinationRows of
      [(handoff,source,destination,revision,owned,received,retiring,retired,reason)] ->
        let identity = " Handoff ID " <> handoff <> ". Commit for the move " <> revision <> "."
            owner = destination <> " is responsible for deployments. "
            notice
              | not owned && not received = Moving ("Waiting for confirmation from " <> source <> ". Both workers remain paused.")
              | not owned = Stalled (owner <> "Check the generation selection on " <> destination <> " before deployments can resume.")
              | retired = Finished (owner <> "Hostenv has moved the provider service and removed its account on " <> source <> ".")
              | Just old <- retiring = (if T.null reason then Moving else Stalled) (owner <>
                  "This server is accepting GitLab notifications. Deployments will resume after Hostenv removes the old service account on " <>
                  old <> "." <> if savedOnly || T.null reason then "" else " " <> reason)
              | otherwise = Moving (owner <> "This server has taken over the provider service. " <>
                  "Deployments are paused while the old server forwards its remaining GitLab notifications. Check Projects on the old server if forwarding stalls.")
        in Just $ case notice of
          Moving message -> Moving (message <> identity)
          Finished message -> Finished (message <> identity)
          Stalled message -> Stalled (message <> identity)
      _ -> Nothing
  where
    stage :: Text -> Bool -> Text
    stage "preparing" False = "Hostenv is setting up the new server. Deployments are paused and the old server is saving GitLab notifications."
    stage "preparing" True = "Time ran out while Hostenv was preparing the new server. This server is still saving GitLab notifications and deployments remain paused."
    stage "publishing" _ = "Hostenv started pushing the commit for the move. Check whether it reached the provider branch before resuming deployments."
    stage "published" False = "The commit for the move is on the provider branch. Deployments are paused while the new server takes over."
    stage "published" True = "The commit for the move reached the provider branch. The new server ran out of time to take over. Deployments are paused while you decide whether to continue the move or keep the service on the old server."
    stage "transferred" _ = "The new server is now responsible for deployments. Check progress on its Projects page once DNS points to it."
    stage "cancelled" _ = "Hostenv cancelled the move. The old server has resumed deployments and kept the GitLab notifications it saved."
    stage _ _ = "Check the deployment logs on both servers before resuming deployments."
