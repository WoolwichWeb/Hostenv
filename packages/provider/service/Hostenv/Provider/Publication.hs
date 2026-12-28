{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.Publication
  ( branchPublisher, runInteractive
  , runPublication
  , checkProviderBranch, compareRevisions
  , FleetOutcome(..)
  , runFleetDeployment
  , runHandoffCutover
  , checkHandoffCutover
  , runHandoffRetirement
  , prepareRegistration
  , webhookErrorText
  , queueRegistration
  , publicationStatus
  , releaseProposal
  ) where

import Data.List.NonEmpty (NonEmpty)
import qualified Data.List.NonEmpty as NE
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe)
import Control.Monad (filterM, forM, forM_, unless, void, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT(..), catchE, runExceptT, throwE, withExceptT)
import qualified Data.Aeson as A
import qualified Data.Aeson.Key as K
import qualified Data.Aeson.KeyMap as KM
import qualified Data.ByteString.Lazy as BL
import Data.Int (Int64)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Data.Text.IO as TIO
import System.Exit (ExitCode(..))
import System.FilePath ( makeRelative, normalise, takeFileName, (</>))
import System.IO (stderr)

import Hostenv.Provider.Command (commandErrorText, runProviderGit)
import qualified Hostenv.Provider.Command as Command
import qualified Hostenv.Provider.Publisher as Publisher
import qualified Hostenv.Provider.Generation as Gen
import Hostenv.Provider.ProjectUpdates (readBytes)
import qualified Hostenv.Provider.Protocol.V1 as V
import qualified Hostenv.Provider.Operation as Core
import qualified Hostenv.Provider.Events as E
import qualified Hostenv.Provider.Request as Request
import qualified Hostenv.Provider.Decision as D
import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), appWorkDir, deploymentSigningKey)
import Hostenv.Provider.Storage (requireDB,databaseResult)
import qualified Hostenv.Provider.DB as DB
import qualified Hostenv.Provider.DB.Deliveries as Auto
import qualified Hostenv.Provider.DB.Progress as Progress
import qualified Hostenv.Provider.DB.Publication as Pub
import qualified Hostenv.Provider.DB.Requests as Requests
import qualified Hostenv.Provider.DB.Worker as Worker
import qualified Hostenv.Provider.ObservedProgress as Observed
import Hostenv.Provider.Handoff (Trigger(..), continueHandoffCutover, continueHandoffRetirement, provisionQueuedHandoff)
import qualified Hostenv.Provider.HandoffRecords as Records
import qualified Hostenv.Provider.GenerationTransfer as Transfer
import Hostenv.Provider.HostKeys (fleetHostKeysToApprove, projectHostKeysToApprove)
import Hostenv.Provider.RepositoryCheck (CheckMode(Worker), CheckedBranch(..), checkForUpdates)
import Hostenv.Provider.Repo (providerContext, webhookErrorText, withProviderWorktree)
import qualified Hostenv.Provider.RepositoryAccess as Access
import Hostenv.Provider.Service
  ( CommandError(..), CommandOutput(..), DeployResult(..)
  , WebhookError(..), cleanupStatus, recoveryStatus, deploymentScope
  )

type Publication = ExceptT WebhookError IO

data ProfileAccess = InspectProfile | RecoverProfile

authority :: AppConfig -> Publication Core.Provider
authority = loadProvider RecoverProfile

loadProvider :: ProfileAccess -> AppConfig -> Publication Core.Provider
loadProvider access cfg = do
  initial <- lift (providerContext cfg)
  (previous,local) <- lift (requireDB (Progress.readHistory cfg.appDatabase))
  requests <- outstandingRequests cfg
  let recent = (.latest) <$> local
  let history = previous{E.requests = requests,E.sinceLocalDeployment = recent}
      provider = Core.observe history E.quiet initial
  case access of
    -- Generation.beginAt reconciles an interrupted switch in memory for a preview.
    InspectProfile -> pure provider
    RecoverProfile -> do
      report <- lift (Core.repairProfile provider)
      case report of
        Core.Report (Core.Held (Core.Failure Core.Publication message)) _ -> throwE (WebhookPaused recoveryStatus message)
        _ -> either stop (const (pure ())) (Core.describe report)
      outcome <- withExceptT WebhookPlanError (ExceptT (Core.reconcileSelection provider))
      pure (maybe provider (\event -> Core.observe (E.advance history event) E.quiet initial) outcome)

-- The queue owns outstanding requests, including ones with no attempt.
-- The scope of a fleet request is the inventory at its accepted revision.
outstandingRequests :: AppConfig -> Publication [E.Target]
outstandingRequests cfg = do
  pending <- lift (requireDB (Pub.pending cfg.appDatabase))
  fleets <- lift (requireDB (Pub.attemptedFleet cfg.appDatabase))
  let requests = [(revision,p.targets) | Just p <- [pending], Just revision <- [p.published]]
  fmap concat $ forM (requests <> [(revision, D.WholeFleet) | revision <- fleets]) $ \(revision,scope) ->
    case scope of
      D.PublishOnly -> pure []
      D.OneProfile profile server -> pure [E.Target server profile]
      D.Servers _ -> pure [E.Target node "system" | node <- D.nodes scope]
      D.WholeFleet -> do
        let path = T.pack (normalise (cfg.appFlakeRoot </> "generated/plan.json"))
        raw <- git cfg cfg.appDataDir ["show", revision <> ":" <> path]
        plan <- either stop pure (D.readPlan (BL.fromStrict (TE.encodeUtf8 raw)))
        pure [E.Target (K.toText node) "system" | node <- KM.keys plan.machines]

