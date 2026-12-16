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
  , AccessSetup(..)
  , handleRegisterProject
  , handleAddProjectGet
  , handleAddProjectPost
  , handleOauthStart
  , handleOauthCallback
  ) where

import qualified Data.ByteString.Char8 as BSC
import qualified Data.ByteString.Lazy as BL
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Database.PostgreSQL.Simple (execute, execute_, query, query_)
import Network.HTTP.Types (Status, hLocation, methodGet, methodPost, status200, status302, status400, status403, status404, status409, status500)
import Network.HTTP.Types.URI (renderSimpleQuery)
import qualified Network.Wai as Wai
import Network.Wai (strictRequestBody)

import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), uiPath)
import Hostenv.Provider.DB (SessionInfo(..), User(..), getSessionInfo, loadProjects, logoutCookie, renderSessionCookie, withDb, withQueueSettings)
import Hostenv.Provider.Gitlab (GitlabTokenResponse(..), consumeOauthState, createOauthState, exchangeOAuthCode, fetchGitlabUser, loadUserProjects, oauthRedirectUri, requireSecrets, selectGitlabHost, upsertUserSession)
import Hostenv.Provider.Handoff (sourceHandoffStatus)
import Hostenv.Provider.HostKeys (Connection(..), DeploymentIdentity(..), Comparison(..), Monitor, allConnected, checkAccess, observedAccess, projectAccess, deploymentIdentity, generateDeploymentIdentity, resumeSshDeployments, trustHostKey)
import Hostenv.Provider.Fingerprint (reviewToken)
import Hostenv.Provider.UI.Access (AccessNotice(..), hostKeysPage)
import Hostenv.Provider.Repo (withQueueChanges)
import Hostenv.Provider.Project (PinnedProject(..), addProjectFlow, loadPinnedProjects, registerPinnedProject, setupProviderWebhook)
import Hostenv.Provider.Publication (recentProgress, publicationStatus)
import Hostenv.Provider.RepositoryCheck (CheckMode(Manual), repositoryStatus, checkForUpdates)
import Hostenv.Provider.Migration (Change(..), ReviewedChange, reviewedChangeState, reviewedKeyState, prepareChange, publishChange, clearSetupError)
import Hostenv.Provider.Service (GitlabSecrets(..))
import Hostenv.Provider.UI.Helpers (respondHtml, respondHtmlWithHeaders, respondRedirect)
import Hostenv.Provider.UI.Views (accessDeniedPage, addProjectPage, errorPage, indexPage, loginPage, migrationPage, registerProjectPage, repositorySetupPage, successPage)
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

handleIndex :: AppConfig -> AccessSetup -> Wai.Request -> (Wai.Response -> IO a) -> IO a
handleIndex cfg (AccessSetup monitor _ _) req respond = do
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
          waiting <- projectAccess cfg monitor
          progress <- recentProgress cfg
          publication <- publicationStatus cfg
          handoff <- sourceHandoffStatus cfg
          webhookUpdates <- pendingWebhookUpdates cfg
          repository <- deploymentIdentity cfg >>= repositoryStatus cfg
          (fleet, project, notices, moves) <- withDb cfg $ \conn -> do
            let repo = cfg.appRepository
            fleet <- query conn "SELECT status, COALESCE(attempted_commit, deployed_commit, seen_commit), details, (waiting_for_cleanup OR (retry_at IS NOT NULL AND status IN ('Fleet deployment failed', 'Could not check the provider branch'))) FROM provider_branch_deployment WHERE (provider_url, provider_branch) = (?, ?) AND status <> ''" (repo.url, repo.branch)
            project <- query_ conn
              "SELECT status, details, false FROM provider_project_deployment AS deployment \
              \WHERE NOT EXISTS (SELECT FROM webhook_events WHERE id = deployment.event_id AND failure IS NOT NULL) \
              \UNION ALL SELECT failure, COALESCE(failure_details, ''), (waiting_for_cleanup OR (available_at > now() AND NOT waiting_for_host_key)) \
              \FROM webhook_events WHERE failure IS NOT NULL"
            notices <- query_ conn "SELECT event_id, generation, details FROM provider_project_manual_notice ORDER BY event_id DESC, generation DESC"
            moves <- query_ conn
              "SELECT e.id, e.generation, p.org || '/' || p.project, e.cancelled_destination FROM webhook_events e \
              \JOIN projects p ON p.id = e.project_id WHERE e.generation = e.move_review_generation AND e.cancelled_destination IS NOT NULL"
            pure (fleet, project, notices, moves)
          respondHtml respond status200 (indexPage cfg sess projects pins waiting progress publication handoff webhookUpdates repository fleet project notices moves)

