{-# LANGUAGE OverloadedRecordDot, OverloadedStrings #-}
module Hostenv.Provider.Auth (application) where

import Hostenv.Provider.DB (Problem(Denied))
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Hostenv.Provider.DB.Accounts as Accounts
import Network.HTTP.Types
import qualified Network.Wai as Wai
import Hostenv.Provider.Config (AppConfig(..), normalizeBasePath, uiPath)
import Hostenv.Provider.Storage (SessionInfo(..), getSessionInfo, logoutCookie, renderSessionCookie, requireDB)
import Hostenv.Provider.Gitlab (GitlabTokenResponse(..), consumeOauthState, createOauthState, exchangeOAuthCode, fetchGitlabUser, oauthRedirectUri, requireSecrets, selectGitlabHost, upsertUserSession)
import Hostenv.Provider.Service (GitlabSecrets(..))
import qualified Hostenv.Provider.Shell as Shell

application :: AppConfig -> Wai.Application
application cfg req respond =
  case T.stripPrefix prefix ("/" <> T.intercalate "/" (Wai.pathInfo req)) of
    Just path | Wai.requestMethod req == methodGet, T.null path || "/" `T.isPrefixOf` path ->
      case filter (/="") (T.splitOn "/" path) of
        ["logout"] -> handleLogout cfg req respond
        ["oauth","gitlab","start"] -> handleOauthStart cfg req respond
        ["oauth","gitlab","callback"] -> handleOauthCallback cfg req respond
        segments -> Shell.serve True base segments req respond
    _ -> respond (Wai.responseLBS status404 [] "")
  where
    base = normalizeBasePath cfg.appUiBasePath
    prefix = if base == "/" then "" else base

redirect headers = Wai.responseLBS status302 ((hCacheControl,"no-store"):headers) ""

handleLogout :: AppConfig -> Wai.Application
handleLogout cfg req respond = do
  session <- getSessionInfo cfg req
  -- Pending approvals belong to this session. Saved permissions belong
  -- to the GitLab connection and survive sign-out.
  result <- case session of
    Nothing -> pure (Right ())
    Just sess -> Accounts.revokeSession cfg.appDatabase sess.sessionId
  case result of
    Left Denied -> Shell.failure (normalizeBasePath cfg.appUiBasePath) status409
      "This server cannot end your session during a provider move. Sign out on the new server once it takes over." req respond
    _ -> do
      requireDB (pure result)
      respond (redirect [(hLocation, TE.encodeUtf8 (uiPath cfg "/login")), ("Set-Cookie", logoutCookie)])

handleOauthStart :: AppConfig -> Wai.Application
handleOauthStart cfg req respond = do
  case requireSecrets cfg of
    Left err -> Shell.failure (normalizeBasePath cfg.appUiBasePath) status400 err req respond
    Right GitlabSecrets { gitlabClientId = clientId } -> do
      let host = selectGitlabHost cfg req
      case host of
        Nothing -> Shell.failure (normalizeBasePath cfg.appUiBasePath) status400 "No GitLab host is configured for this provider." req respond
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
          respond (redirect [(hLocation, TE.encodeUtf8 url)])

handleOauthCallback :: AppConfig -> Wai.Application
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
        Nothing -> Shell.failure (normalizeBasePath cfg.appUiBasePath) status400 "This GitLab sign-in request has expired or is invalid. Start again." req respond
        Just glHost -> do
          tokenResp <- exchangeOAuthCode cfg glHost code
          case tokenResp of
            Left msg -> Shell.failure (normalizeBasePath cfg.appUiBasePath) status500 msg req respond
            Right token -> do
              let GitlabTokenResponse { tokenAccessToken = accessToken } = token
              mUser <- fetchGitlabUser cfg glHost accessToken
              case mUser of
                Left msg -> Shell.failure (normalizeBasePath cfg.appUiBasePath) status500 msg req respond
                Right glUser -> do
                  result <- upsertUserSession cfg glHost glUser token
                  case result of
                    Left msg -> Shell.failure (normalizeBasePath cfg.appUiBasePath) status409 msg req respond
                    Right session -> do
                      let cookieHeader = ("Set-Cookie", renderSessionCookie session)
                      respond (redirect [(hLocation, TE.encodeUtf8 (uiPath cfg "/")), cookieHeader])
    _ -> Shell.failure (normalizeBasePath cfg.appUiBasePath) status400 "GitLab did not return the information needed to sign in. Start again." req respond
