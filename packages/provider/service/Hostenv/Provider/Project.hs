{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.Project
  ( addProjectFlow
  , PinnedProject(..)
  , loadPinnedProjects
  , replacementFor
  , registerPinnedProject
  , setupProviderWebhook
  ) where

import Control.Applicative ((<|>))
import Control.Monad (forM_, unless, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT, throwE)
import Data.Int (Int64)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import Hostenv.Provider.DB (Login(..))
import qualified Hostenv.Provider.DB.Repositories as DB
import qualified Hostenv.Provider.DB.Hooks as Hooks

import qualified Hostenv.Provider.Operation as Core
import qualified Hostenv.Provider.Sources as Sources
import qualified Hostenv.Provider.RepositoryAccess as Access
import qualified Hostenv.Provider.Decision as D
import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), appWorkDir)
import Hostenv.Provider.Storage (ProjectRow(..), SessionInfo(..), User(..), requireDB, databaseResult, loadProjects)
import Hostenv.Provider.Gitlab (GitlabHook(..), GitlabProject(..), ensureGitlabWebhook, fetchGitlabProject, fetchGitlabProjectByPath, userGitlabConnection)
import Hostenv.Provider.Publication (prepareRegistration, queueRegistration, releaseProposal)
import Hostenv.Provider.Repo (providerContext, withQueueChanges)
import Hostenv.Provider.Service (projectIdentityForPin)
import Hostenv.Provider.Util (randomToken, sanitizeName, splitNamespace)
import Hostenv.Provider.Webhook (loadPlan)


addProjectFlow :: AppConfig -> SessionInfo -> Int64 -> Maybe Text -> Maybe Text -> Maybe Text -> Maybe Text -> IO (Either Text Text)
addProjectFlow cfg sess repoId orgInput projectInput branchInput approval = withQueueChanges cfg $ do
  let SessionInfo { sessionUser = User { userId = userIdVal } } = sess
  credential <- userGitlabConnection cfg userIdVal Nothing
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
                      context <- lift (providerContext cfg)
                      update <- Access.registrationUpdate cfg sess input
                      let provider = Core.withSources (Access.prepareSources cfg) update context
                          registration = Core.Registration input host repo.glProjectHttpUrl repo.glProjectPath (branch <|> repo.glDefaultBranch)
                      result <- lift (Core.proposal provider (appWorkDir candidate) registration)
                      either throwE (pure . (.targets)) (Core.describe result)
                registerProject cfg userIdVal host token repo org proj input (fromMaybe "main" (branch <|> repo.glDefaultBranch)) (Just planRegistration)
  where
    nonempty value | T.null value = Nothing
                   | otherwise = Just value

-- A pin can be listed even when its source cannot receive a GitLab webhook.
data PinnedProject = PinnedProject
  { pinName :: Text
  , pinGitlabRepository :: Maybe (Text, Text)
  }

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
  rows <- loadProjects cfg
  case [r.projectRepoId | (r,_) <- rows, (r.projectFlakeInput,r.projectGitHost,r.projectRepoPath)==(name,host,path)] of
    [previous] -> do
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
  (_, token) <- ExceptT (userGitlabConnection cfg user (Just host))
  repo <- ExceptT (fetchGitlabProjectByPath cfg host token path)
  unless (repo.glProjectPath == path && ("https://" <> host <> "/") `T.isPrefixOf` repo.glProjectHttpUrl) $
    throwE "GitLab returned a different repository. Check the Tack pin and try again."
  expected <- lift (replacementFor cfg sess name (host,path))
  unless (expected == replacement) (throwE changed)
  let branch = fromMaybe "main" repo.glDefaultBranch
  case replacement of
    Nothing -> ExceptT (registerProject cfg user host token repo org project name branch Nothing)
    Just (previous,current) -> do
      unless (current == repo.glProjectId) (throwE changed)
      candidate <- lift (("project-" <>) <$> randomToken 24)
      let source = DB.ProjectSource (DB.Location host current path) branch repo.glProjectHttpUrl
      (row,address) <- ExceptT $ databaseResult (DB.saveRegistration cfg.appDatabase (Login user) org project name source candidate (Just previous))
      result <- lift (ensureWebhook cfg user host token current row address)
      case result of
          Left reason -> throwE ("Hostenv saved the new registration and stopped accepting the previous webhook. Check Settings → Webhooks in the new GitLab project, then retry setup from Projects.\n" <> reason)
          Right () -> pure "Automatic updates are enabled for the new GitLab project. You can remove the previous webhook in GitLab."

  where changed = "The GitLab project or its permission has changed. Review repository access and set up updates again."

