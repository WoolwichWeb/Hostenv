{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.DB
  ( User(..)
  , SessionInfo(..)
  , ProjectRow(..)
  , withDb
  , ensureSchema
  , reserveHandoffDestination
  , lockProviderSchema
  , providerGitConnection
  , providerProjectId
  , providerPushProjectId
  , recordProviderPush
  , bindWebhookQueue
  , WebhookIntake(..)
  , lockWebhookIntake
  , queueIsOpen
  , withQueueSettings
  , repositoryChangesAllowed
  , lockQueueState
  , queuePausedMessage
  , wakeWorker
  , enqueueProviderPush
  , receiveDelivery
  , finishProjectDelivery
  , isOwnProviderPush
  , loadProjects
  , getSessionInfo
  , createSession
  , renderSessionCookie
  , logoutCookie
  ) where

import Control.Exception (bracket, catchJust)
import Control.Monad (forM_, void, when)
import qualified Data.ByteString as BS
import Data.ByteString.Builder (toLazyByteString)
import qualified Data.ByteString.Lazy as BL
import Data.Int (Int64)
import Data.Maybe (listToMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Data.Text.Read as T
import Data.Time (UTCTime, addUTCTime, getCurrentTime)
import Database.PostgreSQL.Simple (Connection, Only (..), (:.) (..), Query, close, connectPostgreSQL, execute, execute_, query, query_, sqlState, withTransaction)
import Database.PostgreSQL.Simple.FromRow (FromRow (..), field)
import Network.Wai (Request)
import qualified Network.Wai as Wai
import Web.Cookie (SetCookie (..), defaultSetCookie, parseCookies, renderSetCookie, sameSiteLax)

import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..))
import qualified Hostenv.Provider.Schema as Schema
import qualified Hostenv.Provider.Client as Client
import Hostenv.Provider.Service (GitlabSecrets(..))
import Database.PostgreSQL.Simple.Internal (withConnection)
import qualified Database.PostgreSQL.LibPQ as PQ
import Hostenv.Provider.Util (randomToken)

providerGitConnection :: Connection -> ProviderRepository -> IO (Maybe Int)
providerGitConnection conn repo = do
  rows <- query conn
    "SELECT gitlab_tokens.id, scopes FROM gitlab_tokens JOIN provider_git_account AS account USING (user_id) JOIN users ON users.id = account.user_id \
    \WHERE account.provider_url = ? AND gitlab_tokens.git_host = ? AND project_id IS NULL AND users.role = 'admin' ORDER BY gitlab_tokens.id DESC LIMIT 1"
    (repo.url, repo.identityHost)
  pure $ case rows of
    [(token, scopes)] | "api" `elem` T.words scopes -> Just token
    _ -> Nothing

providerProjectId :: Connection -> ProviderRepository -> IO (Maybe (Int64, Text))
providerProjectId conn repo = do
  rows <- query conn "SELECT provider_repo_id FROM webhooks WHERE (provider_host, provider_url) = (?, ?)"
    (repo.identityHost, repo.url)
  pure $ do
    Only key <- listToMaybe rows
    value <- parseProjectId key
    pure (value, key)

parseProjectId :: Text -> Maybe Int64
parseProjectId key = case T.decimal key of
  Right (value, rest)
    | T.null rest, value > (0 :: Integer), value <= fromIntegral (maxBound :: Int64) ->
        Just (fromIntegral value)
  _ -> Nothing

-- The provider can also be registered as a project before its fleet webhook exists.
providerPushProjectId :: Connection -> ProviderRepository -> IO (Maybe (Int64, Text))
providerPushProjectId conn repo = do
  known <- providerProjectId conn repo
  case known of
    Just _ -> pure known
    Nothing -> do
      ids <- query conn "SELECT repo_id FROM projects WHERE (git_host, repo_path) = (?, ?)"
        (repo.identityHost, repo.projectPath)
      pure $ case ids of
        [Only value] -> Just (value, T.pack (show value))
        _ -> Nothing

