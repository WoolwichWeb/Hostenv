{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.UI.Handlers
  ( handleLogin
  , handleRepositorySetup
  , handleLogout
  , handleMigration
  , handleIndex
  , handleDeploymentAction
  , handleHostKeys
  , handleRegisterProject
  , handleAddProjectGet
  , handleAddProjectPost
  , handleOauthStart
  , handleOauthCallback
  ) where

import qualified Data.ByteString.Char8 as BSC
import qualified Data.ByteString.Lazy as BL
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Database.PostgreSQL.Simple (Only(..), execute, execute_, query, query_)
import Network.HTTP.Types (Status, hLocation, methodGet, methodPost, status200, status302, status400, status403, status404, status409, status500)
import Network.HTTP.Types.URI (renderSimpleQuery)
import qualified Network.Wai as Wai
import Network.Wai (strictRequestBody)

import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), uiPath)
import Hostenv.Provider.DB (SessionInfo(..), User(..), getSessionInfo, loadProjects, logoutCookie, providerProjectId, renderSessionCookie, withDb, withQueueSettings)
import Hostenv.Provider.Gitlab (GitlabTokenResponse(..), consumeOauthState, createOauthState, exchangeOAuthCode, fetchGitlabUser, loadUserProjects, oauthRedirectUri, requireSecrets, selectGitlabHost, upsertUserSession)
import Hostenv.Provider.Handoff (sourceHandoffStatus)
import Hostenv.Provider.HostKeys (DeploymentIdentity(..), checkHostKeys, deploymentIdentity, generateDeploymentIdentity, resumeSshDeployments, sshDeploymentsWaiting, trustHostKey)
import Hostenv.Provider.Repo (withQueueChanges)
import Hostenv.Provider.Project (PinnedProject(..), addProjectFlow, loadPinnedProjects, registerPinnedProject, setupProviderWebhook)
import Hostenv.Provider.Publication (publicationStatus, repositoryStatus)
import Hostenv.Provider.Migration (Change(..), ReviewedChange, reviewedChangeState, prepareChange, publishChange)
import Hostenv.Provider.Service (GitlabSecrets(..))
import Hostenv.Provider.UI.Helpers (respondHtml, respondHtmlWithHeaders, respondRedirect)
import Hostenv.Provider.UI.Views (accessDeniedPage, addProjectPage, errorPage, hostKeysPage, indexPage, loginPage, migrationPage, registerProjectPage, repositorySetupPage, successPage)
import Hostenv.Provider.Util (lookupParam, parseForm, readInt64)
import Hostenv.Provider.WebhookHost (pendingWebhookUpdates)


csrfFieldName :: BSC.ByteString
csrfFieldName = "csrf"

handleLogin :: AppConfig -> Wai.Request -> (Wai.Response -> IO a) -> IO a
handleLogin cfg _ respond =
  respondHtml respond status200 (loginPage cfg Nothing)

handleLogout :: AppConfig -> (Wai.Response -> IO a) -> IO a
handleLogout cfg respond =
  respondHtmlWithHeaders respond status302 [(hLocation, TE.encodeUtf8 (uiPath cfg "/login")), ("Set-Cookie", logoutCookie)] mempty

handleRepositorySetup :: AppConfig -> ProviderRepository -> IO (Either Text Text) -> Wai.Application
handleRepositorySetup cfg repository connect req respond = do
  session <- getSessionInfo cfg req
  case session of
    Nothing -> respondRedirect respond cfg "/login"
    Just sess
      | sess.sessionUser.userRole /= "admin" -> respondHtml respond status403 (accessDeniedPage cfg)
      | Wai.requestMethod req == methodGet -> render sess status200 Nothing
      | Wai.requestMethod req == methodPost -> do
          params <- parseForm <$> strictRequestBody req
          if lookupParam csrfFieldName params /= Just sess.sessionCsrf then
            respondHtml respond status403 (errorPage cfg "This form is no longer valid. Open repository setup and try again.")
          else case lookupParam "action" params of
            Just "connect" -> connect >>= finish sess
            _ -> respond (Wai.responseLBS status400 [] BL.empty)
      | otherwise -> respond (Wai.responseLBS status404 [] BL.empty)
  where
    render :: SessionInfo -> Status -> Maybe Text -> IO Wai.ResponseReceived
    render sess status problem =
      respondHtml respond status (repositorySetupPage cfg repository sess.sessionCsrf problem)
    finish sess = either (render sess status409 . Just) (respondRedirect respond cfg)

