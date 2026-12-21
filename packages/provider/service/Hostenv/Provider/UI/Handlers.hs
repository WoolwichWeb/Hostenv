{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.UI.Handlers
  ( handleLogin
  , handleRepositorySetup
  , handleLogout
  , handleMigration
  , handleRepositoryAccess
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

import Control.Monad (void, when, forM_)
import Control.Monad.Trans.Except (runExceptT, throwE)
import Control.Monad.IO.Class (liftIO)
import Data.Maybe (isJust)
import Lucid (h1_, p_, toHtml, a_, href_, class_, div_)
import qualified Hostenv.Provider.RepositoryAccess as Access
import Hostenv.Provider.UI.Layout (adminPage)
import Hostenv.Provider.UI.Permissions (AccessMode(..), accessReview, approvalImpact, needsReview, diagnostic)
import Hostenv.Provider.Sources (address)
import qualified Data.ByteString.Char8 as BSC
import qualified Data.ByteString.Lazy as BL
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Database.PostgreSQL.Simple (Only(..), execute, execute_)
import Network.HTTP.Types (Status, hLocation, methodGet, methodPost, status200, status302, status400, status403, status404, status409, status500)
import Network.HTTP.Types.URI (renderSimpleQuery)
import qualified Network.Wai as Wai
import Network.Wai (strictRequestBody)

import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), appWorkDir, uiPath)
import Hostenv.Provider.DB (SessionInfo(..), User(..), getSessionInfo, loadProjects, logoutCookie, renderSessionCookie, withDb, withQueueSettings, repositoryChangesAllowed, queuePausedMessage)
import Hostenv.Provider.Gitlab (GitlabTokenResponse(..), consumeOauthState, createOauthState, exchangeOAuthCode, fetchGitlabUser, loadUserProjects, oauthRedirectUri, requireSecrets, selectGitlabHost, upsertUserSession)
import Hostenv.Provider.HostKeys (Connection(..), DeploymentIdentity(..), Comparison(..), Monitor, allConnected, checkAccess, observedAccess, deploymentIdentity, generateDeploymentIdentity, resumeSshDeployments, trustHostKey)
import Hostenv.Provider.Fingerprint (reviewToken, validReview)
import Hostenv.Provider.UI.Dashboard (Destination(..), DeploymentDecision(..), dashboard)
import Hostenv.Provider.UI.Access (AccessNotice(..), hostKeysPage)
import Hostenv.Provider.Repo (withQueueChanges, withCheckoutLock)
import Hostenv.Provider.Project (PinnedProject(..), addProjectFlow, loadPinnedProjects, registerPinnedProject, replacementFor, setupProviderWebhook)
import Hostenv.Provider.RepositoryCheck (RepositoryStatus(..), Problem(..), CheckMode(Manual), reviewBranch, checkForUpdates)
import Hostenv.Provider.Migration (Change(..), ReviewedChange, reviewedChangeState, reviewedKeyState, prepareChange, publishChange, clearSetupError)
import Hostenv.Provider.Service (GitlabSecrets(..))
import Hostenv.Provider.UI.Helpers (respondHtml, respondHtmlWithHeaders, respondRedirect)
import Hostenv.Provider.UI.Views (accessDeniedPage, addProjectPage, errorPage, loginPage, migrationPage, registerProjectPage, repositorySetupPage, successPage)
import Hostenv.Provider.Util (lookupParam, parseForm, readInt64)


csrfFieldName :: BSC.ByteString
csrfFieldName = "csrf"

handleLogin :: AppConfig -> Wai.Request -> (Wai.Response -> IO a) -> IO a
handleLogin cfg _ respond =
  respondHtml respond status200 (loginPage cfg Nothing)

handleLogout :: AppConfig -> Wai.Request -> (Wai.Response -> IO a) -> IO a
handleLogout cfg req respond = do
  session <- getSessionInfo cfg req
  -- Pending approvals belong to this session. Saved permissions belong
  -- to the GitLab connection and survive sign-out.
  forM_ session $ \sess -> withDb cfg $ \db ->
    void (execute db "DELETE FROM sessions WHERE id = ?" (Only sess.sessionId))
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
    finish sess (Left reason) = render sess status409 (Just reason)
    finish sess (Right path) = do
      let migrating = path == "/migration"
      result <- runExceptT (Access.review cfg sess (appWorkDir cfg) migrating)
      case result of
        Right reviewed | not (needsReview reviewed) -> respondRedirect respond cfg path
        _ -> respondRedirect respond cfg (if migrating then "/repository-access?migration" else "/repository-access?setup")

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

