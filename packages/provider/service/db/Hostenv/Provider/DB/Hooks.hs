module Hostenv.Provider.DB.Hooks
  ( Registration, secret, externalId, addresses, prepare, confirm
  , knownAddresses, pendingUpdates, Update, details, nextUpdate, finishUpdate ) where

import Control.Monad (forM_,void)
import Data.Int (Int64)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime)
import Database.PostgreSQL.Simple (Only(..),Query,execute)
import Database.PostgreSQL.Simple.Types (PGArray(..))
import Hostenv.Provider.DB.Internal.Connection
import Hostenv.Provider.DB.Internal.Delivery (scheduleFleetCheck,subscribeHook)
import Hostenv.Provider.DB.Internal.Inputs (administrator,providerLock)
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types hiding (Registration)

data Registration = Registration
  { row :: Int, project :: Maybe Project, owner :: Login, secret :: Text
  , externalId :: Maybe Text, addresses :: [Text], url :: Text }

remember :: Provider -> Int -> Text -> Tx ()
remember p row url = change
  "UPDATE repository.hook_registrations SET possible_webhook_urls=ARRAY( \
  \SELECT DISTINCT address FROM unnest(possible_webhook_urls || ARRAY[update_target,?]) AS urls(address) \
  \WHERE address IS NOT NULL AND address IS DISTINCT FROM webhook_url) WHERE provider_id=? AND id=?" (url,p,row)

prepare :: Database -> Login -> Maybe Int -> Text -> Int64 -> Text -> Text -> IO (Either Problem Registration)
prepare db login number host repo candidate url = runWrite db "Prepare GitLab webhook" $ do
  p <- providerLock
  void (administrator p login)
  (project,row) <- case number of
    Just n -> do
      Only key <- one "SELECT r.id FROM repository.projects r JOIN public.projects q \
        \ON (r.provider_id,r.registration_number)=(q.provider_id,q.id) WHERE q.provider_id=? AND q.id=? AND q.git_host=? AND q.repo_id=?" (p,n,host,repo)
      Only row <- one "INSERT INTO repository.hook_registrations AS h(provider_id,project_id,secret) VALUES (?,?,?) \
        \ON CONFLICT (provider_id,project_id) DO UPDATE SET secret=h.secret RETURNING id" (p,n,candidate)
      pure (Just key,row)
    Nothing -> do
      void $ onConnection $ \c -> execute c "UPDATE repository.hook_registrations SET provider_url=NULL \
        \WHERE provider_id=? AND provider_host=? AND provider_repo_id<>?" (p,host,show repo)
      Only row <- one "INSERT INTO repository.hook_registrations(provider_id,provider_host,provider_repo_id,provider_url,secret) \
        \SELECT provider_id,git_host,?,provider_url,? FROM repository.configuration WHERE provider_id=? AND git_host=? \
        \ON CONFLICT (provider_id,provider_host,provider_repo_id) DO UPDATE SET provider_url=excluded.provider_url RETURNING id"
        (show repo,candidate,p,host)
      pure (Nothing,row)
  (secret,hook,PGArray addresses) <- one "SELECT secret,webhook_id,possible_webhook_urls || array_remove(ARRAY[webhook_url,update_target],NULL) \
    \FROM repository.hook_registrations WHERE provider_id=? AND id=?" (p,row)
  remember p row url
  pure (Registration row project login secret hook addresses url)

confirm :: Database -> Registration -> Int64 -> IO (Either Problem ())
confirm db reg external = runWrite db "Confirm GitLab webhook" $ do
  p <- providerLock
  void (administrator p reg.owner)
  let hookId = T.pack (show external)
      owner = case reg.project of Just _ -> Nothing; Nothing -> Just reg.owner
  hook <- subscribeHook p reg.project hookId reg.url ("registration/"<>T.pack (show reg.row)) True
  change "UPDATE repository.hook_registrations SET hook_id=?,webhook_id=?,webhook_url=?,provider_webhook_user_id=?,updated_at=now(), \
    \update_target=NULL,update_token_id=NULL,update_retry_at=NULL,update_error=NULL,possible_webhook_urls='{}' \
    \WHERE provider_id=? AND id=? AND secret=? AND webhook_id IS NOT DISTINCT FROM ?"
    (hook,hookId,reg.url,owner,p,reg.row,reg.secret,reg.externalId)
  case reg.project of
    Nothing -> void (scheduleFleetCheck p)
    Just _ -> pure ()

knownAddresses :: Database -> IO (Either Problem [Text])
knownAddresses db = readSnapshot db "Read webhook addresses" $ map fromOnly <$> rows
  "SELECT address FROM repository.hook_registrations h JOIN repository.configuration c USING(provider_id) \
  \CROSS JOIN LATERAL unnest(possible_webhook_urls || ARRAY[webhook_url,update_target]) AS urls(address) \
  \WHERE address IS NOT NULL AND (project_id IS NOT NULL OR (h.provider_host,h.provider_url)=(c.git_host,c.provider_url))" ()

