{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.Publication
  ( runPublication
  , checkProviderBranch
  , FleetOutcome(..)
  , runFleetDeployment
  , runHandoffCutover
  , checkHandoffCutover
  , runHandoffRetirement
  , prepareRegistration
  , webhookErrorText
  , queueRegistration
  , recentProgress
  , publicationStatus
  , releaseProposal
  ) where

import Control.Exception (finally, try)
import Control.Monad (forM, forM_, unless, void, when)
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
import Database.PostgreSQL.Simple (fold, SqlError(..), Connection, Only(..), execute, query, withTransaction)
import System.Directory (canonicalizePath, doesFileExist)
import System.Exit (ExitCode(..))
import System.FilePath (isAbsolute, makeRelative, normalise, (</>))
import System.IO (stderr)
import System.IO.Temp (withSystemTempDirectory)

import Hostenv.Provider.Command (commandErrorText, runProviderGit)
import qualified Hostenv.Provider.Command as Command
import qualified Hostenv.Provider.Operation as Core
import qualified Hostenv.Provider.Events as E
import qualified Hostenv.Provider.Request as Request
import qualified Hostenv.Provider.Decision as D
import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), appWorkDir, deploymentSigningKey)
import Hostenv.Provider.DB (providerPushProjectId, recordProviderPush, withDb)
import Hostenv.Provider.Handoff (continueHandoffCutover, continueHandoffRetirement, provisionQueuedHandoff)
import Hostenv.Provider.HostKeys (fleetHostKeysToApprove, projectHostKeysToApprove)
import Hostenv.Provider.RepositoryCheck (CheckMode(Worker), CheckedBranch(..), checkForUpdates)
import Hostenv.Provider.Repo (providerContext)
import qualified Hostenv.Provider.RepositoryAccess as Access
import Hostenv.Provider.Service
  ( CommandError(..), CommandOutput(..), DeployResult(..)
  , WebhookConfig(..), WebhookError(..), WebhookResult(..), cleanupStatus, recoveryStatus, deploymentScope
  )

type Publication = ExceptT WebhookError IO

authority :: AppConfig -> Publication Core.Provider
authority cfg = do
  initial <- lift (providerContext cfg)
  (attempt, previous) <- ExceptT (withDb cfg (readHistory cfg))
  requests <- outstandingRequests cfg
  let history = previous{E.requests = requests}
      provider = Core.observe history E.quiet initial
  report <- lift (Core.repairProfile provider)
  case report of
    Core.Report (Core.Held (Core.Failure Core.Publication message)) _ -> throwE (WebhookPaused recoveryStatus message)
    _ -> either stop (const (pure ())) (Core.describe report)
  outcome <- withExceptT WebhookPlanError (ExceptT (Core.reconcileSelection provider))
  case (attempt,outcome) of
    (Just identifier,Just event) -> do
      saved <- lift (saveProgress cfg identifier event)
      either (stop . Core.problemText) pure saved
      pure (Core.observe (E.advance history event) E.quiet initial)
    _ -> pure provider

-- The queue owns outstanding requests, including ones with no attempt.
-- The scope of a fleet request is the inventory at its accepted revision.
outstandingRequests :: AppConfig -> Publication [E.Target]
outstandingRequests cfg = do
  let repo = cfg.appRepository
      repository = (repo.url, repo.branch)
  (projects, fleets) <- lift $ withDb cfg $ \conn -> do
    projects <- query conn
      "SELECT deploy_commit, targets::text, generation = 0 FROM provider_publication WHERE deploy_commit IS NOT NULL AND (provider_url, provider_branch) = (?, ?)" repository
    fleets <- query conn
      "SELECT attempted_commit FROM provider_branch_deployment WHERE attempted_commit IS NOT NULL AND (provider_url, provider_branch) = (?, ?)" repository
    pure (projects, fleets)
  requests <- forM projects $ \(revision, raw, registration) -> do
    scope <- either stop pure (D.decodeRequest registration (BL.fromStrict (TE.encodeUtf8 raw)))
    pure (revision, scope)
  fmap concat $ forM (requests <> [(revision, D.WholeFleet) | Only revision <- fleets]) $ \(revision,scope) ->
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
data Delivery = FleetRevision Text | ProjectRevision Int64 Int64 Text

