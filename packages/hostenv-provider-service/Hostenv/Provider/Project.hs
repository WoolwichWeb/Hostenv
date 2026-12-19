{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.Project
  ( addProjectFlow
  , PinnedProject(..)
  , loadPinnedProjects
  , replacementFor
  , registerPinnedProject
  , ensureWebhook
  , setupProviderWebhook
  ) where

import Control.Exception (finally)
import Control.Applicative ((<|>))
import Control.Monad (forM_, unless, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT, throwE)
import qualified Data.Aeson as A
import qualified Data.Aeson.Key as K
import qualified Data.Aeson.KeyMap as KM
import Data.Int (Int64)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Database.PostgreSQL.Simple.Types (PGArray(..))
import Database.PostgreSQL.Simple (Connection, Only (..), (:.) (..), execute, query, withTransaction)

import qualified Hostenv.Provider.Operation as Core
import qualified Hostenv.Provider.Sources as Sources
import qualified Hostenv.Provider.RepositoryAccess as Access
import qualified Hostenv.Provider.Decision as D
import Hostenv.Provider.Command (commandErrorText, runCommand)
import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), appWorkDir)
import Hostenv.Provider.DB (ProjectRow(..), SessionInfo(..), User(..), enqueueProviderPush, withDb)
import Hostenv.Provider.Gitlab (GitlabHook(..), GitlabProject(..), ensureGitlabWebhook, fetchGitlabProject, fetchGitlabProjectByPath, userGitlabConnection)
import Hostenv.Provider.Publication (prepareRegistration, queueRegistration, releaseProposal)
import Hostenv.Provider.Repo (providerContext, withQueueChanges)
import Hostenv.Provider.Service (CommandOutput(..), CommandSpec(..), projectIdentityForPin)
import Hostenv.Provider.Util (randomToken, sanitizeName, splitNamespace)
import Hostenv.Provider.Webhook (loadPlan)
import Hostenv.Provider.WebhookHost (rememberWebhookAddress)


addProjectFlow :: AppConfig -> SessionInfo -> Int64 -> Maybe Text -> Maybe Text -> Maybe Text -> Maybe Text -> IO (Either Text Text)
addProjectFlow cfg sess repoId orgInput projectInput branchInput approval = withQueueChanges cfg $ withDb cfg $ \conn -> do
  let SessionInfo { sessionUser = User { userId = userIdVal } } = sess
  credential <- userGitlabConnection cfg conn userIdVal Nothing
  case credential of
    Left failure -> pure (Left failure)
    Right (host, token) -> do
      projectInfo <- fetchGitlabProject cfg host token repoId
      case projectInfo of
        Left msg -> pure (Left msg)
        Right repo -> do
          let (defaultOrg, defaultProject) = splitNamespace repo.glProjectPath
          let orgCandidate = fromMaybe defaultOrg orgInput
          let projCandidate = fromMaybe defaultProject projectInput
          let org = if T.strip orgCandidate == "" then sanitizeName defaultOrg else sanitizeName orgCandidate
          let proj = if T.strip projCandidate == "" then sanitizeName defaultProject else sanitizeName projCandidate
          if org == "" || proj == ""
            then pure (Left "Hostenv could not determine a valid organisation and project name. Enter both values and try again.")
            else if repo.glProjectId /= repoId || not (("https://" <> host <> "/") `T.isPrefixOf` repo.glProjectHttpUrl)
              then pure (Left "GitLab returned a clone URL outside the sign-in host. Check the GitLab host and try registering the project again.")
              else do
                let input = org <> "__" <> proj
                    branch = branchInput >>= nonempty . T.strip
                    planRegistration candidate = do
                      forM_ approval $ \version -> Access.approveNewProject cfg sess version input host repo
                      projects <- ExceptT (loadTackProjects candidate)
                      context <- lift (providerContext cfg)
                      update <- Access.registrationUpdate cfg sess input
                      let provider = Core.withSources (Access.prepareSources cfg) update context
                          registration = Core.Registration input host repo.glProjectHttpUrl repo.glProjectPath (branch <|> repo.glDefaultBranch) projects
                      result <- lift (Core.proposal provider (appWorkDir candidate) registration)
                      either throwE (pure . (.targets)) (Core.describe result)
                registerProject cfg conn userIdVal host token repo org proj input (Just planRegistration)
  where
    nonempty value | T.null value = Nothing
                   | otherwise = Just value