registerProject :: AppConfig -> Int -> Text -> Text -> GitlabProject -> Text -> Text -> Text -> Text -> Maybe (AppConfig -> ExceptT Text IO D.Targets) -> IO (Either Text Text)
registerProject cfg userIdVal host token repo org proj flakeInput branch plan = runExceptT $ do
  let location = DB.Location host repo.glProjectId repo.glProjectPath
  (existing,collision,conflict) <- lift $ requireDB (DB.registrationState cfg.appDatabase org proj flakeInput location)
  forM_ existing $ \oldInput ->
    unless (oldInput == flakeInput) $
      throwE ("This repository is already registered as " <> oldInput <> ". Use that name to update its registration.")
  when collision $
    throwE "This project name is already registered to another repository. Choose another name."
  let blocked = maybe False (const conflict) plan
  when blocked $
    throwE "A provider update is awaiting publication or deployment. Registration and read access have not changed. Check Repository access for missing permissions, then finish the update before adding this project."
  publication <- case plan of
    Nothing -> pure Nothing
    Just prepare -> do
      let repository = cfg.appRepository
      (base, proposal, targets) <- prepareRegistration cfg repository flakeInput prepare
      pure (Just (base, proposal, targets))
  candidate <- lift (("project-" <>) <$> randomToken 24)
  let source = DB.ProjectSource location branch repo.glProjectHttpUrl
  (projectRow,address) <- ExceptT $ databaseResult $
    DB.saveRegistration cfg.appDatabase (Login userIdVal) org proj flakeInput source candidate Nothing
  webhook <- lift (ensureWebhook cfg userIdVal host token repo.glProjectId projectRow address)
  case webhook of
    Left reason -> do
      forM_ publication $ \(_, proposal, _) -> lift $ do
        pending <- requireDB (DB.recordedProposal cfg.appDatabase proposal)
        unless pending (releaseProposal cfg proposal)
      let deferred = maybe "" (const " This attempt did not queue a provider update.") publication
      throwE ("The project registration was saved, but GitLab webhook setup failed." <> deferred
        <> " Check Settings → Webhooks in the GitLab project and retry with the same Hostenv project name.\n" <> reason)
    Right () -> lift $ forM_ publication $ \(base, proposal, targets) ->
      queueRegistration cfg projectRow.projectId base proposal targets
  let AppConfig { appWebhookHost = webhookHost } = cfg
  let queued = maybe "" (const " The provider update is queued for publication.") publication
  pure ("GitLab webhook configured at https://" <> webhookHost <> "/webhook/" <> address <> "." <> queued)

ensureWebhook :: AppConfig -> Int -> Text -> Text -> Int64 -> ProjectRow -> Text -> IO (Either Text ())
ensureWebhook cfg user host token repoId projectRow address =
  saveWebhook cfg user host token repoId ("https://" <> cfg.appWebhookHost <> "/webhook/" <> address) (Just projectRow.projectId)

setupProviderWebhook :: AppConfig -> SessionInfo -> ProviderRepository -> IO (Either Text ())
setupProviderWebhook cfg sess repo = withQueueChanges cfg $ runExceptT $ do
  let host = repo.identityHost
  (_, token) <- ExceptT (userGitlabConnection cfg sess.sessionUser.userId (Just host))
  let path = repo.projectPath
      context = "Could not look up " <> path <> " on " <> host <> ". Check the provider repository URL and your GitLab access. "
  project <- ExceptT (fmap (either (Left . (context <>)) Right) (fetchGitlabProjectByPath cfg host token path))
  unless (project.glProjectPath == path && ("https://" <> host <> "/") `T.isPrefixOf` project.glProjectHttpUrl) $
    throwE "GitLab returned a different project. Check the provider repository URL before setting up its webhook."
  let repoId = project.glProjectId
      url = "https://" <> cfg.appWebhookHost <> "/webhook/provider"
  ExceptT (saveWebhook cfg sess.sessionUser.userId host token repoId url Nothing)

saveWebhook :: AppConfig -> Int -> Text -> Text -> Int64 -> Text -> Maybe Int -> IO (Either Text ())
saveWebhook cfg user host token repoId url number = runExceptT $ do
  candidate <- lift (randomToken 24)
  reg <- ExceptT (databaseResult (Hooks.prepare cfg.appDatabase (Login user) number host repoId candidate url))
  hook <- ExceptT (ensureGitlabWebhook cfg host token repoId reg.externalId reg.addresses url reg.secret (maybe False (const True) number))
  unless (hook.glHookUrl == url) $
    throwE "GitLab did not confirm the requested webhook address. Check the webhook under Settings → Webhooks in GitLab."
  ExceptT (databaseResult (Hooks.confirm cfg.appDatabase reg hook.glHookId))