handleMigration :: AppConfig -> ReviewedChange -> IO () -> Wai.Request -> (Wai.Response -> IO a) -> IO a
handleMigration cfg job activate req respond = do
  session <- getSessionInfo cfg req
  case session of
    Nothing -> respondRedirect respond cfg "/login"
    Just SessionInfo { sessionUser = User { userRole = role }, sessionCsrf = csrf }
      | role /= "admin" -> respondHtml respond status403 (accessDeniedPage cfg)
      | Wai.requestMethod req == methodGet ->
          reviewedChangeState job >>= respondHtml respond status200 . migrationPage cfg csrf
      | Wai.requestMethod req == methodPost -> do
          params <- parseForm <$> strictRequestBody req
          if lookupParam csrfFieldName params /= Just csrf then
            respondHtml respond status403 (errorPage cfg "This form is no longer valid. Open the migration page and try again.")
          else do
            started <- case lookupParam "tree" params of
              Nothing -> prepareChange cfg TackMigration job
              Just tree -> publishChange cfg TackMigration job activate tree
            if started
              then respondRedirect respond cfg "/migration"
              else reviewedChangeState job >>= respondHtml respond status409 . migrationPage cfg csrf
      | otherwise -> respond (Wai.responseLBS status404 [] BL.empty)

handleIndex :: AppConfig -> Wai.Request -> (Wai.Response -> IO a) -> IO a
handleIndex cfg req respond = do
  mSession <- getSessionInfo cfg req
  case mSession of
    Nothing -> respondRedirect respond cfg "/login"
    Just sess ->
      let SessionInfo { sessionUser = User { userRole = role } } = sess
       in if role /= "admin"
        then respondHtml respond status403 (accessDeniedPage cfg)
        else do
          projects <- withDb cfg (\conn -> loadProjects conn)
          pins <- loadPinnedProjects cfg
          waiting <- sshDeploymentsWaiting cfg
          publication <- publicationStatus cfg
          handoff <- sourceHandoffStatus cfg
          webhookUpdates <- pendingWebhookUpdates cfg
          repository <- repositoryStatus cfg
          (fleet, project, notices, moves, providerHook) <- withDb cfg $ \conn -> do
            let repo = cfg.appRepository
            fleet <- query conn "SELECT status, COALESCE(attempted_commit, deployed_commit, seen_commit), details, (waiting_for_cleanup OR (retry_at IS NOT NULL AND status IN ('Fleet deployment failed', 'Could not check the provider branch'))) FROM provider_branch_deployment WHERE (provider_url, provider_branch) = (?, ?) AND status <> ''" (repo.url, repo.branch)
            providerProject <- providerProjectId conn repo
            hook <- query conn "SELECT EXISTS (SELECT FROM webhooks WHERE (provider_host, provider_repo_id) = (?, ?) AND webhook_id IS NOT NULL)"
              (repo.identityHost, snd <$> providerProject)
            project <- query_ conn
              "SELECT status, details, false FROM provider_project_deployment AS deployment \
              \WHERE NOT EXISTS (SELECT FROM webhook_events WHERE id = deployment.event_id AND failure IS NOT NULL) \
              \UNION ALL SELECT failure, COALESCE(failure_details, ''), (waiting_for_cleanup OR (available_at > now() AND NOT waiting_for_host_key)) \
              \FROM webhook_events WHERE failure IS NOT NULL"
            notices <- query_ conn "SELECT event_id, generation, details FROM provider_project_manual_notice ORDER BY event_id DESC, generation DESC"
            moves <- query_ conn
              "SELECT e.id, e.generation, p.org || '/' || p.project, e.cancelled_destination FROM webhook_events e \
              \JOIN projects p ON p.id = e.project_id WHERE e.generation = e.move_review_generation AND e.cancelled_destination IS NOT NULL"
            pure (fleet, project, notices, moves, Just (hook == [Only True]))
          respondHtml respond status200 (indexPage cfg sess projects pins waiting publication handoff webhookUpdates repository providerHook fleet project notices moves)