readHistory :: AppConfig -> Connection -> IO (Either WebhookError (Maybe Int64, E.History))
readHistory cfg conn = fold conn
  "SELECT p.attempt, p.event::text FROM provider_progress p JOIN provider_attempt a ON a.id=p.attempt WHERE (a.provider_url,a.provider_branch)=(?,?) ORDER BY p.sequence"
  (cfg.appRepository.url,cfg.appRepository.branch) (Right (Nothing,E.emptyHistory)) apply
  where
    apply (Left err) _ = pure (Left err)
    apply (Right (pending,previous)) (attempt,raw) = case A.eitherDecodeStrict' (TE.encodeUtf8 raw) of
      Left err -> pure (Left (WebhookPlanError ("Check the saved deployment event in provider_progress. " <> T.pack err)))
      Right event -> do
        let owner = case event of
              E.DeploymentPlanned{} -> Just attempt
              _ -> pending
            next = E.advance previous event
        next `seq` pure (Right (owner, next))

json :: A.ToJSON a => a -> Text
json = TE.decodeUtf8 . BL.toStrict . A.encode

saveProgress :: AppConfig -> Int64 -> E.ProgressHandler
saveProgress cfg attempt event = do
  saved <- try (withDb cfg $ \conn -> execute conn "INSERT INTO provider_progress (attempt,event) VALUES (?,?::jsonb)" (attempt,json event))
  pure $ case saved of
    Right 1 -> Right ()
    Right _ -> Left (E.Failure E.Recording "PostgreSQL did not save the deployment event. Check the database before retrying.")
    Left err -> Left (E.Failure E.Recording ("Check PostgreSQL before retrying deployment attempt " <>
      T.pack (show attempt) <> ". " <> TE.decodeUtf8 (sqlErrorMsg err)))