recordProviderPush :: Connection -> ProviderRepository -> Text -> Text -> Text -> IO ()
recordProviderPush conn repo ref before after =
  when (before /= after) $ do
    project <- providerPushProjectId conn repo
    forM_ project $ \(_, key) ->
      void (execute conn "INSERT INTO provider_published_push (repository_host, repository_id, ref, before_commit, after_commit) VALUES (?, ?, ?, ?, ?) ON CONFLICT DO NOTHING"
        (repo.identityHost, key, ref, before, after))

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
    Just connStr -> bracket (connectPostgreSQL connStr) close $ \conn -> do
      -- Bind the secret separately so the SQL text never contains the key.
      forM_ cfg.appGitlabSecrets $ \secrets -> do
        let key = TE.encodeUtf8 (Client.digest (TE.encodeUtf8 ("hostenv.gitlab.credentials/" <> secrets.gitlabClientSecret)))
        configured <- withConnection conn $ \raw ->
          PQ.execParams raw "SELECT set_config('hostenv.credential_key',$1,false)" [Just (PQ.Oid 25,key,PQ.Text)] PQ.Text
        ok <- traverse PQ.resultStatus configured
        when (ok /= Just PQ.TuplesOk) (fail "PostgreSQL could not open the protected GitLab credentials.")
      action conn

ensureSchema :: AppConfig -> IO ()
ensureSchema cfg = prepareSchema cfg $ \conn ->
  void (query conn "SELECT local.initialise(?,?,?,?)"
    (cfg.appRepository.url,cfg.appRepository.branch,cfg.appRepository.identityHost,cfg.appServiceProfile) :: IO [Only Bool])

-- Provision before the destination web and worker units start. A normal
-- startup can then migrate the schema without granting queue access.
-- TODO: In a follow-up merge request, detect the state left on a retired
-- server before pausing deployments for a move back to that server.
reserveHandoffDestination :: AppConfig -> Text -> Text -> Text -> Text -> IO (Either Text ())
reserveHandoffDestination cfg handoff revision tokenHash ownershipHash = prepareSchema cfg $ \conn -> do
  inserted <- execute_ conn
    "INSERT INTO provider_queue_state (state) SELECT 'closed' WHERE NOT EXISTS (SELECT FROM webhook_queue_checkout) AND NOT EXISTS (SELECT FROM users) AND NOT EXISTS (SELECT FROM projects) ON CONFLICT (singleton) DO NOTHING"
  when (inserted == 1) $
    void (execute conn "INSERT INTO provider_handoff_destination (handoff_id, reviewed_commit, token_hash, ownership_hash) VALUES (?, ?, ?, ?)" (handoff, revision, tokenHash, ownershipHash))
  reservation <- query_ conn
    "SELECT handoff_id, reviewed_commit, ownership_hash FROM provider_handoff_destination JOIN provider_queue_state USING (singleton) WHERE state = 'closed' OR owned"
  pure $
    if reservation == [(handoff, revision, Just ownershipHash)]
      then Right ()
      else Left "The database on the new server already belongs to another service or move. Check which service uses it. Prepare a separate empty database for this move."

prepareSchema :: AppConfig -> (Connection -> IO a) -> IO a
prepareSchema cfg initialise = withDb cfg $ \conn -> do
  -- A running worker can hold queue locks during a restart or a handoff.
  -- Retry once if PostgreSQL rolled back the whole startup transaction.
  let deadlock err
        | sqlState err == "40P01" = Just ()
        | otherwise = Nothing
      migrate = withTransaction conn (migrateSchema conn >> initialise conn)
  catchJust deadlock migrate (const migrate)

migrateSchema :: Connection -> IO ()
migrateSchema conn = do
  lockProviderSchema conn
  Schema.install conn

-- Call inside a transaction. Startup and handoff snapshots share this lock
-- so the schema stays in place while Hostenv copies or restores a database.
lockProviderSchema :: Connection -> IO ()
lockProviderSchema conn =
  void (query conn "SELECT TRUE FROM pg_advisory_xact_lock(?)" (Only (0x686f7374656e76 :: Int64)) :: IO [Only Bool])

