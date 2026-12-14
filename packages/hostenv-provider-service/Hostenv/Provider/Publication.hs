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
import System.Directory (canonicalizePath)
import System.Exit (ExitCode(..))
import System.FilePath (isAbsolute, makeRelative, normalise, (</>))
import System.IO (stderr)
import System.IO.Temp (withSystemTempDirectory)

import Hostenv.Provider.Command (commandErrorText, runCommand, runProviderGit)
import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), appWorkDir, deploymentSigningKey)
import Hostenv.Provider.DB (providerPushProjectId, recordProviderPush, withDb)
import Hostenv.Provider.Handoff (continueHandoffCutover, continueHandoffRetirement, provisionQueuedHandoff)
import Hostenv.Provider.HostKeys (fleetHostKeysToApprove, projectHostKeysToApprove, isHostKeyFailure)
import Hostenv.Provider.Repo (writeGitCredentials)
import Hostenv.Provider.Service
  ( CommandError(..), CommandOutput(..), CommandRunner, CommandSpec(..), DeployResult(..), DeploymentTargets
  , ServiceCheckout(..), WebhookConfig(..), WebhookError(..), WebhookResult(..)
  , checkServicePlacement, cleanupRequired, deployWebhook, deploymentScope, planWebhook, planWebhookForHandoff, serviceNodeInPlan
  )

type Publication = ExceptT WebhookError IO

serviceCheckout :: AppConfig -> Maybe ServiceCheckout
serviceCheckout cfg = (\name -> ServiceCheckout name cfg.appRepository.url cfg.appRepository.branch) <$> cfg.appServiceProfile

runHandoffCutover :: AppConfig -> IO ()
runHandoffCutover cfg = continueHandoffCutover cfg (checkHandoffCutover cfg)

checkHandoffCutover :: AppConfig -> Text -> FilePath -> Bool -> IO (Either Text ())
checkHandoffCutover cfg reviewed ticket verifyOnly = do
  result <- runExceptT $ withProviderWorktree cfg reviewed $ \candidate ->
    void $ ExceptT $ fmap (either (Left . WebhookCommandError) Right) $
      runCommand cfg (CommandSpec "nix" (["run", ".#hostenv-provider", "--", "cutover-provider-handoff", "--ticket", T.pack ticket]
        <> ["--verify-only" | verifyOnly]) (appWorkDir candidate))
  pure $ case result of
    Right () -> Right ()
    Left (WebhookCommandError err) -> Left (commandErrorText err)
    Left (WebhookPlanError err) -> Left err
    Left _ -> Left "Hostenv needs the commit for the move to update DNS. Check that it is still available in the provider repository on the old server."

runHandoffRetirement :: AppConfig -> IO ()
runHandoffRetirement cfg = continueHandoffRetirement cfg $ \reviewed profile source destination hosts -> do
  writeGitCredentials cfg
  result <- runCommand cfg (CommandSpec "nix"
    (["run", ".#hostenv-provider", "--", "retire-provider-source", reviewed, profile, source, destination]
      <> concatMap (\host -> ["--webhook-host", host]) hosts) (appWorkDir cfg))
  pure (either (Left . commandErrorText) (const (Right ())) result)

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

checkProviderBranch :: AppConfig -> ProviderRepository -> Text -> Publication (Text, Bool)
checkProviderBranch cfg repo seen = do
  checkCheckout cfg repo
  commit <- fetchTarget cfg repo
  forward <- isAncestor cfg seen commit
  unless forward $
    stop "The provider branch no longer contains the last checked revision. Review the remote branch history before resuming deployments."
  external <- containsExternalChanges cfg repo seen commit
  pure (commit, external)

containsExternalChanges :: AppConfig -> ProviderRepository -> Text -> Text -> Publication Bool
containsExternalChanges cfg repo seen commit = do
  changes <- git cfg cfg.appDataDir ["rev-list", "--first-parent", "--parents", seen <> ".." <> commit]
  known <- lift $ withDb cfg $ \conn -> do
    project <- providerPushProjectId conn repo
    query conn "SELECT before_commit, after_commit FROM provider_published_push WHERE repository_host = ? AND repository_id = ? AND ref = ? UNION SELECT base_commit, proposed_commit FROM provider_publication WHERE provider_url = ? AND provider_branch = ?"
      (repo.identityHost, snd <$> project, branchRef repo.branch, repo.url, repo.branch)
  let own entry = case T.words entry of
        [after, before] -> (before, after) `elem` known
        _ -> False
  pure (any (not . own) (T.lines changes))

