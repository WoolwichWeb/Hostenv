{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.Publication
  ( runPublication
  , prepareRegistration
  , queueRegistration
  , publicationStatus
  , repositoryStatus
  , releaseProposal
  ) where

import Control.Exception (finally)
import Control.Monad (unless, void, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT, throwE, withExceptT)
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
import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), RepositoryIdentity(..), appWorkDir)
import Hostenv.Provider.DB (withDb)
import Hostenv.Provider.Service
  ( CommandError(..), CommandOutput(..), DeployResult
  , WebhookConfig(..), WebhookError(..), WebhookResult
  , deployWebhook, planWebhook
  )

type Publication = ExceptT WebhookError IO
type Targets = [(Text, Maybe Text)]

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
      stop "Planning left unstaged files. Review the provider planning command before retrying publication."
    unless (T.null dirty) $
      void (gitCandidate ["-c", "user.name=Hostenv", "-c", "user.email=hostenv@localhost", "commit", "-m", message])
    proposal <- gitCandidate ["rev-parse", "HEAD"]
    void (gitRoot ["update-ref", proposalRef proposal, proposal])
    pure (base, proposal, result)

savePublication :: Connection -> ProviderRepository -> Int64 -> Int64 -> Text -> Text -> Targets -> IO ()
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

-- Queue publication after webhook setup. Keep any project pushes already
-- queued so they can deploy once the registration is published.
queueRegistration :: Connection -> ProviderRepository -> Int -> Text -> Text -> IO ()
queueRegistration conn repo projectId base proposal = do
  _ <- execute conn "DELETE FROM provider_publication USING webhook_events WHERE provider_publication.event_id = webhook_events.id AND webhook_events.project_id = ? AND provider_publication.targets = '[]'::jsonb AND provider_publication.deploy_commit IS NULL" (Only projectId)
  [Only eventId] <- query conn
    "INSERT INTO webhook_events (project_id, generation) VALUES (?, 0) ON CONFLICT (project_id) DO UPDATE SET available_at = LEAST(webhook_events.available_at, now()) RETURNING id"
    (Only projectId)
  savePublication conn repo eventId 0 base proposal []

publicationStatus :: AppConfig -> IO (Maybe Text)
publicationStatus cfg = withDb cfg $ \conn -> do
  rows <- query conn "SELECT proposed_commit, deploy_commit FROM provider_publication" ()
  pure $ case rows of
    [(_, Just commit)] ->
      Just ("Deploying provider revision " <> commit <> ".")
    [(proposal, Nothing)] ->
      Just ("Provider revision " <> proposal <> " is waiting to be published.")
    _ -> Nothing

repositoryStatus :: AppConfig -> IO (Maybe (FilePath, Text, Text))
repositoryStatus cfg = case cfg.appRepository of
  Nothing -> pure Nothing
  Just repo -> do
    revision <- runExceptT (git cfg cfg.appDataDir ["rev-parse", "HEAD"])
    pure (either (const Nothing) (\commit -> Just (cfg.appDataDir, repo.branch, commit)) revision)

-- Returning Nothing retires an unpublished proposal and leaves the newer delivery queued.
runPublication :: AppConfig -> ProviderRepository -> Int64 -> Int64 -> Text -> (DeployResult -> IO ()) -> IO (Either WebhookError (Maybe WebhookResult))
runPublication cfg repo eventId generation input report = runExceptT $ do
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
      targets <- either (stop . ("Could not read saved deployment targets. " <>) . T.pack) pure $
        A.eitherDecodeStrict' (TE.encodeUtf8 rawTargets)
      case deployment of
        Just commit -> Just <$> deploy commit targets
        Nothing -> publish hasNewerDelivery (base, proposal, targets)
    _ -> stop "The database contains conflicting publication records. Inspect provider_publication before resuming deployments."
  where
    root = cfg.appDataDir
    gitRoot = git cfg root
    target = branchRef repo.branch

    ancestor older newer = do
      result <- lift (gitResult cfg root ["merge-base", "--is-ancestor", older, newer])
      case result of
        Right _ -> pure True
        Left err | err.errExit == ExitFailure 1 -> pure False
        Left err -> throwE (WebhookCommandError err)

    prepare :: Publication (Text, Text, Targets)
    prepare = do
      (base, proposal, targets) <- prepareUpdate cfg repo ("Update provider project " <> input <> ".") $ \candidate ->
        ExceptT (planWebhook (runCommand cfg) candidate.appWebhookConfig cfg.appServiceProfile input)
      lift $ withDb cfg $ \conn -> withTransaction conn $
        savePublication conn repo eventId generation base proposal targets
      pure (base, proposal, targets)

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
              when (null targets) $
                stop "The provider branch advanced during project registration. Add the same project again to prepare its registration against the new revision."
              lift $ withDb cfg $ \conn ->
                void (execute conn "DELETE FROM provider_publication WHERE event_id = ?" (Only eventId))
              lift (releaseProposal cfg proposal)
              stop "The provider branch advanced while the plan was being prepared. The worker will plan again from the new revision."
          | otherwise -> do
              void (gitRoot ["push", "--no-follow-tags", "--force-with-lease=" <> target <> ":" <> base, "--", "origin", proposal <> ":" <> target])
              Just <$> recordAndDeploy base proposal targets

    recordAndDeploy base commit targets = do
      lift $ withDb cfg $ \conn -> withTransaction conn $ do
        -- A webhook that arrives during the push is queued. The worker
        -- can recognise it once the confirmed transition is recorded.
        when (base /= commit) $
          void (execute conn "INSERT INTO provider_published_push (repository_host, repository_id, ref, before_commit, after_commit) VALUES (?, ?, ?, ?, ?) ON CONFLICT DO NOTHING"
            (repo.identity.identityHost, repo.identity.identityId, target, base, commit))
        void (execute conn "UPDATE provider_publication SET deploy_commit = ? WHERE event_id = ?" (commit, eventId))
      deploy commit targets

    deploy commit targets = do
      headCommit <- gitRoot ["rev-parse", "HEAD"]
      fastForward <- ancestor headCommit commit
      let runDeployment candidate = ExceptT (deployWebhook (runCommand candidate) report candidate.appWebhookConfig targets)
      lift (TIO.hPutStrLn stderr ("Provider revision " <> commit <> " for " <> input <> "."))
      if fastForward
        then do
          void (gitRoot ["merge", "--ff-only", commit])
          runDeployment cfg
        else do
          advanced <- ancestor commit headCommit
          unless advanced $
            stop "The checkout diverged from the published deployment revision. Resolve the branch before retrying."
          withProviderWorktree cfg commit runDeployment