-- A database has one webhook queue. Only instances that use the same
-- checkout can rely on its filesystem lock to serialise deployments.
bindWebhookQueue :: AppConfig -> Text -> Text -> IO (Either Text ())
bindWebhookQueue cfg installation checkout = withDb cfg $ \conn -> withTransaction conn $ do
  _ <- execute conn
    "INSERT INTO webhook_queue_checkout (installation_id, checkout_path) VALUES (?, ?) ON CONFLICT (singleton) DO NOTHING"
    (installation, checkout)
  bindings <- query_ conn "SELECT installation_id, checkout_path FROM webhook_queue_checkout"
  when (bindings == [(installation,checkout)]) $
    void $ execute_ conn "UPDATE local.authority SET mode='active' WHERE mode='paused' AND move_id IS NULL AND EXISTS (SELECT FROM provider_queue_state WHERE state='open')"
  pure $ case bindings of
    [(owner, path)] | owner == installation && path == checkout -> Right ()
    [(_, path)] ->
      Left ("The webhook queue belongs to checkout " <> path <> " on its original provider service installation. "
        <> "Use that checkout and the provider account's original state directory. Use a separate database for a separate provider.")
    _ -> Left "Could not determine which checkout owns the webhook queue. Check the webhook_queue_checkout table before restarting the service."

data WebhookIntake = QueueDeliveries | BufferDeliveries

-- Hold the shared row lock until the delivery commits. Taking the exclusive
-- lock to change state waits for requests already saving to the old queue.
lockWebhookIntake :: Connection -> IO (Maybe WebhookIntake)
lockWebhookIntake conn = do
  rows <- lockQueueState conn
  pure $ case rows of
    [Only "open"] -> Just QueueDeliveries
    [Only "receiving"] -> Just QueueDeliveries
    [Only "buffering"] -> Just BufferDeliveries
    _ -> Nothing

lockQueueState :: Connection -> IO [Only Text]
lockQueueState conn = query_ conn "SELECT state FROM provider_queue_state WHERE singleton FOR SHARE"

queuePausedMessage :: Text
queuePausedMessage =
  "Changes are paused while Hostenv moves the provider service. Check the move notice on the Projects page."

-- For database-only changes, use the intake row as the transaction boundary
-- so normal settings changes can run while the worker holds the checkout lock.
withQueueSettings :: AppConfig -> (Connection -> IO a) -> IO (Either Text a)
withQueueSettings cfg change = withDb cfg $ \conn -> withTransaction conn $ do
  state <- lockQueueState conn
  case state of
    [Only "open"] -> Right <$> change conn
    _ -> pure (Left queuePausedMessage)

-- The destination must be able to read both the reviewed commit and
-- the current branch before it can retire the source and open the queue.
repositoryChangesAllowed :: Connection -> IO Bool
repositoryChangesAllowed conn = do
  rows <- query_ conn
    "SELECT state='open' OR (state='receiving' AND EXISTS \
    \(SELECT FROM provider_handoff_destination WHERE restored AND owned AND NOT retired)) \
    \FROM provider_queue_state WHERE singleton FOR SHARE"
  pure (rows == [Only True])

-- Call while holding the checkout lock, which also serialises transitions
-- away from normal intake with outstanding deployments and settings changes.
queueIsOpen :: AppConfig -> IO Bool
queueIsOpen cfg = withDb cfg $ \conn -> do
  rows <- query_ conn "SELECT state = 'open' FROM provider_queue_state WHERE singleton"
  pure (rows == [Only True])

wakeWorker :: Connection -> IO ()
wakeWorker conn = void (execute_ conn "UPDATE provider_worker SET wake=clock_timestamp(),recheck_at=NULL")

-- Receipt and scheduling run inside the intake transaction. A repeat
-- returns no new subscriptions. A forwarding retry uses the source UUID.
receiveDelivery :: Connection -> ProviderRepository -> WebhookIntake -> Text -> Maybe Text -> Maybe Text
                -> Maybe Int64 -> (Text,Text,Text) -> Bool -> IO ()
receiveDelivery conn repo intake hook external original project push@(ref,before,after) own = do
  let buffering = case intake of
        BufferDeliveries -> True
        QueueDeliveries -> False
  subscriptions <- query conn "SELECT delivery::text,consumer_project,subscription::text FROM repository.receive(?::uuid,?,?::uuid,?,?,?,?,?,?)"
    (hook,external,original,ref,before,after,own,buffering,project) :: IO [(Text,Maybe Int64,Text)]
  forM_ subscriptions $ \(delivery,consumer,subscription) -> do
    case consumer of
      Just pid -> enqueueProjectPush conn pid push
      Nothing -> enqueueProviderPush conn repo
    void (query conn "SELECT deployment.schedule(?::uuid,?,?::uuid)" (delivery,consumer,subscription) :: IO [Only Bool])

