{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.DB
  ( User(..)
  , SessionInfo(..)
  , ProjectRow(..)
  , withDb
  , ensureSchema
  , recordProviderPush
  , bindWebhookQueue
  , loadProjects
  , getSessionInfo
  , createSession
  , renderSessionCookie
  , logoutCookie
  ) where

import Control.Exception (bracket)
import Control.Monad (forM_, void, when)
import qualified Data.ByteString as BS
import Data.ByteString.Builder (toLazyByteString)
import qualified Data.ByteString.Lazy as BL
import Data.Int (Int64)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Data.Time (UTCTime, addUTCTime, getCurrentTime)
import Database.PostgreSQL.Simple (Connection, Only (..), (:.) (..), Query, close, connectPostgreSQL, execute, execute_, query, query_, withTransaction)
import Database.PostgreSQL.Simple.FromRow (FromRow (..), field)
import Network.Wai (Request)
import qualified Network.Wai as Wai
import Web.Cookie (SetCookie (..), defaultSetCookie, parseCookies, renderSetCookie, sameSiteLax)

import Hostenv.Provider.Config (AppConfig(..), RepositoryIdentity(..))
import Hostenv.Provider.Util (randomToken)

recordProviderPush :: Connection -> RepositoryIdentity -> Text -> Text -> Text -> IO ()
recordProviderPush conn repository ref before after =
  when (before /= after) $
    void (execute conn "INSERT INTO provider_published_push (repository_host, repository_id, ref, before_commit, after_commit) VALUES (?, ?, ?, ?, ?) ON CONFLICT DO NOTHING"
      (repository.identityHost, repository.identityId, ref, before, after))

sessionCookieName :: BS.ByteString
sessionCookieName = "hostenv_session"


data User = User
  { userId :: Int
  , userGitlabId :: Int64
  , userUsername :: Text
  , userName :: Text
  , userRole :: Text
  } deriving (Eq, Show)

instance FromRow User where
  fromRow = User <$> field <*> field <*> field <*> field <*> field


data SessionInfo = SessionInfo
  { sessionId :: Text
  , sessionCsrf :: Text
  , sessionUser :: User
  }


data ProjectRow = ProjectRow
  { projectId :: Int
  , projectOrg :: Text
  , projectName :: Text
  , projectGitHost :: Text
  , projectRepoId :: Int64
  , projectRepoUrl :: Text
  , projectRepoPath :: Text
  , projectFlakeInput :: Text
  }

instance FromRow ProjectRow where
  fromRow = ProjectRow <$> field <*> field <*> field <*> field <*> field <*> field <*> field <*> field


withDb :: AppConfig -> (Connection -> IO a) -> IO a
withDb cfg action =
  let AppConfig { appDbConnString = dbConn } = cfg
   in case dbConn of
    Nothing -> error "Provider database is not configured."
    Just connStr -> bracket (connectPostgreSQL connStr) close action

ensureSchema :: AppConfig -> IO ()
ensureSchema cfg = withDb cfg $ \conn -> withTransaction conn $ do
  -- Serialise schema creation when two services start against the same database.
  _ <- query conn "SELECT TRUE FROM pg_advisory_xact_lock(?)" (Only (0x686f7374656e76 :: Int64)) :: IO [Only Bool]
  let migrations :: [Query]
      migrations =
        [ "DO $$ BEGIN CREATE TYPE hostenv_role AS ENUM ('admin','user'); EXCEPTION WHEN duplicate_object THEN null; END $$;"
        , "CREATE TABLE IF NOT EXISTS users (id SERIAL PRIMARY KEY, gitlab_user_id BIGINT UNIQUE NOT NULL, username TEXT NOT NULL, name TEXT NOT NULL, role hostenv_role NOT NULL DEFAULT 'user', created_at TIMESTAMPTZ NOT NULL DEFAULT now(), updated_at TIMESTAMPTZ NOT NULL DEFAULT now());"
        , "CREATE TABLE IF NOT EXISTS sessions (id TEXT PRIMARY KEY, user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE, csrf_token TEXT NOT NULL, expires_at TIMESTAMPTZ NOT NULL, created_at TIMESTAMPTZ NOT NULL DEFAULT now());"
        , "CREATE TABLE IF NOT EXISTS oauth_states (state TEXT PRIMARY KEY, git_host TEXT NOT NULL, expires_at TIMESTAMPTZ NOT NULL, created_at TIMESTAMPTZ NOT NULL DEFAULT now());"
        , "CREATE TABLE IF NOT EXISTS projects (id SERIAL PRIMARY KEY, org TEXT NOT NULL, project TEXT NOT NULL, git_host TEXT NOT NULL, repo_id BIGINT NOT NULL, repo_url TEXT NOT NULL, repo_path TEXT NOT NULL, flake_input TEXT NOT NULL, webhook_address TEXT UNIQUE CHECK (webhook_address ~ '^project-[0-9a-f]{48}$'), created_at TIMESTAMPTZ NOT NULL DEFAULT now(), updated_at TIMESTAMPTZ NOT NULL DEFAULT now(), UNIQUE (git_host, repo_id), UNIQUE (org, project));"
        , "CREATE TABLE IF NOT EXISTS gitlab_tokens (id SERIAL PRIMARY KEY, user_id INTEGER REFERENCES users(id) ON DELETE SET NULL, project_id INTEGER REFERENCES projects(id) ON DELETE CASCADE, git_host TEXT NOT NULL, token TEXT NOT NULL, scopes TEXT NOT NULL, created_at TIMESTAMPTZ NOT NULL DEFAULT now(), updated_at TIMESTAMPTZ NOT NULL DEFAULT now());"
        , "CREATE TABLE IF NOT EXISTS webhooks (id SERIAL PRIMARY KEY, project_id INTEGER NOT NULL REFERENCES projects(id) ON DELETE CASCADE, webhook_id BIGINT, webhook_url TEXT, secret TEXT NOT NULL, created_at TIMESTAMPTZ NOT NULL DEFAULT now(), updated_at TIMESTAMPTZ NOT NULL DEFAULT now(), UNIQUE (project_id));"
        , "CREATE TABLE IF NOT EXISTS webhook_events (id BIGSERIAL PRIMARY KEY, project_id INTEGER NOT NULL UNIQUE REFERENCES projects(id) ON DELETE CASCADE, generation BIGINT NOT NULL DEFAULT 1, available_at TIMESTAMPTZ NOT NULL DEFAULT now());"
        , "DO $$ BEGIN IF EXISTS (SELECT FROM pg_attribute WHERE attrelid = 'projects'::regclass AND attname = 'default_env_hash' AND NOT attisdropped) THEN ALTER TABLE projects ADD COLUMN webhook_address TEXT UNIQUE CHECK (webhook_address ~ '^project-[0-9a-f]{48}$'); UPDATE projects SET webhook_address = default_env_hash WHERE default_env_hash ~ '^project-[0-9a-f]{48}$'; ALTER TABLE projects DROP COLUMN default_env_hash; END IF; END $$;"
        , "DO $$ BEGIN IF EXISTS (SELECT FROM pg_attribute WHERE attrelid = 'webhook_events'::regclass AND attname = 'legacy_org' AND NOT attisdropped) THEN DELETE FROM webhook_events AS event WHERE NOT EXISTS (SELECT FROM projects WHERE id = event.project_id AND webhook_address IS NOT NULL); ALTER TABLE webhook_events ALTER COLUMN project_id SET NOT NULL, DROP COLUMN legacy_org, DROP COLUMN legacy_project; END IF; END $$;"
        , "ALTER TABLE webhook_events ADD COLUMN IF NOT EXISTS waiting_for_host_key BOOLEAN NOT NULL DEFAULT false;"
        , "CREATE INDEX IF NOT EXISTS webhook_events_available ON webhook_events (available_at, id);"
        , "CREATE TABLE IF NOT EXISTS webhook_queue_checkout (singleton BOOLEAN PRIMARY KEY DEFAULT TRUE CHECK (singleton), installation_id TEXT NOT NULL, checkout_path TEXT NOT NULL);"
        , "CREATE TABLE IF NOT EXISTS webhook_event_push (event_id BIGINT NOT NULL REFERENCES webhook_events(id) ON DELETE CASCADE, ref TEXT NOT NULL, before_commit TEXT NOT NULL, after_commit TEXT NOT NULL, generation BIGINT NOT NULL, PRIMARY KEY (event_id, ref, before_commit, after_commit));"
        , "CREATE TABLE IF NOT EXISTS provider_publication (singleton BOOLEAN PRIMARY KEY CHECK (singleton), event_id BIGINT NOT NULL UNIQUE REFERENCES webhook_events(id) ON DELETE CASCADE, generation BIGINT NOT NULL, provider_url TEXT NOT NULL, provider_branch TEXT NOT NULL, base_commit TEXT NOT NULL, proposed_commit TEXT NOT NULL, deploy_commit TEXT, targets JSONB NOT NULL);"
        , "CREATE TABLE IF NOT EXISTS provider_published_push (repository_host TEXT NOT NULL, repository_id TEXT NOT NULL, ref TEXT NOT NULL, before_commit TEXT NOT NULL, after_commit TEXT NOT NULL, PRIMARY KEY (repository_host, repository_id, ref, before_commit, after_commit));"
        ]
  forM_ migrations (execute_ conn)
  missingIssuer <- query_ conn "SELECT NOT EXISTS (SELECT FROM pg_attribute WHERE attrelid = 'users'::regclass AND attname = 'gitlab_host' AND NOT attisdropped)"
  when (missingIssuer == [Only True]) $ do
    _ <- execute_ conn "ALTER TABLE users ADD COLUMN gitlab_host TEXT, DROP CONSTRAINT users_gitlab_user_id_key, ADD UNIQUE (gitlab_host, gitlab_user_id)"
    _ <- execute_ conn "UPDATE users SET gitlab_host = known.host FROM (SELECT user_id, min(git_host) AS host FROM gitlab_tokens WHERE project_id IS NULL GROUP BY user_id HAVING count(DISTINCT git_host) = 1) AS known WHERE users.id = known.user_id"
    case cfg.appGitlabHosts of
      [host] -> do
        _ <- execute conn "UPDATE users SET gitlab_host = ? WHERE gitlab_host IS NULL AND NOT EXISTS (SELECT FROM gitlab_tokens WHERE user_id = users.id AND project_id IS NULL)" (Only host)
        pure ()
      _ -> pure ()
    _ <- execute_ conn "DELETE FROM sessions WHERE user_id IN (SELECT id FROM users WHERE gitlab_host IS NULL)"
    pure ()
  _ <- execute_ conn "CREATE TABLE IF NOT EXISTS initial_admin_claim (singleton BOOLEAN PRIMARY KEY CHECK (singleton), claimed_at TIMESTAMPTZ NOT NULL DEFAULT now())"
  _ <- execute_ conn "INSERT INTO initial_admin_claim (singleton) SELECT TRUE WHERE EXISTS (SELECT FROM users WHERE role = 'admin') ON CONFLICT DO NOTHING"
  pure ()

-- A database has one webhook queue. Only instances that use the same
-- checkout can rely on its filesystem lock to serialise deployments.
bindWebhookQueue :: AppConfig -> Text -> Text -> IO (Either Text ())
bindWebhookQueue cfg installation checkout = withDb cfg $ \conn -> withTransaction conn $ do
  _ <- execute conn
    "INSERT INTO webhook_queue_checkout (installation_id, checkout_path) VALUES (?, ?) ON CONFLICT (singleton) DO NOTHING"
    (installation, checkout)
  bindings <- query_ conn "SELECT installation_id, checkout_path FROM webhook_queue_checkout"
  pure $ case bindings of
    [(owner, path)] | owner == installation && path == checkout -> Right ()
    [(_, path)] ->
      Left ("The webhook queue belongs to checkout " <> path <> " on its original provider service installation. "
        <> "Use that checkout and the provider account's original state directory. Use a separate database for a separate provider.")
    _ -> Left "Could not determine which checkout owns the webhook queue. Check the webhook_queue_checkout table before restarting the service."

loadProjects :: Connection -> IO [(ProjectRow, Bool)]
loadProjects conn = do
  rows <- query_ conn "SELECT id, org, project, git_host, repo_id, repo_url, repo_path, flake_input, EXISTS (SELECT FROM webhooks WHERE project_id = projects.id AND webhook_id IS NOT NULL) FROM projects"
  pure [(project, configured) | project :. Only configured <- rows]

getSessionInfo :: AppConfig -> Request -> IO (Maybe SessionInfo)
getSessionInfo cfg req = do
  let cookieHeader = lookup "Cookie" (Wai.requestHeaders req)
  let mSessionId = cookieHeader >>= lookup sessionCookieName . parseCookies
  case mSessionId of
    Nothing -> pure Nothing
    Just raw -> do
      let sid = TE.decodeUtf8 raw
      withDb cfg $ \conn -> do
        now <- getCurrentTime
        rows <- query conn
          "SELECT sessions.id, sessions.csrf_token, sessions.expires_at, users.id, users.gitlab_user_id, users.username, users.name, users.role::text FROM sessions JOIN users ON users.id = sessions.user_id WHERE sessions.id = ?"
          (Only sid)
        case rows of
          [] -> pure Nothing
          ((sessId, csrfToken, expiresAt, uId, uGitlab, uUsername, uName, uRole):_) ->
            if expiresAt <= now
              then do
                _ <- execute conn "DELETE FROM sessions WHERE id = ?" (Only sessId)
                pure Nothing
              else do
                let user = User uId uGitlab uUsername uName uRole
                pure (Just (SessionInfo sessId csrfToken user))

renderSessionCookie :: SessionInfo -> BS.ByteString
renderSessionCookie sess =
  let cookie =
        defaultSetCookie
          { setCookieName = sessionCookieName
          , setCookieValue = TE.encodeUtf8 sess.sessionId
          , setCookiePath = Just "/"
          , setCookieHttpOnly = True
          , setCookieSecure = True
          , setCookieSameSite = Just sameSiteLax
          }
   in renderSetCookieBytes cookie

logoutCookie :: BS.ByteString
logoutCookie =
  renderSetCookieBytes
    defaultSetCookie
      { setCookieName = sessionCookieName
      , setCookieValue = ""
      , setCookiePath = Just "/"
      , setCookieMaxAge = Just 0
      }

renderSetCookieBytes :: SetCookie -> BS.ByteString
renderSetCookieBytes = BL.toStrict . toLazyByteString . renderSetCookie

createSession :: Connection -> Int -> IO SessionInfo
createSession conn userIdVal = do
  sid <- randomToken 24
  csrf <- randomToken 16
  now <- getCurrentTime
  let expires = addUTCTime (60 * 60 * 24 * 7) now
  _ <- execute conn
    "INSERT INTO sessions (id, user_id, csrf_token, expires_at) VALUES (?, ?, ?, ?)"
    (sid, userIdVal, csrf, expires)
  rows <- query conn "SELECT id, gitlab_user_id, username, name, role::text FROM users WHERE id = ?" (Only userIdVal)
  case rows of
    (user:_) -> pure (SessionInfo sid csrf user)
    _ -> error "The signed-in user could not be found."