operation :: IO Core.Report -> Publication Core.Progress
operation action = do
  result@(Core.Report outcome progress) <- lift action
  case outcome of
    Core.Held (Core.Cancelled message) -> throwE (WebhookPaused cleanupStatus (T.unlines (message : progress.diagnostics)))
    Core.Held (Core.Unavailable message) -> throwE (WebhookProjectUnavailable message)
    Core.Held (E.Failure E.SourcePin message) -> throwE (WebhookPinError message)
    Core.Held (E.AccessRequired scope message) -> throwE (WebhookNeedsAccess scope message)
    _ -> either stop pure (Core.describe result)

placement :: Core.Provider -> AppConfig -> Publication D.Placement
placement provider candidate = withExceptT WebhookExternalRunnerRequired $
  ExceptT (Core.reviewPlacement provider (appWorkDir candidate))

-- Keep the original delivery number even if GitLab sends a newer push
-- while this attempt is running. The queue owns retries and acknowledgement.
data Delivery = Interactive Requests.Work (Text -> IO ()) (Maybe Text) (Maybe D.Inputs) [E.Target]
              | Automatic Auto.DeliveryClaim Text (Maybe D.Inputs)

saveProgress :: AppConfig -> Delivery -> D.Targets -> E.ProgressHandler
saveProgress cfg delivery targets event = runExceptT $ do
  facts <- ExceptT (Observed.observeProgress (Records.checkoutRoot cfg) event)
  let record = withExceptT (E.Failure E.Recording) . ExceptT . databaseResult
      db = cfg.appDatabase
  case delivery of
    Interactive work _ _ (Just _) _ | E.DeploymentStarted <- event ->
      record (Progress.recordTransferredStart db (Requests.workClaim work) facts)
    Automatic dc _ (Just _) | E.DeploymentStarted <- event ->
      record (Progress.recordTransferredStart db (Auto.deliveryClaim dc) facts)
    Interactive work _ _ _ reused -> do
      case event of
        E.DeploymentPlanned store base _ | not (null reused) -> do
          covered <- ExceptT (Observed.observeProgress (Records.checkoutRoot cfg) (E.DeploymentPlanned store base reused))
          record (Progress.recordOverlap db work facts covered)
        _ -> record (Progress.recordProgress db work facts)
      case event of
        E.DeploymentPlanned{} -> record (Progress.confirmPublication db work (Requests.workRevision work))
        _ -> pure ()
    Automatic dc revision _ -> record (Progress.recordDelivery db (Auto.deliveryClaim dc) targets revision facts)

cancelledMoves :: AppConfig -> Publication [Request.CancelledMove]
cancelledMoves cfg = case cfg.appServiceProfile of
    Nothing -> pure []
    Just profile -> map (Request.CancelledMove profile) <$> lift (requireDB (Pub.cancelledNodes cfg.appDatabase))

-- Inspect the same pinned outputs and the current move selection under
-- the checkout lock before deciding whether the interrupted work is done.
remainingTransferred :: AppConfig -> Either Requests.Work Auto.DeliveryClaim -> FilePath -> D.Targets -> Publication (Maybe D.Targets)
remainingTransferred cfg work store targets = do
  let db = cfg.appDatabase
      observe = withExceptT (WebhookPlanError . E.problemText) . ExceptT . Observed.observeProgress (Records.checkoutRoot cfg)
  (history,recent) <- lift (requireDB (Progress.readHistory db))
  let outstanding scope = case D.remainingTargets store (fromMaybe history recent) Nothing [] scope of
        (covered,Nothing) | not (null covered) -> do
          matches <- withExceptT WebhookPlanError (ExceptT (Core.verifyInstalled store covered))
          if not matches then pure True else do
            planned <- observe (E.DeploymentPlanned store Nothing covered)
            selection <- observe E.DeploymentStarted
            let confirmed = case work of
                  Left request -> Progress.reuseTransferred db (Requests.workClaim request) selection planned
                  Right delivery -> Progress.confirmedDelivery db (Auto.deliveryClaim delivery) selection planned
            not <$> lift (requireDB confirmed)
        _ -> pure True
  case (work,targets) of
    -- Confirmations in the shared history may belong to different
    -- deliveries. Check each server against this project's own work.
    (Right _,D.Servers nodes) -> do
      pending <- filterM (outstanding . D.Servers . NE.singleton) (NE.toList nodes)
      pure (D.Servers <$> NE.nonEmpty pending)
    _ -> do
      pending <- outstanding targets
      pure (if pending then Just targets else Nothing)

executeRequest :: Delivery -> AppConfig -> AppConfig -> Core.Provider -> Maybe FilePath -> D.Targets -> Publication Core.Progress
executeRequest delivery cfg candidate provider generation targets = do
  key <- lift (deploymentSigningKey cfg)
  copies <- cancelledMoves cfg
  let record = saveProgress cfg delivery targets
      output = case delivery of
        Interactive _ send _ _ _ -> E.Output send send record
        _ -> E.quiet{E.receive = record}
      observed = Core.withOutput output provider
      apply = case (delivery,generation) of
        (Interactive work _ _ (Just original) _,Just store) -> Core.applyTransferred observed store (Requests.workRevision work) original
        (Interactive{},Just store) -> Core.applyGenerationAt observed (appWorkDir candidate) store
        (Interactive _ _ (Just name) _ _,_) -> Core.applyPrepared observed (appWorkDir candidate) (T.unpack name)
        (_,Nothing) -> Core.apply observed (appWorkDir candidate)
        (Automatic _ revision (Just original), Just store) -> Core.applyTransferred observed store revision original
        (_,Just store) -> Core.applyGeneration observed store
  operation (apply (Request.authorised targets copies) Request.defaultAccess{Request.signingKey = Just (T.pack key)})

