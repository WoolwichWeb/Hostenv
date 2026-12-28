{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}

module Hostenv.Provider.Gitlab
  ( GitlabTokenResponse(..)
  , GitlabUser(..)
  , GitlabProject(..)
  , GitlabHook(..)
  , requireManager
  , requireSecrets
  , selectGitlabHost
  , createOauthState
  , consumeOauthState
  , oauthRedirectUri
  , exchangeOAuthCode
  , accessGitlabConnection
  , userGitlabConnection
  , fetchGitlabUser
  , loadUserProjects
  , fetchGitlabProjects
  , fetchGitlabProject
  , fetchGitlabProjectByPath
  , updateGitlabWebhookUrl
  , ensureGitlabWebhook
  , upsertUserSession
  ) where

import Control.Applicative ((<|>))
import Control.Exception (IOException, fromException, try)
import Data.Aeson (FromJSON (..), (.:))
import qualified Data.Aeson as A
import Data.Aeson.Types (parseMaybe)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BL
import Data.Char (isControl)
import Data.Int (Int64)
import Data.Maybe (listToMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Data.Time (addUTCTime, getCurrentTime)
import Network.HTTP.Client.TLS (tlsManagerSettings)
import Network.HTTP.Client (newManager, managerRetryableException, HttpException(..), HttpExceptionContent(..), Manager, Request (..), RequestBody (..), httpLbs, parseRequest, responseBody, responseStatus, responseTimeoutMicro)
import Network.HTTP.Types (Status, methodPost, statusCode)
import Network.HTTP.Types.URI (renderSimpleQuery, urlEncode)
import qualified Network.TLS as TLS
import qualified Network.Wai as Wai
import System.IO.Error (ioeGetErrorString, isDoesNotExistError)

import Hostenv.Provider.Config (AppConfig(..), InitialAdmin(..), uiPath)
import Hostenv.Provider.Storage (SessionInfo(..), User(..), requireDB, databaseResult)
import Hostenv.Provider.DB (Login(..), Problem(Denied))
import qualified Hostenv.Provider.DB.Accounts as Accounts
import qualified Hostenv.Provider.DB.Service as DB
import Hostenv.Provider.Service (GitlabSecrets(..))
import Hostenv.Provider.Util (randomToken, readInt64)


requireSecrets :: AppConfig -> Either Text GitlabSecrets
requireSecrets cfg =
  let AppConfig { appGitlabSecrets = secrets } = cfg
   in case secrets of
    Just s -> Right s
    Nothing -> Left "GitLab sign-in is not configured for this provider."

requireManager :: AppConfig -> IO Manager
requireManager cfg =
  let AppConfig { appHttpManager = manager } = cfg
   in case manager of
    Just mgr -> pure mgr
    Nothing -> error "HTTP manager not configured"

selectGitlabHost :: AppConfig -> Wai.Request -> Maybe Text
selectGitlabHost cfg req =
  case lookup "host" (Wai.queryString req) >>= id of
    Nothing ->
      let AppConfig { appGitlabHosts = hosts } = cfg
       in listToMaybe hosts
    Just hostRaw ->
      let host = TE.decodeUtf8 hostRaw
          AppConfig { appGitlabHosts = hosts } = cfg
       in if host `elem` hosts then Just host else Nothing

createOauthState :: AppConfig -> Text -> IO Text
createOauthState cfg host = do
  state <- randomToken 18
  now <- getCurrentTime
  let expires = addUTCTime (60 * 10) now
  requireDB (Accounts.rememberState cfg.appDatabase state host expires)
  pure state

consumeOauthState :: AppConfig -> Text -> IO (Maybe Text)
consumeOauthState cfg state = requireDB (Accounts.consumeState cfg.appDatabase state)

oauthRedirectUri :: AppConfig -> Text
oauthRedirectUri cfg =
  let AppConfig { appUiBaseUrl = baseUrl } = cfg
   in baseUrl <> uiPath cfg "/oauth/gitlab/callback"

exchangeOAuthCode :: AppConfig -> Text -> Text -> IO (Either Text GitlabTokenResponse)
exchangeOAuthCode cfg host code =
  fmap (either (Left . snd . oauthFailureDetails host) Right) $
    requestOAuthToken cfg host (oauthRedirectUri cfg)
      [("grant_type", "authorization_code"), ("code", TE.encodeUtf8 code)]

data OAuthFailure = OAuthGrantRejected | OAuthRequestFailed Bool Text | NoReply Text

oauthFailureDetails :: Text -> OAuthFailure -> (Bool, Text)
oauthFailureDetails host OAuthGrantRejected = (False, reconnectGitlab host)
oauthFailureDetails _ (OAuthRequestFailed retry message) = (retry, message)
oauthFailureDetails _ (NoReply detail) = (False, detail)

requestOAuthToken :: AppConfig -> Text -> Text -> [(BS.ByteString, BS.ByteString)] -> IO (Either OAuthFailure GitlabTokenResponse)
requestOAuthToken cfg host redirect fields = do
  case requireSecrets cfg of
    Left err -> pure (Left (OAuthRequestFailed False err))
    Right _ | host `notElem` cfg.appGitlabHosts ->
      pure (Left (OAuthRequestFailed False ("GitLab sign-in for " <> host <> " is disabled. Check the provider's gitlabHosts setting.")))
    Right secrets -> do
      let GitlabSecrets { gitlabClientId = clientId, gitlabClientSecret = clientSecret } = secrets
      manager <- requireManager cfg
      let params = fields <>
            [ ("client_id", TE.encodeUtf8 clientId)
            , ("client_secret", TE.encodeUtf8 clientSecret)
            , ("redirect_uri", TE.encodeUtf8 redirect)
            ]
      result <- try $ do
        initialReq <- parseRequest (T.unpack ("https://" <> host <> "/oauth/token"))
        httpLbs (initialReq
          { method = methodPost
          , requestHeaders = [("Content-Type", "application/x-www-form-urlencoded")]
          , requestBody = RequestBodyLBS (BL.fromStrict (renderSimpleQuery False params))
          , redirectCount = 0
          , responseTimeout = responseTimeoutMicro (15 * 1000000)
          }) manager
      pure $ case result of
        Left failure -> Left (NoReply (snd (oauthFailureDetails host (oauthTransportFailure host failure))))
        Right resp
          | isSuccessStatus (responseStatus resp) ->
              case A.eitherDecode' (responseBody resp) of
                Left _ -> Left (NoReply (host <> " returned an unreadable OAuth token. Sign in to Hostenv again."))
                Right token -> Right token
          | statusCode (responseStatus resp) == 400
          , Just ("invalid_grant" :: Text) <- A.decode (responseBody resp) >>= parseMaybe (A.withObject "OAuth error" (.: "error")) ->
              Left OAuthGrantRejected
          -- A gateway error can arrive after GitLab spent the refresh
          -- token. Only a definite refusal permits another use.
          | let code = statusCode (responseStatus resp)
          , code >= 500 || code == 408
          , Just ("temporarily_unavailable" :: Text) /= (A.decode (responseBody resp) >>= parseMaybe (A.withObject "OAuth error" (.: "error"))) ->
              Left (NoReply (host <> " returned HTTP " <> T.pack (show code) <> " without confirming the token exchange. Sign in again."))
          | otherwise ->
              let status = statusCode (responseStatus resp)
                  retry = status >= 500 || status == 429
                  action = if retry then "Try again shortly." else "Check the GitLab OAuth application settings, then sign in again."
              in Left (OAuthRequestFailed retry (host <> " rejected the OAuth token request (HTTP " <> T.pack (show status) <> "). " <> action))

-- HTTP exceptions can contain the request or response body. Render only the
-- transport diagnostic, without OAuth credentials or untrusted response data.
oauthTransportFailure :: Text -> HttpException -> OAuthFailure
oauthTransportFailure host failure = case failure of
  InvalidUrlException _ _ -> badHost "The GitLab address is invalid."
  HttpExceptionRequest _ reason -> case reason of
    InvalidDestinationHost _ -> badHost "The GitLab address is invalid."
    ConnectionTimeout -> retry "The connection timed out."
    ResponseTimeout -> retry "GitLab did not respond in time."
    ConnectionFailure cause -> connectionError cause
    InternalException cause -> connectionError cause
    TlsNotSupported -> configure "HTTPS is unavailable. Check the service's TLS configuration."
    InvalidProxyEnvironmentVariable _ _ -> configure "The HTTPS proxy address is invalid. Check the service's proxy settings."
    InvalidProxySettings _ -> configure "The HTTPS proxy settings are invalid. Check the service's proxy settings."
    ProxyConnectException _ _ status ->
      configure ("The HTTPS proxy refused the connection (HTTP " <> T.pack (show (statusCode status)) <> "). Check the service's proxy settings.")
    _ -> retry "The connection ended without a usable HTTP response."
  where
    context = "Could not request an OAuth token from " <> host <> ". "
    retry reason = OAuthRequestFailed True (context <> reason <> " Try again shortly.")
    configure reason = OAuthRequestFailed False (context <> reason)
    badHost reason = configure (reason <> " Check gitlabHosts and DNS on the server.")
    connectionError cause
      | Just (TLS.HandshakeFailed tlsError) <- fromException cause = case tlsError of
          TLS.Error_EOF -> retry "The connection closed during the TLS handshake."
          TLS.Error_TCP_Terminate -> retry "The connection closed during the TLS handshake."
          TLS.Error_Protocol _ alert -> badTls ("TLS handshake failed (" <> T.pack (show alert) <> ").")
          TLS.Error_Certificate _ -> badTls "TLS certificate validation failed."
          _ -> badTls "The TLS handshake failed."
      | Just err <- fromException cause
      , let detail = T.pack (ioeGetErrorString (err :: IOException))
      , isDoesNotExistError err =
          if T.isInfixOf "temporary" (T.toLower detail)
            then retry "DNS lookup failed temporarily."
            else badHost "DNS could not resolve the GitLab hostname."
      | otherwise = retry "Could not establish or keep a connection to GitLab."
    badTls reason = configure (reason <> " Check GitLab's certificate and the trusted certificates on this server.")

reconnectGitlab :: Text -> Text
reconnectGitlab host = "Hostenv could not renew GitLab access for " <> host <> ". Sign in to Hostenv again with the connected GitLab account."

userGitlabConnection :: AppConfig -> Int -> Maybe Text -> IO (Either Text (Text, Text))
userGitlabConnection cfg user host = do
  connection <- requireDB (Accounts.lookupConnection cfg.appDatabase (Login user) host)
  case connection of
    Just (gitHost, ident) -> fmap (either (Left . snd) (Right . (,) gitHost)) (accessGitlabConnection cfg ident)
    Nothing -> pure (Left "No GitLab connection is available. Sign in to Hostenv again with the account that can access the repository.")

-- A disposable check may be killed at any time. Ask the worker to renew
-- an expiring connection, then read the committed replacement.
accessGitlabConnection :: AppConfig -> Int -> IO (Either (Bool, Text) Text)
accessGitlabConnection cfg ident = do
  saved <- current
  case saved of
    Accounts.Current token -> pure (Right token)
    Accounts.Reconnect host -> pure (Left (False,reconnectGitlab host))
    Accounts.Missing -> pure (Left (False,"This GitLab connection is no longer available. Sign in to Hostenv again."))
    Accounts.Expiring conn version host scopes redirect -> do
      result <- case cfg.appRequestRenewal of
        Just renew -> renew ident
        Nothing -> do
          renewed <- Accounts.renew cfg.appDatabase conn version (rotate host scopes redirect)
          case renewed of
            Left Denied -> pure (Left (True,"GitLab access will be renewed on the server responsible for deployments. Check the move notice on Projects."))
            _ -> do
              outcome <- requireDB (pure renewed)
              pure $ case outcome of
                Accounts.Renewed -> Right ()
                Accounts.AlreadyRenewed -> Right ()
                Accounts.Refused retry reason -> Left (retry,reason)
                _ -> Left (False,reconnectGitlab host)
      case result of
        Left failure -> pure (Left failure)
        Right () -> do
          updated <- current
          pure $ case updated of
            Accounts.Current token -> Right token
            _ -> Left (True,"The GitLab connection changed during renewal. Try the check again.")
  where
    current = requireDB (Accounts.accessToken cfg.appDatabase ident)
    rotate host scopes redirect refresh = do
      fresh <- requestOAuthToken cfg host redirect
        [("grant_type","refresh_token"),("refresh_token",TE.encodeUtf8 refresh)]
      now <- getCurrentTime
      pure $ case fresh of
        Right response | Just next <- response.tokenRefreshToken
                       , Just seconds <- response.tokenExpiresIn ->
          Accounts.Rotated (Accounts.Credentials response.tokenAccessToken (Just next)
            (Just (addUTCTime (fromIntegral seconds) now))
            (if T.null response.tokenScope then scopes else response.tokenScope) (Just redirect))
        Left OAuthGrantRejected -> Accounts.Rejected
        Left (OAuthRequestFailed retry reason) -> Accounts.NotProcessed retry reason
        _ -> Accounts.Uncertain

fetchGitlabUser :: AppConfig -> Text -> Text -> IO (Either Text GitlabUser)
fetchGitlabUser cfg host token = do
  manager <- requireManager cfg
  req <- parseRequest (T.unpack ("https://" <> host <> "/api/v4/user"))
  let req' = req { redirectCount = 0, requestHeaders = [("Authorization", TE.encodeUtf8 ("Bearer " <> token))] }
  resp <- httpLbs req' manager
  if isSuccessStatus (responseStatus resp)
    then case A.eitherDecode' (responseBody resp) of
      Left err -> pure (Left (T.pack err))
      Right user -> pure (Right user)
    else pure (Left "Could not load your GitLab account. Sign out, then sign in again.")

loadUserProjects :: AppConfig -> SessionInfo -> IO (Either Text [GitlabProject])
loadUserProjects cfg sess = do
  let SessionInfo { sessionUser = User { userId = userIdVal } } = sess
  credential <- userGitlabConnection cfg userIdVal Nothing
  case credential of
    Left failure -> pure (Left failure)
    Right (host, token) -> fetchGitlabProjects cfg host token

fetchGitlabProjects :: AppConfig -> Text -> Text -> IO (Either Text [GitlabProject])
fetchGitlabProjects cfg host token = do
  manager <- requireManager cfg
  req <- parseRequest (T.unpack ("https://" <> host <> "/api/v4/projects?membership=true&per_page=100&simple=true"))
  let req' = req { redirectCount = 0, requestHeaders = [("Authorization", TE.encodeUtf8 ("Bearer " <> token))] }
  resp <- httpLbs req' manager
  if isSuccessStatus (responseStatus resp)
    then case A.eitherDecode' (responseBody resp) of
      Left err -> pure (Left (T.pack err))
      Right projects -> pure (Right projects)
    else pure (Left "Could not load your GitLab projects. Try again.")

fetchGitlabProject :: AppConfig -> Text -> Text -> Int64 -> IO (Either Text GitlabProject)
fetchGitlabProject cfg host token repoId =
  fetchGitlabProjectAt cfg host token (T.pack (show repoId))

fetchGitlabProjectByPath :: AppConfig -> Text -> Text -> Text -> IO (Either Text GitlabProject)
fetchGitlabProjectByPath cfg host token path =
  fetchGitlabProjectAt cfg host token (TE.decodeUtf8 (urlEncode False (TE.encodeUtf8 path)))

fetchGitlabProjectAt :: AppConfig -> Text -> Text -> Text -> IO (Either Text GitlabProject)
fetchGitlabProjectAt cfg host token projectRef = do
  manager <- requireManager cfg
  req <- parseRequest (T.unpack ("https://" <> host <> "/api/v4/projects/" <> projectRef))
  let req' = req { redirectCount = 0, requestHeaders = [("Authorization", TE.encodeUtf8 ("Bearer " <> token))] }
  resp <- httpLbs req' manager
  if isSuccessStatus (responseStatus resp)
    then case A.eitherDecode' (responseBody resp) of
      Left err -> pure (Left (T.pack err))
      Right project -> pure (Right project)
    else pure (Left "Could not load the selected GitLab project. Try again.")

ensureGitlabWebhook :: AppConfig -> Text -> Text -> Int64 -> Maybe Text -> [Text] -> Text -> Text -> Bool -> IO (Either Text GitlabHook)
ensureGitlabWebhook cfg host token repoId savedId previous url secret tagPushes = do
  result <- try $ case traverse readInt64 savedId of
    Nothing -> pure (Left "Hostenv could not read the saved GitLab webhook ID. Check the registered webhook under Settings → Webhooks in GitLab.")
    Just Nothing | null previous -> snd <$> save Nothing
                 | otherwise -> reconcile 1 []
    Just hookId -> do
      (status, saved) <- save hookId
      if statusCode status == 404 then reconcile 1 [] else pure saved
  pure $ case result of
    Left (_ :: HttpException) -> Left "Hostenv could not confirm the webhook in GitLab. Retry setup for this repository to check for an existing webhook."
    Right saved -> saved
  where
    -- A lost POST response can leave a working hook without a local ID.
    -- Check every page before deciding whether a new hook is needed.
    reconcile :: Int -> [Int64] -> IO (Either Text GitlabHook)
    reconcile page matches = do
      manager <- requireManager cfg
      req <- parseRequest ("https://" <> T.unpack host <> "/api/v4/projects/" <> show repoId <> "/hooks?per_page=100&page=" <> show page)
      resp <- httpLbs (req { redirectCount = 0, requestHeaders = [("Authorization", TE.encodeUtf8 ("Bearer " <> token))] }) manager
      case A.decode (responseBody resp) of
        Just hooks | isSuccessStatus (responseStatus resp) -> do
          let found = matches <> [ident | GitlabHook ident address <- hooks, address `elem` (url : previous)]
          case found of
            _:_:_ -> pure (Left "Several GitLab webhooks match this registration. Check Settings → Webhooks in GitLab, keep one matching hook and retry setup for this repository.")
            _ | length hooks == 100 -> reconcile (page + 1) found
            _ -> snd <$> save (listToMaybe found)
        _ -> pure (Left ("Could not check existing GitLab webhooks (HTTP " <> T.pack (show (statusCode (responseStatus resp))) <>
          "). Check access to Settings → Webhooks in GitLab and retry setup for this repository."))

    save existing = do
      (status, body) <- writeGitlabWebhook cfg host token repoId existing $
        webhookUrlFields url secret <>
        [ ("push_events", "true")
        , ("tag_push_events", if tagPushes then "true" else "false")
        , ("enable_ssl_verification", "true")
        ]
      pure (status, if isSuccessStatus status
        then either (Left . T.pack) Right (A.eitherDecode' body)
        else Left ("GitLab could not " <> maybe "create" (const "update") existing <> " the project webhook (HTTP "
          <> T.pack (show (statusCode status)) <> "). " <> webhookRecovery token secret status body))

-- A retry targets the same hook, including when the previous request timed out.
-- Send its secret with the URL because GitLab clears it when the address changes.
updateGitlabWebhookUrl :: AppConfig -> Text -> Text -> Int64 -> Int64 -> Text -> Text -> IO (Either (Bool, Text) ())
updateGitlabWebhookUrl cfg host token repoId hookId url secret = do
  result <- try (writeGitlabWebhook cfg host token repoId (Just hookId) (webhookUrlFields url secret))
  pure $ case result of
    Left (HttpExceptionRequest _ reason) ->
      Left (True, "The request to change the webhook address did not complete. Hostenv will try again. " <> safeDetail token secret (T.pack (show reason)))
    Left (InvalidUrlException _ _) -> Left (False, "Hostenv could not read the repository's GitLab address. Check the address before setting up its webhook again.")
    Right (status, body)
      | isSuccessStatus status -> case A.eitherDecode' body of
          Right (GitlabHook confirmedId confirmedUrl) | confirmedId == hookId && confirmedUrl == url -> Right ()
          _ -> Left (True, "GitLab did not confirm the new address. Check the webhook under Settings → Webhooks in GitLab.")
      | otherwise ->
          let code = statusCode status
           in Left (code `elem` [408, 425, 429, 500, 502, 503, 504],
             "GitLab could not update the webhook (HTTP " <> T.pack (show code) <> "). " <> webhookRecovery token secret status body)

webhookUrlFields :: Text -> Text -> [(BS.ByteString, BS.ByteString)]
webhookUrlFields url secret = [("url", TE.encodeUtf8 url), ("token", TE.encodeUtf8 secret)]

writeGitlabWebhook :: AppConfig -> Text -> Text -> Int64 -> Maybe Int64 -> [(BS.ByteString, BS.ByteString)] -> IO (Status, BL.ByteString)
writeGitlabWebhook cfg host token repoId existing params = do
  -- Replaying a POST after a dropped connection can create a second hook
  -- before the caller has a chance to check which address GitLab saved.
  manager <- case existing of
    Nothing -> newManager tlsManagerSettings { managerRetryableException = const False }
    Just _ -> requireManager cfg
  let endpoint = "https://" <> host <> "/api/v4/projects/" <> T.pack (show repoId)
        <> "/hooks" <> maybe "" (("/" <>) . T.pack . show) existing
  req <- parseRequest (T.unpack endpoint)
  let req' = req
        { method = maybe methodPost (const "PUT") existing
        , requestHeaders = [("Authorization", TE.encodeUtf8 ("Bearer " <> token)), ("Content-Type", "application/x-www-form-urlencoded")]
        , requestBody = RequestBodyLBS (BL.fromStrict (renderSimpleQuery False params))
        , redirectCount = 0
        , responseTimeout = responseTimeoutMicro 10000000
        }
  resp <- httpLbs req' manager
  pure (responseStatus resp, responseBody resp)

webhookRecovery :: Text -> Text -> Status -> BL.ByteString -> Text
webhookRecovery token secret status body
  | statusCode status == 401 = "Sign out, then sign in again and retry."
  | statusCode status == 403 = "Check that your GitLab account can manage webhooks for this repository, then sign in again and retry."
  | statusCode status == 404 = "Check that the webhook still exists and that the connected account can manage it in GitLab."
  | elem (statusCode status) [400, 422] =
      maybe "" (<> " ") validationDetail
        <> "Check the webhook address and your GitLab instance’s webhook settings before retrying."
  | statusCode status >= 500 = "Try again when GitLab is available."
  | otherwise = "Check the repository and webhook settings in GitLab before retrying."
  where
    validationDetail = do
      payload <- A.decode body
      detail <- parseMaybe (A.withObject "GitLab webhook error" $ \o ->
        o .: "message" <|> (o .: "message" >>= A.withObject "validation errors" (\fields ->
          T.intercalate "; " <$> fields .: "url")) <|> o .: "error") payload
      pure (safeDetail token secret detail)

safeDetail :: Text -> Text -> Text -> Text
safeDetail token secret = T.take 1000 . T.map (\c -> if isControl c then ' ' else c) . redact secret . redact token
  where
    redact value
      | T.null value = id
      | otherwise = T.replace value "[redacted]"


-- GitLab JSON types

data GitlabTokenResponse = GitlabTokenResponse
  { tokenAccessToken :: Text
  , tokenScope :: Text
  , tokenRefreshToken :: Maybe Text
  , tokenExpiresIn :: Maybe Int
  }

instance FromJSON GitlabTokenResponse where
  parseJSON = A.withObject "GitlabTokenResponse" $ \o ->
    GitlabTokenResponse
      <$> o .: "access_token"
      <*> (o A..:? "scope" A..!= "")
      <*> o A..:? "refresh_token"
      <*> o A..:? "expires_in"


data GitlabUser = GitlabUser
  { glUserId :: Int64
  , glUserUsername :: Text
  , glUserName :: Text
  } deriving (Eq, Show)

instance FromJSON GitlabUser where
  parseJSON = A.withObject "GitlabUser" $ \o ->
    GitlabUser
      <$> o .: "id"
      <*> o .: "username"
      <*> o .: "name"


data GitlabProject = GitlabProject
  { glProjectId :: Int64
  , glProjectPath :: Text
  , glProjectHttpUrl :: Text
  , glProjectName :: Text
  , glDefaultBranch :: Maybe Text
  } deriving (Eq, Show)

instance FromJSON GitlabProject where
  parseJSON = A.withObject "GitlabProject" $ \o ->
    GitlabProject
      <$> o .: "id"
      <*> o .: "path_with_namespace"
      <*> o .: "http_url_to_repo"
      <*> o .: "name"
      <*> o A..:? "default_branch"


data GitlabHook = GitlabHook
  { glHookId :: Int64
  , glHookUrl :: Text
  } deriving (Eq, Show)

instance FromJSON GitlabHook where
  parseJSON = A.withObject "GitlabHook" $ \o ->
    GitlabHook
      <$> o .: "id"
      <*> o .: "url"


upsertUserSession :: AppConfig -> Text -> GitlabUser -> GitlabTokenResponse -> IO (Either Text SessionInfo)
upsertUserSession cfg host glUser token = do
  sid <- randomToken 24
  csrf <- randomToken 16
  now <- getCurrentTime
  let InitialAdmin issuer username = cfg.appInitialAdmin
      session = Accounts.Session sid csrf (addUTCTime (60 * 60 * 24 * 7) now)
      expiry = (\seconds -> addUTCTime (fromIntegral seconds) now) <$> token.tokenExpiresIn
      credentials = Accounts.Credentials token.tokenAccessToken token.tokenRefreshToken expiry token.tokenScope (Just (oauthRedirectUri cfg))
      user = Accounts.Identity host glUser.glUserId glUser.glUserUsername glUser.glUserName
  result <- Accounts.signIn cfg.appDatabase (Accounts.InitialAdmin issuer username) user session credentials
  case result of
    Left Denied -> pure (Left "While the service is moving, sign in with the GitLab administrator account that connected the provider repository if you need to renew access.")
    Left problem -> databaseResult (pure (Left problem))
    Right _ -> do
      saved <- requireDB (DB.sessionInfo cfg.appDatabase sid)
      pure (maybe (Left "Could not find the new GitLab session. Sign in again.") Right saved)

isSuccessStatus :: Status -> Bool
isSuccessStatus st = statusCode st >= 200 && statusCode st < 300
