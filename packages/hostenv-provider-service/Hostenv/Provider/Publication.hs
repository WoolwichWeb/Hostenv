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
  , queueRegistration
  , publicationStatus
  , repositoryStatus
  , releaseProposal
  ) where

import Control.Exception (finally)
import Control.Monad (forM_, unless, void, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT(..), catchE, runExceptT, throwE, withExceptT)
import qualified Data.Aeson as A
import qualified Data.ByteString.Lazy as BL
import Data.Int (Int64)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Data.Text.IO as TIO
import Database.PostgreSQL.Simple (Connection, Only(..), execute, query, withTransaction)
import System.Directory (canonicalizePath, doesFileExist)
import System.Exit (ExitCode(..))
import System.FilePath (isAbsolute, makeRelative, normalise, (</>))
import System.IO (stderr)
import System.IO.Temp (withSystemTempDirectory)

import Hostenv.Provider.Command (commandErrorText, runProviderGit)
import qualified Hostenv.Provider.Operation as Core
import qualified Hostenv.Provider.Decision as D
import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), appWorkDir, deploymentSigningKey)
import Hostenv.Provider.DB (providerPushProjectId, recordProviderPush, withDb)
import Hostenv.Provider.Handoff (continueHandoffCutover, continueHandoffRetirement, provisionQueuedHandoff)
import Hostenv.Provider.HostKeys (fleetHostKeysToApprove, projectHostKeysToApprove)
import Hostenv.Provider.Repo (writeGitCredentials, providerContext)
import Hostenv.Provider.Service
  ( CommandError(..), CommandOutput(..), DeployResult(..)
  , WebhookConfig(..), WebhookError(..), WebhookResult(..), cleanupStatus, recoveryStatus, deploymentScope
  )

type Publication = ExceptT WebhookError IO

authority :: AppConfig -> Publication Core.Provider
authority cfg = do
  provider <- lift (providerContext cfg)
  report <- lift (Core.repairProfile provider)
  case report of
    Core.Report (Core.Held (Core.Failure Core.Publication message)) _ -> throwE (WebhookPaused recoveryStatus message)
    _ -> either stop (const (pure provider)) (Core.describe report)

operation :: IO Core.Report -> Publication Core.Progress
operation action = do
  result@(Core.Report outcome progress) <- lift action
  case outcome of
    Core.Held (Core.Cancelled message) -> throwE (WebhookPaused cleanupStatus (T.unlines (message : progress.diagnostics)))
    Core.Held (Core.Unavailable message) -> throwE (WebhookProjectUnavailable message)
    _ -> either stop pure (Core.describe result)

placement :: Core.Provider -> AppConfig -> Publication D.Placement
placement provider candidate = withExceptT WebhookExternalRunnerRequired $
  ExceptT (Core.reviewPlacement provider (appWorkDir candidate))

executeRequest :: AppConfig -> AppConfig -> Core.Provider -> Maybe FilePath -> D.Targets -> Publication Core.Progress
executeRequest cfg candidate provider generation targets = do
  key <- lift (deploymentSigningKey cfg)
  copies <- case cfg.appServiceProfile of
    Nothing -> pure []
    Just profile -> lift $ withDb cfg $ \conn -> do
      nodes <- query conn "SELECT node FROM provider_cancelled_destination" ()
      pure [(profile, node) | Only node <- nodes]
  let apply = case generation of
        Nothing -> Core.apply provider (appWorkDir candidate)
        Just store -> Core.applyGeneration provider store
  operation (apply targets (Just (T.pack key)) copies)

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
    Left _ -> Left "Hostenv needs the commit for the move to update DNS. Check that it is still available in the provider repository on the old server."

runHandoffRetirement :: AppConfig -> IO ()
runHandoffRetirement cfg = continueHandoffRetirement cfg $ \reviewed profile source destination hosts -> do
  writeGitCredentials cfg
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

checkProviderBranch :: AppConfig -> ProviderRepository -> Text -> Publication (Text, Maybe D.Targets)
checkProviderBranch cfg repo seen = do
  checkCheckout cfg repo
  commit <- fetchTarget cfg repo
  external <- providerTargets cfg repo seen commit
  pure (commit, external)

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
        (Nothing <$ executeRequest cfg candidate provider Nothing targets) `catchE` \failure ->
          case failure of
            WebhookPlanError _ -> do
              pendingKeys <- checkKeys
              maybe (throwE failure) (pure . Just) pendingKeys
            _ -> throwE failure
  case waiting of
    Just keys -> pure (FleetWaitingForHostKeys keys)
    Nothing -> do
      void (gitRoot ["merge", "--ff-only", commit])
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
    stop "The provider branch has a change awaiting deployment. On Projects, refresh the provider webhook to check the branch, or resend the push delivery in GitLab."
  withExceptT WebhookPlanError (ExceptT (Core.captureBaseline provider))
  void (gitRoot ["merge", "--ff-only", base])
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
  withExceptT describe $
    prepareUpdate cfg repo ("Register provider project " <> input <> ".") (withExceptT WebhookPlanError . action)
  where
    describe (WebhookCommandError failure) = commandErrorText failure
    describe (WebhookPlanError message) = message
    describe (WebhookProjectUnavailable message) = message
    describe (WebhookExternalRunnerRequired message) = message
    describe (WebhookPaused _ message) = message
    describe (WebhookMoveConfirmation node) = "Confirm the move to " <> node <> " on Projects."
    describe (WebhookHandoffStarted message) = message
    describe (WebhookWaitingForHostKeys _) = "Review the pending SSH host keys before retrying."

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

repositoryStatus :: AppConfig -> IO (Maybe (FilePath, Text, Text))
repositoryStatus cfg = do
  let repo = cfg.appRepository
  revision <- runExceptT (git cfg cfg.appDataDir ["rev-parse", "HEAD"])
  pure (either (const Nothing) (\commit -> Just (cfg.appDataDir, repo.branch, commit)) revision)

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
        result <- operation (Core.proposal provider (appWorkDir candidate) (Core.ProjectPush input))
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
      runDeployment provider revision Nothing request

    runDeployment provider revision requested request = do
      lift (reportScope ("Provider revision " <> revision <> ". " <> deploymentScope request))
      lift (TIO.hPutStrLn stderr ("Provider revision " <> revision <> " for " <> input <> "."))
      result <- executeRequest cfg cfg provider requested request `catchE` \failure -> do
        case failure of
          WebhookPlanError details -> do
            lift (report (DeployResult input False "" details))
            unless (request == D.PublishOnly) $ do
              keys <- withExceptT WebhookPlanError (ExceptT (projectHostKeysToApprove cfg (D.nodes request)))
              forM_ keys (throwE . WebhookWaitingForHostKeys)
          _ -> pure ()
        throwE failure
      let deployments = [DeployResult node True (profile <> " " <> verification) "" |
            (node, profile, "succeeded", verification) <- result.results, verification /= "pending"]
      lift (mapM_ report deployments)
      pure (WebhookResult result.targets (D.nodes result.targets) deployments True)
