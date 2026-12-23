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
import Data.Int (Int64)
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Data.Text.Encoding.Error (lenientDecode)
import qualified Data.ByteString.Lazy as BL
import Database.PostgreSQL.Simple
  ( Connection, Only(..), execute, execute_, query, query_, withTransaction )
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
import Hostenv.Provider.DB
  ( WebhookIntake(..), bindWebhookQueue, receiveDelivery, enqueueProviderPush, finishProjectDelivery, isOwnProviderPush, lockWebhookIntake, queueIsOpen, queuePausedMessage
  , recordProviderPush, withDb
  )
import Hostenv.Provider.Gitlab (readGitlabConnections, restoreGitlabConnections)
import qualified Hostenv.Provider.Operation as Core
import qualified Hostenv.Provider.Publisher as Publisher
import qualified Hostenv.Provider.HandoffRecords as Records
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
  let repo = cfg.appRepository
  changed <- lift $ withDb cfg $ \conn -> execute conn
    "WITH approved AS (UPDATE provider_publication SET allow_dropped_webhook_hosts = TRUE \
    \WHERE provider_url = ? AND provider_branch = ? AND proposed_commit = ? AND deploy_commit IS NULL RETURNING event_id) \
    \UPDATE webhook_events SET available_at = now() FROM approved WHERE id = approved.event_id"
    (repo.url, repo.branch, revision)
  unless (changed == 1) $
    throwE ("There is no unpublished provider update for " <> revision <>
      ". Copy the full commit ID from the deployment notice on Deployments.")

data Trigger = ManualMove | ProjectDelivery Int64 Int64 | BranchDeployment | OperatorRequest Text (Maybe Text)

-- The webhook worker already holds the checkout lock.
provisionQueuedHandoff
  :: AppConfig -> Text -> Text -> Trigger
  -> (FilePath -> IO (Either Text ())) -> IO (Either Text Text)
