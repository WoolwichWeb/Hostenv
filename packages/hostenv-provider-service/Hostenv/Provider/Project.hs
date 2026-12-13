{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.Project
  ( addProjectFlow
  , PinnedProject(..)
  , loadPinnedProjects
  , registerPinnedProject
  , ensureWebhook
  , setupProviderWebhook
  ) where

import Control.Exception (finally, onException)
import Control.Applicative ((<|>))
import Control.Monad (forM_, unless, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT, throwE)
import qualified Data.Aeson as A
import qualified Data.Aeson.Key as K
import qualified Data.Aeson.KeyMap as KM
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BL
import Data.Int (Int64)
import Data.Maybe (fromMaybe, isJust, listToMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Database.PostgreSQL.Simple.Types (PGArray(..))
import Database.PostgreSQL.Simple (Connection, Only (..), (:.) (..), execute, query, withTransaction)
import System.FilePath ((</>))
import System.IO.Error (tryIOError)

import Hostenv.Provider.Command (commandErrorText, runCommand)
import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), appWorkDir)
import Hostenv.Provider.DB (ProjectRow(..), SessionInfo(..), User(..), enqueueProviderPush, withDb)
import Hostenv.Provider.Gitlab (GitlabHook(..), GitlabProject(..), ensureGitlabWebhook, fetchGitlabProject, fetchGitlabProjectByPath, userGitlabConnection)
import Hostenv.Provider.Publication (prepareRegistration, queueRegistration, releaseProposal)
import Hostenv.Provider.Repo (projectGitCredentials, withQueueChanges, writeCredentials, writeGitCredentials)
import Hostenv.Provider.Service (CommandOutput(..), CommandSpec(..), projectEnvironmentPlacements, projectIdentityForPin, renderProjectPin)
import Hostenv.Provider.Util (randomToken, sanitizeName, splitNamespace)
import Hostenv.Provider.Webhook (loadPlan)
import Hostenv.Provider.WebhookHost (rememberWebhookAddress)


addProjectFlow :: AppConfig -> SessionInfo -> Int64 -> Maybe Text -> Maybe Text -> Maybe Text -> IO (Either Text Text)
addProjectFlow cfg sess repoId orgInput projectInput branchInput = withQueueChanges cfg $ withDb cfg $ \conn -> do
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
            else if not (("https://" <> host <> "/") `T.isPrefixOf` repo.glProjectHttpUrl)
              then pure (Left "GitLab returned a clone URL outside the sign-in host. Check the GitLab host and try registering the project again.")
              else do
                let input = org <> "__" <> proj
                    branch = branchInput >>= nonempty . T.strip
                    planRegistration candidate = do
                      ExceptT (ensureProjectPin candidate input host repo branch)
                      planResult <- lift (runCommand candidate (CommandSpec "nix" ["run", ".#hostenv-provider", "--", "plan"] (appWorkDir candidate)))
                      case planResult of
                        Left err -> throwE ("Could not plan the project registration. Check the project flake and dependency access before retrying.\n" <> commandErrorText err)
                        Right _ -> pure ()
                      planRaw <- lift (loadPlan candidate)
                      placements <- either throwE pure (projectEnvironmentPlacements org proj planRaw)
                      when (null placements) $
                        throwE "The project is missing from generated/plan.json. Check that it defines at least one enabled environment."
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
registerPinnedProject cfg sess name (host, path) = withQueueChanges cfg $ runExceptT $ do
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
  blocked <- case plan of
    Just _ -> lift $ do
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
  entries <- lift (projectGitCredentials cfg conn)
  lift (writeCredentials cfg ((url, token) : filter ((/= url) . fst) entries))
  publication <- case plan of
    Nothing -> pure Nothing
    Just prepare -> do
      let repository = cfg.appRepository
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

ensureProjectPin :: AppConfig -> Text -> Text -> GitlabProject -> Maybe Text -> IO (Either Text ())
ensureProjectPin cfg name host repo branch = do
  result <- tryIOError (runExceptT ensure)
  pure (either (Left . ("Could not update the provider's Tack files. " <>) . T.pack . show) id result)
  where
    workDir = appWorkDir cfg
    manifest = workDir </> ".tack/pins.toml"
    lock = workDir </> ".tack/pins.lock.json"
    key = K.fromText name
    url = "git+" <> repo.glProjectHttpUrl
    pinParameter field project = do
      A.String existing <- KM.lookup "url" project
      let query = T.takeWhile (/= '#') (T.drop 1 (snd (T.breakOn "?" existing)))
      listToMaybe [value | part <- T.splitOn "&" query, Just value <- [T.stripPrefix (field <> "=") part]]
    branchRef name = "refs/heads/" <> name
    qualifyPinRef ref
      | "refs/" `T.isPrefixOf` ref = ref
      | otherwise = branchRef ref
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
      selected <- maybe (throwE "Enter the branch containing the project's .hostenv directory. GitLab did not supply a default branch.")
        pure (branch <|> repo.glDefaultBranch)
      projects <- ExceptT (loadTackProjects cfg)
      newPin <- case KM.lookup key projects of
        Just (A.Object project)
          | sameRepository project -> do
              when (isJust (pinParameter "rev" project)) $
                throwE ("The Tack pin " <> name <> " fixes a commit with rev=. In .tack/pins.toml, remove rev= and set ref=" <>
                  branchRef selected <> ". Run tack update and regenerate the provider plan, then add the project again.")
              existingRef <- maybe
                (throwE ("The Tack pin " <> name <> " follows the repository default branch, which can change. Set ref=" <>
                  branchRef selected <> " in its URL in .tack/pins.toml. Run tack update and regenerate the provider plan, then add the project again."))
                pure (pinParameter "ref" project >>= nonempty)
              when (qualifyPinRef existingRef /= branchRef selected) $
                throwE "This project is already set up with a different configuration branch. Change its branch in .tack/pins.toml, regenerate the provider plan and add the project again with that branch."
              pure False
          | otherwise -> throwE ("Tack already uses " <> name <> " for another repository. Choose another project name or review .tack/pins.toml.")
        Just _ -> throwE ("Could not read the Tack project pin " <> name <> ". Review .tack/pins.toml.")
        Nothing -> pure True
      explicitUrl <- if newPin
        then do
          _ <- run "git" ["check-ref-format", branchRef selected]
          -- Tack reads ref values literally and uses these two characters as URL separators.
          when (T.any (`elem` ("&#" :: String)) selected) $
            throwE "Choose a branch whose name contains neither & nor #. Tack uses the branch name in the project URL."
          pure (url <> "?ref=" <> branchRef selected)
        else pure url
      lockBefore <- lift (BS.readFile lock)
      old <- decode ".tack/pins.lock.json" (BL.fromStrict lockBefore)
      unless (not newPin && locked old) $ do
        manifestBefore <- lift (BS.readFile manifest)
        let declarations = if newPin then manifestBefore <> TE.encodeUtf8 (renderProjectPin name explicitUrl) else manifestBefore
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

    nonempty value
      | T.null value = Nothing
      | otherwise = Just value

    locked pins = case KM.lookup key pins of
      Just (A.Object pin) | Just (A.String _) <- KM.lookup "rev" pin -> True
      _ -> False

    unrelated pins =
      let other = KM.delete key pins
      in maybe other (\declared -> KM.insert "$declared" (omitDeclared declared) other) (KM.lookup "$declared" other)
    omitDeclared (A.Object pins) = A.Object (KM.delete key pins)
    omitDeclared value = value