-- A pin can be listed even when its source cannot receive a GitLab webhook.
data PinnedProject = PinnedProject
  { pinName :: Text
  , pinGitlabRepository :: Maybe (Text, Text)
  }

loadTackProjects :: AppConfig -> IO (Either Text A.Object)
loadTackProjects cfg = runExceptT $ do
  Access.fetchSources cfg (appWorkDir cfg)
  output <- ExceptT $ fmap (either (Left . commandErrorText) (Right . outStdout)) $
    runCommand cfg (CommandSpec "nix" ["eval", "--json", "--no-update-lock-file", ".#lib.provider.tackProjects"] (appWorkDir cfg))
  either (throwE . ("Could not read the provider's Tack project group. " <>) . T.pack) pure $
    A.eitherDecodeStrict' (TE.encodeUtf8 output)

loadPinnedProjects :: AppConfig -> IO (Either Text [PinnedProject])
loadPinnedProjects cfg = runExceptT $ do
  pins <- Sources.readInventory (appWorkDir cfg)
  pure [PinnedProject pin.name (configured pin.repo) | pin <- pins, pin.project]
  where
    configured repo
      | Sources.host repo `elem` cfg.appGitlabHosts = Just (Sources.host repo, Sources.path repo)
      | otherwise = Nothing

-- Use the same identity shown on Projects, including a project whose
-- webhook is being set up before it has a read permission.
replacementFor :: AppConfig -> SessionInfo -> Text -> (Text, Text) -> IO (Maybe (Int64, Int64))
replacementFor cfg sess name (host,path) = do
  rows <- withDb cfg $ \conn -> query conn
    "SELECT repo_id FROM projects WHERE (flake_input,git_host,repo_path)=(?,?,?)" (name,host,path)
  case rows of
    [Only previous] -> do
      review <- runExceptT (Access.summary cfg sess (appWorkDir cfg))
      pure $ case review of
        Right current -> case [ident | e <- current.entries, e.use == Sources.Project name,
            Sources.host e.repo == host, Sources.path e.repo == path, Just ident <- [e.sourceId]] of
          [ident] | ident /= previous -> Just (previous,ident)
          _ -> Nothing
        Left _ -> Nothing
    _ -> pure Nothing

