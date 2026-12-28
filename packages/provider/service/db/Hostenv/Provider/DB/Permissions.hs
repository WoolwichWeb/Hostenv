{-# LANGUAGE NoFieldSelectors #-}
module Hostenv.Provider.DB.Permissions
  ( Grant(..), Waiting, Choice(..), Outcome(..), Retry(..)
  , permission, savedPermissions, reviewAccount, waitingAccess, decide, checked
  , claimRetry, cancelApproval, resume, saveInputs, readInputs, discardInputs ) where

import Control.Monad (forM_,unless,void,when)
import Control.Monad.Trans.Except (throwE)
import Data.Aeson qualified as A
import Data.ByteString.Lazy qualified as BL
import Data.Int (Int64)
import Data.Maybe (isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8)
import Database.PostgreSQL.Simple (Only(..),(:.)(..),execute,execute_)
import Hostenv.Provider.DB.Internal.Access hiding (Permission)
import Hostenv.Provider.DB.Internal.Access qualified as Access
import Hostenv.Provider.DB.Internal.Connection
import Hostenv.Provider.DB.Internal.Inputs (administrator)
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types hiding (Grant)
import Hostenv.Provider.DB.Internal.Types qualified as Types
import Hostenv.Provider.DB.Service (SessionInfo(..),User(..))

data Grant = ReadGrant
  { ownerAddress :: Text, ownerId :: Maybe Int64, connection :: Int, username :: Text
  , projectId :: Int64, checked :: Maybe Text, failure :: Maybe Text, retry :: Maybe Text
  , grantId :: Types.Grant } deriving (Eq,Show)

type Waiting = [(Int64,Int64,Text)]
data Choice = Choice Text Text Text Text Int64 (Maybe Grant) Outcome
data Outcome = Allow Int Int64 | Remove | Verified | Unavailable | RetryLater Text
data Retry = Approval Text Text Text Text | Permission Text Text Text Text

waiting :: Tx Waiting
waiting = rows "SELECT e.id,coalesce(b.generation,e.generation),e.access_scope FROM deployment.webhook_events e \
  \JOIN repository.configuration c USING(provider_id) LEFT JOIN deployment.provider_publication b \
  \ON (b.provider_id,b.event_id)=(e.provider_id,e.id) AND (b.deploy_commit IS NOT NULL OR b.generation=0) \
  \WHERE e.waiting_for_access AND e.access_scope IS NOT NULL ORDER BY e.id FOR SHARE OF e" ()

waitingAccess :: Database -> IO (Either Problem Waiting)
waitingAccess db = runWrite db "Check deliveries awaiting access" waiting

lookupGrant :: Text -> Text -> Text -> Text -> Tx (Maybe Grant)
lookupGrant input host path owner = do
  found <- rows "SELECT consumer_repo,nullif(consumer_id,0),connection_id,username,repo_id, \
    \to_char(checked_at AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI UTC'),problem, \
    \to_char(retry_at AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI:SS UTC'),grant_id FROM repository.active_reads \
    \WHERE (consumer,git_host,repo_path,consumer_repo)=(?,?,?,?)" (input,host,path,owner)
  case found of
    [(o,n,c,u,r,t,f,next,key)] -> pure (Just (ReadGrant o n c u r t f next key))
    [] -> pure Nothing
    _ -> throwE Conflict

permission :: Database -> Text -> Text -> Text -> Text -> IO (Either Problem (Maybe Grant))
permission db input host path owner = readSnapshot db "Find repository permission" (lookupGrant input host path owner)

savedPermissions :: Database -> IO (Either Problem [(Text,Text,Text,Text,Maybe Grant)])
savedPermissions db = readSnapshot db "Read repository permissions" $ do
  entries <- rows "SELECT git_host,repo_path,consumer,consumer_repo FROM repository.active_reads" ()
  mapM (\(h,r,c,o) -> do g <- lookupGrant c h r o; pure (h,r,c,o,g)) entries

reviewAccount :: Database -> Login -> Text -> Text -> Text -> IO (Either Problem (Maybe Int,[(Text,Text,Text)]))
reviewAccount db login host path revision = readSnapshot db "Review repository access" $ do
  ids <- rows "SELECT c.connection_number FROM identity.accounts a JOIN identity.issuers i ON i.id=a.issuer_id \
    \JOIN identity.connections c ON c.account_id=a.id JOIN identity.connection_periods t ON t.connection_id=c.id \
    \JOIN identity.credentials k ON k.connection_id=c.id WHERE a.login_number=? AND i.base_url='https://'||? \
    \AND i.service_type='gitlab' AND t.revoked_at IS NULL AND 'read_repository'=ANY(string_to_array(k.scopes,' '))"
    (login,host)
  pending <- rows "SELECT consumer,consumer_repo,to_char(retry_at AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI:SS UTC') \
    \FROM repository.repository_approvals JOIN repository.configuration USING(provider_id,provider_url) \
    \WHERE (repository_approvals.git_host,repo_path,revision)=(?,?,?)" (host,path,revision)
  pure (case ids of [Only key] -> Just key; _ -> Nothing,pending)

decide :: Database -> SessionInfo -> Waiting -> Text -> Text -> [Choice] -> IO (Either Problem ())
decide db session expected revision mode choices = runWrite db "Save repository permissions" $ do
  (p,url) <- lockAccess
  (who,account) <- administrator p (Login session.sessionUser.userId)
  valid <- rows "SELECT true FROM identity.sessions WHERE session_key=? AND csrf_token=? AND user_id=? \
    \AND expires_at>clock_timestamp() AND revoked_at IS NULL FOR SHARE" (session.sessionId,session.sessionCsrf,who)
  unless (valid == [Only True]) (throwE Denied)
  current <- waiting
  unless (current == expected) (throwE Stale)
  forM_ choices $ \(Choice input host path owner number prior outcome) -> do
    currentGrant <- lookupGrant input host path owner
    unless (fmap (.grantId) currentGrant == fmap (.grantId) prior) (throwE Stale)
    let fields = (p,url,input,host,path,owner,number)
    void $ onConnection $ \c -> execute c
      "DELETE FROM repository.repository_approvals WHERE (provider_id,provider_url,consumer,git_host,repo_path,consumer_repo,consumer_id)=(?,?,?,?,?,?,?)" fields
    case outcome of
      RetryLater selection | isNothing prior -> change
        "INSERT INTO repository.repository_approvals(provider_id,provider_url,consumer,git_host,repo_path,consumer_repo,consumer_id, \
        \session_id,selection,revision,mode,retry_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,clock_timestamp()+interval '1 minute')"
        (fields :. (session.sessionId,selection,revision,mode))
      Remove | Just g <- currentGrant -> do
        change "UPDATE repository.access_grants SET revoked_at=clock_timestamp() WHERE provider_id=? AND id=? AND revoked_at IS NULL"
          (p,g.grantId)
        audit p (Just who) (Access.Permission g.grantId True)
      Allow key external | isNothing prior -> do
        origin <- issuer host
        conn <- rows "SELECT c.id FROM identity.connections c JOIN identity.accounts a ON a.id=c.account_id \
          \JOIN identity.connection_periods t ON t.connection_id=c.id JOIN identity.credentials k ON k.connection_id=c.id \
          \WHERE c.connection_number=? AND a.id=? AND a.issuer_id=? AND t.revoked_at IS NULL \
          \AND 'read_repository'=ANY(string_to_array(k.scopes,' ')) FOR SHARE OF c,t,k" (key,account,origin)
        connection <- case conn of
          [Only active] -> pure (active :: ConnectionId)
          _ -> throwE Denied
        when (owner==host<>"/"<>path && number/=external) (throwE Stale)
        consumer <- reviewedConsumer p who input owner number
        repo <- identify p who origin external path
        Only grant <- one "INSERT INTO repository.access_grants(provider_id,consumer_id,repository_id,approved_path_id,connection_id,capability,granted_by) \
          \SELECT ?,?,repository_id,id,?,'read',? FROM repository.repository_paths WHERE repository_id=? AND path=? AND valid_until IS NULL RETURNING id"
          (p,consumer,connection,who,repo,path)
        change "INSERT INTO repository.grant_checks(provider_id,grant_id,consumer_repo,external_consumer_id,checked_at) VALUES (?,?,?,?,now())"
          (p,grant,owner,number)
        audit p (Just who) (Access.Permission grant False)
        restart p
      Verified | Just _ <- currentGrant -> restart p
      Unavailable -> pure ()
      _ -> throwE Stale

identify :: Provider -> Person -> Issuer -> Int64 -> Text -> Tx Repository
identify p who origin external path = do
  unless (external>0 && not (T.null path)) (throwE Denied)
  repo <- repository origin (T.pack (show external))
  closed <- assign p origin repo path
  forM_ closed $ \key -> audit p (Just who) (Access.Permission key True)
  pure repo

-- Keep permissions for two projects that used the same pin separately
-- withdrawable. A reviewed project can exist before webhook registration.
reviewedConsumer :: Provider -> Person -> Text -> Text -> Int64 -> Tx ConsumerId
reviewedConsumer p who input owner number
  | T.null input = do
      unless (T.null owner && number==0) (throwE Denied)
      fromOnly <$> one "SELECT consumer_id FROM repository.configuration WHERE provider_id=?" (Only p)
  | otherwise = do
      let (host,suffix) = T.breakOn "/" owner
      repo <- if number==0 then pure Nothing else do
        origin <- issuer host
        Just <$> identify p who origin number (T.drop 1 suffix)
      found <- rows "SELECT c.id FROM repository.consumers c JOIN repository.projects r \
        \ON (r.provider_id,r.id)=(c.provider_id,c.project_id) LEFT JOIN repository.reviewed_projects k \
        \ON (k.provider_id,k.consumer_id)=(c.provider_id,c.id) LEFT JOIN repository.sources s \
        \ON (s.provider_id,s.consumer_id)=(c.provider_id,c.id) AND s.valid_until IS NULL \
        \WHERE c.provider_id=? AND r.retired_at IS NULL AND coalesce(k.input_name,r.flake_input)=? \
        \AND (k.repository_id=? OR (k.repository_id IS NULL AND (s.repository_id IS NULL OR s.repository_id=? OR ?::uuid IS NULL))) \
        \ORDER BY k.repository_id IS NULL LIMIT 1" (p,input,repo,repo,repo)
      consumer <- case found of
        [Only key] -> pure key
        _ -> do
          -- A Tack input may be an alias. Reserve a separate project
          -- for this review without claiming a name in the provider's plan.
          Only project <- one "INSERT INTO repository.projects(provider_id,organisation,name,flake_input) VALUES (?,?,?,?) RETURNING id"
            (p,host<>"/"<>T.pack (show number),input,if number==0 then Just input else Nothing)
          fromOnly <$> one "INSERT INTO repository.consumers(provider_id,kind,project_id) VALUES (?,'project',?) RETURNING id" (p,project :: Project)
      forM_ repo $ \key -> void $ onConnection $ \c -> execute c
        "INSERT INTO repository.reviewed_projects(provider_id,input_name,repository_id,consumer_id) VALUES (?,?,?,?) \
        \ON CONFLICT (provider_id,input_name,repository_id) DO UPDATE SET consumer_id=excluded.consumer_id" (p,input,key,consumer)
      pure consumer

checked :: Database -> Grant -> Bool -> Maybe Text -> IO (Either Problem Bool)
checked db grant temporary reason = runWrite db "Record repository access check" $ do
  Only open <- one "SELECT state IN ('open','receiving') FROM local.provider_queue_state FOR SHARE" ()
  -- Reading a sealed checkout must leave its transfer inventory intact.
  if not open then fromOnly <$> one "SELECT EXISTS (SELECT FROM repository.active_reads WHERE grant_id=?)" (Only grant.grantId)
  else do
    count <- onConnection $ \c -> execute c "UPDATE repository.grant_checks k SET problem=?, \
      \retry_at=CASE WHEN ? THEN clock_timestamp()+interval '1 minute' WHEN ?::text IS NULL THEN k.retry_at END, \
      \checked_at=CASE WHEN ?::text IS NULL THEN now() ELSE k.checked_at END FROM repository.active_reads a \
      \WHERE (k.provider_id,k.grant_id)=(a.provider_id,a.grant_id) AND a.grant_id=?" (reason,temporary,reason,reason,grant.grantId)
    pure (count==1)

restart :: Provider -> Tx ()
restart p = onConnection $ \c -> do
  void $ execute c "UPDATE repository.grant_checks SET retry_at=NULL WHERE provider_id=? AND problem IS NULL AND retry_at IS NOT NULL" (Only p)
  void $ execute_ c "UPDATE local.provider_handoff_destination SET retirement_retry_at=NULL WHERE restored AND owned AND NOT retired"
  void $ execute c "UPDATE deployment.webhook_events SET available_at=now(),waiting_for_access=false \
    \WHERE provider_id=? AND waiting_for_access AND available_at='infinity'" (Only p)
  void $ execute c "UPDATE deployment.provider_branch_deployment SET retry_at=now() WHERE provider_id=? \
    \AND retry_at='infinity' AND access_scope IS NOT NULL" (Only p)

resume :: Database -> IO (Either Problem ())
resume db = runWrite db "Resume deployments after restoring access" (lockAccess >>= restart . fst)

claimRetry :: Database -> Bool -> IO (Either Problem (Maybe Retry))
claimRetry db migration = runWrite db "Find pending repository access check" $ do
  (p,url) <- lockAccess
  pending <- rows "UPDATE repository.repository_approvals SET retry_at=clock_timestamp()+interval '1 minute' \
    \WHERE (provider_id,consumer,git_host,repo_path,consumer_repo,consumer_id,provider_url)= \
    \(SELECT provider_id,consumer,git_host,repo_path,consumer_repo,consumer_id,provider_url FROM repository.repository_approvals \
    \WHERE provider_id=? AND provider_url=? AND (mode=?)=? AND retry_at<=now() \
    \ORDER BY retry_at LIMIT 1 FOR UPDATE SKIP LOCKED) RETURNING session_id,selection,revision,mode" (p,url,"?migration" :: Text,migration)
  case pending of
    [(sid,choice,revision,mode)] -> pure (Just (Approval sid choice revision mode))
    _ | migration -> pure Nothing
    _ -> do
      saved <- rows "UPDATE repository.grant_checks k SET retry_at=clock_timestamp()+interval '1 minute' \
        \FROM (SELECT r.* FROM repository.grant_checks c JOIN repository.active_reads r USING(provider_id,grant_id) \
        \WHERE c.provider_id=? AND c.retry_at<=now() ORDER BY c.retry_at LIMIT 1 FOR UPDATE OF c SKIP LOCKED) a \
        \WHERE (k.provider_id,k.grant_id)=(a.provider_id,a.grant_id) RETURNING a.git_host,a.repo_path,a.consumer,a.consumer_repo" (Only p)
      pure $ case saved of
        [(h,path,input,owner)] -> Just (Permission h path input owner)
        _ -> Nothing

cancelApproval :: Database -> Text -> Text -> IO (Either Problem ())
cancelApproval db sid choice = runWrite db "Cancel pending repository approval" $ do
  (p,url) <- lockAccess
  void $ onConnection $ \c -> execute c "DELETE FROM repository.repository_approvals WHERE provider_id=? AND provider_url=? \
    \AND session_id=? AND selection=?" (p,url,sid,choice)

saveInputs :: Database -> Text -> A.Value -> IO (Either Problem ())
saveInputs db key inputs = runWrite db "Save repository inputs" $ do
  Only open <- one "SELECT state IN ('open','receiving') FROM local.provider_queue_state FOR SHARE" ()
  when open $ void $ onConnection $ \c -> execute c
    "INSERT INTO repository.repository_inputs AS r(provider_id,provider_url,source_key,inputs) SELECT provider_id,provider_url,?,?::jsonb \
    \FROM repository.configuration ON CONFLICT(provider_id,provider_url,source_key) DO UPDATE SET inputs=excluded.inputs WHERE r.inputs<>excluded.inputs"
    (key,decodeUtf8 (BL.toStrict (A.encode inputs)))

readInputs :: Database -> Text -> IO (Either Problem (Maybe Text))
readInputs db key = readSnapshot db "Read repository inputs" $ do
  found <- rows "SELECT inputs::text FROM repository.repository_inputs JOIN repository.configuration USING(provider_id,provider_url) WHERE source_key=?" (Only key)
  pure $ case found of [Only description] -> Just description; _ -> Nothing

discardInputs :: Database -> Text -> IO (Either Problem ())
discardInputs db key = runWrite db "Discard previous registration inputs" $ do
  (p,url) <- lockAccess
  void $ onConnection $ \c -> execute c "DELETE FROM repository.repository_inputs WHERE provider_id=? AND provider_url=? AND source_key=?" (p,url,key)