handleDeploymentAction :: AppConfig -> Wai.Request -> (Wai.Response -> IO a) -> IO a
handleDeploymentAction cfg req respond = do
  session <- getSessionInfo cfg req
  case session of
    Nothing -> respondRedirect respond cfg "/login"
    Just sess
      | sess.sessionUser.userRole /= "admin" -> respondHtml respond status403 (accessDeniedPage cfg)
      | otherwise -> do
          params <- parseForm <$> strictRequestBody req
          if lookupParam csrfFieldName params /= Just sess.sessionCsrf
            then respondHtml respond status403 (errorPage cfg "Hostenv could not verify this form. Open Projects and try again.")
            else case lookupParam "action" params of
              Just "retry" -> retry
              Just "retry-move"
                | Just eventId <- lookupParam "event" params >>= readInt64
                , Just generation <- lookupParam "generation" params >>= readInt64 -> do
                    result <- withQueueSettings cfg $ \conn ->
                      execute conn
                        "UPDATE webhook_events SET cancelled_destination = NULL, move_review_generation = NULL, available_at = now() \
                        \WHERE id = ? AND generation = ? AND move_review_generation = generation"
                        (eventId, generation)
                    case result of
                      Right 1 -> respondRedirect respond cfg "/"
                      Right _ -> respondHtml respond status409 (errorPage cfg "The saved push changed. Review the latest move on Projects.")
                      Left msg -> respondHtml respond status409 (errorPage cfg msg)
              Just "dismiss-manual-notice"
                | Just eventId <- lookupParam "event" params >>= readInt64
                , Just generation <- lookupParam "generation" params >>= readInt64 -> do
                    result <- withQueueSettings cfg $ \conn ->
                      execute conn "DELETE FROM provider_project_manual_notice WHERE event_id = ? AND generation = ?" (eventId, generation)
                    either (respondHtml respond status409 . errorPage cfg) (const (respondRedirect respond cfg "/")) result
              Just "setup-provider-webhook" -> do
                result <- setupProviderWebhook cfg sess cfg.appRepository
                either (respondHtml respond status409 . errorPage cfg) (const (respondRedirect respond cfg "/")) result
              _ -> respondHtml respond status400 (errorPage cfg "Go back to Projects and choose an action under Deployment status.")
  where
    retry = do
      result <- withQueueSettings cfg $ \conn -> do
        let repo = cfg.appRepository
        fleet <- execute conn "UPDATE provider_branch_deployment SET retry_at = now(), waiting_for_cleanup = false WHERE (provider_url, provider_branch) = (?, ?) AND (waiting_for_cleanup OR (retry_at IS NOT NULL AND status IN ('Fleet deployment failed', 'Could not check the provider branch')))"
          (repo.url, repo.branch)
        if fleet > 0 then pure fleet else execute_ conn
          "UPDATE webhook_events SET available_at = now(), waiting_for_cleanup = false WHERE failure IS NOT NULL AND (waiting_for_cleanup OR (available_at > now() AND NOT waiting_for_host_key))"
      case result of
        Right changed | changed > 0 -> respondRedirect respond cfg "/"
        Right _ -> respondHtml respond status409 (errorPage cfg "There is no deployment to retry. Check Deployment status on Projects.")
        Left msg -> respondHtml respond status409 (errorPage cfg msg)