provisionQueuedHandoff cfg base reviewed trigger provision = runExceptT $ do
  approval <- case trigger of
    ProjectDelivery event _ -> lift $ withDb cfg $ \conn -> query conn
      "SELECT allow_dropped_webhook_hosts FROM provider_publication WHERE event_id = ? AND proposed_commit = ?"
      (event, reviewed)
    _ -> pure []
  ticket <- beginHandoffLocked cfg base reviewed 3600 trigger (approval == [Only True])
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
      lift $ withDb cfg $ \conn -> void (execute conn
        "UPDATE provider_handoff_source SET preparation_error = ? WHERE handoff_id = ?"
        (detail, handoff))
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
  let (event,request,preparation) = case trigger of
        ProjectDelivery ident version -> (Just (ident,version),Nothing,Nothing)
        OperatorRequest key saved -> (Nothing,Just key,T.unpack <$> saved)
        _ -> (Nothing,Nothing,Nothing)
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
    _ -> pure ()
  review@(generations,_) <- Records.capture cfg reviewed preparation
  sourceConnection <- planConnection cfg base source
  handoff <- lift (randomToken 24)
  token <- lift (randomToken 32)
  proof <- lift (randomToken 32)
  let repo = cfg.appRepository
  void (git cfg ["update-ref", "refs/hostenv/handoffs/" <> handoff, reviewed])
  let ticket = handoffTicket handoff token proof source destination profile reviewed sourceConnection (Transfer.proposal generations)
  path <- maybe (throwE "Set handoffReservationFile on the old server so its worker can save the move ticket.") pure (sourceTicketFile cfg)
  saved <- lift $ tryIOError $ withDb cfg $ \conn -> withTransaction conn $ do
    locked <- query_ conn "SELECT state FROM provider_queue_state WHERE singleton FOR UPDATE"
    inserted <- if locked == [Only ("open" :: Text)] then execute conn
      "INSERT INTO provider_handoff_source (handoff_id, provider_url, provider_branch, source_node, destination_node, base_commit, reviewed_commit, deadline, phase, token_hash, ownership_proof) \
      \VALUES (?, ?, ?, ?, ?, ?, ?, clock_timestamp() + ? * interval '1 second', 'preparing', ?, ?) \
      \ON CONFLICT (singleton) DO UPDATE SET handoff_id = EXCLUDED.handoff_id, provider_url = EXCLUDED.provider_url, provider_branch = EXCLUDED.provider_branch, \
      \source_node = EXCLUDED.source_node, destination_node = EXCLUDED.destination_node, base_commit = EXCLUDED.base_commit, reviewed_commit = EXCLUDED.reviewed_commit, \
      \deadline = EXCLUDED.deadline, phase = EXCLUDED.phase, token_hash = EXCLUDED.token_hash, \
      \ownership_proof = EXCLUDED.ownership_proof, next_check_at = NULL, operator_detail = '', preparation_error = '', drain_completed = FALSE WHERE provider_handoff_source.phase = 'cancelled'"
      (handoff, repo.url, repo.branch, source, destination, base, reviewed, seconds, tokenHash token, proof)
      else pure 0
    when (inserted == 1) $ do
      case trigger of
        ManualMove -> do
          void (query_ conn "SELECT deployment.recover_claims()" :: IO [Only Int])
          void (execute_ conn "INSERT INTO provider_worker(singleton) VALUES(true) ON CONFLICT DO NOTHING")
          void (execute conn "UPDATE provider_worker SET publisher='service',revision=?,checked_at=clock_timestamp()" (Only live))
        _ -> pure ()
      void (execute conn "UPDATE provider_handoff_source SET trigger_event = ?, trigger_generation = ?, branch_tip = ?, staged = FALSE WHERE singleton"
        (fst <$> event, snd <$> event, live))
      let manual = case trigger of
            ManualMove -> True
            _ -> False
      Records.record conn handoff reviewed source destination request manual review
      forM_ request $ \key -> void (execute conn "INSERT INTO provider_request_output (request,message) VALUES (?,?)"
        (key, "Moving the provider service from " <> source <> " to " <> destination <> ". Handoff " <> handoff <>
          ". Follow this request at the same address after the move."))
      writePrivateFile path (TE.decodeUtf8 (BL.toStrict (A.encode ticket)))
      -- The destination resumes the saved publication after retirement.
      void (execute_ conn "UPDATE provider_queue_state SET state = 'buffering' WHERE singleton")
    pure (inserted == 1)
  recorded <- case saved of
    Left err -> throwE ("Could not save the move and its ticket at " <> T.pack path <>
      ". Check the directory permissions and database connection. " <> T.pack (show err))
    Right result -> pure result
  unless recorded (throwE "A move is already recorded for this provider service. Check the move notice on the Projects page before starting another.")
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
  let repo = cfg.appRepository
  rows <- lift $ withDb cfg $ \conn -> query conn
    "UPDATE provider_handoff_source SET renewal_generation = renewal_generation + 1 \
    \WHERE handoff_id = ? AND reviewed_commit = ? AND provider_url = ? AND provider_branch = ? \
    \AND (phase IN ('publishing', 'published') OR (phase='preparing' AND branch_tip=reviewed_commit)) AND deadline <= clock_timestamp() \
    \RETURNING base_commit, source_node, destination_node, phase, ownership_proof, renewal_generation"
    (handoff, reviewed, repo.url, repo.branch)
  (base, source, destination, phase, proof, generation) <- case rows of
    [(base, source, destination, phase, Just proof, generation)] -> pure (base, source, destination, phase :: Text, proof, generation :: Int64)
    _ -> throwE "Check the move notice on Projects. You can renew the move when its deadline has passed and the old server still has responsibility for deployments."
  live <- liveRevision cfg
  unless (live == reviewed) $
    throwE "The provider branch now points to a different commit. Compare it with the commit in the move notice on the Projects page."
  when (phase == "preparing") $ lift $ withDb cfg $ \conn -> void (execute conn
    "UPDATE provider_handoff_source SET phase='publishing' WHERE handoff_id=? AND phase='preparing' AND staged" (Only handoff))
  -- The reviewed commit may already be live while the copy is incomplete.
  -- Leave that move in preparation until staging confirms the destination.
  when (phase /= "published") (lift (recordPublication cfg handoff base reviewed))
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
  updated <- lift $ withDb cfg $ \conn -> execute conn
    "UPDATE provider_handoff_source SET token_hash = ?, deadline = clock_timestamp() + interval '60 minutes', \
    \operator_detail = '', next_check_at = NULL WHERE handoff_id = ? AND deadline <= clock_timestamp() \
    \AND (phase = 'published' OR (phase='preparing' AND NOT staged AND branch_tip=reviewed_commit))"
    (tokenHash token, handoff)
  unless (updated == 1) $
    throwE "The move changed before Hostenv could accept the renewed ticket. Check Projects on the old server for the current stage of the move."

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
      rows <- lift $ withDb cfg $ \conn -> query conn
        "SELECT branch_tip FROM provider_handoff_source WHERE handoff_id=? AND staged" (Only handoff)
      tip <- case rows of
        [Only (Just tip)] -> pure tip
        _ -> throwE "Finish copying and checking the database, checkout and generations on the new server before publishing the move."
      unless (live == tip) $ do
        let detail = "The provider branch changed after Hostenv prepared the move. Compare the latest commit with the one shown on the Projects page before trying again."
        lift (saveDetail cfg handoff detail)
        throwE detail
      started <- lift $ withDb cfg $ \conn ->
        execute conn
          "UPDATE provider_handoff_source SET phase = 'publishing', operator_detail = '' WHERE handoff_id = ? AND phase = 'preparing' AND deadline > clock_timestamp()"
          (Only handoff)
      unless (started == 1) (throwE deadlineMessage)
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
          when (any rejected (T.lines err.errStdout)) $ lift $ withDb cfg $ \conn ->
            void (execute conn "UPDATE provider_handoff_source SET phase = 'preparing' WHERE handoff_id = ? AND phase = 'publishing'" (Only handoff))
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
    Just _ -> ExceptT (withDb cfg readGitlabConnections)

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
    moved <- lift $ withDb cfg $ \conn -> withTransaction conn $ do
      -- Finish any in-flight refresh before handing over the current grants.
      void (query_ conn "SELECT state FROM provider_queue_state WHERE singleton FOR UPDATE" :: IO [Only Text])
      execute conn
        "UPDATE provider_handoff_source SET phase = 'transferred', operator_detail = '' WHERE handoff_id = ? AND phase = 'published' AND deadline > clock_timestamp()"
        (Only handoff)
    unless (moved == 1) (throwE deadlineMessage)
  ExceptT $ withDb cfg $ \conn -> runExceptT $ do
    confirmations <- lift $ query conn
      "SELECT ownership_proof FROM provider_handoff_source WHERE handoff_id = ? AND phase = 'transferred'" (Only handoff)
    proof <- case confirmations of
      [Only (Just proof)] -> pure (proof :: Text)
      _ -> throwE "The old server recorded the transfer. It could not confirm the transfer to the new server. Leave deployments paused and check the move notice on the old server."
    grants <- ExceptT (readGitlabConnections conn)
    pure (A.object ["proof" A..= proof, "gitlabConnections" A..= grants])

