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
  , readGitlabConnections
  , restoreGitlabConnections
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
import Control.Monad (void, when)
import Data.Aeson (FromJSON (..), (.:))
import qualified Data.Aeson as A
import Data.Aeson.Types (parseMaybe)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BL
import Data.Char (isAsciiUpper, isControl, toLower)
import Data.Int (Int64)
import Data.Maybe (listToMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Data.Time (addUTCTime, getCurrentTime)
import Database.PostgreSQL.Simple (Connection, Only (..), execute, query, query_, withTransaction)
import Network.HTTP.Client.TLS (tlsManagerSettings)
import Network.HTTP.Client (newManager, managerRetryableException, HttpException(..), HttpExceptionContent(..), Manager, Request (..), RequestBody (..), httpLbs, parseRequest, responseBody, responseStatus, responseTimeoutMicro)
import Network.HTTP.Types (Status, methodPost, statusCode)
import Network.HTTP.Types.URI (renderSimpleQuery, urlEncode)
import qualified Network.TLS as TLS
import qualified Network.Wai as Wai
import System.IO.Error (ioeGetErrorString, isDoesNotExistError)

import Hostenv.Provider.Config (AppConfig(..), InitialAdmin(..), ProviderRepository(..), uiPath)
import Hostenv.Provider.DB (SessionInfo(..), User(..), createSession, lockQueueState, queuePausedMessage, repositoryChangesAllowed, withDb)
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
  withDb cfg $ \conn -> do
    _ <- execute conn "INSERT INTO oauth_states (state, git_host, expires_at) VALUES (?, ?, ?)" (state, host, expires)
    pure state

consumeOauthState :: AppConfig -> Text -> IO (Maybe Text)
consumeOauthState cfg state = withDb cfg $ \conn -> do
  rows <- query conn "DELETE FROM oauth_states WHERE state = ? RETURNING git_host, expires_at > now()" (Only state)
  case rows of
    [(host, True)] -> pure (Just host)
    _ -> pure Nothing

oauthRedirectUri :: AppConfig -> Text
oauthRedirectUri cfg =
  let AppConfig { appUiBaseUrl = baseUrl } = cfg
   in baseUrl <> uiPath cfg "/oauth/gitlab/callback"

exchangeOAuthCode :: AppConfig -> Text -> Text -> IO (Either Text GitlabTokenResponse)
exchangeOAuthCode cfg host code =
  fmap (either (Left . snd . oauthFailureDetails host) Right) $
    requestOAuthToken cfg host (oauthRedirectUri cfg)
      [("grant_type", "authorization_code"), ("code", TE.encodeUtf8 code)]

data OAuthFailure = OAuthGrantRejected | OAuthRequestFailed Bool Text

oauthFailureDetails :: Text -> OAuthFailure -> (Bool, Text)
oauthFailureDetails host OAuthGrantRejected = (False, reconnectGitlab host)
oauthFailureDetails _ (OAuthRequestFailed retry message) = (retry, message)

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
        Left failure -> Left (oauthTransportFailure host failure)
        Right resp
          | isSuccessStatus (responseStatus resp) ->
              case A.eitherDecode' (responseBody resp) of
                Left _ -> Left (OAuthRequestFailed False (host <> " returned an unreadable OAuth token. Sign in to Hostenv again."))
                Right token -> Right token
          | statusCode (responseStatus resp) == 400
          , Just ("invalid_grant" :: Text) <- A.decode (responseBody resp) >>= parseMaybe (A.withObject "OAuth error" (.: "error")) ->
              Left OAuthGrantRejected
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

userGitlabConnection :: AppConfig -> Connection -> Int -> Maybe Text -> IO (Either Text (Text, Text))
userGitlabConnection cfg conn user host = do
  rows <- query conn
    "SELECT git_host, id FROM gitlab_tokens WHERE user_id = ? AND project_id IS NULL \
    \AND git_host = COALESCE(?, git_host) ORDER BY id DESC LIMIT 1"
    (user, host)
  case rows of
    [(gitHost, ident)] -> fmap (either (Left . snd) (Right . (,) gitHost)) (accessGitlabConnection cfg conn ident)
    _ -> pure (Left "No GitLab connection is available. Sign in to Hostenv again with the account that can access the repository.")

-- GitLab replaces both tokens on refresh. Lock the connection so concurrent
-- requests reuse the replacement, and share the queue lock with the handoff.
accessGitlabConnection :: AppConfig -> Connection -> Int -> IO (Either (Bool, Text) Text)
-- A disposable check may be killed at any time. Ask the worker to renew
-- an expiring connection, then read the committed replacement from the DB.
accessGitlabConnection cfg conn ident | Just renew <- cfg.appRequestRenewal = do
  let current = query conn
        "SELECT token FROM gitlab_tokens WHERE id=? AND project_id IS NULL \
        \AND (expires_at IS NULL OR expires_at > clock_timestamp() + interval '30 seconds')" (Only ident)
  rows <- current
  case rows of
    [Only token] -> pure (Right token)
    _ -> do
      result <- renew ident
      case result of
        Left problem -> pure (Left problem)
        Right () -> do
          updated <- current
          pure $ case updated of
            [Only token] -> Right token
            _ -> Left (True,"The GitLab connection changed during renewal. Try the check again.")
accessGitlabConnection cfg conn ident = withTransaction conn $ do
  _ <- lockQueueState conn
  rows <- query conn
    "SELECT git_host, token, scopes, refresh_token, oauth_redirect_uri, \
    \COALESCE(expires_at <= clock_timestamp() + interval '30 seconds', FALSE) \
    \FROM gitlab_tokens WHERE id = ? AND project_id IS NULL FOR UPDATE"
    (Only ident)
  case rows of
    [(_, token, _, _, _, False)] -> pure (Right token)
    [(host, _, scopes, Just refresh, Just redirect, True)] -> do
      owner <- canRefreshOAuth conn
      if owner
        then do
          fresh <- requestOAuthToken cfg host redirect
            [("grant_type", "refresh_token"), ("refresh_token", TE.encodeUtf8 refresh)]
          case fresh of
            Right response | Just nextRefresh <- response.tokenRefreshToken
                           , Just seconds <- response.tokenExpiresIn -> do
                void $ execute conn
                  "UPDATE gitlab_tokens SET token = ?, refresh_token = ?, scopes = ?, \
                  \expires_at = clock_timestamp() + ? * interval '1 second', updated_at = clock_timestamp() WHERE id = ?"
                  (response.tokenAccessToken, nextRefresh, if T.null response.tokenScope then scopes else response.tokenScope, seconds, ident)
                pure (Right response.tokenAccessToken)
            Right _ -> pure (Left (False, reconnectGitlab host))
            Left OAuthGrantRejected -> do
              void (execute conn "UPDATE gitlab_tokens SET refresh_token = NULL, updated_at = clock_timestamp() WHERE id = ?" (Only ident))
              pure (Left (False, reconnectGitlab host))
            Left failure -> pure (Left (oauthFailureDetails host failure))
        else pure (Left (True, "GitLab access will be renewed on the server responsible for deployments. Check the move notice on Projects."))
    [(host, _, _, _, _, True)] -> pure (Left (False, reconnectGitlab host))
    _ -> pure (Left (False, "This GitLab connection is no longer available. Sign in to Hostenv again."))

canRefreshOAuth :: Connection -> IO Bool
canRefreshOAuth conn = do
  rows <- query_ conn
    "SELECT NOT EXISTS (SELECT FROM provider_handoff_source WHERE phase = 'transferred') \
    \AND NOT EXISTS (SELECT FROM provider_handoff_destination WHERE NOT owned)"
  pure (rows == [Only True])

-- The source may renew an access token after the database snapshot. Send the
-- current grants with the ownership receipt, once the source has stopped
-- refreshing them. The receipt travels over the private deployment SSH link.
readGitlabConnections :: Connection -> IO (Either Text A.Value)
readGitlabConnections conn = do
  rows <- query_ conn
    "SELECT COALESCE(jsonb_agg(to_jsonb(credential)), '[]'::jsonb)::text FROM ( \
    \SELECT DISTINCT ON (user_id, git_host) user_id, git_host, token, scopes, \
    \refresh_token, expires_at, oauth_redirect_uri, created_at, updated_at \
    \FROM gitlab_tokens WHERE project_id IS NULL AND user_id IS NOT NULL \
    \ORDER BY user_id, git_host, id DESC) AS credential"
  pure $ case rows of
    [Only payload] | Just grants <- A.decodeStrict' (TE.encodeUtf8 payload) -> Right grants
    _ -> Left "Could not read the GitLab connections on the old server. Check its database before continuing the move."

restoreGitlabConnections :: Connection -> A.Value -> IO ()
restoreGitlabConnections conn grants =
  void $ execute conn
    "INSERT INTO gitlab_tokens (user_id, git_host, token, scopes, refresh_token, expires_at, oauth_redirect_uri, created_at, updated_at) \
    \SELECT source.user_id, source.git_host, source.token, source.scopes, source.refresh_token, \
    \source.expires_at, source.oauth_redirect_uri, source.created_at, source.updated_at \
    \FROM jsonb_to_recordset(?::jsonb) AS source(user_id integer, git_host text, token text, scopes text, \
    \refresh_token text, expires_at timestamptz, oauth_redirect_uri text, created_at timestamptz, updated_at timestamptz) \
    \JOIN users ON (users.id, users.gitlab_host) = (source.user_id, source.git_host) \
    \LEFT JOIN LATERAL (SELECT created_at, updated_at FROM gitlab_tokens \
    \WHERE user_id = source.user_id AND git_host = source.git_host AND project_id IS NULL ORDER BY id DESC LIMIT 1) AS latest ON true \
    \WHERE latest.created_at IS NULL OR (source.created_at, source.updated_at) > (latest.created_at, latest.updated_at) \
    \ON CONFLICT (user_id,git_host) WHERE project_id IS NULL DO UPDATE SET token=excluded.token,scopes=excluded.scopes, \
    \refresh_token=excluded.refresh_token,expires_at=excluded.expires_at,oauth_redirect_uri=excluded.oauth_redirect_uri, \
    \created_at=excluded.created_at,updated_at=excluded.updated_at"
    (Only (TE.decodeUtf8 (BL.toStrict (A.encode grants))))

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
loadUserProjects cfg sess = withDb cfg $ \conn -> do
  let SessionInfo { sessionUser = User { userId = userIdVal } } = sess
  credential <- userGitlabConnection cfg conn userIdVal Nothing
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
upsertUserSession cfg host glUser token = withDb cfg $ \conn -> withTransaction conn $ do
  state <- lockQueueState conn
  case state of
    [Only "open"] -> Right <$> signIn conn
    [Only "receiving"] -> do
      owner <- repositoryChangesAllowed conn
      admins <- query conn
        "SELECT id FROM users WHERE gitlab_host=? AND gitlab_user_id=? AND role='admin' FOR SHARE"
        (host,glUser.glUserId)
      case admins of
        [Only uid] | owner -> Right <$> reconnect conn (uid :: Int)
        _ -> pure (Left queuePausedMessage)
    [Only paused] | paused `elem` ["buffering", "closed"] -> renewProviderSession conn
    _ -> pure (Left queuePausedMessage)
  where
    repo = cfg.appRepository
    providerAccess = host == repo.identityHost && "api" `elem` T.words token.tokenScope
    foldUsername = T.map (\c -> if isAsciiUpper c then toLower c else c)

    signIn conn = do
      [Only userIdVal] <- query conn
        "INSERT INTO users (gitlab_host, gitlab_user_id, username, name) VALUES (?, ?, ?, ?) ON CONFLICT (gitlab_host, gitlab_user_id) DO UPDATE SET username = EXCLUDED.username, name = EXCLUDED.name, updated_at = now() RETURNING id"
        (host, glUser.glUserId, glUser.glUserUsername, glUser.glUserName)
      let InitialAdmin issuer username = cfg.appInitialAdmin
      when (issuer == "https://" <> host && foldUsername username == foldUsername glUser.glUserUsername) $ do
        claimed <- execute conn "INSERT INTO initial_admin_claim (singleton) SELECT TRUE WHERE NOT EXISTS (SELECT FROM users WHERE role = 'admin') ON CONFLICT DO NOTHING" ()
        when (claimed == 1) $
          void $ execute conn "UPDATE users SET role = 'admin' WHERE id = ?" (Only userIdVal)
      when providerAccess $
        void $ execute conn
          "INSERT INTO provider_git_account (provider_url, user_id) SELECT ?, id FROM users WHERE id = ? AND role = 'admin' ON CONFLICT DO NOTHING"
          (repo.url, userIdVal)
      reconnect conn userIdVal

    reconnect conn userIdVal = do
      session <- saveSession conn userIdVal
      -- Only the returning account can restore its failed reads.
      void $ execute conn "UPDATE repository_permissions SET retry_at=now() WHERE problem IS NOT NULL AND connection_id IN \
        \(SELECT id FROM gitlab_tokens WHERE user_id=? AND git_host=? AND project_id IS NULL)" (userIdVal,host)
      pure session

    -- A paused worker may need fresh credentials to finish the move.
    -- Only the account already connected to this repository can renew them.
    renewProviderSession conn
      | providerAccess = do
          accounts <- query conn
            "SELECT users.id FROM provider_git_account AS account JOIN users ON users.id = account.user_id \
            \WHERE account.provider_url = ? AND users.gitlab_host = ? AND users.gitlab_user_id = ? AND users.role = 'admin' \
            \AND NOT EXISTS (SELECT FROM provider_handoff_source WHERE phase = 'transferred') \
            \FOR SHARE OF account, users"
            (repo.url, host, glUser.glUserId)
          case accounts of
            [Only userIdVal] -> Right <$> saveSession conn userIdVal
            _ -> pure (Left renewalMessage)
      | otherwise = pure (Left renewalMessage)
    renewalMessage = "While the service is moving, sign in with the GitLab administrator account that connected the provider repository if you need to renew access."

    saveSession conn userIdVal = do
      now <- getCurrentTime
      let expiry = (\seconds -> addUTCTime (fromIntegral seconds) now) <$> token.tokenExpiresIn
      _ <- execute conn
        "INSERT INTO gitlab_tokens (user_id, git_host, token, scopes, refresh_token, expires_at, oauth_redirect_uri) VALUES (?, ?, ?, ?, ?, ?, ?) \
        \ON CONFLICT (user_id,git_host) WHERE project_id IS NULL DO UPDATE SET token=excluded.token,scopes=excluded.scopes, \
        \refresh_token=excluded.refresh_token,expires_at=excluded.expires_at,oauth_redirect_uri=excluded.oauth_redirect_uri, \
        \created_at=clock_timestamp(),updated_at=clock_timestamp()"
        (userIdVal, host, token.tokenAccessToken, token.tokenScope, token.tokenRefreshToken, expiry, oauthRedirectUri cfg)
      void $ execute conn "UPDATE webhooks SET update_token_id=NULL WHERE update_token_id IN \
        \(SELECT id FROM gitlab_tokens WHERE user_id=? AND git_host=? AND project_id IS NULL)" (userIdVal,host)
      createSession conn userIdVal


isSuccessStatus :: Status -> Bool
isSuccessStatus st = statusCode st >= 200 && statusCode st < 300