handleHostKeys :: AppConfig -> Maybe ReviewedChange -> Wai.Request -> (Wai.Response -> IO a) -> IO a
handleHostKeys cfg deploymentKey req respond = do
  session <- getSessionInfo cfg req
  case session of
    Nothing -> respondRedirect respond cfg "/login"
    Just sess
      | sess.sessionUser.userRole /= "admin" -> respondHtml respond status403 (accessDeniedPage cfg)
      | Wai.requestMethod req == methodGet -> showKeys sess Nothing
      | otherwise -> do
          params <- parseForm <$> strictRequestBody req
          if lookupParam csrfFieldName params /= Just sess.sessionCsrf
            then respondHtml respond status403 (errorPage cfg "This form is no longer valid. Open SSH host keys and try again.")
            else do
              case lookupParam "action" params of
                Just "prepare-deployment-key" -> updateKeyChange sess Nothing
                Just "publish-deployment-key" | Just tree <- lookupParam "tree" params -> updateKeyChange sess (Just tree)
                action -> do
                  result <- withQueueChanges cfg (updateSsh action params)
                  showKeys sess (Just (either id id result))
  where
    updateSsh action params = case action of
      Just "retry" -> retry
      Just "generate-identity" ->
        fmap (fmap (const "Deployment key ready. Authorise the public key on the nodes, then check access again.")) (generateDeploymentIdentity cfg)
      Just "approve" -> case (lookupParam "node" params, lookupParam "address" params, lookupParam "previous" params, lookupParam "fingerprint" params) of
        (Just node, Just address, Just previous, Just fingerprint) -> do
          approved <- trustHostKey cfg node address previous fingerprint
          either (pure . Left) (const retry) approved
        _ -> pure (Left "Open SSH host keys and review the key before approving it.")
      _ -> pure (Left "Choose a host key to approve, set up a deployment key or check SSH access again.")
    updateKeyChange sess tree = do
      identity <- deploymentIdentity cfg
      case (deploymentKey, identity) of
        (Just job, Right (ManagedIdentity key)) -> do
          started <- case tree of
            Nothing -> prepareChange cfg (DeploymentKey key) job
            Just reviewed -> publishChange cfg (DeploymentKey key) job (pure ()) reviewed
          if started
            then respondRedirect respond cfg "/host-keys"
            else showKeys sess (Just "The deployment key preview is no longer ready. Review its current status.")
        _ -> showKeys sess (Just "A managed provider repository and deployment key are required to prepare this change.")
    showKeys sess message = do
      keys <- checkHostKeys cfg
      identity <- deploymentIdentity cfg
      change <- traverse reviewedChangeState deploymentKey
      respondHtml respond status200 (hostKeysPage cfg sess message keys identity change)
    retry = fmap (fmap resumed) (resumeSshDeployments cfg)
    resumed count
      | count == 0 = "SSH access verified. No deliveries are waiting for host keys."
      | otherwise = "SSH access verified. Hostenv can now retry the waiting deployments."

handleRegisterProject :: AppConfig -> Wai.Request -> (Wai.Response -> IO a) -> IO a
handleRegisterProject cfg req respond = do
  session <- getSessionInfo cfg req
  case session of
    Nothing -> respondRedirect respond cfg "/login"
    Just sess
      | sess.sessionUser.userRole /= "admin" -> respondHtml respond status403 (accessDeniedPage cfg)
      | Wai.requestMethod req == methodGet -> do
          let name = lookup "pin" (Wai.queryString req) >>= id >>= either (const Nothing) Just . TE.decodeUtf8'
          pins <- loadPinnedProjects cfg
          case pins of
            Left msg -> respondHtml respond status500 (errorPage cfg msg)
            Right projects -> case [(pin.pinName, repo) | pin <- projects, Just pin.pinName == name, Just repo <- [pin.pinGitlabRepository]] of
              [(pin, repo)] -> respondHtml respond status200 (registerProjectPage cfg sess pin repo)
              _ -> respondHtml respond status404 (errorPage cfg "No GitLab project is available for this pin. Open the projects page and review the current pins.")
      | otherwise -> do
          params <- parseForm <$> strictRequestBody req
          if lookupParam csrfFieldName params /= Just sess.sessionCsrf
            then respondHtml respond status403 (errorPage cfg "This form is no longer valid. Open the projects page and try again.")
            else case (lookupParam "pin" params, lookupParam "host" params, lookupParam "repository" params) of
              (Just pin, Just host, Just repo) -> do
                result <- registerPinnedProject cfg sess pin (host, repo)
                case result of
                  Left msg -> respondHtml respond status500 (errorPage cfg msg)
                  Right msg -> respondHtml respond status200 (successPage cfg msg)
              _ -> respondHtml respond status400 (errorPage cfg "Open the projects page and choose a project to set up.")

handleAddProjectGet :: AppConfig -> Wai.Request -> (Wai.Response -> IO a) -> IO a
handleAddProjectGet cfg req respond = do
  mSession <- getSessionInfo cfg req
  case mSession of
    Nothing -> respondRedirect respond cfg "/login"
    Just sess ->
      let SessionInfo { sessionUser = User { userRole = role } } = sess
       in if role /= "admin"
        then respondHtml respond status403 (accessDeniedPage cfg)
        else do
          result <- loadUserProjects cfg sess
          case result of
            Left msg -> respondHtml respond status500 (errorPage cfg msg)
            Right repos -> respondHtml respond status200 (addProjectPage cfg sess repos)