handleRepositoryAccess :: AppConfig -> Maybe (ReviewedChange, IO ()) -> Wai.Application
handleRepositoryAccess cfg migration req respond = do
  session <- getSessionInfo cfg req
  case session of
    Nothing -> respondRedirect respond cfg "/login"
    Just sess
      | sess.sessionUser.userRole /= "admin" -> respondHtml respond status403 (accessDeniedPage cfg)
      | Wai.requestMethod req == methodGet, Just (Just key) <- lookup "saved" (Wai.queryString req) -> do
          result <- runExceptT (inspect sess)
          case result of
            Right review | e:_ <- [entry | entry <- review.entries, isJust entry.grant,
                                      TE.encodeUtf8 (Access.scope entry.repo entry.use) == key],
                           Just why <- e.problem -> incomplete (Just (address e.repo)) why
            _ -> respondRedirect respond cfg ("/repository-access" <> suffix)
      | Wai.requestMethod req == methodGet -> display sess status200 ([] :: [Text])
      | otherwise -> do
          params <- parseForm <$> strictRequestBody req
          if lookupParam csrfFieldName params /= Just sess.sessionCsrf then
            respondHtml respond status403 (errorPage cfg "Open Projects and review repository access again.")
          else do
            let selected = maybe [TE.decodeUtf8 v | ("use",v) <- params] (:[]) (lookupParam "recheck" params)
                remove = lookupParam "remove" params
            result <- withCheckoutLock cfg $ runExceptT $ do
              allowed <- liftIO (withDb cfg repositoryChangesAllowed)
              when (not allowed) (throwE queuePausedMessage)
              current <- inspect sess
              saved <- Access.submit cfg sess current mode (maybe "" id (lookupParam "version" params)) selected remove
              -- Only a fresh review can authorise newly discovered inputs.
              -- Keep unrelated pending uses out of a single decision.
              let uses Access.Review{Access.entries=entries} =
                    [Access.scope e.repo e.use | e <- entries, not e.anonymous, e.grant == Nothing]
              let repeatCheck = not migrating && not (null saved.restored)
              next <- liftIO $ runExceptT $ if not repeatCheck || not (null saved.errors)
                then pure (afterDecision remove [])
                else do
                  updated <- inspect sess
                  -- An inspection can succeed for the provider but fail to
                  -- read a project's own lock. Keep the permission in place.
                  let incompleteUses = [key | e <- updated.entries, isJust e.problem, isJust e.grant,
                                              let key = Access.scope e.repo e.use, setup || key `elem` saved.restored]
                  pure $ case incompleteUses of
                    key:_ -> "/repository-access" <> suffix <> (if T.null suffix then "?" else "&") <> "saved=" <> key
                    [] -> afterDecision remove (filter (`notElem` uses current) (uses updated))
              pure (repeatCheck,saved.errors,next)
            -- A failed selection or a later discovery error does not roll
            -- back a successful grant. Check outside the checkout lock.
            when (case result of Right (check,_,_) -> check; _ -> False) $
              void (checkForUpdates cfg Manual)
            case result of
              Left reason -> display sess status409 [reason]
              Right (_,_,Left reason) -> incomplete Nothing reason
              Right (check,errors,Right next) -> do
                case (errors,migration) of
                  ([],Just (job,_)) | migrating -> do
                    void (prepareChange cfg TackMigration job)
                    respondRedirect respond cfg "/migration"
                  ([],_) -> respondRedirect respond cfg next
                  _ -> display sess status409 (["Hostenv saved the permissions it could confirm." | check] <> errors)
  where
    flag key = any ((== key) . fst) (Wai.queryString req)
    migrating = case migration of Just _ -> True; Nothing -> False
    setup = flag "setup"
    branch = flag "branch" && not migrating
    bulk = migrating || setup || flag "all"
    target = case lookup "scope" (Wai.queryString req) of
      Nothing -> Nothing
      Just (Just key) | BSC.length key == 64 && BSC.all (\ch -> ch `elem` ("0123456789abcdef" :: String)) key -> Just (TE.decodeUtf8 key)
      _ -> Just "invalid"
    overview = if branch then "?branch" else ""
    allUses = if branch then "?branch&all" else "?all"
    scoped key = (if branch then "?branch&" else "?") <> "scope=" <> key
    -- The stored mode identifies the checkout and use for a later retry.
    -- Navigation flags are only for returning to the originating page.
    mode | Just key <- target = scoped key
         | migrating = "?migration"
         | setup = "?setup"
         | bulk = allUses
         | otherwise = overview
    suffix = mode <> T.concat ["&" <> TE.decodeUtf8 k | Just _ <- [target],
                 k <- ["check","deployments","servers","overview"], flag k]
    back | migrating = "/migration"
         | flag "deployments" = "/deployments"
         | flag "servers" = "/host-keys"
         | flag "overview" || flag "all" = "/repository-access" <> overview
         | otherwise = "/"
    afterDecision remove more
      | Just _ <- remove = "/repository-access" <> overview
      | setup = if null more then "/host-keys" else "/repository-access?setup"
      | [key] <- more = "/repository-access" <> scoped key <> "&overview&new"
      | not (null more) = "/repository-access" <> (if branch then "?branch&new" else "?new")
      | Just key <- target, flag "check" = "/?checked&access=" <> key
      | Just key <- target, flag "deployments" = "/deployments?access=" <> key
      | flag "servers" = "/host-keys#authorise"
      | Just key <- target, not (flag "overview") = "/?access=" <> key
      | otherwise = "/repository-access" <> overview
    inspect sess | branch = reviewBranch cfg (\dir -> Access.review cfg sess dir False)
                 | otherwise = Access.review cfg sess (appWorkDir cfg) migrating
    incomplete repo reason =
      respondHtmlWithHeaders respond status200 [("Cache-Control","no-store")] $
        adminPage cfg "/repository-access" "Repository access saved" $ do
          h1_ "Repository access saved"
          case repo of
            Nothing -> p_ "Hostenv could not check for further inputs."
            Just name -> p_ $ toHtml ("Hostenv couldn’t check which other repositories " <> name <> " needs." :: Text)
          p_ [class_ "alert"] (toHtml (T.takeWhile (/= '\n') reason))
          p_ "After fixing the problem, refresh the review. You don’t need to grant the same access again."
          a_ [href_ (uiPath cfg ("/repository-access" <> suffix))] "Refresh review"
          diagnostic reason
    display sess status errors = do
      result <- runExceptT (inspect sess)
      (projects,impact) <- withDb cfg $ \db -> (,) <$> loadProjects db <*> approvalImpact db
      respondHtmlWithHeaders respond status [("Cache-Control","no-store")] $ adminPage cfg "/repository-access" "Repository access" $ do
        forM_ errors $ \reason -> do
          p_ [class_ "alert"] (toHtml (T.takeWhile (/= '\n') reason))
          diagnostic reason
        when (flag "new") $ p_ [class_ "panel"] "The project declares further inputs. Review the additional permissions separately."
        let decision = case (result,target) of
              (Right review,Just key) -> case [e | e <- review.entries, Access.scope e.repo e.use == key] of
                [entry] -> Just review{Access.entries=[entry],Access.obsolete=[]}
                _ -> Nothing
              _ -> Nothing
            reconnect = do
              raw <- lookup "connection" (Wai.queryString req) >>= id
              either (const Nothing) readInt64 (TE.decodeUtf8' raw)
            focused = isJust decision || case (result, target, reconnect) of
              (Right _, Nothing, Just _) -> not bulk
              _ -> False
        case (result,decision) of
          (Left reason,_) -> p_ [class_ "alert"] (toHtml reason)
          (Right full,Just review) -> accessReview cfg sess suffix projects impact (Single back full.entries) review
          (Right review,Nothing) | target == Nothing -> accessReview cfg sess suffix projects impact
            (if bulk then Bulk back else maybe Overview Reconnect reconnect) review
          _ -> p_ [class_ "alert"] "This use has changed. Open the full review and check the current repositories."
        div_ [class_ "actions"] $ do
          let bulkReview = case (result,target) of (Right _,Nothing) -> bulk; _ -> False
          when (not focused && not bulkReview) $
            a_ [href_ (uiPath cfg back)] (if bulk || target /= Nothing then "Back without changes" else "Back to Projects")
          when (not bulk && not focused) $
            a_ [href_ (uiPath cfg ("/repository-access" <> allUses))] "Review all repositories"
          let failedCheck = case decision of
                Just review -> any (isJust . (.problem)) review.entries
                Nothing -> False
          when (not focused || failedCheck || not (null errors)) $
            a_ [href_ (uiPath cfg ("/repository-access" <> suffix))] "Refresh review"

handleIndex :: AppConfig -> AccessSetup -> Destination -> Wai.Application
handleIndex cfg (AccessSetup monitor _ job) destination req respond = do
  session <- getSessionInfo cfg req
  case session of
    Nothing -> respondRedirect respond cfg "/login"
    Just sess
      | sess.sessionUser.userRole /= "admin" -> respondHtml respond status403 (accessDeniedPage cfg)
      | otherwise -> do
          let params = Wai.queryString req
              number name = lookup name params >>= id >>= either (const Nothing) readInt64 . TE.decodeUtf8'
              deployment
                | elem ("automatic",Nothing) params = ReviewDeployment AutomaticDeployments
                | elem ("retry",Nothing) params = ReviewDeployment RetryDeployment
                | Just event <- number "move" = ReviewDeployment (RetryMove event)
                | Just event <- number "notice", Just generation <- number "generation" =
                    ReviewDeployment (DismissNotice event generation)
                | otherwise = Deployments
              screen | Projects <- destination, elem ("checked",Nothing) params = ConfigurationResult
                     | Deployments <- destination = deployment
                     | otherwise = destination
              receipt = case lookup "access" params of
                Just (Just key) | BSC.length key == 64, BSC.all (\c -> c `elem` ("0123456789abcdef" :: String)) key -> Just (TE.decodeUtf8 key)
                _ -> Nothing
          html <- dashboard cfg sess monitor job screen receipt
          respondHtmlWithHeaders respond status200 [("Cache-Control","no-store")] html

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
            then respondHtml respond status403 (errorPage cfg "Hostenv could not verify this form. Open Deployments and try again.")
            else case lookupParam "action" params of
              Just "check-repository" -> do
                _ <- checkForUpdates cfg Manual
                (_, current) <- deploymentIdentity cfg >>= reviewedKeyState cfg job
                let target
                      | lookupParam "return" params == Just "access" = "/host-keys?status#repository"
                      | Just PermissionRequired {} <- current.problem = "/#configuration-issue"
                      | otherwise = "/#repository"
                respondRedirect respond cfg target
              Just "resume" | Just key <- lookupParam "request" params ->
                retry $ \conn -> execute conn "UPDATE provider_request SET pause=NULL WHERE id=? AND pause IS NOT NULL" (Only key)
              Just "retry" -> case [value | ("scope",value) <- params] of
                ["provider"] -> retry retryProvider
                ["projects"] -> retry retryProjects
                _ -> respondHtml respond status400 (errorPage cfg "Open Deployments and review which deployments to retry.")
              Just "retry-move"
                | Just eventId <- lookupParam "event" params >>= readInt64
                , Just generation <- lookupParam "generation" params >>= readInt64 -> do
                    result <- withQueueSettings cfg $ \conn ->
                      execute conn
                        "UPDATE webhook_events SET cancelled_destination = NULL, move_review_generation = NULL, available_at = now() \
                        \WHERE id = ? AND generation = ? AND move_review_generation = generation"
                        (eventId, generation)
                    case result of
                      Right 1 -> respondRedirect respond cfg "/deployments"
                      Right _ -> respondHtml respond status409 (errorPage cfg "The saved push changed. Review the latest move on Deployments.")
                      Left msg -> respondHtml respond status409 (errorPage cfg msg)
              Just "dismiss-manual-notice"
                | Just eventId <- lookupParam "event" params >>= readInt64
                , Just generation <- lookupParam "generation" params >>= readInt64 -> do
                    result <- withQueueSettings cfg $ \conn ->
                      execute conn "DELETE FROM provider_project_manual_notice WHERE event_id = ? AND generation = ?" (eventId, generation)
                    either (respondHtml respond status409 . errorPage cfg) (const (respondRedirect respond cfg "/deployments")) result
              Just "setup-provider-webhook" -> do
                result <- setupProviderWebhook cfg sess cfg.appRepository
                either (respondHtml respond status409 . errorPage cfg) (const (respondRedirect respond cfg "/deployments")) result
              _ -> respondHtml respond status400 (errorPage cfg "Open Deployments and choose an action.")
  where
    -- A provider failure can clear or appear while a project retry is
    -- open. Never switch the reviewed scope when the form is submitted.
    retryProvider conn = execute conn
      "UPDATE provider_branch_deployment SET retry_at = now(), waiting_for_cleanup = false, access_scope = NULL WHERE (provider_url, provider_branch) = (?, ?) AND (waiting_for_cleanup OR retry_at > now())"
      (cfg.appRepository.url, cfg.appRepository.branch)
    retryProjects conn = execute_ conn
      "UPDATE webhook_events SET available_at = now(), waiting_for_cleanup = false, waiting_for_access = false, access_scope = NULL WHERE failure IS NOT NULL AND (waiting_for_cleanup OR (available_at > now() AND NOT waiting_for_host_key))"
    retry update = do
      result <- withQueueSettings cfg update
      case result of
        Right changed | changed > 0 -> respondRedirect respond cfg "/deployments"
        Right _ -> respondHtml respond status409 (errorPage cfg "These deployments are no longer waiting for a retry. Check the current queue on Deployments.")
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
          do
            now <- floor <$> getPOSIXTime
            let params = Wai.queryString req
                field key = lookup key params >>= id >>= either (const Nothing) Just . TE.decodeUtf8'
                saved = do
                  name <- field "saved"
                  outcome <- field "queued"
                  proof <- field "receipt"
                  if validReview secret now sess.sessionId (receipt name outcome) proof
                    then Just (KeySaved name (outcome == "yes"))
                    else Nothing
                -- Approval already checked sign-in. Repeating it here could
                -- trigger the server’s limit on failed SSH connections.
                observed = isJust saved || ("status", Nothing) `elem` params
            showKeys sess (if observed then observedAccess else checkAccess) status200 saved
      | otherwise -> do
          params <- parseForm <$> strictRequestBody req
          let field name = lookupParam name params
              comparison = case (field "manual", field "console") of
                (Just "confirmed", Nothing) -> Just ManualConfirmation
                (Nothing, Just value) -> Just (ConsoleFingerprint value)
                _ -> Nothing
          if field csrfFieldName /= Just sess.sessionCsrf
            then respondHtml respond status403 (errorPage cfg "This form is no longer valid. Open Servers and try again.")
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
                            pure $ case resumed of
                              Left reason -> Left ("Hostenv saved the host key for " <> target.node <>
                                " but couldn’t retry waiting deployments. Check Deployments. " <> reason)
                              Right jobs -> Right (KeySaved target.node (not (null jobs)))
                  _ -> pure (Left "Compare the complete fingerprint before approving a host key.")
                case result of
                  Left err -> showKeys sess checkAccess status409 (Just (Message err))
                  Right (KeySaved name queued) -> do
                    now <- floor <$> getPOSIXTime
                    let outcome = if queued then "yes" else "no"
                        proof = reviewToken secret now sess.sessionId (receipt name outcome)
                    respondRedirect respond cfg ("/host-keys" <> TE.decodeUtf8 (renderSimpleQuery True
                      [("saved",TE.encodeUtf8 name),("queued",TE.encodeUtf8 outcome),("receipt",TE.encodeUtf8 proof)]))
                  Right msg -> showKeys sess observedAccess status200 (Just msg)
  where
    -- Only display confirmation for a successful save in this session.
    -- Refreshing the result must not submit a second key decision.
    receipt name queued = "saved:" <> queued <> ":" <> name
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
            then respondRedirect respond cfg "/host-keys#authorise"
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
              [(pin, repo)] -> do
                replacement <- replacementFor cfg sess pin repo
                respondHtml respond status200 (registerProjectPage cfg sess pin repo replacement)
              _ -> respondHtml respond status404 (errorPage cfg "No GitLab project is available for this pin. Open the projects page and review the current pins.")
      | otherwise -> do
          params <- parseForm <$> strictRequestBody req
          if lookupParam csrfFieldName params /= Just sess.sessionCsrf
            then respondHtml respond status403 (errorPage cfg "This form is no longer valid. Open the projects page and try again.")
            else case (lookupParam "pin" params, lookupParam "host" params, lookupParam "repository" params) of
              (Just pin, Just host, Just repo) -> do
                let number key = lookupParam key params >>= readInt64
                    replacement = (,) <$> number "previous" <*> number "replacement"
                result <- registerPinnedProject cfg sess pin (host, repo) replacement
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
            Right repos -> do
              review <- runExceptT (Access.review cfg sess (appWorkDir cfg) False)
              case review of
                Left reason -> respondHtml respond status409 (errorPage cfg reason)
                Right current -> respondHtml respond status200 (addProjectPage cfg sess current.version repos)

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
                      result <- addProjectFlow cfg sess repoId orgInput projectInput (lookupParam "branch" params) (lookupParam "approve" params)
                      case result of
                        Left msg -> respondHtml respond status500 $ adminPage cfg "/" "Could not add project" $ do
                          p_ [class_ "alert"] (toHtml msg)
                          a_ [href_ (uiPath cfg "/repository-access")] "Review repository access"
                          p_ "If the project needs other private repositories, review their permissions and add the project again with the same name and branch."
                          a_ [href_ (uiPath cfg "/add-project")] "Back to Add project"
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