runHandoffCutover :: AppConfig -> IO ()
runHandoffCutover cfg = continueHandoffCutover cfg (checkHandoffCutover cfg)

checkHandoffCutover :: AppConfig -> Text -> FilePath -> Bool -> IO (Either Text ())
checkHandoffCutover cfg reviewed ticket verifyOnly = do
  result <- runExceptT $ withProviderWorktree cfg reviewed $ \candidate ->
    do
      provider <- lift (providerContext cfg)
      void (operation (Core.handoff provider (appWorkDir candidate) (Core.Cutover (T.pack ticket) verifyOnly)))
  pure $ case result of
    Right () -> Right ()
    Left (WebhookCommandError err) -> Left (commandErrorText err)
    Left (WebhookPlanError err) -> Left err
    Left (WebhookNeedsAccess _ err) -> Left err
    Left (WebhookPinError err) -> Left err
    Left _ -> Left "Hostenv needs the commit for the move to update DNS. Check that it is still available in the provider repository on the old server."

runHandoffRetirement :: AppConfig -> IO ()
runHandoffRetirement cfg = continueHandoffRetirement cfg $ \reviewed profile source destination hosts -> do
  provider <- providerContext cfg
  void . Core.describe <$> Core.handoff provider (appWorkDir cfg) (Core.Retire reviewed profile source destination hosts)

branchRef :: Text -> Text
branchRef name = "refs/heads/" <> name

proposalRef :: Text -> Text
proposalRef commit = "refs/hostenv/proposals/" <> commit

releaseProposal :: AppConfig -> Text -> IO ()
releaseProposal cfg commit = do
  result <- gitResult cfg cfg.appDataDir ["update-ref", "-d", proposalRef commit, commit]
  case result of
    Left failure -> TIO.hPutStrLn stderr (commandErrorText failure)
    Right _ -> pure ()

stop :: Text -> Publication a
stop = throwE . WebhookPlanError

gitResult :: AppConfig -> FilePath -> [Text] -> IO (Either CommandError CommandOutput)
gitResult = runProviderGit

git :: AppConfig -> FilePath -> [Text] -> Publication Text
git cfg directory args =
  ExceptT (fmap (either (Left . WebhookCommandError) (Right . T.dropWhileEnd (== '\n') . (.outStdout))) (gitResult cfg directory args))

initialiseSubmodules :: AppConfig -> FilePath -> Publication ()
initialiseSubmodules cfg directory =
  withExceptT WebhookCommandError (ExceptT (Command.initialiseSubmodules cfg directory))

checkCheckout :: AppConfig -> ProviderRepository -> Publication ()
checkCheckout cfg repo = do
  let gitRoot = git cfg cfg.appDataDir
  currentBranch <- gitRoot ["symbolic-ref", "HEAD"]
  fetchUrl <- gitRoot ["remote", "get-url", "--all", "origin"]
  pushUrl <- gitRoot ["remote", "get-url", "--push", "--all", "origin"]
  unless (currentBranch == branchRef repo.branch && fetchUrl == repo.url && pushUrl == repo.url) $
    stop "The checkout differs from the configured repository or branch. Restore its origin and branch before resuming deployments."
  changes <- gitRoot ["status", "--porcelain=v1", "-z", "--untracked-files=all"]
  let lockPath = makeRelative cfg.appDataDir (appWorkDir cfg </> ".hostenv-provider-service.lock")
  let lock = "?? " <> T.pack (normalise lockPath)
  unless (all (\entry -> T.null entry || entry == lock) (T.splitOn "\0" changes)) $
    stop "The provider checkout contains local edits. Review and commit or set aside the edits before resuming publication."
  initialiseSubmodules cfg cfg.appDataDir

fetchTarget :: AppConfig -> ProviderRepository -> Publication Text
fetchTarget cfg repo = do
  void (git cfg cfg.appDataDir ["fetch", "--no-tags", "--", "origin", branchRef repo.branch])
  git cfg cfg.appDataDir ["rev-parse", "FETCH_HEAD"]

isAncestor :: AppConfig -> Text -> Text -> Publication Bool
isAncestor cfg older newer = do
  result <- lift (gitResult cfg cfg.appDataDir ["merge-base", "--is-ancestor", older, newer])
  case result of
    Right _ -> pure True
    Left err | err.errExit == ExitFailure 1 -> pure False
    Left err -> throwE (WebhookCommandError err)

checkProviderBranch :: AppConfig -> ProviderRepository -> Text -> Auto.DeliveryClaim -> CheckedBranch -> Publication (Maybe D.Targets)
checkProviderBranch cfg repo seen delivery (CheckedBranch commit _) = do
  checkCheckout cfg repo
  revisions <- lift (requireDB (Pub.pushed cfg.appDatabase (Auto.deliveryClaim delivery)))
  missing <- filterM (fmap not . includedIn cfg commit) revisions
  unless (null missing) $
    stop ("Push " <> T.intercalate ", " missing <> " is outside the fetched history. Review the provider branch before retrying.")
  providerTargets cfg repo seen commit

compareRevisions :: AppConfig -> Text -> [(DB.Operation,Text)] -> Publication [(DB.Operation,Maybe Text)]
compareRevisions cfg commit revisions = forM revisions $ \(op,revision) -> do
  reachable <- includedIn cfg commit revision
  pure (op,if reachable then Nothing else Just ("Push " <> revision <> " is outside the fetched history. Review the provider branch."))

includedIn :: AppConfig -> Text -> Text -> Publication Bool
includedIn cfg commit revision = do
      available <- lift (gitResult cfg cfg.appDataDir ["rev-parse","--verify","--quiet",revision <> "^{commit}"])
      case available of
        Left err | err.errExit == ExitFailure 1 -> pure False
        Left err -> throwE (WebhookCommandError err)
        Right _ -> isAncestor cfg revision commit

