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
  , enqueueProjectPush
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
    Just connStr -> bracket (connectPostgreSQL connStr) close action

ensureSchema :: AppConfig -> IO ()
ensureSchema cfg = prepareSchema cfg $ \conn ->
  void (execute_ conn "INSERT INTO provider_queue_state (state) VALUES ('open') ON CONFLICT (singleton) DO NOTHING")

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
      migrate = withTransaction conn (migrateSchema cfg conn >> initialise conn)
  catchJust deadlock migrate (const migrate)

migrateSchema :: AppConfig -> Connection -> IO ()
migrateSchema cfg conn = do
  lockProviderSchema conn
  let migrations :: [Query]
      migrations =
        [ "DO $$ BEGIN CREATE TYPE hostenv_role AS ENUM ('admin','user'); EXCEPTION WHEN duplicate_object THEN null; END $$;"
        , "CREATE TABLE IF NOT EXISTS users (id SERIAL PRIMARY KEY, gitlab_user_id BIGINT UNIQUE NOT NULL, username TEXT NOT NULL, name TEXT NOT NULL, role hostenv_role NOT NULL DEFAULT 'user', created_at TIMESTAMPTZ NOT NULL DEFAULT now(), updated_at TIMESTAMPTZ NOT NULL DEFAULT now());"
        , "CREATE TABLE IF NOT EXISTS provider_key_advice (provider_url TEXT, branch TEXT, public_key TEXT NOT NULL, reason TEXT NOT NULL, key_file TEXT, PRIMARY KEY (provider_url, branch));"
        , "CREATE TABLE IF NOT EXISTS provider_ssh_success (connection TEXT PRIMARY KEY, checked_at TIMESTAMPTZ NOT NULL);"
        , "CREATE TABLE IF NOT EXISTS provider_repository_check (singleton BOOLEAN PRIMARY KEY DEFAULT true CHECK (singleton), request BIGINT NOT NULL, success JSONB, failure JSONB, historical BOOLEAN NOT NULL DEFAULT false);"
        , "CREATE TABLE IF NOT EXISTS sessions (id TEXT PRIMARY KEY, user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE, csrf_token TEXT NOT NULL, expires_at TIMESTAMPTZ NOT NULL, created_at TIMESTAMPTZ NOT NULL DEFAULT now());"
        , "CREATE TABLE IF NOT EXISTS oauth_states (state TEXT PRIMARY KEY, git_host TEXT NOT NULL, expires_at TIMESTAMPTZ NOT NULL, created_at TIMESTAMPTZ NOT NULL DEFAULT now());"
        , "CREATE TABLE IF NOT EXISTS projects (id SERIAL PRIMARY KEY, org TEXT NOT NULL, project TEXT NOT NULL, git_host TEXT NOT NULL, repo_id BIGINT NOT NULL, repo_url TEXT NOT NULL, repo_path TEXT NOT NULL, flake_input TEXT NOT NULL, webhook_address TEXT UNIQUE CHECK (webhook_address ~ '^project-[0-9a-f]{48}$'), created_at TIMESTAMPTZ NOT NULL DEFAULT now(), updated_at TIMESTAMPTZ NOT NULL DEFAULT now(), UNIQUE (git_host, repo_id), UNIQUE (org, project));"
        , "CREATE TABLE IF NOT EXISTS gitlab_tokens (id SERIAL PRIMARY KEY, user_id INTEGER REFERENCES users(id) ON DELETE SET NULL, project_id INTEGER REFERENCES projects(id) ON DELETE CASCADE, git_host TEXT NOT NULL, token TEXT NOT NULL, scopes TEXT NOT NULL, created_at TIMESTAMPTZ NOT NULL DEFAULT now(), updated_at TIMESTAMPTZ NOT NULL DEFAULT now());"
        , "ALTER TABLE gitlab_tokens ADD COLUMN IF NOT EXISTS refresh_token TEXT, ADD COLUMN IF NOT EXISTS expires_at TIMESTAMPTZ, ADD COLUMN IF NOT EXISTS oauth_redirect_uri TEXT;"
        , "CREATE TABLE IF NOT EXISTS provider_git_account (provider_url TEXT PRIMARY KEY, user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE);"
        , "CREATE TABLE IF NOT EXISTS webhooks ( \
          \id SERIAL PRIMARY KEY, project_id INTEGER UNIQUE REFERENCES projects(id) ON DELETE CASCADE, \
          \provider_host TEXT, provider_repo_id TEXT, webhook_id TEXT, webhook_url TEXT, secret TEXT NOT NULL, \
          \created_at TIMESTAMPTZ NOT NULL DEFAULT now(), updated_at TIMESTAMPTZ NOT NULL DEFAULT now(), \
          \UNIQUE (provider_host, provider_repo_id), CONSTRAINT webhooks_one_owner CHECK ( \
          \(project_id IS NOT NULL AND provider_host IS NULL AND provider_repo_id IS NULL) OR \
          \(project_id IS NULL AND provider_host IS NOT NULL AND provider_repo_id IS NOT NULL)));"
        , "ALTER TABLE webhooks ADD COLUMN IF NOT EXISTS provider_url TEXT;"
        , "ALTER TABLE webhooks ADD COLUMN IF NOT EXISTS provider_webhook_user_id INTEGER REFERENCES users(id) ON DELETE SET NULL, \
          \ADD COLUMN IF NOT EXISTS update_target TEXT, ADD COLUMN IF NOT EXISTS update_token_id INTEGER, \
          \ADD COLUMN IF NOT EXISTS update_retry_at TIMESTAMPTZ, ADD COLUMN IF NOT EXISTS update_error TEXT, \
          \ADD COLUMN IF NOT EXISTS possible_webhook_urls TEXT[] NOT NULL DEFAULT '{}';"
        , "CREATE UNIQUE INDEX IF NOT EXISTS webhooks_provider_url ON webhooks (provider_host, provider_url) WHERE provider_url IS NOT NULL;"
        , "CREATE TABLE IF NOT EXISTS webhook_events (id BIGSERIAL PRIMARY KEY, project_id INTEGER NOT NULL UNIQUE REFERENCES projects(id) ON DELETE CASCADE, generation BIGINT NOT NULL DEFAULT 1, available_at TIMESTAMPTZ NOT NULL DEFAULT now());"
        , "DO $$ BEGIN IF EXISTS (SELECT FROM pg_attribute WHERE attrelid = 'projects'::regclass AND attname = 'default_env_hash' AND NOT attisdropped) THEN ALTER TABLE projects ADD COLUMN webhook_address TEXT UNIQUE CHECK (webhook_address ~ '^project-[0-9a-f]{48}$'); UPDATE projects SET webhook_address = default_env_hash WHERE default_env_hash ~ '^project-[0-9a-f]{48}$'; ALTER TABLE projects DROP COLUMN default_env_hash; END IF; END $$;"
        , "DO $$ BEGIN IF EXISTS (SELECT FROM pg_attribute WHERE attrelid = 'webhook_events'::regclass AND attname = 'legacy_org' AND NOT attisdropped) THEN DELETE FROM webhook_events AS event WHERE NOT EXISTS (SELECT FROM projects WHERE id = event.project_id AND webhook_address IS NOT NULL); ALTER TABLE webhook_events ALTER COLUMN project_id SET NOT NULL, DROP COLUMN legacy_org, DROP COLUMN legacy_project; END IF; END $$;"
        , "ALTER TABLE webhook_events ADD COLUMN IF NOT EXISTS waiting_for_host_key BOOLEAN NOT NULL DEFAULT false;"
        , "ALTER TABLE webhook_events ADD COLUMN IF NOT EXISTS pending_ssh JSONB;"
        , "ALTER TABLE webhook_events ADD COLUMN IF NOT EXISTS cancelled_destination TEXT, ADD COLUMN IF NOT EXISTS move_review_generation BIGINT;"
        , "ALTER TABLE webhook_events ADD COLUMN IF NOT EXISTS waiting_for_cleanup BOOLEAN NOT NULL DEFAULT false;"
        , "CREATE INDEX IF NOT EXISTS webhook_events_available ON webhook_events (available_at, id);"
        , "CREATE TABLE IF NOT EXISTS webhook_queue_checkout (singleton BOOLEAN PRIMARY KEY DEFAULT TRUE CHECK (singleton), installation_id TEXT NOT NULL, checkout_path TEXT NOT NULL);"
        , "CREATE TABLE IF NOT EXISTS provider_queue_state (singleton BOOLEAN PRIMARY KEY DEFAULT TRUE CHECK (singleton), state TEXT NOT NULL CHECK (state IN ('open', 'buffering', 'closed', 'receiving')));"
        , "CREATE TABLE IF NOT EXISTS provider_handoff_destination (singleton BOOLEAN PRIMARY KEY DEFAULT TRUE CHECK (singleton), handoff_id TEXT NOT NULL, reviewed_commit TEXT NOT NULL, restored BOOLEAN NOT NULL DEFAULT FALSE);"
        , "ALTER TABLE provider_handoff_destination ADD COLUMN IF NOT EXISTS restored BOOLEAN NOT NULL DEFAULT FALSE;"
        , "ALTER TABLE provider_handoff_destination ADD COLUMN IF NOT EXISTS token_hash TEXT, ADD COLUMN IF NOT EXISTS ownership_hash TEXT, ADD COLUMN IF NOT EXISTS owned BOOLEAN NOT NULL DEFAULT FALSE;"
        , "ALTER TABLE provider_handoff_destination ADD COLUMN IF NOT EXISTS renewal_generation BIGINT NOT NULL DEFAULT 0;"
        , "ALTER TABLE provider_handoff_destination ADD COLUMN IF NOT EXISTS retirement_source TEXT, ADD COLUMN IF NOT EXISTS retirement_destination TEXT, ADD COLUMN IF NOT EXISTS retired BOOLEAN NOT NULL DEFAULT FALSE, ADD COLUMN IF NOT EXISTS retirement_retry_at TIMESTAMPTZ, ADD COLUMN IF NOT EXISTS retirement_error TEXT NOT NULL DEFAULT '';"
        , "CREATE TABLE IF NOT EXISTS provider_handoff_source (singleton BOOLEAN PRIMARY KEY DEFAULT TRUE CHECK (singleton), \
          \handoff_id TEXT NOT NULL, provider_url TEXT NOT NULL, provider_branch TEXT NOT NULL, \
          \source_node TEXT NOT NULL, destination_node TEXT NOT NULL CHECK (source_node <> destination_node), \
          \base_commit TEXT NOT NULL, reviewed_commit TEXT NOT NULL, deadline TIMESTAMPTZ NOT NULL, \
          \phase TEXT NOT NULL CHECK (phase IN ('preparing', 'publishing', 'published', 'transferred', 'cancelled')), \
          \token_hash TEXT, operator_detail TEXT NOT NULL DEFAULT '', next_check_at TIMESTAMPTZ, \
          \CHECK ((phase = 'cancelled') = (token_hash IS NULL)));"
        , "ALTER TABLE provider_handoff_source ADD COLUMN IF NOT EXISTS ownership_proof TEXT;"
        , "ALTER TABLE provider_handoff_source ADD COLUMN IF NOT EXISTS staged BOOLEAN NOT NULL DEFAULT FALSE, ADD COLUMN IF NOT EXISTS branch_tip TEXT;"
        , "ALTER TABLE provider_handoff_destination ADD COLUMN IF NOT EXISTS receipt_received BOOLEAN NOT NULL DEFAULT FALSE;"
        -- Unlike the local ownership records, this review travels with the queue.
        , "CREATE TABLE IF NOT EXISTS provider_move (handoff_id TEXT PRIMARY KEY, reviewed_commit TEXT NOT NULL, source_node TEXT NOT NULL, destination_node TEXT NOT NULL, request_id TEXT, generations JSONB NOT NULL, evidence TEXT NOT NULL, queue_hash TEXT);"
        , "ALTER TABLE provider_handoff_source ADD COLUMN IF NOT EXISTS renewal_generation BIGINT NOT NULL DEFAULT 0;"
        , "ALTER TABLE provider_handoff_source ADD COLUMN IF NOT EXISTS trigger_event BIGINT, ADD COLUMN IF NOT EXISTS trigger_generation BIGINT;"
        , "ALTER TABLE provider_handoff_source DROP COLUMN IF EXISTS dns_verified, ADD COLUMN IF NOT EXISTS drain_completed BOOLEAN NOT NULL DEFAULT FALSE;"
        , "ALTER TABLE provider_handoff_source ADD COLUMN IF NOT EXISTS preparation_error TEXT NOT NULL DEFAULT '';"
        , "CREATE TABLE IF NOT EXISTS provider_cancelled_destination (node TEXT PRIMARY KEY);"
        , "INSERT INTO provider_cancelled_destination SELECT destination_node FROM provider_handoff_source WHERE phase = 'cancelled' ON CONFLICT DO NOTHING;"
        , "CREATE TABLE IF NOT EXISTS provider_forwarded_delivery (handoff_id TEXT NOT NULL, delivery_id BIGINT NOT NULL, PRIMARY KEY (handoff_id, delivery_id));"
        , "CREATE TABLE IF NOT EXISTS provider_delivery_buffer (id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY, project_id INTEGER REFERENCES projects(id), \
          \ref TEXT, before_commit TEXT, after_commit TEXT, \
          \CHECK ((project_id IS NULL AND ref IS NULL AND before_commit IS NULL AND after_commit IS NULL) OR \
          \(project_id IS NOT NULL AND ref IS NOT NULL AND before_commit IS NOT NULL AND after_commit IS NOT NULL)));"
        , "CREATE TABLE IF NOT EXISTS webhook_event_push (event_id BIGINT NOT NULL REFERENCES webhook_events(id) ON DELETE CASCADE, ref TEXT NOT NULL, before_commit TEXT NOT NULL, after_commit TEXT NOT NULL, generation BIGINT NOT NULL, PRIMARY KEY (event_id, ref, before_commit, after_commit));"
        , "CREATE TABLE IF NOT EXISTS provider_attempt (id BIGSERIAL PRIMARY KEY, provider_url TEXT NOT NULL, provider_branch TEXT NOT NULL, revision TEXT NOT NULL, event_id BIGINT, delivery_generation BIGINT, started_at TIMESTAMPTZ NOT NULL DEFAULT now(), finished_at TIMESTAMPTZ, failure JSONB);"
        , "CREATE TABLE IF NOT EXISTS provider_workstation (device TEXT PRIMARY KEY, user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE, expires_at TIMESTAMPTZ NOT NULL);"
        , "CREATE TABLE IF NOT EXISTS provider_request (id TEXT PRIMARY KEY, user_id INTEGER NOT NULL REFERENCES users(id), provider_url TEXT NOT NULL, provider_branch TEXT NOT NULL, revision TEXT NOT NULL, task JSONB NOT NULL, submitted TIMESTAMPTZ NOT NULL DEFAULT now(), started TIMESTAMPTZ, success BOOLEAN, result TEXT);"
        , "ALTER TABLE provider_request ADD COLUMN IF NOT EXISTS proposed_commit TEXT, ADD COLUMN IF NOT EXISTS pending_ssh JSONB, ADD COLUMN IF NOT EXISTS pause TEXT, ADD COLUMN IF NOT EXISTS covered JSONB, ADD COLUMN IF NOT EXISTS prepared_generation TEXT;"
        , "ALTER TABLE provider_attempt ADD COLUMN IF NOT EXISTS request_id TEXT REFERENCES provider_request(id);"
        , "CREATE INDEX IF NOT EXISTS provider_attempt_request ON provider_attempt(request_id) WHERE request_id IS NOT NULL;"
        , "CREATE INDEX IF NOT EXISTS provider_waiting ON provider_request (submitted) WHERE success IS NULL;"
        , "CREATE TABLE IF NOT EXISTS provider_request_output (sequence BIGSERIAL PRIMARY KEY, request TEXT NOT NULL REFERENCES provider_request(id), message TEXT NOT NULL);"
        , "CREATE INDEX IF NOT EXISTS provider_output_order ON provider_request_output (request,sequence);"
        , "CREATE TABLE IF NOT EXISTS provider_worker (singleton BOOLEAN PRIMARY KEY CHECK(singleton), heartbeat TIMESTAMPTZ NOT NULL DEFAULT now(), status TEXT NOT NULL DEFAULT '', revision TEXT NOT NULL DEFAULT '');"
        , "ALTER TABLE provider_worker ADD COLUMN IF NOT EXISTS local_since TIMESTAMPTZ, ADD COLUMN IF NOT EXISTS wake TIMESTAMPTZ, ADD COLUMN IF NOT EXISTS recheck_at TIMESTAMPTZ, ADD COLUMN IF NOT EXISTS publisher TEXT, ADD COLUMN IF NOT EXISTS checked_at TIMESTAMPTZ, ADD COLUMN IF NOT EXISTS check_requested BOOLEAN NOT NULL DEFAULT FALSE;"
        , "ALTER TABLE provider_attempt DROP COLUMN IF EXISTS targets;"
        , "CREATE TABLE IF NOT EXISTS provider_progress (sequence BIGSERIAL PRIMARY KEY, attempt BIGINT NOT NULL REFERENCES provider_attempt(id), recorded_at TIMESTAMPTZ NOT NULL DEFAULT now(), event JSONB NOT NULL);"
        , "CREATE INDEX IF NOT EXISTS provider_progress_attempt ON provider_progress (attempt, sequence);"
        , "CREATE TABLE IF NOT EXISTS provider_publication (singleton BOOLEAN PRIMARY KEY CHECK (singleton), event_id BIGINT NOT NULL UNIQUE REFERENCES webhook_events(id) ON DELETE CASCADE, generation BIGINT NOT NULL, provider_url TEXT NOT NULL, provider_branch TEXT NOT NULL, base_commit TEXT NOT NULL, proposed_commit TEXT NOT NULL, deploy_commit TEXT, targets JSONB NOT NULL);"
        , "ALTER TABLE provider_publication ADD COLUMN IF NOT EXISTS requested_generation TEXT;"
        , "ALTER TABLE provider_publication ADD COLUMN IF NOT EXISTS allow_dropped_webhook_hosts BOOLEAN NOT NULL DEFAULT FALSE;"
        , "CREATE TABLE IF NOT EXISTS provider_published_push (repository_host TEXT NOT NULL, repository_id TEXT NOT NULL, ref TEXT NOT NULL, before_commit TEXT NOT NULL, after_commit TEXT NOT NULL, PRIMARY KEY (repository_host, repository_id, ref, before_commit, after_commit));"
        , "CREATE TABLE IF NOT EXISTS provider_branch_deployment (singleton BOOLEAN PRIMARY KEY CHECK (singleton), provider_url TEXT NOT NULL, provider_branch TEXT NOT NULL, seen_commit TEXT NOT NULL, attempted_commit TEXT, deployed_commit TEXT, status TEXT NOT NULL DEFAULT '', details TEXT NOT NULL DEFAULT '', retry_at TIMESTAMPTZ, delivery_generation BIGINT NOT NULL DEFAULT 0);"
        , "ALTER TABLE provider_branch_deployment ADD COLUMN IF NOT EXISTS pending_ssh JSONB;"
        , "ALTER TABLE provider_branch_deployment ADD COLUMN IF NOT EXISTS waiting_for_cleanup BOOLEAN NOT NULL DEFAULT false;"
        , "ALTER TABLE webhook_events ADD COLUMN IF NOT EXISTS failure TEXT, ADD COLUMN IF NOT EXISTS failure_details TEXT;"
        , "CREATE TABLE IF NOT EXISTS provider_project_deployment (singleton BOOLEAN PRIMARY KEY CHECK (singleton), event_id BIGINT NOT NULL, status TEXT NOT NULL, details TEXT NOT NULL DEFAULT '');"
        , "ALTER TABLE provider_project_deployment ADD COLUMN IF NOT EXISTS generation BIGINT;"
        , "CREATE TABLE IF NOT EXISTS provider_project_manual_notice (event_id BIGINT NOT NULL, generation BIGINT NOT NULL, project_id INTEGER NOT NULL REFERENCES projects(id) ON DELETE CASCADE, details TEXT NOT NULL, PRIMARY KEY (event_id, generation));"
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
  -- Before per-use approval the project token row also assigned the
  -- webhook owner. Import that assignment once. A restart after removal
  -- must never restore a grant from the webhook.
  [Only upgrade] <- query_ conn "SELECT to_regclass('repository_permissions') IS NULL"
  when upgrade $ do
    void $ execute_ conn "DELETE FROM gitlab_tokens AS older USING gitlab_tokens AS newer \
      \WHERE older.project_id IS NULL AND newer.project_id IS NULL AND older.id < newer.id \
      \AND (older.user_id, older.git_host) = (newer.user_id, newer.git_host)"
    void $ execute_ conn "CREATE UNIQUE INDEX gitlab_connection ON gitlab_tokens(user_id,git_host) WHERE project_id IS NULL"
    void $ execute_ conn "CREATE TABLE repository_permissions (provider_url text NOT NULL, consumer text NOT NULL, \
      \git_host text NOT NULL, repo_path text NOT NULL, repo_id bigint NOT NULL, connection_id integer NOT NULL REFERENCES gitlab_tokens(id) ON DELETE CASCADE, \
      \consumer_repo text NOT NULL DEFAULT '', consumer_id bigint, checked_at timestamptz, PRIMARY KEY(provider_url, consumer, git_host, repo_path))"
    void $ execute conn "INSERT INTO repository_permissions(provider_url,consumer,git_host,repo_path,repo_id,connection_id,consumer_repo,consumer_id) \
      \SELECT DISTINCT ON (p.id) ?,p.flake_input,p.git_host,p.repo_path,p.repo_id,personal.id,p.git_host||'/'||p.repo_path,p.repo_id FROM projects p \
      \JOIN gitlab_tokens a ON a.project_id=p.id AND a.git_host=p.git_host \
      \JOIN gitlab_tokens personal ON personal.user_id=a.user_id AND personal.git_host=p.git_host AND personal.project_id IS NULL \
      \ORDER BY p.id, a.id DESC" (Only cfg.appRepository.url)
    void $ execute_ conn "UPDATE gitlab_tokens SET token='' WHERE project_id IS NOT NULL"
  void $ execute_ conn "ALTER TABLE repository_permissions ADD COLUMN IF NOT EXISTS problem text, ADD COLUMN IF NOT EXISTS retry_at timestamptz, \
    \ADD COLUMN IF NOT EXISTS consumer_repo text NOT NULL DEFAULT '', ADD COLUMN IF NOT EXISTS consumer_id bigint"
  -- Pending decisions confer no access. Signing out cancels unfinished approvals.
  void $ execute_ conn "CREATE TABLE IF NOT EXISTS repository_approvals (provider_url text NOT NULL, consumer text NOT NULL, git_host text NOT NULL, \
    \repo_path text NOT NULL, session_id text NOT NULL REFERENCES sessions(id) ON DELETE CASCADE, selection text NOT NULL, \
    \revision text NOT NULL, mode text NOT NULL, retry_at timestamptz NOT NULL, PRIMARY KEY(provider_url,consumer,git_host,repo_path))"
  void $ execute_ conn "ALTER TABLE provider_repository_check ADD COLUMN IF NOT EXISTS retry_at timestamptz"
  -- The working and fetched revisions can use the same pin for different
  -- projects. Zero represents a use without a GitLab consumer ID.
  void $ execute_ conn "ALTER TABLE repository_approvals ADD COLUMN IF NOT EXISTS consumer_repo text NOT NULL DEFAULT '', ADD COLUMN IF NOT EXISTS consumer_id bigint NOT NULL DEFAULT 0"
  [Only oldKey] <- query_ conn "SELECT EXISTS (SELECT FROM pg_constraint WHERE conrelid='repository_permissions'::regclass AND contype='p' AND cardinality(conkey)=4)"
  when oldKey $ do
    void $ execute_ conn "UPDATE repository_permissions SET consumer_id=0 WHERE consumer_id IS NULL"
    void $ execute_ conn "ALTER TABLE repository_permissions ALTER COLUMN consumer_id SET DEFAULT 0, ALTER COLUMN consumer_id SET NOT NULL, \
      \DROP CONSTRAINT repository_permissions_pkey, ADD PRIMARY KEY(provider_url,consumer,git_host,repo_path,consumer_repo,consumer_id)"
    void $ execute_ conn "ALTER TABLE repository_approvals DROP CONSTRAINT repository_approvals_pkey, ADD PRIMARY KEY(provider_url,consumer,git_host,repo_path,consumer_repo,consumer_id)"
  void $ execute_ conn "ALTER TABLE webhook_events ADD COLUMN IF NOT EXISTS waiting_for_access boolean NOT NULL DEFAULT false, ADD COLUMN IF NOT EXISTS access_scope text"
  void $ execute_ conn "ALTER TABLE provider_branch_deployment ADD COLUMN IF NOT EXISTS access_scope text"
  -- These are descriptions for the review, never authority to fetch.
  void $ execute_ conn "CREATE TABLE IF NOT EXISTS repository_inputs (provider_url text NOT NULL, source_key text NOT NULL, inputs jsonb NOT NULL, \
    \PRIMARY KEY(provider_url,source_key))"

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

enqueueProviderPush :: Connection -> ProviderRepository -> IO ()
enqueueProviderPush conn repo = do
  wakeWorker conn
  let repository = (repo.url, repo.branch)
  void $ execute conn
    "DELETE FROM provider_branch_deployment WHERE (provider_url, provider_branch) <> (?, ?)" repository
  void $ execute conn
    "INSERT INTO provider_branch_deployment (singleton, provider_url, provider_branch, seen_commit, retry_at) VALUES (TRUE, ?, ?, '', now()) \
    \ON CONFLICT (singleton) DO UPDATE SET delivery_generation = provider_branch_deployment.delivery_generation + 1, retry_at = now()"
    repository

enqueueProjectPush :: Connection -> Int64 -> (Text, Text, Text) -> IO ()
enqueueProjectPush conn pid (ref, before, after) = do
  wakeWorker conn
  -- A new push can remove an unapproved input. Recheck its own lock,
  -- leaving published work and unrelated deployment holds in place.
  void $ execute conn
    "WITH queued AS (INSERT INTO webhook_events AS event (project_id) VALUES (?) ON CONFLICT (project_id) DO UPDATE SET generation = event.generation + 1, \
    \(available_at,waiting_for_access,access_scope,failure,failure_details) = \
    \(SELECT CASE WHEN recheck THEN now() ELSE event.available_at END, event.waiting_for_access AND NOT recheck, \
    \CASE WHEN NOT recheck THEN event.access_scope END, CASE WHEN NOT recheck THEN event.failure END, \
    \CASE WHEN NOT recheck THEN event.failure_details END FROM \
    \(SELECT event.available_at='infinity' AND NOT (event.waiting_for_host_key OR event.waiting_for_cleanup) \
    \AND NOT EXISTS (SELECT FROM provider_publication WHERE event_id=event.id AND (deploy_commit IS NOT NULL OR generation=0)) AS recheck) AS state) \
    \RETURNING id, generation) \
    \INSERT INTO webhook_event_push (event_id, ref, before_commit, after_commit, generation) SELECT id, ?, ?, ?, generation FROM queued \
    \ON CONFLICT (event_id, ref, before_commit, after_commit) DO UPDATE SET generation = EXCLUDED.generation"
    (pid, ref, before, after)

finishProjectDelivery :: Connection -> Int64 -> Int64 -> IO [Only Text]
finishProjectDelivery conn eventId generation = do
  proposals <- query conn "DELETE FROM provider_publication WHERE event_id = ? RETURNING proposed_commit" (Only eventId)
  deleted <- execute conn "DELETE FROM webhook_events WHERE id = ? AND generation = ?" (eventId, generation)
  -- A newer delivery goes behind the other ready projects.
  when (deleted == 0) $ do
    _ <- execute conn "UPDATE webhook_events SET available_at = clock_timestamp(), failure = NULL, failure_details = NULL, waiting_for_host_key = false, pending_ssh = NULL, waiting_for_access = false, access_scope = NULL WHERE id = ?" (Only eventId)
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