registerPinnedProject :: AppConfig -> SessionInfo -> Text -> (Text, Text) -> Maybe (Int64, Int64) -> IO (Either Text Text)
registerPinnedProject cfg sess name (host, path) replacement = withQueueChanges cfg $ runExceptT $ do
  pins <- ExceptT (loadPinnedProjects cfg)
  unless (any (\pin -> pin.pinName == name && pin.pinGitlabRepository == Just (host, path)) pins) $
    throwE "This Tack pin has changed. Open the projects page and review it again."
  plan <- lift (loadPlan cfg)
  (org, project) <- either throwE pure (projectIdentityForPin name plan)
  let user = sess.sessionUser.userId
  ExceptT $ withDb cfg $ \conn -> runExceptT $ do
    (_, token) <- ExceptT (userGitlabConnection cfg conn user (Just host))
    repo <- ExceptT (fetchGitlabProjectByPath cfg host token path)
    unless (repo.glProjectPath == path && ("https://" <> host <> "/") `T.isPrefixOf` repo.glProjectHttpUrl) $
      throwE "GitLab returned a different repository. Check the Tack pin and try again."
    expected <- lift (replacementFor cfg sess name (host,path))
    unless (expected == replacement) (throwE changed)
    case replacement of
      Nothing -> ExceptT (registerProject cfg conn user host token repo org project name Nothing)
      Just (previous,current) -> do
        address <- lift (("project-" <>) <$> randomToken 24)
        row <- ExceptT $ withTransaction conn $ runExceptT $ do
          registered <- lift $ query conn
            "SELECT repo_id FROM projects WHERE (flake_input,git_host,repo_path)=(?,?,?) FOR UPDATE" (name,host,path)
          unless (registered == [Only previous] && current == repo.glProjectId) (throwE changed)
          -- Incoming deliveries hold a shared lock on the project. Check
          -- for pending work after taking the exclusive lock above.
          rows <- lift $ query conn
            "UPDATE projects p SET repo_id=?,repo_url=?,webhook_address=?,updated_at=now() \
            \WHERE (git_host,repo_id,repo_path,flake_input)=(?,?,?,?) \
            \AND NOT EXISTS (SELECT FROM webhook_events WHERE project_id=p.id) \
            \AND NOT EXISTS (SELECT FROM provider_delivery_buffer WHERE project_id=p.id) \
            \AND NOT EXISTS (SELECT FROM projects WHERE (git_host,repo_id)=(?,?)) \
            \RETURNING id,org,project,git_host,repo_id,repo_url,repo_path,flake_input"
            (current,repo.glProjectHttpUrl,address,host,previous,path,name,host,current)
          case rows of
            [row] -> lift $ do
              _ <- execute conn "DELETE FROM webhooks WHERE project_id=?" (Only row.projectId)
              saveWebhookOwner conn user row.projectId host
              pure row
            _ -> throwE "Finish pending deployments for the previous project and check that the new project is not registered under another name."
        result <- lift (ensureWebhook cfg conn host token current row address)
        case result of
          Left reason -> throwE ("Hostenv saved the new registration and stopped accepting the previous webhook. Check Settings → Webhooks in the new GitLab project, then retry setup from Projects.\n" <> reason)
          Right () -> pure "Automatic updates are enabled for the new GitLab project. You can remove the previous webhook in GitLab."

  where changed = "The GitLab project or its permission has changed. Review repository access and set up updates again."

registerProject :: AppConfig -> Connection -> Int -> Text -> Text -> GitlabProject -> Text -> Text -> Text -> Maybe (AppConfig -> ExceptT Text IO D.Targets) -> IO (Either Text Text)
registerProject cfg conn userIdVal host token repo org proj flakeInput plan = runExceptT $ do
  existing <- lift (query conn
    "SELECT flake_input FROM projects WHERE git_host = ? AND repo_id = ?"
    (host, repo.glProjectId))
  forM_ existing $ \(Only oldInput) ->
    unless (oldInput == flakeInput) $
      throwE ("This repository is already registered as " <> oldInput <> ". Use that name to update its registration.")
  collisions <- lift (query conn
    "SELECT EXISTS (SELECT FROM projects WHERE ((org, project) = (?, ?) OR flake_input = ?) AND (git_host, repo_id) <> (?, ?))"
    (org, proj, flakeInput, host, repo.glProjectId))
  unless (collisions == [Only False]) $
    throwE "This project name is already registered to another repository. Choose another name."
  blocked <- case plan of
    Just _ -> lift $ do
      conflicts <- query conn "SELECT EXISTS (SELECT FROM provider_publication AS p JOIN webhook_events AS e ON p.event_id = e.id JOIN projects AS r ON e.project_id = r.id WHERE r.flake_input <> ? OR p.generation <> 0 OR p.deploy_commit IS NOT NULL)" (Only flakeInput)
      pure (conflicts == [Only True])
    _ -> pure False
  when blocked $
    throwE "A provider update is awaiting publication or deployment. Registration and read access have not changed. Check Repository access for missing permissions, then finish the update before adding this project."
  completeRegistration cfg conn userIdVal host token repo org proj flakeInput plan