pending :: Query
pending =
  "WITH pending AS ( \
  \SELECT h.*,coalesce(q.git_host,h.provider_host) AS git_host,coalesce(q.repo_path,?) AS repo_path, \
  \coalesce(q.repo_id::text,h.provider_repo_id) AS repo_id,coalesce(o.user_id,h.provider_webhook_user_id,g.user_id) AS owner_id, \
  \'https://'||?||'/webhook/'||(CASE WHEN q.id IS NULL THEN 'provider' ELSE q.webhook_address END) AS target \
  \FROM repository.hook_registrations h JOIN repository.configuration c USING(provider_id) \
  \LEFT JOIN public.projects q ON (q.provider_id,q.id)=(h.provider_id,h.project_id) \
  \LEFT JOIN repository.hook_owners o ON (o.provider_id,o.project_id)=(h.provider_id,h.project_id) \
  \LEFT JOIN repository.provider_git_account g ON (g.provider_id,g.provider_url)=(h.provider_id,h.provider_url) \
  \WHERE (h.webhook_url IS NOT NULL OR cardinality(h.possible_webhook_urls)>0) \
  \AND (q.id IS NOT NULL OR (h.provider_host,h.provider_url)=(c.git_host,c.provider_url)) \
  \AND (h.update_target IS NOT NULL OR cardinality(h.possible_webhook_urls)>0 OR lower(rtrim(split_part(h.webhook_url,'/',3),'.'))<>?)) "

pendingUpdates :: Database -> (Text,Text,Text) -> IO (Either Problem [(Text,Text,Maybe Text,Maybe Text)])
pendingUpdates db params = readSnapshot db "Read outstanding webhook changes" $ rows
  (pending <> "SELECT h.git_host||'/'||h.repo_path,coalesce(h.webhook_url,h.possible_webhook_urls[1]),a.username, \
    \CASE WHEN h.target IS NULL OR h.webhook_id IS NULL \
    \THEN 'GitLab has not confirmed this webhook. Retry setup for this repository to check for an existing webhook.' \
    \WHEN h.owner_id IS NULL THEN 'Set up the webhook again with a GitLab account that can manage it.' \
    \WHEN h.target=h.update_target THEN h.update_error END \
    \FROM pending h LEFT JOIN identity.accounts a ON a.login_number=h.owner_id ORDER BY 1") params

data Update = Update Int UTCTime (Text,Text,Text,Text,Text,Int)

details :: Update -> (Text,Text,Text,Text,Text,Int)
details (Update _ _ result) = result

nextUpdate :: Database -> (Text,Text,Text) -> IO (Either Problem (Maybe Update))
nextUpdate db params = runWrite db "Prepare webhook address change" $ do
  p <- providerLock
  found <- rows (pending <> "SELECT h.id,h.git_host,h.repo_id,h.webhook_id,h.target,h.secret,c.connection_number \
    \FROM pending h JOIN identity.accounts a ON a.login_number=h.owner_id JOIN identity.issuers i ON i.id=a.issuer_id \
    \JOIN identity.connections c ON c.account_id=a.id JOIN identity.credentials k ON k.connection_id=c.id \
    \JOIN identity.connection_periods t ON t.connection_id=c.id WHERE i.base_url='https://'||h.git_host AND t.revoked_at IS NULL \
    \AND h.target IS NOT NULL AND h.webhook_id IS NOT NULL AND 'api'=ANY(string_to_array(k.scopes,' ')) \
    \AND (h.update_target IS DISTINCT FROM h.target OR h.update_token_id IS DISTINCT FROM c.connection_number \
    \OR h.update_retry_at<=now()) ORDER BY h.id LIMIT 1") params
  case found of
    [(row,host,repo,hook,target,secret,token)] -> do
      remember p row target
      Only retryAt <- one "UPDATE repository.hook_registrations SET update_target=?,update_token_id=?,update_retry_at=now()+interval '1 minute', \
        \update_error=NULL WHERE provider_id=? AND id=? RETURNING update_retry_at" (target,token,p,row)
      pure (Just (Update row retryAt (host,repo,hook,target,secret,token)))
    _ -> pure Nothing

finishUpdate :: Database -> Update -> Either (Bool,Text) () -> IO (Either Problem ())
finishUpdate db (Update row retryAt (_,_,_,target,_,token)) result = runWrite db "Record webhook address change" $ do
  p <- providerLock
  -- A fresh sign-in clears the pending token. A later attempt can use
  -- the same connection and address, so match its retry time as well.
  current <- rows "SELECT hook_id FROM repository.hook_registrations WHERE provider_id=? AND id=? \
    \AND update_target=? AND update_token_id=? AND update_retry_at=? FOR UPDATE" (p,row,target,token,retryAt)
  forM_ current $ \(Only hook) -> case result of
    Right () -> do
      change "UPDATE repository.hook_registrations SET webhook_url=?,updated_at=now(),update_target=NULL, \
        \update_token_id=NULL,update_retry_at=NULL,update_error=NULL,possible_webhook_urls='{}' \
        \WHERE provider_id=? AND id=?" (target,p,row)
      forM_ (hook :: Maybe Hook) $ \key -> change "UPDATE repository.webhooks SET endpoint=? WHERE provider_id=? AND id=?" (target,p,key)
    Left (retry,problem) -> change "UPDATE repository.hook_registrations SET update_error=?,update_retry_at=CASE WHEN ? THEN now()+interval '1 minute' END \
      \WHERE provider_id=? AND id=?" (problem,retry,p,row)