-- A successful fleet deployment also fulfils any pending project update
-- contained in the deployed revision.
data FleetOutcome
  = FleetDeployed (Maybe (Int64, Int64))
  | FleetWaitingForHostKeys Text

runFleetDeployment :: AppConfig -> ProviderRepository -> Text -> Publication FleetOutcome
runFleetDeployment cfg repo commit = do
  let gitRoot = git cfg cfg.appDataDir
  current <- gitRoot ["rev-parse", "HEAD"]
  forward <- isAncestor cfg current commit
  unless forward $
    stop "The local provider branch has commits missing from the remote branch. Compare the two histories before resuming deployments."
  pending <- lift $ withDb cfg $ \conn ->
    query conn "SELECT event_id, generation, provider_url, provider_branch, COALESCE(deploy_commit, proposed_commit), deploy_commit IS NOT NULL FROM provider_publication" ()
  covered <- case pending of
    [] -> pure Nothing
    [(event, generation, url, branch, revision, published)] -> do
      unless ((url, branch) == (repo.url, repo.branch)) $
        stop "A project update is pending for a different provider repository or branch. Restore the previous settings before resuming deployments."
      included <- isAncestor cfg revision commit
      when (published && not included) $
        stop "The provider branch no longer contains the published project update. Review the branch history before resuming fleet deployments."
      pure (if included then Just (event, generation) else Nothing)
    _ -> stop "Hostenv found conflicting records for the project update in the database table provider_publication. Check which commit reached the provider branch before resuming deployments."
  -- Keep the managed checkout on the last deployed revision until this
  -- revision has been checked and deployed from its temporary worktree.
  waiting <- withProviderWorktree cfg commit $ \candidate -> do
    checkServicePlacement (serviceCheckout cfg) cfg.appWebhookConfig candidate.appWebhookConfig
    let checkKeys = withExceptT WebhookPlanError (ExceptT (fleetHostKeysToApprove candidate))
    keys <- checkKeys
    case keys of
      Just _ -> pure keys
      Nothing -> do
        runner <- lift (worktreeDeploymentRunner cfg)
        lift (TIO.hPutStrLn stderr ("Deploying the fleet at provider revision " <> commit <> "."))
        let command = CommandSpec "nix" ["run", ".#hostenv-provider", "--", "deploy"] (appWorkDir candidate)
        (Nothing <$ withExceptT WebhookCommandError (ExceptT (runner command))) `catchE` \failure ->
          case failure of
            WebhookCommandError err | cleanupRequired err -> throwE (WebhookCleanupRequired (commandErrorText err))
            WebhookCommandError err | isHostKeyFailure (err.errStdout <> err.errStderr) -> do
              pendingKeys <- checkKeys
              maybe (throwE failure) (pure . Just) pendingKeys
            _ -> throwE failure
  case waiting of
    Just keys -> pure (FleetWaitingForHostKeys keys)
    Nothing -> do
      void (gitRoot ["merge", "--ff-only", commit])
      lift (TIO.hPutStrLn stderr ("Fleet deployment succeeded at provider revision " <> commit <> "."))
      pure (FleetDeployed covered)

worktreeDeploymentRunner :: AppConfig -> IO CommandRunner
worktreeDeploymentRunner cfg = do
  absolute <- deploymentSigningKey cfg
  pure $ \spec -> runCommand cfg spec { cmdArgs = spec.cmdArgs <> ["--signing-key-file", T.pack absolute] }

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
  let gitRoot = git cfg cfg.appDataDir
  checkCheckout cfg repo
  base <- fetchTarget cfg repo
  headCommit <- gitRoot ["rev-parse", "HEAD"]
  checkpoints <- lift $ withDb cfg $ \conn ->
    query conn "SELECT seen_commit FROM provider_branch_deployment WHERE provider_url = ? AND provider_branch = ? AND seen_commit <> ''" (repo.url, repo.branch)
  let seen = case checkpoints of
        [Only checkpoint] -> checkpoint
        _ -> headCommit
  external <- containsExternalChanges cfg repo seen base
  when external $
    stop "The provider branch has a change awaiting deployment. On Projects, refresh the provider webhook to check the branch, or resend the push delivery in GitLab."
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

savePublication :: Connection -> ProviderRepository -> Int64 -> Int64 -> Text -> Text -> DeploymentTargets -> IO ()
savePublication conn repo eventId generation base proposal targets = do
  let encoded = TE.decodeUtf8 (BL.toStrict (A.encode targets))
  void (execute conn "INSERT INTO provider_publication (singleton, event_id, generation, provider_url, provider_branch, base_commit, proposed_commit, targets) VALUES (TRUE, ?, ?, ?, ?, ?, ?, ?::jsonb)" (eventId, generation, repo.url, repo.branch, base, proposal, encoded))