-- The Deployments page can show committed events while the worker is still
-- waiting for a health check or a DNS update.
recentProgress :: AppConfig -> IO [Text]
recentProgress cfg = withDb cfg $ \conn -> do
  rows <- query conn
    "SELECT a.revision,p.event::text FROM provider_progress p JOIN provider_attempt a ON a.id=p.attempt WHERE (a.provider_url,a.provider_branch)=(?,?) AND p.event->>'tag' <> 'StepCompleted' ORDER BY p.sequence DESC LIMIT 25"
    (cfg.appRepository.url,cfg.appRepository.branch)
  pure [T.take 12 revision <> "  " <> either (const "Check the saved deployment event.") render (A.eitherDecodeStrict' (TE.encodeUtf8 raw)) | (revision,raw) <- rows]
  where
    name (E.Target server profile) = server <> "." <> profile
    render event = case event of
      E.StepCompleted step -> T.pack (show step) <> " completed"
      E.RetiredDnsRecord host destination -> E.retiredDnsWarning host destination
      E.DeploymentPlanned store _ _ -> "Preparing to deploy " <> T.pack store
      E.DeploymentStarted -> "Selected the generation for deployment"
      E.SelectionNotMade -> "The interrupted deployment did not select its generation"
      E.ApplicationVerified t -> "Verified " <> name t <> ". The server deployment is still pending."
      E.ProfileInspected t _ -> "Inspected " <> name t
      E.ActivationStarted t -> "Activating " <> name t
      E.Activated t -> "Activated " <> name t
      E.VerificationFinished t checks -> name t <> "  " <> case checks of
        E.ChecksPassed -> "Checks passed"
        E.ChecksFailed reason -> "Checks failed. " <> reason
        E.NoChecksRequired -> "No checks configured"
        E.ChecksSkipped -> "Checks skipped"
      E.RestorePrepared t source _ -> "Prepared restore for " <> name t <> " from " <> source
      E.RestoreConfirmed t _ -> "Confirmed the restored snapshots for " <> name t
      E.MigrationAccepted t source -> name t <> " accepted the migration from " <> source
      E.MigrationCompleted t source -> "Completed migration to " <> name t <> " from " <> source
      E.TargetFailed t problem -> name t <> "  " <> Core.problemText problem
      E.TargetConfirmed t -> "Confirmed " <> name t

executeRequest :: Delivery -> AppConfig -> AppConfig -> Core.Provider -> Maybe FilePath -> D.Targets -> Publication Core.Progress
executeRequest delivery cfg candidate provider generation targets = do
  key <- lift (deploymentSigningKey cfg)
  copies <- case cfg.appServiceProfile of
    Nothing -> pure []
    Just profile -> lift $ withDb cfg $ \conn -> do
      nodes <- query conn "SELECT node FROM provider_cancelled_destination" ()
      pure [Request.CancelledMove profile node | Only node <- nodes]
  let (eventId,number,revision) = case delivery of
        FleetRevision commit -> (Nothing,Nothing,commit)
        ProjectRevision event n commit -> (Just event,Just n,commit)
  ids <- lift $ withDb cfg $ \conn -> query conn
      "INSERT INTO provider_attempt (provider_url,provider_branch,revision,event_id,delivery_generation) VALUES (?,?,?,?,?) RETURNING id"
      (cfg.appRepository.url,cfg.appRepository.branch,revision,eventId,number)
  attempt <- case ids of
    [Only n] -> pure n
    _ -> stop "PostgreSQL did not return the deployment attempt. Check provider_attempt before retrying."
  let observed = Core.withOutput E.quiet{E.receive = saveProgress cfg attempt} provider
      apply = case generation of
        Nothing -> Core.apply observed (appWorkDir candidate)
        Just store -> Core.applyGeneration observed store
  report@(Core.Report outcome _) <- lift (apply (Request.authorised targets copies) Request.defaultAccess{Request.signingKey = Just (T.pack key)})
  let failure = case outcome of
        Core.Held reason -> Just (json reason)
        _ -> Nothing
  lift $ withDb cfg $ \conn -> void (execute conn "UPDATE provider_attempt SET finished_at=now(),failure=?::jsonb WHERE id=?" (failure,attempt))
  operation (pure report)

runHandoffCutover :: AppConfig -> IO ()
runHandoffCutover cfg = continueHandoffCutover cfg (checkHandoffCutover cfg)

checkHandoffCutover :: AppConfig -> Text -> FilePath -> Bool -> IO (Either Text ())
checkHandoffCutover cfg reviewed ticket verifyOnly = do
  result <- runExceptT $ withProviderWorktree cfg reviewed $ \candidate ->
    do
      provider <- authority cfg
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

checkProviderBranch :: AppConfig -> ProviderRepository -> Text -> Publication (CheckedBranch, Maybe D.Targets)
checkProviderBranch cfg repo seen = do
  checkCheckout cfg repo
  checked@(CheckedBranch commit _) <- withExceptT WebhookPlanError (ExceptT (checkForUpdates cfg Worker))
  external <- providerTargets cfg repo seen commit
  pure (checked, external)

providerTargets :: AppConfig -> ProviderRepository -> Text -> Text -> Publication (Maybe D.Targets)
providerTargets cfg repo seen commit = do
  forward <- isAncestor cfg seen commit
  changes <- git cfg cfg.appDataDir ["rev-list", "--first-parent", "--parents", seen <> ".." <> commit]
  known <- lift $ withDb cfg $ \conn -> do
    project <- providerPushProjectId conn repo
    query conn "SELECT before_commit, after_commit FROM provider_published_push WHERE repository_host = ? AND repository_id = ? AND ref = ? UNION SELECT base_commit, proposed_commit FROM provider_publication WHERE provider_url = ? AND provider_branch = ?"
      (repo.identityHost, snd <$> project, branchRef repo.branch, repo.url, repo.branch)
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
  = FleetDeployed (Maybe (Int64, Int64))
  | FleetWaitingForHostKeys Text

runFleetDeployment :: AppConfig -> ProviderRepository -> Text -> D.Targets -> Publication FleetOutcome
runFleetDeployment cfg repo commit targets = do
  provider <- authority cfg
  let gitRoot = git cfg cfg.appDataDir
  current <- gitRoot ["rev-parse", "HEAD"]
  forward <- isAncestor cfg current commit
  unless forward $
    stop "The local provider branch has commits missing from the remote branch. Compare the two histories before resuming deployments."
  pending <- lift $ withDb cfg $ \conn ->
    query conn "SELECT p.event_id, p.generation, p.provider_url, p.provider_branch, COALESCE(p.deploy_commit, p.proposed_commit), p.deploy_commit IS NOT NULL, p.targets::text, project.flake_input, p.requested_generation IS NULL FROM provider_publication p JOIN webhook_events e ON e.id = p.event_id JOIN projects project ON project.id = e.project_id" ()
  covered <- case pending of
    [] -> pure Nothing
    [(event, generation, url, branch, revision, published, raw, input, automatic)] -> do
      _ <- either stop pure (D.decodeRequest (generation == 0) (BL.fromStrict (TE.encodeUtf8 raw)))
      unless ((url, branch) == (repo.url, repo.branch)) $
        stop "A project update is pending for a different provider repository or branch. Restore the previous settings before resuming deployments."
      included <- isAncestor cfg revision commit
      requested <- deploymentInputs cfg revision
      currentInputs <- deploymentInputs cfg commit
      covers <- either stop pure (D.fleetCoverage input published included requested currentInputs)
      pure (if automatic && covers then Just (event, generation) else Nothing)
    _ -> stop "Hostenv found conflicting records for the project update in the database table provider_publication. Check which commit reached the provider branch before resuming deployments."
  -- Keep the managed checkout on the last deployed revision until this
  -- revision has been checked and deployed from its temporary worktree.
  waiting <- withProviderWorktree cfg commit $ \candidate -> do
    move <- placement provider candidate
    either (throwE . WebhookExternalRunnerRequired) pure (D.requireStationary move)
    let checkKeys = withExceptT WebhookPlanError (ExceptT (fleetHostKeysToApprove candidate))
    keys <- checkKeys
    case keys of
      Just _ -> pure keys
      Nothing -> do
        lift (TIO.hPutStrLn stderr ("Deploying the fleet at provider revision " <> commit <> "."))
        (Nothing <$ executeRequest (FleetRevision commit) cfg candidate provider Nothing targets) `catchE` \failure ->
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

withProviderWorktree :: AppConfig -> Text -> (AppConfig -> Publication a) -> Publication a
withProviderWorktree cfg revision action = ExceptT $
  withSystemTempDirectory "hostenv-provider-publication" $ \temporary -> do
    let checkout = temporary </> "checkout"
        directory = checkout </> cfg.appFlakeRoot
        plan = WebhookConfig directory (directory </> "generated/plan.json")
        command args = gitResult cfg cfg.appDataDir args
    runExceptT $ do
      void (git cfg cfg.appDataDir ["worktree", "add", "--detach", T.pack checkout, revision])
      ExceptT $ flip finally (void (command ["worktree", "remove", "--force", T.pack checkout])) $ runExceptT $ do
        root <- lift (canonicalizePath checkout)
        work <- lift (canonicalizePath directory)
        when (isAbsolute (makeRelative root work)) $
          stop "flakeRoot points outside the temporary provider checkout. Check the provider repository and flakeRoot before retrying."
        initialiseSubmodules cfg checkout
        action cfg { appDataDir = checkout, appWebhookConfig = plan }

prepareUpdate :: AppConfig -> ProviderRepository -> Text -> (AppConfig -> Publication a) -> Publication (Text, Text, a)
prepareUpdate cfg repo message action = do
  provider <- authority cfg
  let gitRoot = git cfg cfg.appDataDir
  checkCheckout cfg repo
  base <- fetchTarget cfg repo
  headCommit <- gitRoot ["rev-parse", "HEAD"]
  checkpoints <- lift $ withDb cfg $ \conn ->
    query conn "SELECT seen_commit FROM provider_branch_deployment WHERE provider_url = ? AND provider_branch = ? AND seen_commit <> ''" (repo.url, repo.branch)
  let seen = case checkpoints of
        [Only checkpoint] -> checkpoint
        _ -> headCommit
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

savePublication :: Connection -> ProviderRepository -> Int64 -> Int64 -> Text -> Text -> D.Targets -> IO ()
savePublication conn repo eventId generation base proposal targets = do
  let encoded = TE.decodeUtf8 (BL.toStrict (A.encode targets))
  void (execute conn "INSERT INTO provider_publication (singleton, event_id, generation, provider_url, provider_branch, base_commit, proposed_commit, targets) VALUES (TRUE, ?, ?, ?, ?, ?, ?, ?::jsonb)" (eventId, generation, repo.url, repo.branch, base, proposal, encoded))

prepareRegistration :: AppConfig -> ProviderRepository -> Text -> (AppConfig -> ExceptT Text IO D.Targets) -> ExceptT Text IO (Text, Text, D.Targets)
prepareRegistration cfg repo input action =
  withExceptT webhookErrorText $
    prepareUpdate cfg repo ("Register provider project " <> input <> ".") (withExceptT WebhookPlanError . action)

webhookErrorText :: WebhookError -> Text
webhookErrorText (WebhookCommandError failure) = commandErrorText failure
webhookErrorText (WebhookPlanError message) = message
webhookErrorText (WebhookNeedsAccess _ message) = message
webhookErrorText (WebhookPinError message) = message
webhookErrorText (WebhookProjectUnavailable message) = message
webhookErrorText (WebhookExternalRunnerRequired message) = message
webhookErrorText (WebhookPaused _ message) = message
webhookErrorText (WebhookMoveConfirmation node) = "Confirm the move to " <> node <> " on Deployments."
webhookErrorText (WebhookHandoffStarted message) = message
webhookErrorText (WebhookWaitingForHostKeys _) = "Review the pending SSH host keys before retrying."

-- Queue publication after webhook setup. Keep any project pushes already
-- queued so they can deploy once the registration is published.
queueRegistration :: Connection -> ProviderRepository -> Int -> Text -> Text -> D.Targets -> IO ()
queueRegistration conn repo projectId base proposal targets = do
  _ <- execute conn "DELETE FROM provider_publication USING webhook_events WHERE provider_publication.event_id = webhook_events.id AND webhook_events.project_id = ? AND provider_publication.generation = 0 AND provider_publication.deploy_commit IS NULL" (Only projectId)
  [Only eventId] <- query conn
    "INSERT INTO webhook_events (project_id, generation) VALUES (?, 0) ON CONFLICT (project_id) DO UPDATE SET available_at = LEAST(webhook_events.available_at, now()) RETURNING id"
    (Only projectId)
  savePublication conn repo eventId 0 base proposal targets

publicationStatus :: AppConfig -> IO (Maybe Text)
publicationStatus cfg = withDb cfg $ \conn -> do
  rows <- query conn "SELECT proposed_commit, deploy_commit FROM provider_publication" ()
  pure $ case rows of
    [(_, Just commit)] ->
      Just ("The project update is on the provider branch at " <> commit <> ".")
    [(proposal, Nothing)] ->
      Just ("Project update " <> proposal <> " is waiting for confirmation on the provider branch.")
    _ -> Nothing

-- Returning Nothing retires an unpublished proposal and leaves the newer delivery queued.
runPublication :: AppConfig -> ProviderRepository -> Int64 -> Int64 -> Text -> (Text -> IO ()) -> (DeployResult -> IO ()) -> IO (Either WebhookError (Maybe WebhookResult))
runPublication cfg repo eventId generation input reportScope report = runExceptT $ do
  checkCheckout cfg repo
  pending <- lift $ withDb cfg $ \conn ->
    query conn
      "SELECT publication.provider_url, publication.provider_branch, publication.base_commit, publication.proposed_commit, publication.deploy_commit, publication.requested_generation, publication.targets::text, publication.generation = 0, (publication.generation > 0 AND event.generation > publication.generation) FROM provider_publication AS publication JOIN webhook_events AS event ON event.id = publication.event_id WHERE event.id = ?"
      (Only eventId)
  case pending of
    [] -> prepare >>= publish False
    [(url, branch, base, proposal, deployment, requested, rawTargets, registration, hasNewerDelivery)] -> do
      unless ((url, branch) == (repo.url, repo.branch)) $
        stop "The repository or branch settings changed while an update was pending. Restore the previous settings before resuming it."
      targets <- either (stop . ("Could not read the saved request in provider_publication. " <>)) pure $
        D.decodeRequest registration (BL.fromStrict (TE.encodeUtf8 rawTargets))
      case (deployment, requested) of
        (Just commit, Nothing) -> Just <$> deploy True commit targets
        (Nothing, Nothing) -> publish hasNewerDelivery (base, proposal, targets)
        (Just commit, Just store) | not registration -> do
          provider <- authority cfg
          current <- gitRoot ["rev-parse", "HEAD"]
          unless (current == commit) $
            stop "The checkout has changed since this generation was requested. Review the provider revision before retrying."
          Just <$> runDeployment provider commit (Just store) targets
        _ -> stop "A generation was requested without a published deployment. Check the request in provider_publication before retrying."
    _ -> stop "Hostenv found conflicting records for the project update in the database table provider_publication. Check which commit reached the provider branch before resuming deployments."
  where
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
      lift $ withDb cfg $ \conn -> withTransaction conn $
        savePublication conn repo eventId generation base proposal targets
      pure (base, proposal, targets)

    handoffIfMoved provider base proposal = withProviderWorktree cfg proposal $ \candidate -> do
      move <- placement provider candidate
      case (cfg.appHandoffReservationFile, move) of
          (Just _, D.Move _ destination) -> do
            cancelled <- lift $ withDb cfg $ \conn ->
              query conn "SELECT id FROM webhook_events WHERE id = ? AND cancelled_destination = ?" (eventId, destination)
            when (cancelled == [Only eventId]) (throwE (WebhookMoveConfirmation destination))
            keys <- withExceptT WebhookPlanError (ExceptT (fleetHostKeysToApprove candidate))
            forM_ keys (throwE . WebhookWaitingForHostKeys)
            key <- lift (deploymentSigningKey cfg)
            started <- lift $ provisionQueuedHandoff cfg base proposal eventId generation $ \ticket ->
              void . Core.describe <$> Core.handoff provider (appWorkDir candidate) (Core.Prepare (T.pack ticket) (Just (T.pack key)))
            either stop (throwE . WebhookHandoffStarted) started
          _ -> either (throwE . WebhookExternalRunnerRequired) pure (D.requireStationary move)

    publish hasNewerDelivery (base, proposal, targets) = do
      provider <- authority cfg
      upstream <- fetchTarget cfg repo
      forward <- ancestor base upstream
      included <- ancestor proposal upstream
      decision <- either stop pure (D.publication targets base proposal upstream forward included hasNewerDelivery)
      case decision of
        D.Confirm -> do
          void (deploymentInputs cfg proposal)
          Just <$> recordAndDeploy base proposal targets
        D.Superseded -> pure Nothing
        D.Replan -> do
          lift $ withDb cfg $ \conn ->
            void (execute conn "DELETE FROM provider_publication WHERE event_id = ?" (Only eventId))
          lift (releaseProposal cfg proposal)
          stop "The provider branch changed while Hostenv was preparing the plan. Hostenv will prepare the project update again from the new commit."
        D.Push -> do
          handoffIfMoved provider base proposal
          void (gitRoot ["push", "--no-follow-tags", "--force-with-lease=" <> target <> ":" <> base, "--", "origin", proposal <> ":" <> target])
          confirmed <- fetchTarget cfg repo
          containsProposal <- ancestor proposal confirmed
          either stop pure (D.confirmPush proposal containsProposal)
          Just <$> recordAndDeploy base proposal targets

    recordAndDeploy base commit targets = do
      lift $ withDb cfg $ \conn -> withTransaction conn $ do
        -- A webhook that arrives during the push is queued. The worker
        -- can recognise it once the confirmed transition is recorded.
        recordProviderPush conn repo target base commit
        void (execute conn "UPDATE provider_publication SET deploy_commit = ? WHERE event_id = ?" (commit, eventId))
      deploy False commit targets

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
          withExceptT WebhookPlanError (ExceptT (Core.reassess provider input targets requested current))
        else pure targets
      when (selection == D.Proposed) $ do
        withExceptT WebhookPlanError (ExceptT (Core.captureBaseline provider))
        void (gitRoot ["merge", "--ff-only", revision])
        initialiseSubmodules cfg cfg.appDataDir
      runDeployment provider revision Nothing request

    runDeployment provider revision requested request = do
      lift (reportScope ("Provider revision " <> revision <> ". " <> deploymentScope request))
      lift (TIO.hPutStrLn stderr ("Provider revision " <> revision <> " for " <> input <> "."))
      result <- executeRequest (ProjectRevision eventId generation revision) cfg cfg provider requested request `catchE` \failure -> do
        case failure of
          WebhookPlanError details -> do
            lift (report (DeployResult input False "" details))
            unless (request == D.PublishOnly) $ do
              keys <- withExceptT WebhookPlanError (ExceptT (projectHostKeysToApprove cfg request))
              forM_ keys (throwE . WebhookWaitingForHostKeys)
          _ -> pure ()
        throwE failure
      let deployments = [DeployResult node True (profile <> " confirmed") "" |
            E.TargetConfirmed (E.Target node profile) <- result.events]
      lift (mapM_ report deployments)
      pure (WebhookResult result.targets (D.nodes result.targets) deployments True)
