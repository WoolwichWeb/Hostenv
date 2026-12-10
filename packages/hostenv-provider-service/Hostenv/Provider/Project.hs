{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.Project
  ( addProjectFlow
  , PinnedProject(..)
  , loadPinnedProjects
  , registerPinnedProject
  , ensureWebhook
  ) where

import Control.Exception (finally, onException)
import Control.Monad (forM_, unless, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT, throwE)
import qualified Data.Aeson as A
import qualified Data.Aeson.Key as K
import qualified Data.Aeson.KeyMap as KM
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BL
import Data.Int (Int64)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Database.PostgreSQL.Simple (Connection, Only (..), (:.) (..), execute, query, withTransaction)
import System.FilePath ((</>))
import System.IO.Error (tryIOError)

import Hostenv.Provider.Command (commandErrorText, runCommand)
import Hostenv.Provider.Config (AppConfig(..), appWorkDir)
import Hostenv.Provider.DB (ProjectRow(..), SessionInfo(..), User(..), withDb)
import Hostenv.Provider.Gitlab (GitlabHook(..), GitlabProject(..), createGitlabWebhook, fetchGitlabProject, fetchGitlabProjectByPath, updateGitlabWebhook)
import Hostenv.Provider.Publication (prepareRegistration, queueRegistration, releaseProposal)
import Hostenv.Provider.Repo (projectGitCredentials, withCheckoutLock, writeCredentials, writeGitCredentials)
import Hostenv.Provider.Service (CommandOutput(..), CommandSpec(..), projectEnvironmentPlacements, projectIdentityForPin, renderProjectPin)
import Hostenv.Provider.Util (randomToken, sanitizeName, splitNamespace)
import Hostenv.Provider.Webhook (loadPlan)


addProjectFlow :: AppConfig -> SessionInfo -> Int64 -> Maybe Text -> Maybe Text -> IO (Either Text Text)
addProjectFlow cfg sess repoId orgInput projectInput = withCheckoutLock cfg $ withDb cfg $ \conn -> do
  let SessionInfo { sessionUser = User { userId = userIdVal } } = sess
  tokenRows <- query conn "SELECT git_host, token FROM gitlab_tokens WHERE user_id = ? AND project_id IS NULL ORDER BY created_at DESC LIMIT 1" (Only userIdVal)
  case tokenRows of
    [] -> pure (Left "No GitLab access token is available. Sign out, then sign in again.")
    ((host, token):_) -> do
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
            else if not (("https://" <> host <> "/") `T.isPrefixOf` repo.glProjectHttpUrl)
              then pure (Left "GitLab returned a clone URL outside the sign-in host. Check the GitLab host and try registering the project again.")
              else do
                let input = org <> "__" <> proj
                    planRegistration candidate = do
                      ExceptT (ensureProjectPin candidate input host repo)
                      planResult <- lift (runCommand candidate (CommandSpec "nix" ["run", ".#hostenv-provider", "--", "plan"] (appWorkDir candidate)))
                      case planResult of
                        Left err -> throwE ("Could not plan the project registration. Check the project flake and dependency access before retrying.\n" <> commandErrorText err)
                        Right _ -> pure ()
                      planRaw <- lift (loadPlan candidate)
                      placements <- either throwE pure (projectEnvironmentPlacements org proj planRaw)
                      when (null placements) $
                        throwE "The project is missing from generated/plan.json. Check that it defines at least one enabled environment."
                registerProject cfg conn userIdVal host token repo org proj input (Just planRegistration)

-- A pin can be listed even when its source cannot receive a GitLab webhook.
data PinnedProject = PinnedProject
  { pinName :: Text
  , pinGitlabRepository :: Maybe (Text, Text)
  }

loadTackProjects :: AppConfig -> IO (Either Text A.Object)
loadTackProjects cfg = runExceptT $ do
  output <- ExceptT $ fmap (either (Left . commandErrorText) (Right . outStdout)) $
    runCommand cfg (CommandSpec "nix" ["eval", "--json", "--no-update-lock-file", ".#lib.provider.tackProjects"] (appWorkDir cfg))
  either (throwE . ("Could not read the provider's Tack project group. " <>) . T.pack) pure $
    A.eitherDecodeStrict' (TE.encodeUtf8 output)

loadPinnedProjects :: AppConfig -> IO (Either Text [PinnedProject])
loadPinnedProjects cfg = fmap (map toProject . KM.toList) <$> loadTackProjects cfg
  where
    toProject (name, A.Object pin) = PinnedProject (K.toText name) (gitlabRepository cfg pin)
    toProject (name, _) = PinnedProject (K.toText name) Nothing

gitlabRepository :: AppConfig -> A.Object -> Maybe (Text, Text)
gitlabRepository cfg pin = do
  (host, path) <- case KM.lookup "source" pin of
    Just (A.Object source) | KM.lookup "type" source == Just (A.String "gitlab") -> do
      owner <- textField "owner" source
      repo <- textField "repo" source
      pure (fromMaybe "gitlab.com" (textField "host" source), owner <> "/" <> repo)
    _ -> do
      url <- textField "url" pin
      address <- T.stripPrefix "git+https://" url
      let (host, suffix) = T.breakOn "/" address
          path = T.dropWhileEnd (== '/') (T.takeWhile (\c -> c /= '?' && c /= '#') (T.drop 1 suffix))
      pure (host, fromMaybe path (T.stripSuffix ".git" path))
  if host `elem` cfg.appGitlabHosts && length (T.splitOn "/" path) >= 2 && all (not . T.null) (T.splitOn "/" path)
    then Just (host, path)
    else Nothing
  where
    textField key obj = case KM.lookup key obj of
      Just (A.String value) -> Just value
      _ -> Nothing

registerPinnedProject :: AppConfig -> SessionInfo -> Text -> (Text, Text) -> IO (Either Text Text)
registerPinnedProject cfg sess name (host, path) = withCheckoutLock cfg $ runExceptT $ do
  pins <- ExceptT (loadPinnedProjects cfg)
  unless (any (\pin -> pin.pinName == name && pin.pinGitlabRepository == Just (host, path)) pins) $
    throwE "This Tack pin has changed. Open the projects page and review it again."
  plan <- lift (loadPlan cfg)
  (org, project) <- either throwE pure (projectIdentityForPin name plan)
  let user = sess.sessionUser.userId
  ExceptT $ withDb cfg $ \conn -> runExceptT $ do
    tokens <- lift (query conn "SELECT token FROM gitlab_tokens WHERE user_id = ? AND git_host = ? AND project_id IS NULL ORDER BY created_at DESC LIMIT 1" (user, host))
    token <- case tokens of
      [Only value] -> pure value
      _ -> throwE ("Sign in with " <> host <> " to set up automatic updates for this project.")
    repo <- ExceptT (fetchGitlabProjectByPath cfg host token path)
    unless (repo.glProjectPath == path && ("https://" <> host <> "/") `T.isPrefixOf` repo.glProjectHttpUrl) $
      throwE "GitLab returned a different repository. Check the Tack pin and try again."
    ExceptT (registerProject cfg conn user host token repo org project name Nothing)

registerProject :: AppConfig -> Connection -> Int -> Text -> Text -> GitlabProject -> Text -> Text -> Text -> Maybe (AppConfig -> ExceptT Text IO ()) -> IO (Either Text Text)
registerProject cfg conn userIdVal host token repo org proj flakeInput plan = flip finally (writeGitCredentials cfg) $ runExceptT $ do
  existing <- lift (query conn
    "SELECT id, flake_input FROM projects WHERE git_host = ? AND repo_id = ?"
    (host, repo.glProjectId))
  forM_ existing $ \(_, oldInput) ->
    unless (oldInput == flakeInput) $
      throwE ("This repository is already registered as " <> oldInput <> ". Use that name to update its registration.")
  collisions <- lift (query conn
    "SELECT EXISTS (SELECT FROM projects WHERE ((org, project) = (?, ?) OR flake_input = ?) AND (git_host, repo_id) <> (?, ?))"
    (org, proj, flakeInput, host, repo.glProjectId))
  unless (collisions == [Only False]) $
    throwE "This project name is already registered to another repository. Choose another name."
  blocked <- case (cfg.appRepository, plan) of
    (Just _, Just _) -> lift $ do
      conflicts <- query conn "SELECT EXISTS (SELECT FROM provider_publication AS p JOIN webhook_events AS e ON p.event_id = e.id JOIN projects AS r ON e.project_id = r.id WHERE r.flake_input <> ? OR p.targets <> '[]'::jsonb OR p.deploy_commit IS NOT NULL)" (Only flakeInput)
      pure (conflicts == [Only True])
    _ -> pure False
  case (blocked, existing) of
    (True, [(projectIdVal, _)]) -> do
      lift (withTransaction conn (saveProjectToken conn userIdVal projectIdVal host token))
      pure "The GitLab credential was renewed. The pending provider update or deployment can continue."
    (True, _) ->
      throwE "Another provider update is awaiting publication or deployment. Finish it before adding this project."
    (False, _) ->
      completeRegistration cfg conn userIdVal host token repo org proj flakeInput plan

saveProjectToken :: Connection -> Int -> Int -> Text -> Text -> IO ()
saveProjectToken conn userIdVal projectIdVal host token = do
  _ <- execute conn "DELETE FROM gitlab_tokens WHERE project_id = ?" (Only projectIdVal)
  _ <- execute conn "INSERT INTO gitlab_tokens (user_id, project_id, git_host, token, scopes) VALUES (?, ?, ?, ?, ?)" (userIdVal, projectIdVal, host, token, ("api read_repository" :: Text))
  pure ()

completeRegistration :: AppConfig -> Connection -> Int -> Text -> Text -> GitlabProject -> Text -> Text -> Text -> Maybe (AppConfig -> ExceptT Text IO ()) -> ExceptT Text IO Text
completeRegistration cfg conn userIdVal host token repo org proj flakeInput plan = do
  let url = repo.glProjectHttpUrl
  entries <- lift (projectGitCredentials conn)
  lift (writeCredentials cfg ((url, token) : filter ((/= url) . fst) entries))
  publication <- case (cfg.appRepository, plan) of
    (_, Nothing) -> pure Nothing
    (Nothing, Just prepare) -> prepare cfg >> pure Nothing
    (Just repository, Just prepare) -> do
      (base, proposal) <- prepareRegistration cfg repository flakeInput prepare
      pure (Just (repository, base, proposal))
  candidate <- lift (("project-" <>) <$> randomToken 24)
  (projectRow, address) <- ExceptT $ withTransaction conn $ do
    rows <- query conn
      "INSERT INTO projects (org, project, git_host, repo_id, repo_url, repo_path, flake_input, webhook_address) VALUES (?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT (git_host, repo_id) DO UPDATE SET org = EXCLUDED.org, project = EXCLUDED.project, repo_url = EXCLUDED.repo_url, repo_path = EXCLUDED.repo_path, flake_input = EXCLUDED.flake_input, webhook_address = COALESCE(projects.webhook_address, EXCLUDED.webhook_address), updated_at = now() RETURNING id, org, project, git_host, repo_id, repo_url, repo_path, flake_input, webhook_address"
      (org, proj, host, repo.glProjectId, url, repo.glProjectPath, flakeInput, candidate)
    case rows of
      [projectRow :. Only address] -> do
        let ProjectRow { projectId = projectIdVal } = projectRow
        saveProjectToken conn userIdVal projectIdVal host token
        pure (Right (projectRow, address))
      _ -> pure (Left "Could not save the project registration. Check the service log and retry.")
  webhook <- lift (ensureWebhook cfg conn host token repo.glProjectId projectRow address)
  case webhook of
    Left reason -> do
      forM_ publication $ \(_, _, proposal) -> lift $ do
        pending <- query conn "SELECT EXISTS (SELECT FROM provider_publication WHERE proposed_commit = ?)" (Only proposal)
        when (pending == [Only False]) (releaseProposal cfg proposal)
      let deferred = maybe "" (const " This attempt did not queue a provider update.") publication
      throwE ("The project registration was saved, but GitLab webhook setup failed." <> deferred
        <> " Check Settings → Webhooks in the GitLab project and retry with the same Hostenv project name.\n" <> reason)
    Right () -> lift $ forM_ publication $ \(repository, base, proposal) ->
      withTransaction conn (queueRegistration conn repository projectRow.projectId base proposal)
  let AppConfig { appWebhookHost = webhookHost } = cfg
  let queued = maybe "" (const " The provider update is queued for publication.") publication
  pure ("GitLab webhook configured at https://" <> webhookHost <> "/webhook/" <> address <> "." <> queued)

ensureWebhook :: AppConfig -> Connection -> Text -> Text -> Int64 -> ProjectRow -> Text -> IO (Either Text ())
ensureWebhook cfg conn host token repoId projectRow address = do
  let ProjectRow { projectId = projectIdVal } = projectRow
  candidate <- randomToken 24
  [(secret, hookId)] <- query conn
    "INSERT INTO webhooks (project_id, secret) VALUES (?, ?) ON CONFLICT (project_id) DO UPDATE SET secret = webhooks.secret RETURNING secret, webhook_id"
    (projectIdVal, candidate)
  let AppConfig { appWebhookHost = webhookHost } = cfg
  let url = "https://" <> webhookHost <> "/webhook/" <> address
  hookResult <- case hookId of
    Just hid -> do
      updated <- updateGitlabWebhook cfg host token repoId hid url secret
      case updated of
        Left _ -> createGitlabWebhook cfg host token repoId url secret
        Right hook -> pure (Right hook)
    Nothing -> createGitlabWebhook cfg host token repoId url secret
  case hookResult of
    Left msg -> pure (Left msg)
    Right hook -> do
      _ <- execute conn "UPDATE webhooks SET webhook_id = ?, webhook_url = ?, updated_at = now() WHERE project_id = ?" (hook.glHookId, hook.glHookUrl, projectIdVal)
      pure (Right ())

ensureProjectPin :: AppConfig -> Text -> Text -> GitlabProject -> IO (Either Text ())
ensureProjectPin cfg name host repo = do
  result <- tryIOError (runExceptT ensure)
  pure (either (Left . ("Could not update the provider's Tack files. " <>) . T.pack . show) id result)
  where
    workDir = appWorkDir cfg
    manifest = workDir </> ".tack/pins.toml"
    lock = workDir </> ".tack/pins.lock.json"
    key = K.fromText name
    url = "git+" <> repo.glProjectHttpUrl
    repoPath = T.dropWhileEnd (== '/') . fromMaybeGitSuffix . T.takeWhile (/= '?')
    fromMaybeGitSuffix path = fromMaybe path (T.stripSuffix ".git" path)
    sameRepository project = case KM.lookup "source" project of
      Just (A.Object source) | KM.lookup "type" source == Just (A.String "gitlab") ->
        fromMaybe (A.String "gitlab.com") (KM.lookup "host" source) == A.String host
          && case (KM.lookup "owner" source, KM.lookup "repo" source) of
            (Just (A.String owner), Just (A.String repository)) -> owner <> "/" <> repository == repo.glProjectPath
            _ -> False
      _ -> case KM.lookup "url" project of
        Just (A.String existing) -> repoPath existing == repoPath url
        _ -> False

    run tool args = ExceptT $ fmap (either (Left . commandErrorText) (Right . outStdout)) $
      runCommand cfg (CommandSpec tool args workDir)

    decode location = either (throwE . (("Could not read " <> location <> ". ") <>) . T.pack) pure . A.eitherDecode

    ensure = do
      projects <- ExceptT (loadTackProjects cfg)
      newPin <- case KM.lookup key projects of
        Just (A.Object project)
          | sameRepository project -> pure False
          | otherwise -> throwE ("Tack already uses " <> name <> " for another repository. Choose another project name or review .tack/pins.toml.")
        Just _ -> throwE ("Could not read the Tack project pin " <> name <> ". Review .tack/pins.toml.")
        Nothing -> pure True
      lockBefore <- lift (BS.readFile lock)
      old <- decode ".tack/pins.lock.json" (BL.fromStrict lockBefore)
      unless (not newPin && locked old) $ do
        manifestBefore <- lift (BS.readFile manifest)
        let declarations = if newPin then manifestBefore <> TE.encodeUtf8 (renderProjectPin name url) else manifestBefore
        let restore = BS.writeFile manifest manifestBefore >> BS.writeFile lock lockBefore
        prepared <- lift $ flip onException restore $ runExceptT $ do
          lift (BS.writeFile manifest declarations)
          diagnostics <- run "tack" ["update", "--", name]
          new <- lift (BL.readFile lock) >>= decode ".tack/pins.lock.json"
          unless (locked new) $
            throwE ("Tack did not lock " <> name <> ". Check access to the repository and retry.\n" <> diagnostics)
          currentDeclarations <- lift (BS.readFile manifest)
          unless (unrelated old == unrelated new && currentDeclarations == declarations) $
            throwE "Tack changed another pin or edited its declarations. Review .tack/pins.toml before registering the project."
          _ <- run "git" ["add", "--", ".tack/pins.toml", ".tack/pins.lock.json"]
          pure ()
        case prepared of
          Right () -> pure ()
          Left reason -> lift restore >> throwE reason

    locked pins = case KM.lookup key pins of
      Just (A.Object pin) | Just (A.String _) <- KM.lookup "rev" pin -> True
      _ -> False

    unrelated pins =
      let other = KM.delete key pins
      in maybe other (\declared -> KM.insert "$declared" (omitDeclared declared) other) (KM.lookup "$declared" other)
    omitDeclared (A.Object pins) = A.Object (KM.delete key pins)
    omitDeclared value = value