prepareRegistration :: AppConfig -> ProviderRepository -> Text -> (AppConfig -> ExceptT Text IO ()) -> ExceptT Text IO (Text, Text)
prepareRegistration cfg repo input action = do
  (base, proposal, ()) <- withExceptT describe $
    prepareUpdate cfg repo ("Register provider project " <> input <> ".") (withExceptT WebhookPlanError . action)
  pure (base, proposal)
  where
    describe (WebhookCommandError failure) = commandErrorText failure
    describe (WebhookPlanError message) = message
    describe (WebhookFleetDeployRequired message) = message
    describe (WebhookProjectUnavailable message) = message
    describe (WebhookExternalRunnerRequired message) = message
    describe (WebhookCleanupRequired message) = message
    describe (WebhookMoveConfirmation node) = "Confirm the move to " <> node <> " on Projects."
    describe (WebhookHandoffStarted message) = message
    describe (WebhookWaitingForHostKeys _) = "Review the pending SSH host keys before retrying."

-- Queue publication after webhook setup. Keep any project pushes already
-- queued so they can deploy once the registration is published.
queueRegistration :: Connection -> ProviderRepository -> Int -> Text -> Text -> IO ()
queueRegistration conn repo projectId base proposal = do
  _ <- execute conn "DELETE FROM provider_publication USING webhook_events WHERE provider_publication.event_id = webhook_events.id AND webhook_events.project_id = ? AND provider_publication.targets = '[]'::jsonb AND provider_publication.deploy_commit IS NULL" (Only projectId)
  [Only eventId] <- query conn
    "INSERT INTO webhook_events (project_id, generation) VALUES (?, 0) ON CONFLICT (project_id) DO UPDATE SET available_at = LEAST(webhook_events.available_at, now()) RETURNING id"
    (Only projectId)
  savePublication conn repo eventId 0 base proposal (Just [])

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
      "SELECT publication.provider_url, publication.provider_branch, publication.base_commit, publication.proposed_commit, publication.deploy_commit, publication.targets::text, (publication.generation > 0 AND event.generation > publication.generation) FROM provider_publication AS publication JOIN webhook_events AS event ON event.id = publication.event_id WHERE event.id = ?"
      (Only eventId)
  case pending of
    [] -> prepare >>= publish False
    [(url, branch, base, proposal, deployment, rawTargets, hasNewerDelivery)] -> do
      unless ((url, branch) == (repo.url, repo.branch)) $
        stop "The repository or branch settings changed while an update was pending. Restore the previous settings before resuming it."
      targets <- either (stop . ("Could not read the saved list of servers for this deployment. Check the pending update in the database table provider_publication. " <>) . T.pack) pure $
        A.eitherDecodeStrict' (TE.encodeUtf8 rawTargets)
      case deployment of
        Just commit -> Just <$> deploy commit targets
        Nothing -> publish hasNewerDelivery (base, proposal, targets)
    _ -> stop "Hostenv found conflicting records for the project update in the database table provider_publication. Check which commit reached the provider branch before resuming deployments."
  where
    root = cfg.appDataDir
    gitRoot = git cfg root
    target = branchRef repo.branch

    ancestor = isAncestor cfg
    readPlan revision = do
      let path = T.pack (normalise (cfg.appFlakeRoot </> "generated/plan.json"))
      BL.fromStrict . TE.encodeUtf8 <$> gitRoot ["show", revision <> ":" <> path]

    prepare :: Publication (Text, Text, DeploymentTargets)
    prepare = do
      (base, proposal, targets) <- prepareUpdate cfg repo ("Update provider project " <> input <> ".") $ \candidate ->
        ExceptT (planner (runCommand cfg) candidate.appWebhookConfig (serviceCheckout cfg) input)
      lift $ withDb cfg $ \conn -> withTransaction conn $
        savePublication conn repo eventId generation base proposal targets
      pure (base, proposal, targets)

    planner = case cfg.appHandoffReservationFile of
      Just _ -> planWebhookForHandoff
      Nothing -> planWebhook

    handoffIfMoved base proposal = case (cfg.appHandoffReservationFile, cfg.appServiceProfile) of
      (Just _, Just profile) | base /= proposal -> do
        old <- lift (BL.readFile cfg.appWebhookConfig.whPlanPath)
        proposed <- readPlan proposal
        case (serviceNodeInPlan profile old, serviceNodeInPlan profile proposed) of
          (Right source, Right destination) | source /= destination -> withProviderWorktree cfg proposal $ \candidate -> do
            cancelled <- lift $ withDb cfg $ \conn ->
              query conn "SELECT id FROM webhook_events WHERE id = ? AND cancelled_destination = ?" (eventId, destination)
            when (cancelled == [Only eventId]) (throwE (WebhookMoveConfirmation destination))
            keys <- withExceptT WebhookPlanError (ExceptT (fleetHostKeysToApprove candidate))
            forM_ keys (throwE . WebhookWaitingForHostKeys)
            runner <- lift (worktreeDeploymentRunner cfg)
            started <- lift $ provisionQueuedHandoff cfg base proposal eventId generation $ \ticket -> do
              result <- runner (CommandSpec "nix"
                ["run", ".#hostenv-provider", "--", "deploy", "--prepare-provider-handoff", T.pack ticket] (appWorkDir candidate))
              pure (either (Left . commandErrorText) (const (Right ())) result)
            either stop (throwE . WebhookHandoffStarted) started
          (Right _, Left _) -> withProviderWorktree cfg proposal $ \candidate ->
            checkServicePlacement (serviceCheckout cfg) cfg.appWebhookConfig candidate.appWebhookConfig
          _ -> pure ()
      _ -> pure ()

    publish hasNewerDelivery (base, proposal, targets) = do
      upstream <- fetchTarget cfg repo
      forward <- ancestor base upstream
      unless forward $
        stop "The provider branch history changed. Restore the expected branch or review the provider checkout before resuming publication."
      inUpstream <- ancestor proposal upstream
      case () of
        _ | proposal /= base && inUpstream -> Just <$> recordAndDeploy base proposal targets
          | hasNewerDelivery -> pure Nothing
          | upstream == base && proposal == base -> Just <$> recordAndDeploy base proposal targets
          | upstream /= base -> do
              when (targets == Just []) $
                stop "The provider branch changed while Hostenv was adding the project. Wait for that change to deploy, then add the project again."
              lift $ withDb cfg $ \conn ->
                void (execute conn "DELETE FROM provider_publication WHERE event_id = ?" (Only eventId))
              lift (releaseProposal cfg proposal)
              stop "The provider branch changed while Hostenv was preparing the plan. Hostenv will prepare the project update again from the new commit."
          | otherwise -> do
              handoffIfMoved base proposal
              void (gitRoot ["push", "--no-follow-tags", "--force-with-lease=" <> target <> ":" <> base, "--", "origin", proposal <> ":" <> target])
              Just <$> recordAndDeploy base proposal targets

    recordAndDeploy base commit targets = do
      lift $ withDb cfg $ \conn -> withTransaction conn $ do
        -- A webhook that arrives during the push is queued. The worker
        -- can recognise it once the confirmed transition is recorded.
        recordProviderPush conn repo target base commit
        void (execute conn "UPDATE provider_publication SET deploy_commit = ? WHERE event_id = ?" (commit, eventId))
      deploy commit targets

    deploy commit targets = do
      headCommit <- gitRoot ["rev-parse", "HEAD"]
      fastForward <- ancestor headCommit commit
      let saveFleetScope = withDb cfg $ \conn ->
            void (execute conn "UPDATE provider_publication SET targets = 'null'::jsonb WHERE event_id = ?" (Only eventId))
          runDeployment runner checkout = do
            result <- ExceptT (deployWebhook runner report saveFleetScope checkout.appWebhookConfig targets)
            let keyFailure :: DeployResult -> Bool
                keyFailure deployResult = not deployResult.deploySuccess
                  && isHostKeyFailure (deployResult.deployStdout <> deployResult.deployStderr)
            when (any keyFailure result.webhookDeploys) $ do
              keys <- withExceptT WebhookPlanError (ExceptT (projectHostKeysToApprove checkout result.webhookNodes))
              forM_ keys (throwE . WebhookWaitingForHostKeys)
            pure result
      lift (reportScope ("Provider revision " <> commit <> ". " <> deploymentScope targets))
      lift (TIO.hPutStrLn stderr ("Provider revision " <> commit <> " for " <> input <> "."))
      if fastForward
        then do
          void (gitRoot ["merge", "--ff-only", commit])
          runDeployment (runCommand cfg) cfg
        else do
          advanced <- ancestor commit headCommit
          unless advanced $
            stop "The checkout diverged from the published deployment revision. Resolve the branch before retrying."
          runner <- lift (worktreeDeploymentRunner cfg)
          withProviderWorktree cfg commit (runDeployment runner)
