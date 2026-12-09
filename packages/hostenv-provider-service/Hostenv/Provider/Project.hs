{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.Project
  ( addProjectFlow
  , PinnedProject(..)
  , loadPinnedProjects
  , registerPinnedProject
  , ensureWebhook
  , writeGitCredentials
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
import Database.PostgreSQL.Simple (Connection, Only (..), (:.) (..), execute, query, query_, withTransaction)
import System.FilePath ((</>))
import System.IO.Error (tryIOError)

import Hostenv.Provider.Command (commandErrorText, runCommand)
import Hostenv.Provider.Config (AppConfig(..), appWorkDir)
import Hostenv.Provider.DB (ProjectRow(..), SessionInfo(..), User(..), withDb)
import Hostenv.Provider.Gitlab (GitlabHook(..), GitlabProject(..), createGitlabWebhook, fetchGitlabProject, fetchGitlabProjectByPath, updateGitlabWebhook)
import Hostenv.Provider.Repo (checkGitCredentialsPath, withCheckoutLock, writePrivateFile)
import Hostenv.Provider.Service (CommandOutput(..), CommandSpec(..), projectEnvironmentPlacements, projectIdentityForPin, renderGitAuthConfig, renderGitCredentials, renderProjectPin)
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
              else registerProject cfg conn userIdVal host token repo org proj (org <> "__" <> proj) $ do
                ExceptT (ensureProjectPin cfg (org <> "__" <> proj) host repo)
                planResult <- lift (runCommand cfg (CommandSpec "nix" ["run", ".#hostenv-provider", "--", "plan"] (appWorkDir cfg)))
                case planResult of
                  Left err -> throwE ("The project pin is available. Check the generated plan and lock before retrying registration.\n" <> commandErrorText err)
                  Right _ -> pure ()
                planRaw <- lift (loadPlan cfg)
                placements <- either throwE pure (projectEnvironmentPlacements org proj planRaw)
                when (null placements) $
                  throwE "The project is missing from generated/plan.json. Check that it defines at least one enabled environment."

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
    ExceptT (registerProject cfg conn user host token repo org project name (pure ()))

registerProject :: AppConfig -> Connection -> Int -> Text -> Text -> GitlabProject -> Text -> Text -> Text -> ExceptT Text IO () -> IO (Either Text Text)
registerProject cfg conn userIdVal host token repo org proj flakeInput prepare = flip finally (writeGitCredentials cfg) $ runExceptT $ do
  let url = repo.glProjectHttpUrl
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
  entries <- lift (projectGitCredentials conn)
  lift (writeCredentials cfg ((url, token) : filter ((/= url) . fst) entries))
  prepare
  candidate <- lift (("project-" <>) <$> randomToken 24)
  (projectRow, address) <- ExceptT $ withTransaction conn $ do
    rows <- query conn
      "INSERT INTO projects (org, project, git_host, repo_id, repo_url, repo_path, flake_input, webhook_address) VALUES (?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT (git_host, repo_id) DO UPDATE SET org = EXCLUDED.org, project = EXCLUDED.project, repo_url = EXCLUDED.repo_url, repo_path = EXCLUDED.repo_path, flake_input = EXCLUDED.flake_input, webhook_address = COALESCE(projects.webhook_address, EXCLUDED.webhook_address), updated_at = now() RETURNING id, org, project, git_host, repo_id, repo_url, repo_path, flake_input, webhook_address"
      (org, proj, host, repo.glProjectId, url, repo.glProjectPath, flakeInput, candidate)
    case rows of
      [projectRow :. Only address] -> do
        let ProjectRow { projectId = projectIdVal } = projectRow
        _ <- execute conn "DELETE FROM gitlab_tokens WHERE project_id = ?" (Only projectIdVal)
        _ <- execute conn "INSERT INTO gitlab_tokens (user_id, project_id, git_host, token, scopes) VALUES (?, ?, ?, ?, ?)" (userIdVal, projectIdVal, host, token, ("api read_repository" :: Text))
        pure (Right (projectRow, address))
      _ -> pure (Left "Could not save the project registration. Check the service log and retry.")
  ExceptT (ensureWebhook cfg conn host token repo.glProjectId projectRow address)
  let AppConfig { appWebhookHost = webhookHost } = cfg
  pure ("GitLab webhook configured at https://" <> webhookHost <> "/webhook/" <> address)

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

projectGitCredentials :: Connection -> IO [(Text, Text)]
projectGitCredentials conn =
  query_ conn "SELECT projects.repo_url, gitlab_tokens.token FROM gitlab_tokens JOIN projects ON gitlab_tokens.project_id = projects.id WHERE gitlab_tokens.project_id IS NOT NULL ORDER BY projects.repo_url"

writeGitCredentials :: AppConfig -> IO ()
writeGitCredentials cfg =
  case cfg.appDbConnString of
    Nothing -> pure ()
    Just _ -> withDb cfg projectGitCredentials >>= writeCredentials cfg

writeCredentials :: AppConfig -> [(Text, Text)] -> IO ()
writeCredentials cfg entries = do
  checkGitCredentialsPath cfg
  writePrivateFile cfg.appGitCredentialsPath (renderGitCredentials entries)
  writePrivateFile (cfg.appGitCredentialsPath <> ".config") (renderGitAuthConfig entries)