-- Only the source has the preimage of the destination's reserved proof.
-- It releases that value after durably giving up the queue.
confirmHandoffDestination :: AppConfig -> Text -> Text -> A.Value -> IO (Either Text ())
confirmHandoffDestination cfg handoff reviewed receipt = withSourceCheckout cfg $ do
  let fields = A.withObject "handoff receipt" $ \o ->
        (,) <$> o A..: "proof" <*> o A..: "gitlabConnections"
  (proof, grants) <- either (const (throwE "The old server did not send the ownership proof and GitLab connections. Check the move notice on that server.")) pure
    (parseEither fields receipt)
  reservation <- lift $ withDb cfg $ \conn -> query conn
    "SELECT owned, state, ownership_hash, receipt_received FROM provider_handoff_destination JOIN provider_queue_state USING (singleton) \
    \WHERE handoff_id = ? AND reviewed_commit = ? AND restored"
    (handoff, reviewed)
  case reservation of
    [(True, state, Just expected, _)] | state `elem` (["receiving", "open"] :: [Text]), tokenMatches expected proof -> pure ()
    [(False, "closed", Just expected, received)] | tokenMatches expected proof -> do
      checkReviewedCheckout cfg reviewed
      generations <- Records.readMove cfg handoff reviewed
      selection <- Transfer.verifySelection (Records.checkoutRoot cfg) reviewed generations received
      -- The source has committed the receipt. Remember it before switching
      -- so that a lost nix-env reply cannot cause a second publication.
      lift $ withDb cfg $ \conn -> void (execute conn
        "UPDATE provider_handoff_destination SET receipt_received=TRUE WHERE handoff_id=? AND NOT owned" (Only handoff))
      Transfer.select (Records.checkoutRoot cfg) generations selection
      selected <- Transfer.selection (Records.checkoutRoot cfg) >>=
        maybe (throwE "Check the numbered generation selected on the destination before retrying takeover.") pure
      profile <- serviceProfile cfg
      destination <- planNode cfg profile reviewed
      opened <- lift $ withDb cfg $ \conn -> withTransaction conn $ do
        gate <- query_ conn "SELECT state FROM provider_queue_state WHERE singleton FOR UPDATE"
        if gate == [Only ("closed" :: Text)]
          then do
            updated <- execute conn
              "UPDATE provider_handoff_destination SET owned = TRUE WHERE handoff_id = ? AND reviewed_commit = ? AND restored AND NOT owned"
              (handoff, reviewed)
            when (updated == 1) $ do
              void (execute conn "DELETE FROM provider_cancelled_destination WHERE node = ?" (Only destination))
              void (query conn "SELECT handoff.record_selection(?,?)" (handoff,selected) :: IO [Only Bool])
              restoreGitlabConnections conn grants
              -- The receipt also confirms publication of the reviewed commit.
              let repo = cfg.appRepository
              published <- query conn
                "UPDATE provider_publication SET deploy_commit = proposed_commit \
                \WHERE (provider_url, provider_branch, proposed_commit) = (?, ?, ?) AND deploy_commit IS NULL RETURNING base_commit"
                (repo.url, repo.branch, reviewed)
              forM_ published $ \(Only base) -> recordProviderPush conn repo (branchRef cfg) base reviewed
              void (execute_ conn "UPDATE provider_queue_state SET state = 'receiving' WHERE singleton")
            pure (updated == 1)
          else pure False
      unless opened (throwE "The record of the move changed on the new server before it could take over deployments. Check the deployment log on that server before trying again.")
    _ -> throwE "The new server could not match the confirmation from the old server to this move. Check the move notice on the old server before retrying."