enqueueProviderPush :: Connection -> ProviderRepository -> IO ()
enqueueProviderPush conn repo = do
  wakeWorker conn
  let repository = (repo.url, repo.branch)
  void $ execute conn
    "DELETE FROM provider_branch_deployment WHERE (provider_url, provider_branch) <> (?, ?)" repository
  void $ execute conn
    "INSERT INTO provider_branch_deployment (singleton, provider_url, provider_branch, seen_commit, retry_at) VALUES (TRUE, ?, ?, '', now()) \
    \ON CONFLICT (provider_id,singleton) DO UPDATE SET delivery_generation = provider_branch_deployment.delivery_generation + 1, retry_at = now()"
    repository

enqueueProjectPush :: Connection -> Int64 -> (Text, Text, Text) -> IO ()
enqueueProjectPush conn pid (ref, before, after) = do
  wakeWorker conn
  -- A new push can remove an unapproved input. Recheck its own lock,
  -- leaving published work and unrelated deployment holds in place.
  void $ execute conn
    "WITH queued AS (INSERT INTO webhook_events AS event (project_id) VALUES (?) ON CONFLICT (provider_id,project_id) DO UPDATE SET generation = event.generation + 1, \
    \(available_at,waiting_for_access,access_scope,failure,failure_details) = \
    \(SELECT CASE WHEN recheck THEN now() ELSE event.available_at END, event.waiting_for_access AND NOT recheck, \
    \CASE WHEN NOT recheck THEN event.access_scope END, CASE WHEN NOT recheck THEN event.failure END, \
    \CASE WHEN NOT recheck THEN event.failure_details END FROM \
    \(SELECT event.available_at='infinity' AND NOT (event.waiting_for_host_key OR event.waiting_for_cleanup) \
    \AND NOT EXISTS (SELECT FROM provider_publication WHERE event_id=event.id AND (deploy_commit IS NOT NULL OR generation=0)) AS recheck) AS state) \
    \RETURNING id, generation) \
    \INSERT INTO webhook_event_push (event_id, ref, before_commit, after_commit, generation) SELECT id, ?, ?, ?, generation FROM queued \
    \ON CONFLICT (provider_id,event_id, ref, before_commit, after_commit) DO UPDATE SET generation = EXCLUDED.generation"
    (pid, ref, before, after)

finishProjectDelivery :: Connection -> Int64 -> Int64 -> IO [Only Text]
finishProjectDelivery conn eventId generation = do
  void (query conn "SELECT deployment.checked(?,?,NULL,'The project has no outstanding changes for this delivery')" (eventId,generation) :: IO [Only Bool])
  proposals <- query conn "DELETE FROM provider_publication WHERE event_id = ? RETURNING proposed_commit" (Only eventId)
  deleted <- execute conn "DELETE FROM webhook_events WHERE id = ? AND generation = ?" (eventId, generation)
  -- A newer delivery goes behind the other ready projects.
  when (deleted == 0) $ do
    _ <- execute conn "UPDATE webhook_events SET available_at = clock_timestamp(), failure = NULL, failure_details = NULL, waiting_for_host_key = false, ssh_hold_id=NULL, waiting_for_access = false, access_scope = NULL WHERE id = ?" (Only eventId)
    _ <- execute conn "DELETE FROM webhook_event_push WHERE event_id = ? AND generation <= ?" (eventId, generation)
    pure ()
  pure proposals

isOwnProviderPush :: Connection -> ProviderRepository -> Text -> Int64 -> Maybe (Text, Text, Text) -> IO Bool
isOwnProviderPush conn repo host repoId push = case push of
  Just (ref, before, after) | host == repo.identityHost -> do
      project <- providerPushProjectId conn repo
      case project of
        Just (expected, key) | expected == repoId -> do
          known <- query conn "SELECT EXISTS (SELECT FROM provider_published_push WHERE repository_host = ? AND repository_id = ? AND ref = ? AND before_commit = ? AND after_commit = ?)"
            (host, key, ref, before, after)
          pure (known == [Only True])
        _ -> pure False
  _ -> pure False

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