saveWebhookOwner :: Connection -> Int -> Int -> Text -> IO ()
saveWebhookOwner conn userIdVal projectIdVal host = do
  _ <- execute conn "DELETE FROM gitlab_tokens WHERE project_id = ?" (Only projectIdVal)
  _ <- execute conn "INSERT INTO gitlab_tokens (user_id, project_id, git_host, token, scopes) VALUES (?, ?, ?, ?, ?)" (userIdVal, projectIdVal, host, ("" :: Text), ("api read_repository" :: Text))
  pure ()

completeRegistration :: AppConfig -> Connection -> Int -> Text -> Text -> GitlabProject -> Text -> Text -> Text -> Maybe (AppConfig -> ExceptT Text IO D.Targets) -> ExceptT Text IO Text
completeRegistration cfg conn userIdVal host token repo org proj flakeInput plan = do
  let url = repo.glProjectHttpUrl
  publication <- case plan of
    Nothing -> pure Nothing
    Just prepare -> do
      let repository = cfg.appRepository
      (base, proposal, targets) <- prepareRegistration cfg repository flakeInput prepare
      pure (Just (repository, base, proposal, targets))
  candidate <- lift (("project-" <>) <$> randomToken 24)
  (projectRow, address) <- ExceptT $ withTransaction conn $ do
    rows <- query conn
      "INSERT INTO projects (org, project, git_host, repo_id, repo_url, repo_path, flake_input, webhook_address) VALUES (?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT (git_host, repo_id) DO UPDATE SET org = EXCLUDED.org, project = EXCLUDED.project, repo_url = EXCLUDED.repo_url, repo_path = EXCLUDED.repo_path, flake_input = EXCLUDED.flake_input, webhook_address = COALESCE(projects.webhook_address, EXCLUDED.webhook_address), updated_at = now() RETURNING id, org, project, git_host, repo_id, repo_url, repo_path, flake_input, webhook_address"
      (org, proj, host, repo.glProjectId, url, repo.glProjectPath, flakeInput, candidate)
    case rows of
      [projectRow :. Only address] -> do
        let ProjectRow { projectId = projectIdVal } = projectRow
        saveWebhookOwner conn userIdVal projectIdVal host
        pure (Right (projectRow, address))
      _ -> pure (Left "Could not save the project registration. Check the service log and retry.")
  webhook <- lift (ensureWebhook cfg conn host token repo.glProjectId projectRow address)
  case webhook of
    Left reason -> do
      forM_ publication $ \(_, _, proposal, _) -> lift $ do
        pending <- query conn "SELECT EXISTS (SELECT FROM provider_publication WHERE proposed_commit = ?)" (Only proposal)
        when (pending == [Only False]) (releaseProposal cfg proposal)
      let deferred = maybe "" (const " This attempt did not queue a provider update.") publication
      throwE ("The project registration was saved, but GitLab webhook setup failed." <> deferred
        <> " Check Settings → Webhooks in the GitLab project and retry with the same Hostenv project name.\n" <> reason)
    Right () -> lift $ forM_ publication $ \(repository, base, proposal, targets) ->
      withTransaction conn (queueRegistration conn repository projectRow.projectId base proposal targets)
  let AppConfig { appWebhookHost = webhookHost } = cfg
  let queued = maybe "" (const " The provider update is queued for publication.") publication
  pure ("GitLab webhook configured at https://" <> webhookHost <> "/webhook/" <> address <> "." <> queued)