handleDeploymentAction :: AppConfig -> AccessSetup -> Wai.Request -> (Wai.Response -> IO a) -> IO a
handleDeploymentAction cfg (AccessSetup _ _ job) req respond = do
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
              Just "check-repository" -> do
                _ <- checkForUpdates cfg Manual
                _ <- deploymentIdentity cfg >>= reviewedKeyState cfg job
                let target = if lookupParam "return" params == Just "access" then "/host-keys?status#repository" else "/"
                respondRedirect respond cfg target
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

data AccessSetup = AccessSetup Monitor BSC.ByteString ReviewedChange

handleHostKeys :: AppConfig -> AccessSetup -> Wai.Request -> (Wai.Response -> IO a) -> IO a
handleHostKeys cfg (AccessSetup monitor secret job) req respond = do
  session <- getSessionInfo cfg req
  case session of
    Nothing -> respondRedirect respond cfg "/login"
    Just sess
      | sess.sessionUser.userRole /= "admin" -> respondHtml respond status403 (accessDeniedPage cfg)
      | Wai.requestMethod req == methodGet ->
          showKeys sess (if ("status", Nothing) `elem` Wai.queryString req then observedAccess else checkAccess) status200 Nothing
      | otherwise -> do
          params <- parseForm <$> strictRequestBody req
          let field name = lookupParam name params
              comparison = case (field "manual", field "console") of
                (Just "confirmed", Nothing) -> Just ManualConfirmation
                (Nothing, Just value) -> Just (ConsoleFingerprint value)
                _ -> Nothing
          if field csrfFieldName /= Just sess.sessionCsrf
            then respondHtml respond status403 (errorPage cfg "This form is no longer valid. Open Set up deployment access and try again.")
            else case field "action" of
              Just "prepare-deployment-key" -> updateKeyChange sess Nothing
              Just "publish-deployment-key" | Just tree <- field "tree" -> updateKeyChange sess (Just tree)
              Just "check" -> showKeys sess checkAccess status200 (Just (Message "Deployment access checked."))
              action -> do
                result <- withQueueChanges cfg $ case action of
                  Just "retry" -> do
                    resumed <- resumeSshDeployments cfg monitor Nothing
                    pure $ case resumed of
                      Right [] -> Left "No waiting deployment is ready. Check the servers listed below."
                      _ -> fmap (Message . retryMessage) resumed
                  Just "generate-identity" ->
                    fmap (fmap (const (Message "Deployment key ready. Authorise the public key on your servers."))) (generateDeploymentIdentity cfg)
                  Just "approve"
                    | Just server <- field "server", Just token <- field "review", Just fingerprint <- field "fingerprint"
                    , Just verified <- comparison -> do
                        approved <- trustHostKey cfg secret sess.sessionId server token fingerprint verified
                        case approved of
                          Left err -> pure (Left err)
                          Right target -> do
                            resumed <- resumeSshDeployments cfg monitor (Just target)
                            pure (Right (KeySaved target.node (either id retryMessage resumed)))
                  _ -> pure (Left "Compare the complete fingerprint before approving a host key.")
                case result of
                  Left err -> showKeys sess checkAccess status409 (Just (Message err))
                  Right msg -> showKeys sess observedAccess status200 (Just msg)
  where
    retryMessage [] = ""
    retryMessage jobs = T.intercalate ", " jobs <> " queued for retry."
    updateKeyChange sess tree = do
      identity <- deploymentIdentity cfg
      case identity of
        Right (ManagedIdentity key) -> do
          started <- case tree of
            Nothing -> prepareChange cfg (DeploymentKey key) job
            Just reviewed -> do
              _ <- reviewedKeyState cfg job identity
              publishChange cfg (DeploymentKey key) job (pure ()) reviewed
          if started
            then respondRedirect respond cfg "/host-keys"
            else showKeys sess observedAccess status409 (Just (Message "The deployment key preview is no longer ready. Review its current status."))
        _ -> showKeys sess observedAccess status409 (Just (Message "A managed deployment key is required to prepare this change."))
    showKeys sess@SessionInfo{} inspect status message = do
      access <- inspect cfg monitor
      case access of
        Right result | allConnected result -> clearSetupError cfg job
        _ -> pure ()
      identity <- deploymentIdentity cfg
      (change, repository) <- reviewedKeyState cfg job identity
      now <- floor <$> getPOSIXTime
      let sign = reviewToken secret now sess.sessionId
      respondHtmlWithHeaders respond status [("Cache-Control","no-store")]
        (hostKeysPage cfg sess.sessionCsrf sign message access identity change repository)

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