-- Both servers check the same Git revision. The source records its URL
-- and branch when it pauses, and checks them again on each callback.
checkMoveRepository :: AppConfig -> Text -> BL.ByteString -> Handoff ()
checkMoveRepository cfg profile plan = do
  let repo = cfg.appRepository
  either throwE pure (D.checkMoveRepository (D.Service profile repo.url repo.branch) plan)

checkHandoffDestination :: AppConfig -> Text -> Text -> IO (Either Text ())
checkHandoffDestination cfg handoff reviewed = withSourceCheckout cfg $ do
  ready <- lift $ withDb cfg $ \conn -> query conn
    "SELECT EXISTS (SELECT FROM provider_handoff_destination JOIN provider_queue_state USING (singleton) \
    \WHERE handoff_id = ? AND reviewed_commit = ? AND restored AND NOT owned AND state = 'closed')"
    (handoff, reviewed)
  unless (ready == [Only True]) $
    throwE "Restore the database for this move on the new server before it can take over deployments."
  checkReviewedCheckout cfg reviewed
  generations <- Records.readMove cfg handoff reviewed
  revisions <- Records.queuedRevisions cfg generations
  forM_ revisions $ \revision -> void (git cfg ["cat-file", "-e", revision <> "^{commit}"])
  let root = Records.checkoutRoot cfg
  receipt <- lift $ withDb cfg $ \conn -> query conn
    "SELECT receipt_received FROM provider_handoff_destination WHERE handoff_id=?" (Only handoff)
  void (Transfer.verifySelection root reviewed generations (receipt == [Only True]))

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
    lift $ withDb cfg $ \conn -> void (execute conn
      "UPDATE provider_handoff_source SET staged=TRUE,preparation_error='' WHERE handoff_id=? AND phase='preparing'" (Only handoff))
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
  ready <- lift $ withDb cfg $ \conn -> query conn
    "SELECT EXISTS (SELECT FROM provider_handoff_destination JOIN provider_queue_state USING (singleton) \
    \WHERE handoff_id = ? AND reviewed_commit = ? AND restored AND NOT owned AND state = 'closed')"
    (handoff, reviewed)
  unless (ready == [Only True]) (throwE "Restore the database for this move on the new server before copying the provider repository.")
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
  restored <- lift $ withDb cfg $ \conn -> query conn
    "SELECT token_hash FROM provider_handoff_destination JOIN provider_queue_state USING (singleton) \
    \WHERE handoff_id = ? AND reviewed_commit = ? AND restored AND owned AND state IN ('receiving', 'open')"
    (handoff, reviewed)
  case restored of
    [Only (Just expected)] | tokenMatches expected token -> pure ()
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
takeOverHandoff :: AppConfig -> Text -> Text -> Text -> Text -> SSH.Connection -> FilePath -> IO (Either Text ())
takeOverHandoff cfg handoff reviewed destination token source generation = runExceptT $ do
  owns <- lift $ withDb cfg $ \conn -> query conn
    "SELECT owned FROM provider_handoff_destination WHERE handoff_id = ? AND reviewed_commit = ? AND restored AND token_hash = ?"
    (handoff, reviewed, tokenHash token)
  case owns of
    [Only True] -> pure ()
    [Only False] -> do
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
          lift $ withDb cfg $ \conn -> withTransaction conn (restoreGitlabConnections conn grants)
          live <- liveRevision cfg
          unless (live == reviewed) $
            throwE "The provider branch no longer points to the reviewed move. Check ownership and the live commit on the old server."
          requestTransfer >>= either throwE pure
      confirmation <- maybe (throwE "Could not read the transfer confirmation from the old server. Check Projects there before continuing the move.") pure
        (A.decodeStrict' (TE.encodeUtf8 receipt))
      ExceptT (confirmHandoffDestination cfg handoff reviewed confirmation)
    _ -> throwE "Set up the new server recorded in the ticket for this move before it can take over deployments."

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
    lift $ withDb cfg $ \conn ->
      void (execute_ conn "UPDATE provider_queue_state SET state = 'closed' WHERE singleton AND state = 'buffering'")
  limit <- lift $ withDb cfg $ \conn -> query_ conn "SELECT COALESCE(max(id), 0) FROM provider_delivery_buffer"
  case limit of
    [Only lastId] -> sendThrough connection profile lastId
    _ -> throwE "Hostenv could not read the saved GitLab notifications. Check PostgreSQL on the old server before trying again."
  forM_ finalCheck $ \_ -> do
    sourceRows <- lift $ withDb cfg $ \conn ->
      query conn "SELECT source_node FROM provider_handoff_source WHERE handoff_id = ?" (Only handoff)
    source <- case sourceRows of
      [Only node] -> pure (node :: Text)
      _ -> throwE "Hostenv could not find the old server in the move record. Check the move notice before removing the old account."
    let finish = A.object
          [ "handoff" A..= handoff, "revision" A..= reviewed, "token" A..= token
          , "source" A..= source, "destination" A..= destination
          ]
    withExceptT ("The old server has sent all saved notifications and stopped accepting webhooks. Check the deployment log on the new server to see why it has yet to confirm the move. " <>) $
      sendToDestination connection profile "--finish-handoff-delivery" token finish
    lift $ withDb cfg $ \conn -> void (execute conn
      "UPDATE provider_handoff_source SET drain_completed = TRUE WHERE handoff_id = ? AND phase = 'transferred'"
      (Only handoff))
  where
    sendThrough connection profile lastId = do
      buffer <- lift $ withDb cfg $ \conn -> query conn
        "SELECT id,delivery_id::text,webhook_id::text,external_delivery_id,project_id, COALESCE(ref, ''), COALESCE(before_commit, ''), COALESCE(after_commit, '') \
        \FROM provider_delivery_buffer WHERE id <= ? ORDER BY id LIMIT 100" (Only (lastId :: Int64)) :: IO [(Int64, Text, Text, Text, Maybe Int64, Text, Text, Text)]
      forM_ buffer $ \(ident, original, hook, external, project, ref, before, after) -> do
        let message = A.object
              [ "handoff" A..= handoff, "revision" A..= reviewed, "token" A..= token
              , "delivery" A..= ident, "notification" A..= (original,hook,external,project,ref,before,after)
              ]
            detail = "Could not confirm delivery " <> T.pack (show ident) <> " on " <> destination <>
              ". The old server still has the notification. Check the deployment log on the new server for the cause. "
        withExceptT (detail <>) (sendToDestination connection profile "--receive-handoff-delivery" token message)
        lift $ withDb cfg $ \conn -> void (execute conn "DELETE FROM provider_delivery_buffer WHERE id = ?" (Only ident))
      unless (null buffer) (sendThrough connection profile lastId)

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
  let repo = cfg.appRepository
  moves <- withDb cfg $ \conn -> query conn
    "UPDATE provider_handoff_source SET next_check_at = clock_timestamp() + interval '15 seconds' \
    \WHERE phase = 'transferred' AND NOT drain_completed AND provider_url = ? AND provider_branch = ? \
    \AND (next_check_at IS NULL OR next_check_at <= clock_timestamp()) RETURNING handoff_id, reviewed_commit, destination_node"
    (repo.url, repo.branch)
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
        state <- lift $ withDb cfg $ \conn -> query_ conn "SELECT state FROM provider_queue_state WHERE singleton"
        case (state :: [Only Text]) of
          [Only "closed"] -> ExceptT (cutover reviewed ticketFile True)
          [Only "buffering"] -> do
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
        (,,,,) <$> o A..: "handoff" <*> o A..: "revision" <*> o A..: "token" <*> o A..: "delivery" <*> o A..: "notification"
  (handoff, reviewed, token, ident, (original,hook,external,project,ref,before,after)) <-
    either (const (throwE "Could not read the GitLab notification forwarded by the old server. Check its deployment log.")) pure (parseEither fields payload)
  ExceptT $ withDb cfg $ \conn -> withTransaction conn $ do
    intake <- lockWebhookIntake conn
    reservation <- query conn
      "SELECT token_hash FROM provider_handoff_destination WHERE handoff_id = ? AND reviewed_commit = ? AND owned"
      (handoff :: Text, reviewed :: Text)
    case (intake, reservation) of
      (Just QueueDeliveries, [Only (Just expected)]) | tokenMatches expected token -> do
        added <- execute conn
          "INSERT INTO provider_forwarded_delivery (handoff_id, delivery_id) VALUES (?, ?) ON CONFLICT DO NOTHING"
          (handoff, ident :: Int64)
        when (added == 1) $
          replayDelivery cfg conn original hook external project (ref,before,after)
        pure (Right ())
      _ -> pure (Left "The new server could not accept the forwarded GitLab notification. Check that it has taken over this move and that the handoff ID and ticket match.")

-- Acknowledge the drain by recording the retirement on the destination,
-- which can finish deploying after the source account stops.
finishHandoffDelivery :: AppConfig -> A.Value -> IO (Either Text ())
finishHandoffDelivery cfg payload = runExceptT $ do
  let fields = A.withObject "handoff completion" $ \o ->
        (,,,,) <$> o A..: "handoff" <*> o A..: "revision" <*> o A..: "token" <*> o A..: "source" <*> o A..: "destination"
  (handoff, reviewed, token, source, destination) <-
    either (const (throwE "Could not read the old server's confirmation that it finished forwarding notifications. Check its deployment log.")) pure (parseEither fields payload)
  ExceptT $ withDb cfg $ \conn -> withTransaction conn $ do
    state <- query_ conn "SELECT state FROM provider_queue_state WHERE singleton FOR UPDATE"
    reservation <- query conn
      "SELECT token_hash FROM provider_handoff_destination WHERE handoff_id = ? AND reviewed_commit = ? AND owned"
      (handoff :: Text, reviewed :: Text)
    case reservation of
      [Only (Just expected)] | tokenMatches expected token, state `elem` [[Only ("receiving" :: Text)], [Only "open"]] -> do
        saved <- execute conn
          "UPDATE provider_handoff_destination SET retirement_source = ?, retirement_destination = ? \
          \WHERE handoff_id = ? AND (retirement_source IS NULL OR (retirement_source, retirement_destination) = (?, ?))"
          (source :: Text, destination :: Text, handoff, source, destination)
        pure $ if saved == 1 then Right () else Left "The confirmation names different servers from those in the move record. Compare the server names in the move notices."
      _ -> pure (Left "The new server could not match the old server's confirmation to the move. Compare the handoff ID in the move notices before retrying.")

-- Called under the destination checkout lock. The recorded drain is enough
-- to resume retirement after a reboot without the runtime ticket.
continueHandoffRetirement :: AppConfig -> (Text -> Text -> Text -> Text -> [Text] -> IO (Either Text ())) -> IO ()
continueHandoffRetirement cfg retire = forM_ cfg.appServiceProfile $ \profile -> do
  rows <- withDb cfg $ \conn -> query_ conn
    "UPDATE provider_handoff_destination SET retirement_retry_at = clock_timestamp() + interval '15 seconds' \
    \WHERE owned AND NOT retired AND retirement_source IS NOT NULL AND retirement_destination IS NOT NULL \
    \AND (retirement_retry_at IS NULL OR retirement_retry_at <= clock_timestamp()) \
    \RETURNING reviewed_commit, retirement_source, retirement_destination"
  forM_ rows $ \(reviewed, source, destination) -> do
    result <- runExceptT $ do
      checkReviewedCheckout cfg reviewed
      (live, hosts) <- checkLiveHandoffPlan cfg reviewed profile destination
      ExceptT (checkGitlabPinAccess cfg (Set.fromList [reviewed, live]))
      ExceptT (retire reviewed profile source destination hosts)
      pure live
    withDb cfg $ \conn -> withTransaction conn $ case result of
      Left err -> void (execute conn "UPDATE provider_handoff_destination SET retirement_error = ? WHERE singleton" (Only err))
      Right live -> do
        when (live /= reviewed) (enqueueProviderPush conn cfg.appRepository)
        void (execute_ conn "UPDATE provider_handoff_destination SET retired = TRUE, retirement_error = '' WHERE singleton")
        void (execute_ conn "UPDATE provider_queue_state SET state = 'open' WHERE singleton AND state = 'receiving'")

withSourceCheckout :: AppConfig -> Handoff a -> IO (Either Text a)
withSourceCheckout cfg action = withCheckoutLock cfg $ runExceptT $ do
  binding <- lift (checkoutIdentity cfg)
  owners <- lift $ withDb cfg $ \conn ->
    query_ conn "SELECT installation_id, checkout_path FROM webhook_queue_checkout"
  unless (owners == [binding]) $
    throwE "Run the command as the provider service account on the old server. Check that the service is using its usual copy of the provider repository."
  provider <- lift (providerContext cfg)
  ExceptT (Core.checkAuthority provider)
  action

authenticate :: AppConfig -> Text -> Text -> Text -> Text -> Handoff (Text, Text, Bool)
authenticate cfg handoff reviewed destination token = do
  let repo = cfg.appRepository
  rows <- lift $ withDb cfg $ \conn -> query conn
    "SELECT base_commit, phase, deadline > clock_timestamp(), token_hash FROM provider_handoff_source \
    \WHERE handoff_id = ? AND reviewed_commit = ? AND destination_node = ? AND provider_url = ? AND provider_branch = ?"
    (handoff, reviewed, destination, repo.url, repo.branch)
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
recordPublication cfg handoff base reviewed = withDb cfg $ \conn -> withTransaction conn $ do
  updated <- query conn
    "UPDATE provider_handoff_source SET phase = 'published', operator_detail = '', preparation_error = '' WHERE handoff_id = ? AND phase = 'publishing' RETURNING branch_tip"
    (Only handoff)
  when (updated == [Only (Just base)]) $
    recordProviderPush conn cfg.appRepository (branchRef cfg) base reviewed

-- Called by the worker under the checkout lock. A failed observation or
-- uncertain publication leaves the queue paused and records what to check.
recoverExpiredHandoff :: AppConfig -> IO ()
recoverExpiredHandoff cfg = do
  let repo = cfg.appRepository
  rows <- withDb cfg $ \conn -> query conn
    "UPDATE provider_handoff_source SET next_check_at = clock_timestamp() + interval '15 seconds' \
    \WHERE phase IN ('preparing', 'publishing') AND provider_url = ? AND provider_branch = ? AND deadline <= clock_timestamp() \
    \AND (next_check_at IS NULL OR next_check_at <= clock_timestamp()) RETURNING handoff_id, base_commit, reviewed_commit, phase"
    (repo.url, repo.branch)
  forM_ rows $ \(handoff, base, reviewed, phase) -> do
    observed <- runExceptT (liveRevision cfg)
    case observed of
      Right live | phase == ("preparing" :: Text), live == base -> do
        void (reopenSource cfg handoff phase False)
      Right live | phase == "publishing", live == reviewed -> recordPublication cfg handoff base reviewed
      Right live -> saveDetail cfg handoff
        ("When time ran out, the latest commit on the provider branch was " <> live <> ". Compare it with the commit for the move and check which server is responsible for deployments before resuming them.")
      Left problem -> saveDetail cfg handoff
        ("The deadline expired while checking the provider branch. " <> problem)

resumeRestoredSource :: AppConfig -> Text -> Text -> IO (Either Text ())
resumeRestoredSource cfg handoff restored = withSourceCheckout cfg $ do
  let repo = cfg.appRepository
  rows <- lift $ withDb cfg $ \conn -> query conn
    "SELECT source_node, base_commit, reviewed_commit, phase FROM provider_handoff_source \
    \WHERE handoff_id = ? AND provider_url = ? AND provider_branch = ? \
    \AND phase IN ('preparing', 'publishing', 'published') AND deadline <= clock_timestamp()"
    (handoff, repo.url, repo.branch)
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
  resumed <- lift (reopenSource cfg handoff phase True)
  unless resumed $
    throwE "The move record changed before deployments could resume on the old server. Check the move notice on the Projects page."

reopenSource :: AppConfig -> Text -> Text -> Bool -> IO Bool
reopenSource cfg handoff phase deployRestored = do
  cancelled <- withDb cfg $ \conn -> withTransaction conn $ cancelInTransaction conn
  when cancelled $ do
    cleanup <- tryIOError (Transfer.releaseTemporary (Records.checkoutRoot cfg))
    case cleanup of
      Left err -> saveDetail cfg handoff ("Deployments have resumed, but Hostenv could not remove the temporary generation roots. Check the permissions in " <>
        T.pack (Records.checkoutRoot cfg) <> " before starting another move. " <> T.pack (show err))
      Right () -> pure ()
    removeSourceTicket cfg
  pure cancelled
  where
    cancelInTransaction conn = do
      -- The exclusive lock waits for deliveries already being saved.
      locked <- query_ conn "SELECT state FROM provider_queue_state WHERE singleton FOR UPDATE"
      if locked /= [Only ("buffering" :: Text)]
        then pure False
        else do
          cancelled <- query conn
            "UPDATE provider_handoff_source SET phase = 'cancelled', token_hash = NULL, ownership_proof = NULL, operator_detail = ? \
            \WHERE handoff_id = ? AND phase = ? AND deadline <= clock_timestamp() RETURNING trigger_event, trigger_generation"
            (if deployRestored then "Hostenv will deploy the new plan with the service on the old server." :: Text else "", handoff, phase)
            :: IO [(Maybe Int64, Maybe Int64)]
          case cancelled of
            [(event, generation)] -> do
              -- Keep earlier abandoned copies protected even after another move starts.
              void (execute_ conn "INSERT INTO provider_cancelled_destination (node) SELECT destination_node FROM provider_handoff_source ON CONFLICT DO NOTHING")
              -- Drop the cancelled move before replaying deliveries that arrived during it.
              forM_ ((,) <$> event <*> generation) $ \(ident, version) ->
                void (finishProjectDelivery conn ident version)
              void (execute conn "UPDATE provider_request SET success=FALSE,result='The service move was cancelled. Review the current placement before retrying.' WHERE id=(SELECT request_id FROM provider_move WHERE handoff_id=?) AND success IS NULL" (Only handoff))
              replayBuffered cfg conn
              -- A redelivery or a push to another branch can plan the same move.
              -- Let saved pushes run, but require confirmation if they do so.
              void (execute_ conn "UPDATE webhook_events SET cancelled_destination = destination_node FROM provider_handoff_source")
              when deployRestored (enqueueProviderPush conn cfg.appRepository)
              void (execute_ conn "UPDATE provider_queue_state SET state = 'open' WHERE singleton")
              pure True
            _ -> pure False

replayDelivery :: AppConfig -> Connection -> Text -> Text -> Text -> Maybe Int64 -> (Text,Text,Text) -> IO ()
replayDelivery cfg conn original hook external project push = do
  projects <- query conn "SELECT git_host,repo_id FROM projects WHERE id=? FOR SHARE" (Only project)
  own <- case projects of
    [(host,repoId)] -> isOwnProviderPush conn cfg.appRepository host repoId (Just push)
    _ -> pure False
  receiveDelivery conn cfg.appRepository QueueDeliveries hook (Just external) (Just original) project push own

replayBuffered :: AppConfig -> Connection -> IO ()
replayBuffered cfg conn = do
  deliveries <- query_ conn
    "SELECT delivery_id::text,webhook_id::text,external_delivery_id,project_id,COALESCE(ref,''),COALESCE(before_commit,''),COALESCE(after_commit,'') FROM provider_delivery_buffer ORDER BY id"
  forM_ deliveries $ \(original,hook,external,project,ref,before,after) ->
    replayDelivery cfg conn original hook external project (ref,before,after)
  void (execute_ conn "DELETE FROM provider_delivery_buffer")

saveDetail :: AppConfig -> Text -> Text -> IO ()
saveDetail cfg handoff message = withDb cfg $ \conn ->
  void (execute conn "UPDATE provider_handoff_source SET operator_detail = ? WHERE handoff_id = ?" (message, handoff))

-- A normal handover needs no administrator action. Keep its progress
-- separate from a stalled move, even when both pause deployments.
sourceHandoffStatus :: AppConfig -> IO (Maybe MoveStatus)
sourceHandoffStatus cfg = withDb cfg (handoffStatus False)

-- Command diagnostics belong to the online report. The browser can retain
-- the ownership and recovery state when the provider cannot be reached.
handoffStatus :: Bool -> Connection -> IO (Maybe MoveStatus)
handoffStatus savedOnly conn = do
  rows <- query_ conn "SELECT handoff_id, source_node, destination_node, reviewed_commit, phase, operator_detail, preparation_error, deadline <= clock_timestamp() FROM provider_handoff_source"
  destinationRows <- query_ conn
    "SELECT handoff_id,source_node,destination_node,reviewed_commit,owned,receipt_received,retirement_source,retired,retirement_error \
    \FROM provider_handoff_destination JOIN provider_move USING (handoff_id,reviewed_commit)"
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