providerTargets :: AppConfig -> ProviderRepository -> Text -> Text -> Publication (Maybe D.Targets)
providerTargets cfg repo seen commit = do
  forward <- isAncestor cfg seen commit
  changes <- git cfg cfg.appDataDir ["rev-list", "--first-parent", "--parents", seen <> ".." <> commit]
  known <- lift (requireDB (Pub.ownChanges cfg.appDatabase repo.projectPath (branchRef repo.branch)))
  either stop pure (D.providerChange forward changes known)

-- A successful fleet deployment also fulfils any pending project update
-- contained in the deployed revision.
deploymentInputs :: AppConfig -> Text -> Publication D.Inputs
deploymentInputs cfg revision = do
  let readFileAt file = do
        let path = T.pack (normalise (cfg.appFlakeRoot </> file))
        BL.fromStrict . TE.encodeUtf8 <$> git cfg cfg.appDataDir ["show", revision <> ":" <> path]
  plan <- readFileAt "generated/plan.json" >>= either stop pure . D.readPlan
  raw <- readFileAt ".tack/pins.lock.json"
  pins <- either (stop . (("Could not compare the Tack lock for " <> revision <> ". ") <>) . T.pack) pure (A.eitherDecode' raw)
  pure (D.Inputs plan pins)

data FleetOutcome
  = FleetDeployed (Maybe (Int64, Int64, Text))
  | FleetWaitingForHostKeys (NonEmpty (Text,Text,[Text]))

-- Only reuse confirmations for the selected generation at this exact
-- revision. A later notification still has to check the fetched branch.
unfinished :: AppConfig -> Text -> Maybe Text -> Maybe Requests.Work -> D.Targets -> Publication ([E.Target], Maybe D.Targets)
unfinished cfg revision requested overlap scope = do
  selected <- withExceptT WebhookPlanError (Gen.current (appWorkDir cfg </> Gen.localRoot))
  commit <- withExceptT WebhookPlanError (Gen.providerRevision selected)
  case selected of
    Just store | commit == Just revision, maybe True (== T.pack (takeFileName store)) requested -> do
      -- A confirmation before the publisher switched cannot describe a
      -- subsequent local repair. Keep confirmations made after the pause.
      (prior,recent) <- lift (requireDB (Progress.readHistory cfg.appDatabase))
      let current = fromMaybe prior recent
      concurrent <- forM overlap $ \work -> do
        eligible <- lift (requireDB (Progress.reusable cfg.appDatabase work))
        pure current{E.latest=Map.filterWithKey (\target _ -> target `elem` eligible) current.latest}
      inventory <- case scope of
        D.WholeFleet -> do
          bytes <- withExceptT WebhookPlanError (readBytes (store </> Gen.plan))
          plan <- either stop pure (D.readPlan bytes)
          pure (map K.toText (KM.keys plan.machines))
        _ -> pure []
      let (covered,remaining) = D.remainingTargets store current concurrent inventory scope
      case overlap of
        Just work | not (null covered) -> do
          matches <- withExceptT WebhookPlanError (ExceptT (Core.verifyInstalled store covered))
          if not matches then pure ([],Just scope)
          else if remaining /= Nothing then pure (covered,remaining)
          else do
            let observe = withExceptT (WebhookPlanError . E.problemText) . ExceptT . Observed.observeProgress (Records.checkoutRoot cfg)
                message = "Already confirmed for " <> T.pack store <> "  " <>
                  T.intercalate ", " [node <> "." <> name | E.Target node name <- covered]
            planned <- observe (E.DeploymentPlanned store Nothing covered)
            selection <- observe E.DeploymentStarted
            result <- lift (Progress.sharePlan cfg.appDatabase work planned selection message)
            case result of
              Right () -> pure ([],Nothing)
              Left DB.Incomplete -> pure ([],Just scope)
              Left problem -> lift (requireDB (pure (Left problem)))
        Just _ -> pure ([],Just scope)
        Nothing -> pure ([],remaining)
    _ -> pure ([],Just scope)

-- Only a fleet deployment can authorise provisioning the new service and
-- retiring the old account. The worker holds the checkout lock throughout.
startMove :: AppConfig -> AppConfig -> Core.Provider -> Text -> Text -> Trigger -> D.Targets -> D.Placement -> Publication ()
startMove _ _ _ _ _ _ _ D.Unchanged = pure ()
startMove cfg candidate provider base revision trigger targets move = do
  unless (targets == D.WholeFleet) $
    stop "Moving the provider service requires a fleet deployment. Review both servers and deploy without a target filter."
  case cfg.appHandoffReservationFile of
    Nothing -> either (throwE . WebhookExternalRunnerRequired) pure (D.requireStationary move)
    Just _ -> do
      key <- lift (deploymentSigningKey cfg)
      started <- lift $ provisionQueuedHandoff cfg base revision trigger $ \ticket ->
        void . Core.describe <$> Core.handoff provider (appWorkDir candidate) (Core.Prepare (T.pack ticket) (Just (T.pack key)))
      either stop (throwE . WebhookHandoffStarted) started

runFleetDeployment :: AppConfig -> Auto.DeliveryClaim -> ProviderRepository -> Text -> D.Targets -> Publication FleetOutcome
runFleetDeployment cfg delivery repo commit targets = do
  provider <- authority cfg
  let gitRoot = git cfg cfg.appDataDir
  current <- gitRoot ["rev-parse", "HEAD"]
  forward <- isAncestor cfg current commit
  unless forward $
    stop "The local provider branch has commits missing from the remote branch. Compare the two histories before resuming deployments."
  pending <- lift (requireDB (Pub.pending cfg.appDatabase))
  covered <- case pending of
    Nothing -> pure Nothing
    Just p -> do
      let (url,branch,input) = (p.url,p.branch,p.input)
          revision = fromMaybe p.proposal p.published
          published = p.published /= Nothing
      unless ((url, branch) == (repo.url, repo.branch)) $
        stop "A project update is pending for a different provider repository or branch. Restore the previous settings before resuming deployments."
      included <- isAncestor cfg revision commit
      requested <- deploymentInputs cfg revision
      currentInputs <- deploymentInputs cfg commit
      covers <- either stop pure (D.fleetCoverage input published included requested currentInputs)
      pure (if p.requested == Nothing && covers && not p.held then Just (p.key,p.number,revision) else Nothing)
  -- Keep the managed checkout on the last deployed revision until this
  -- revision has been checked and deployed from its temporary worktree.
  waiting <- withProviderWorktree cfg commit $ \candidate -> do
    move <- placement provider candidate
    let checkKeys = withExceptT WebhookPlanError (ExceptT (fleetHostKeysToApprove candidate))
    keys <- checkKeys
    case keys of
      Just _ -> pure keys
      Nothing -> do
        startMove cfg candidate provider current commit (BranchDeployment (Auto.deliveryClaim delivery)) targets move
        lift (TIO.hPutStrLn stderr ("Deploying the fleet at provider revision " <> commit <> "."))
        (_,remaining) <- unfinished cfg commit Nothing Nothing targets
        moved <- lift (requireDB (Worker.transferredGeneration cfg.appDatabase (Auto.deliveryClaim delivery)))
        (Nothing <$ forM_ remaining (executeRequest (Automatic delivery commit Nothing) cfg candidate provider moved)) `catchE` \failure ->
          case failure of
            WebhookPlanError _ -> do
              pendingKeys <- checkKeys
              maybe (throwE failure) (pure . Just) pendingKeys
            _ -> throwE failure
  case waiting of
    Just keys -> pure (FleetWaitingForHostKeys keys)
    Nothing -> do
      void (gitRoot ["merge", "--ff-only", commit])
      initialiseSubmodules cfg cfg.appDataDir
      lift (TIO.hPutStrLn stderr ("Fleet deployment succeeded at provider revision " <> commit <> "."))
      pure (FleetDeployed covered)

prepareUpdate :: AppConfig -> ProviderRepository -> Text -> (AppConfig -> Publication a) -> Publication (Text, Text, a)
prepareUpdate cfg repo message action = do
  provider <- authority cfg
  let gitRoot = git cfg cfg.appDataDir
  checkCheckout cfg repo
  base <- fetchTarget cfg repo
  headCommit <- gitRoot ["rev-parse", "HEAD"]
  seen <- fromMaybe headCommit <$> lift (requireDB (Pub.checkpoint cfg.appDatabase))
  external <- providerTargets cfg repo seen base
  forM_ external $ \_ ->
    stop "The provider branch has a change awaiting deployment. On Deployments, refresh the provider webhook to check the branch, or resend the push delivery in GitLab."
  withExceptT WebhookPlanError (ExceptT (Core.captureBaseline provider))
  void (gitRoot ["merge", "--ff-only", base])
  initialiseSubmodules cfg cfg.appDataDir
  current <- gitRoot ["rev-parse", "HEAD"]
  unless (current == base) $
    stop "The local provider branch is ahead of the remote. Publish or set aside the local commits before resuming automatic updates."
  withProviderWorktree cfg base $ \candidate -> do
    let gitCandidate = git candidate candidate.appDataDir
    result <- action candidate
    dirty <- gitCandidate ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--no-renames"]
    let staged entry = T.take 1 entry `elem` ["A", "D", "M", "T"] && T.take 1 (T.drop 1 entry) == " "
    unless (all staged (filter (not . T.null) (T.splitOn "\0" dirty))) $
      stop "The planning command left files out of the proposed commit. Check the plan and Git status before retrying the project update."
    unless (T.null dirty) $
      void (gitCandidate ["-c", "user.name=Hostenv", "-c", "user.email=hostenv@localhost", "commit", "-m", message])
    proposal <- gitCandidate ["rev-parse", "HEAD"]
    void (gitRoot ["update-ref", proposalRef proposal, proposal])
    pure (base, proposal, result)

prepareRegistration :: AppConfig -> ProviderRepository -> Text -> (AppConfig -> ExceptT Text IO D.Targets) -> ExceptT Text IO (Text, Text, D.Targets)
prepareRegistration cfg repo input action =
  withExceptT webhookErrorText $
    prepareUpdate cfg repo ("Register provider project " <> input <> ".") (withExceptT WebhookPlanError . action)

-- Queue publication after webhook setup. Keep any project pushes already
-- queued so they can deploy once the registration is published.
queueRegistration :: AppConfig -> Int -> Text -> Text -> D.Targets -> IO ()
queueRegistration cfg project base proposal targets =
  requireDB (Pub.queueRegistration cfg.appDatabase project base proposal targets)

publicationStatus :: AppConfig -> IO (Maybe Text)
publicationStatus cfg = do
  pending <- requireDB (Pub.pending cfg.appDatabase)
  pure $ do
    p <- pending
    pure $ case p.published of
      Just commit -> "The project update is on the provider branch at " <> commit <> "."
      Nothing -> "Project update " <> p.proposal <> " is waiting for confirmation on the provider branch."

-- Returning Nothing retires an unpublished proposal and leaves the newer delivery queued.
runPublication :: AppConfig -> Auto.DeliveryClaim -> ProviderRepository -> Int64 -> Int64 -> Text -> (Text -> IO ()) -> (DeployResult -> IO ()) -> IO (Either WebhookError (Maybe D.Targets))
runPublication cfg delivery repo eventId generation input reportScope report = runExceptT $ do
  checkCheckout cfg repo
  pending <- lift (requireDB (Pub.pending cfg.appDatabase))
  case pending of
    Nothing -> prepare >>= publish False
    Just p -> do
      unless ((p.url,p.branch,p.key,p.number)==(repo.url,repo.branch,eventId,generation)) $
        stop "The repository, branch or delivery changed while an update was pending. Check the saved project publication before resuming it."
      let targets = p.targets
          registration = generation == 0
      case (p.published,p.requested) of
        (Just commit, Nothing) -> Just <$> deploy True commit targets
        (Nothing, Nothing) -> publish p.newer (p.base,p.proposal,targets)
        (Just commit, Just store) | not registration -> do
          provider <- authority cfg
          current <- gitRoot ["rev-parse", "HEAD"]
          original <- if current == commit then pure Nothing else do
            requested <- deploymentInputs cfg commit
            active <- deploymentInputs cfg current
            (baseline,paths) <- transferredInputs targets requested active
            unless (store `elem` paths) $
              stop "The checkout has changed since this generation was requested. Check its original path in the completed move."
            _ <- withExceptT WebhookPlanError (ExceptT (Core.reassess provider input targets baseline active))
            pure (Just requested)
          remaining <- case original of
            Nothing -> pure (Just targets)
            Just _ -> remainingTransferred cfg (Right delivery) store targets
          forM_ remaining (runDeployment provider commit (Just store) original)
          pure (Just targets)
        _ -> stop "A generation was requested without a published deployment. Check the request in provider_publication before retrying."
  where
    claim = Auto.deliveryClaim delivery
    db = cfg.appDatabase
    root = cfg.appDataDir
    gitRoot = git cfg root
    target = branchRef repo.branch

    ancestor = isAncestor cfg
    prepare :: Publication (Text, Text, D.Targets)
    prepare = do
      (base, proposal, targets) <- prepareUpdate cfg repo ("Update provider project " <> input <> ".") $ \candidate -> do
        provider <- authority cfg
        let update = Access.deliveryUpdate cfg eventId generation input
            scoped = Core.withSources (Access.prepareSources cfg) update provider
        result <- operation (Core.proposal scoped (appWorkDir candidate) (Core.ProjectPush input))
        move <- placement provider candidate
        case cfg.appHandoffReservationFile of
          Nothing -> either (throwE . WebhookExternalRunnerRequired) pure (D.requireStationary move)
          Just _ -> pure ()
        pure result.targets
      lift (requireDB (Pub.saveProposal db claim base proposal targets))
      pure (base, proposal, targets)

    handoffIfMoved provider base proposal targets = withProviderWorktree cfg proposal $ \candidate -> do
      move <- placement provider candidate
      case (cfg.appHandoffReservationFile, move) of
          (Just _, D.Move _ destination) -> do
            cancelled <- lift (requireDB (Pub.cancelled db eventId destination))
            when cancelled (throwE (WebhookMoveConfirmation destination))
            keys <- withExceptT WebhookPlanError (ExceptT (fleetHostKeysToApprove candidate))
            forM_ keys (throwE . WebhookWaitingForHostKeys)
            startMove cfg candidate provider base proposal (ProjectDelivery claim eventId generation) targets move
          _ -> either (throwE . WebhookExternalRunnerRequired) pure (D.requireStationary move)

    publish hasNewerDelivery (base, proposal, targets) = do
      provider <- authority cfg
      upstream <- fetchTarget cfg repo
      forward <- ancestor base upstream
      included <- ancestor proposal upstream
      decision <- either stop pure (D.publication targets base proposal upstream forward included hasNewerDelivery)
      case decision of
        D.Confirm -> do
          handoffIfMoved provider base proposal targets
          void (deploymentInputs cfg proposal)
          Just <$> recordAndDeploy base proposal targets
        D.Superseded -> pure Nothing
        D.Replan -> do
          lift (requireDB (Pub.discardProposal db claim))
          lift (releaseProposal cfg proposal)
          stop "The provider branch changed while Hostenv was preparing the plan. Hostenv will prepare the project update again from the new commit."
        D.Push -> do
          handoffIfMoved provider base proposal targets
          void (gitRoot ["push", "--no-follow-tags", "--force-with-lease=" <> target <> ":" <> base, "--", "origin", proposal <> ":" <> target])
          confirmed <- fetchTarget cfg repo
          containsProposal <- ancestor proposal confirmed
          either stop pure (D.confirmPush proposal containsProposal)
          Just <$> recordAndDeploy base proposal targets

    recordAndDeploy base commit targets = do
      lift (requireDB (Pub.commitProposal db claim repo.projectPath target base commit))
      deploy False commit targets

    transferredInputs targets original current = do
      moves <- lift (requireDB (Pub.completedMove db))
      case (moves,cfg.appServiceProfile) of
        ([(key,revision,source,destination)],Just name) -> do
          let move = D.CompletedMove (D.Service name repo.url repo.branch) source destination
          baseline <- either stop pure (D.afterHandoff move targets original current)
          manifest <- withExceptT WebhookPlanError (Records.manifestFor cfg key revision)
          pure (baseline,Transfer.paths manifest)
        _ -> pure (original,[])

    deploy retrying commit targets = do
      headCommit <- gitRoot ["rev-parse", "HEAD"]
      provider <- authority cfg
      selected <- withExceptT WebhookPlanError (ExceptT (Core.acceptedRevision provider))
      let accepted = maybe headCommit id selected
      upToDate <- ancestor accepted headCommit
      pending <- ancestor accepted commit
      forward <- ancestor headCommit commit
      advanced <- ancestor commit headCommit
      selection <- either stop pure (D.deploymentRevision input accepted upToDate pending forward advanced)
      let revision = case selection of
            D.Proposed -> commit
            D.Reassess -> headCommit
      request <- if retrying || selection == D.Reassess then do
          requested <- deploymentInputs cfg commit
          current <- if revision == commit then pure requested else deploymentInputs cfg revision
          (baseline,_) <- transferredInputs targets requested current
          withExceptT WebhookPlanError (ExceptT (Core.reassess provider input targets baseline current))
        else pure targets
      when (selection == D.Proposed) $ do
        withExceptT WebhookPlanError (ExceptT (Core.captureBaseline provider))
        void (gitRoot ["merge", "--ff-only", revision])
        initialiseSubmodules cfg cfg.appDataDir
      -- An administrator can complete a published project request while
      -- the original notification is waiting for access or a retry.
      confirmed <- lift (requireDB (Pub.confirmedDeployment db claim revision))
      remaining <- if confirmed then snd <$> unfinished cfg revision Nothing Nothing request else pure (Just request)
      case remaining of
        Nothing -> lift (reportScope ("Confirmed by a deployment at " <> revision <> ".")) >> pure request
        Just scope -> runDeployment provider revision Nothing Nothing scope

    runDeployment provider revision requested original request = do
      lift (reportScope ("Provider revision " <> revision <> ". " <> deploymentScope request))
      lift (TIO.hPutStrLn stderr ("Provider revision " <> revision <> " for " <> input <> "."))
      result <- executeRequest (Automatic delivery revision original) cfg cfg provider requested request `catchE` \failure -> do
        case failure of
          WebhookPlanError details -> do
            lift (report (DeployFailed input details))
            unless (request == D.PublishOnly) $ do
              keys <- withExceptT WebhookPlanError (ExceptT (projectHostKeysToApprove cfg request))
              forM_ keys (throwE . WebhookWaitingForHostKeys)
          _ -> pure ()
        throwE failure
      forM_ result.events $ \event -> case event of
        E.TargetConfirmed (E.Target node _) -> lift (report (DeploySucceeded node))
        _ -> pure ()
      pure result.targets

-- Always check the fetched branch, even for a retry of a saved generation.
-- A delayed delivery is not evidence of the current publisher.
branchPublisher :: AppConfig -> Bool -> Publication (CheckedBranch, Publisher.Publisher)
branchPublisher cfg fleet = do
  let repo = cfg.appRepository
  origin <- git cfg cfg.appDataDir ["remote", "get-url", "origin"]
  unless (origin == repo.url) (stop "Check the provider repository URL before resuming the queue.")
  -- A fleet delivery also refreshes the repository comparison. Reserve it
  -- before the lookup so even a failed fetch retires the previous result.
  checked@(CheckedBranch revision _) <- if fleet
    then withExceptT WebhookPlanError (ExceptT (checkForUpdates cfg Worker))
    else flip CheckedBranch (pure ()) <$> fetchTarget cfg repo
  publisher <- withProviderWorktree cfg revision $ \candidate -> do
    withExceptT (WebhookPlanError . E.problemText) (Access.fetchKeys cfg (appWorkDir candidate))
    withExceptT WebhookPlanError (Publisher.publisherAt (appWorkDir candidate))
  pure (checked,publisher)

checkAcceptedReview :: AppConfig -> DB.Claim -> Text -> Publication ()
checkAcceptedReview cfg claim saved = do
  linked <- withExceptT WebhookPlanError (Gen.storedPreparation (Records.checkoutRoot cfg) (T.unpack saved))
  valid <- lift (requireDB (Pub.acceptedReview cfg.appDatabase claim (snd <$> linked)))
  unless valid $ stop ("The starting inputs for " <> saved <> " have changed. Run deploy --prepare-only and review the generation again.")

runInteractive :: AppConfig -> Requests.Work -> Maybe FilePath -> Maybe Text -> (Text -> IO ()) -> Publication (Maybe Text)
runInteractive cfg work transferred pendingUpdate send = do
  let claim = Requests.workClaim work
      DB.RequestId identifier = Requests.workRequest work
      revision = Requests.workRevision work
      task = Requests.workTask work
      db = cfg.appDatabase
  let repo = cfg.appRepository
      root = git cfg cfg.appDataDir
      output = E.Output send send (\event -> send (E.describeEvent event) >> pure (Right ()))
  checkCheckout cfg repo
  current <- root ["rev-parse","HEAD"]
  forward <- isAncestor cfg current revision
  unless (forward || transferred /= Nothing || pendingUpdate /= Nothing) (stop "The managed checkout is ahead of the requested provider revision. Review both branches.")
  let access = case task of
        V.Preview{} -> InspectProfile
        V.Update True _ -> InspectProfile
        _ -> RecoverProfile
  provider <- Core.withOutput output <$> loadProvider access cfg
  -- Include first deliveries received during activation. Their comparison
  -- starts at the managed revision before this request advanced the checkout.
  let preserveBaseline = lift (requireDB (Pub.preserveBaseline db claim current))
      review candidate mode request names = operation $
        Core.reviewHosted provider (appWorkDir candidate) mode request names (Just register)
      inspect candidate mode target = do
        copies <- cancelledMoves cfg
        let request = (Request.deployment (V.scope target)){Request.cancelledMoves = copies}
        review candidate mode (Just request) Nothing
      register prepared = ExceptT (databaseResult (Requests.savePreparation db claim prepared))
  case task of
    V.Deploy saved target | Just store <- transferred -> do
      original@(D.Inputs plan _) <- deploymentInputs cfg revision
      targets <- either stop pure (D.resolveScope plan.environments (V.scope target))
      selected <- withExceptT WebhookPlanError (Gen.current (Records.checkoutRoot cfg)) >>=
        maybe (stop "Check the generation selected by the completed move before retrying.") pure
      latest <- withExceptT WebhookPlanError (Gen.storedPlan selected)
      either stop pure (D.checkPinnedScope targets plan latest)
      pending <- withExceptT WebhookPlanError (ExceptT (projectHostKeysToApprove cfg targets))
      forM_ pending (throwE . WebhookWaitingForHostKeys)
      remaining <- remainingTransferred cfg (Left work) store targets
      forM_ remaining $ void . executeRequest (Interactive work send saved (Just original) []) cfg cfg provider (Just store)
      pure Nothing
    V.Update False names -> do
      preserveBaseline
      (base,commit,rejected) <- case pendingUpdate of
        Just commit -> do
          rejected <- lift (requireDB (Pub.rejectedProjects db claim))
          pure (revision,commit,if null rejected then Nothing else Just (Core.ProjectsRejected [] rejected))
        Nothing -> do
          prepareUpdate cfg repo "Update provider project revisions." $ \candidate -> do
            actual <- git candidate candidate.appDataDir ["rev-parse","HEAD"]
            unless (actual == revision) (stop "The provider branch advanced. Review the new revision before updating.")
            report@(Core.Report outcome _) <- lift (Core.reviewHosted provider (appWorkDir candidate) Gen.Export Nothing (Just names) Nothing)
            rejected <- case outcome of
              Core.Held problem@(Core.ProjectsRejected (_:_) _) -> pure (Just problem)
              _ -> operation (pure report) >> pure Nothing
            move <- placement provider candidate
            either (throwE . WebhookExternalRunnerRequired) pure (D.requireStationary move)
            pure rejected
      D.Inputs _ original <- deploymentInputs cfg base
      D.Inputs _ proposed <- deploymentInputs cfg commit
      let failed = case rejected of Just (Core.ProjectsRejected _ rejectedNames) -> rejectedNames; _ -> []
          revisions pins = [(K.toText k,rev) | (k,A.Object entry) <- KM.toList pins,Just (A.String rev) <- [KM.lookup "rev" entry]]
          target = branchRef repo.branch
      lift (requireDB (Pub.recordUpdates db claim repo.projectPath target base commit (revisions original) (revisions proposed) failed))
      when (commit /= base) $ do
        tip <- fetchTarget cfg repo
        alreadyPublished <- isAncestor cfg commit tip
        unless (alreadyPublished || tip==base) $
          stop ("The provider branch advanced to " <> tip <> " without the proposed update " <> commit <> ". Review both commits before retrying.")
        push <- if alreadyPublished then pure (Right ()) else fmap (fmap (const ())) $ lift (gitResult cfg cfg.appDataDir ["push","--no-follow-tags","--force-with-lease=" <> target <> ":" <> base,"--","origin",commit <> ":" <> target])
        let uncertain failure = stop $ T.unlines
              [ either commandErrorText (const "") push
              , webhookErrorText failure
              , "Check whether " <> commit <> " reached " <> repo.branch <> " before retrying the update." ]
        (do confirmed <- fetchTarget cfg repo
            contains <- isAncestor cfg commit confirmed
            either stop pure (D.confirmPush commit contains)) `catchE` uncertain
        case push of
          Left err -> lift (send (commandErrorText err <> "\nThe fetched branch contains the proposed commit."))
          Right _ -> pure ()
        incorporated <- isAncestor cfg commit current
        unless incorporated (void (root ["merge","--ff-only",commit]))
        lift (releaseProposal cfg commit)
      lift (send ("Updated provider revision " <> commit))
      forM_ rejected (stop . Core.problemText)
      pure Nothing
    _ -> withProviderWorktree cfg revision $ \candidate -> case task of
      V.Prepare -> Nothing <$ review candidate Gen.Prepare Nothing Nothing
      V.Preview target -> Nothing <$ inspect candidate Gen.Preview target
      V.PrepareReview target -> do
        details <- inspect candidate Gen.Prepare target
        Just <$> either stop pure (Publisher.reviewedGeneration details)
      V.Update _ names -> Nothing <$ review candidate Gen.Preview Nothing (Just names)
      V.Deploy requested target -> do
        let saved = case (requested,Requests.workPin work) of
              (Just _,Just path) -> Just (T.pack (takeFileName (T.unpack path)))
              _ -> requested
        started <- lift (requireDB (Pub.startedGeneration db claim))
        when (started == Nothing) (forM_ saved (checkAcceptedReview cfg claim))
        plan <- lift (BL.readFile (appWorkDir candidate </> "generated/plan.json")) >>= either stop pure . D.readPlan
        targets <- either stop pure (D.resolveScope plan.environments (V.scope target))
        -- Check the requested names against the provider inventory before
        -- looking up a connection or inspecting a server.
        either stop pure (D.checkScope targets plan plan)
        move <- placement provider candidate
        pending <- withExceptT WebhookPlanError (ExceptT (projectHostKeysToApprove candidate targets))
        forM_ pending (throwE . WebhookWaitingForHostKeys)
        startMove cfg candidate provider current revision (OperatorRequest claim identifier saved) targets move
        -- A fresh identifier submitted after an attempt finished asks for a
        -- redeployment. Work already in flight at submission can satisfy it.
        (covered,remaining) <- unfinished cfg revision saved (Just work) targets
        case remaining of
          Nothing -> pure ()
          Just scope -> void (executeRequest (Interactive work send saved Nothing covered) cfg candidate provider started scope)
        preserveBaseline
        void (root ["merge","--ff-only",revision])
        initialiseSubmodules cfg cfg.appDataDir
        pure Nothing