handleAddProjectPost :: AppConfig -> Wai.Request -> (Wai.Response -> IO a) -> IO a
handleAddProjectPost cfg req respond = do
  mSession <- getSessionInfo cfg req
  case mSession of
    Nothing -> respondRedirect respond cfg "/login"
    Just sess ->
      let SessionInfo { sessionUser = User { userRole = role }, sessionCsrf = csrf } = sess
       in if role /= "admin"
        then respondHtml respond status403 (accessDeniedPage cfg)
        else do
          body <- strictRequestBody req
          let params = parseForm body
          case lookupParam csrfFieldName params of
            Nothing -> respondHtml respond status400 (errorPage cfg "This form is no longer valid. Go back and try again.")
            Just csrfToken ->
              if csrfToken /= csrf
                then respondHtml respond status403 (errorPage cfg "This form is no longer valid. Go back and try again.")
                else do
                  let mRepoId = lookupParam "repo_id" params >>= readInt64
                  let orgInput = lookupParam "org" params
                  let projectInput = lookupParam "project" params
                  case mRepoId of
                    Nothing -> respondHtml respond status400 (errorPage cfg "Select a repository.")
                    Just repoId -> do
                      result <- addProjectFlow cfg sess repoId orgInput projectInput (lookupParam "branch" params)
                      case result of
                        Left msg -> respondHtml respond status500 (errorPage cfg msg)
                        Right successMsg -> respondHtml respond status200 (successPage cfg successMsg)

handleOauthStart :: AppConfig -> Wai.Request -> (Wai.Response -> IO a) -> IO a
handleOauthStart cfg req respond = do
  case requireSecrets cfg of
    Left err -> respondHtml respond status400 (errorPage cfg err)
    Right GitlabSecrets { gitlabClientId = clientId } -> do
      let host = selectGitlabHost cfg req
      case host of
        Nothing -> respondHtml respond status400 (errorPage cfg "No GitLab host is configured for this provider.")
        Just glHost -> do
          state <- createOauthState cfg glHost
          let redirectUri = oauthRedirectUri cfg
          let params =
                [ ("client_id", TE.encodeUtf8 clientId)
                , ("redirect_uri", TE.encodeUtf8 redirectUri)
                , ("response_type", "code")
                , ("scope", "api read_repository")
                , ("state", TE.encodeUtf8 state)
                ]
          let url = T.concat
                [ "https://"
                , glHost
                , "/oauth/authorize?"
                , TE.decodeUtf8 (renderSimpleQuery False params)
                ]
          respondHtmlWithHeaders respond status302 [(hLocation, TE.encodeUtf8 url)] mempty

handleOauthCallback :: AppConfig -> Wai.Request -> (Wai.Response -> IO a) -> IO a
handleOauthCallback cfg req respond = do
  let params = Wai.queryString req
  let mCode = lookup "code" params >>= id
  let mState = lookup "state" params >>= id
  case (mCode, mState) of
    (Just codeRaw, Just stateRaw) -> do
      let code = TE.decodeUtf8 codeRaw
      let state = TE.decodeUtf8 stateRaw
      mHost <- consumeOauthState cfg state
      case mHost of
        Nothing -> respondHtml respond status400 (errorPage cfg "This GitLab sign-in request has expired or is invalid. Start again.")
        Just glHost -> do
          tokenResp <- exchangeOAuthCode cfg glHost code
          case tokenResp of
            Left msg -> respondHtml respond status500 (errorPage cfg msg)
            Right token -> do
              let GitlabTokenResponse { tokenAccessToken = accessToken } = token
              mUser <- fetchGitlabUser cfg glHost accessToken
              case mUser of
                Left msg -> respondHtml respond status500 (errorPage cfg msg)
                Right glUser -> do
                  result <- upsertUserSession cfg glHost glUser token
                  case result of
                    Left msg -> respondHtml respond status409 (errorPage cfg msg)
                    Right session -> do
                      let cookieHeader = ("Set-Cookie", renderSessionCookie session)
                      respondHtmlWithHeaders respond status302 [(hLocation, TE.encodeUtf8 (uiPath cfg "/")), cookieHeader] mempty
    _ -> respondHtml respond status400 (errorPage cfg "GitLab did not return the information needed to sign in. Start again.")