ensureWebhook :: AppConfig -> Connection -> Text -> Text -> Int64 -> ProjectRow -> Text -> IO (Either Text ())
ensureWebhook cfg conn host token repoId projectRow address = do
  let ProjectRow { projectId = projectIdVal } = projectRow
  candidate <- randomToken 24
  rows <- query conn
    "INSERT INTO webhooks (project_id, secret) VALUES (?, ?) ON CONFLICT (project_id) DO UPDATE SET secret = webhooks.secret RETURNING id, secret, webhook_id"
    (projectIdVal, candidate)
  let AppConfig { appWebhookHost = webhookHost } = cfg
  let url = "https://" <> webhookHost <> "/webhook/" <> address
  saveWebhook cfg conn host token repoId url True Nothing rows

setupProviderWebhook :: AppConfig -> SessionInfo -> ProviderRepository -> IO (Either Text ())
setupProviderWebhook cfg sess repo = withQueueChanges cfg $ withDb cfg $ \conn -> runExceptT $ do
  let host = repo.identityHost
  (_, token) <- ExceptT (userGitlabConnection cfg conn sess.sessionUser.userId (Just host))
  let path = repo.projectPath
      context = "Could not look up " <> path <> " on " <> host <> ". Check the provider repository URL and your GitLab access. "
  project <- ExceptT (fmap (either (Left . (context <>)) Right) (fetchGitlabProjectByPath cfg host token path))
  unless (project.glProjectPath == path && ("https://" <> host <> "/") `T.isPrefixOf` project.glProjectHttpUrl) $
    throwE "GitLab returned a different project. Check the provider repository URL before setting up its webhook."
  let repoId = project.glProjectId
      idText = T.pack (show repoId)
  candidate <- lift (randomToken 24)
  rows <- lift $ withTransaction conn $ do
    _ <- execute conn "UPDATE webhooks SET provider_url = NULL WHERE (provider_host, provider_url) = (?, ?) AND provider_repo_id <> ?"
      (host, repo.url, idText)
    query conn
      "INSERT INTO webhooks (provider_host, provider_repo_id, provider_url, secret) VALUES (?, ?, ?, ?) ON CONFLICT (provider_host, provider_repo_id) DO UPDATE SET provider_url = EXCLUDED.provider_url RETURNING id, secret, webhook_id"
      (host, idText, repo.url, candidate)
  let url = "https://" <> cfg.appWebhookHost <> "/webhook/provider"
  ExceptT (saveWebhook cfg conn host token repoId url False (Just sess.sessionUser.userId) rows)
  lift (withTransaction conn (enqueueProviderPush conn repo))

saveWebhook :: AppConfig -> Connection -> Text -> Text -> Int64 -> Text -> Bool -> Maybe Int -> [(Int, Text, Maybe Text)] -> IO (Either Text ())
saveWebhook cfg conn host token repoId url tagPushes owner rows = runExceptT $ do
  (rowId, secret, hookId) <- case rows of
    [row] -> pure row
    _ -> throwE "Could not save the webhook secret. Check the service log and try again."
  previous <- lift $ query conn
    "SELECT possible_webhook_urls || array_remove(ARRAY[webhook_url, update_target], NULL) FROM webhooks WHERE id = ?"
    (Only rowId)
  addresses <- case previous of
    [Only (PGArray saved)] -> pure saved
    _ -> throwE "Could not read the saved webhook addresses. Check the service log and try again."
  lift (rememberWebhookAddress conn rowId url)
  hook <- ExceptT (ensureGitlabWebhook cfg host token repoId hookId addresses url secret tagPushes)
  unless (hook.glHookUrl == url) $
    throwE "GitLab did not confirm the requested webhook address. Check the webhook under Settings → Webhooks in GitLab."
  lift $ do
    _ <- execute conn "UPDATE webhooks SET webhook_id = ?, webhook_url = ?, provider_webhook_user_id = ?, updated_at = now(), \
      \update_target = NULL, update_token_id = NULL, update_retry_at = NULL, update_error = NULL, possible_webhook_urls = '{}' WHERE id = ?"
      (T.pack (show hook.glHookId), hook.glHookUrl, owner, rowId)
    pure ()
