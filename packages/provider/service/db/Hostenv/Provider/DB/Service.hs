module Hostenv.Provider.DB.Service
  ( User(..), SessionInfo(..), ProjectRow(..), sessionInfo, sessionStatus, workstation
  , providerGitConnection, providerPushProjectId, recordProviderPush
  , retired, queueIsOpen, readyForDeliveries, repositoryChangesAllowed, loadProjects
  , readAdvice, forgetAdvice, saveAdvice, invalidateComparison
  ) where

import Control.Monad (void,when)
import Data.Int (Int64)
import Data.Text (Text)
import Data.Text qualified as T
import Hostenv.Provider.DB.Internal.Service
import Data.Time (UTCTime)
import Database.PostgreSQL.Simple (Only(..),execute,(:.)(..))
import Database.PostgreSQL.Simple.FromRow (FromRow(..),field)
import Hostenv.Provider.DB.Internal.Connection
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types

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


sessionInfo :: Database -> Text -> IO (Either Problem (Maybe SessionInfo))
sessionInfo db sid = readSnapshot db "Read user session" $ do
  result <- rows "SELECT s.csrf_token,a.login_number,a.external_account_id::bigint,a.username,u.display_name,m.role \
    \FROM identity.sessions s JOIN identity.users u ON u.id=s.user_id JOIN identity.accounts a ON a.user_id=u.id \
    \JOIN identity.provider_memberships m ON m.user_id=u.id JOIN repository.configuration USING(provider_id) \
    \WHERE s.session_key=? AND s.expires_at>now() AND s.revoked_at IS NULL AND u.disabled_at IS NULL" (Only sid)
  pure $ case result of
    [Only csrf :. user] -> Just (SessionInfo sid csrf user)
    _ -> Nothing

sessionStatus :: Database -> Text -> IO (Either Problem [(UTCTime,Text)])
sessionStatus db sid = readSnapshot db "Check administrator session" $
  rows "SELECT s.expires_at,coalesce((SELECT publisher FROM local.provider_worker),'unknown') \
       \FROM identity.sessions s JOIN identity.users u ON u.id=s.user_id JOIN identity.provider_memberships m ON m.user_id=u.id \
       \JOIN repository.configuration USING(provider_id) WHERE s.session_key=? AND s.expires_at>now() \
       \AND s.revoked_at IS NULL AND u.disabled_at IS NULL AND m.role='admin'" (Only sid)

workstation :: Database -> Text -> IO (Either Problem [Int])
workstation db device = runWrite db "Check workstation access" $ do
  queue <- rows "SELECT state FROM local.provider_queue_state FOR SHARE" ()
  found <- rows "SELECT a.login_number,w.expires_at<now()+interval '29 days' FROM identity.workstations w \
    \JOIN identity.users u ON u.id=w.user_id JOIN identity.provider_memberships m ON m.user_id=u.id \
    \JOIN repository.configuration USING(provider_id) JOIN identity.accounts a ON a.user_id=u.id \
    \WHERE w.device=? AND w.revoked_at IS NULL AND w.expires_at>now() AND u.disabled_at IS NULL AND m.role='admin' FOR UPDATE OF w" (Only device)
  case found of
    [(login,renew)] -> do
      when (renew && queue == [Only ("open" :: Text)]) $ change "UPDATE identity.workstations SET expires_at=now()+interval '30 days' WHERE device=?" (Only device)
      pure [login]
    _ -> pure []

providerGitConnection :: Database -> IO (Either Problem (Maybe Int))
providerGitConnection db = readSnapshot db "Find the provider GitLab account" $ do
  matches <- rows "SELECT c.connection_number,k.scopes FROM repository.provider_git_account g \
    \JOIN repository.configuration cfg USING(provider_id,provider_url) JOIN identity.accounts a ON a.login_number=g.user_id \
    \JOIN identity.users u ON u.id=a.user_id JOIN identity.issuers i ON i.id=a.issuer_id AND i.base_url='https://'||cfg.git_host \
    \JOIN identity.provider_memberships m ON m.provider_id=g.provider_id AND m.user_id=u.id \
    \JOIN identity.connections c ON c.account_id=a.id JOIN identity.connection_periods p ON p.connection_id=c.id \
    \JOIN identity.credentials k ON k.connection_id=c.id WHERE p.revoked_at IS NULL AND u.disabled_at IS NULL AND m.role='admin'" ()
  pure $ case matches of
    [(token,scopes)] | elem "api" (T.words scopes) -> Just token
    _ -> Nothing

providerPushProjectId :: Database -> Text -> IO (Either Problem (Maybe (Int64,Text)))
providerPushProjectId db path = readSnapshot db "Find the provider project" (pushKey path)

recordProviderPush :: Database -> Text -> Text -> Text -> Text -> IO (Either Problem ())
recordProviderPush db path ref before after = runWrite db "Record the provider push" (recordProviderPushTx path ref before after)

retired :: Database -> IO (Either Problem Bool)
retired db = readSnapshot db "Check service ownership" $
  fromOnly <$> one "SELECT EXISTS (SELECT FROM local.authority WHERE mode='retired')" ()

queueIsOpen, readyForDeliveries, repositoryChangesAllowed :: Database -> IO (Either Problem Bool)
queueIsOpen db = readSnapshot db "Check the provider queue" $
  fromOnly <$> one "SELECT EXISTS (SELECT FROM local.provider_queue_state WHERE state='open')" ()
readyForDeliveries db = readSnapshot db "Check webhook readiness" $
  fromOnly <$> one "SELECT EXISTS (SELECT FROM local.provider_queue_state WHERE state IN ('open','receiving'))" ()
repositoryChangesAllowed db = readSnapshot db "Check repository access during a move" $
  fromOnly <$> one "SELECT EXISTS (SELECT FROM local.provider_queue_state WHERE state='open' OR (state='receiving' AND EXISTS \
    \(SELECT FROM local.provider_handoff_destination WHERE restored AND owned AND NOT retired)))" ()

loadProjects :: Database -> IO (Either Problem [(ProjectRow,Bool)])
loadProjects db = readSnapshot db "List registered projects" loadProjectsTx

type Advice = (Text,Text,Maybe FilePath)

readAdvice :: Database -> IO (Either Problem [Advice])
readAdvice db = runWrite db "Load deployment key advice" $ do
  void $ onConnection $ \c -> execute c "UPDATE local.provider_repository_check SET request=request+1" ()
  rows "SELECT public_key,reason,key_file FROM local.provider_key_advice a JOIN repository.configuration c \
    \ON (a.provider_url,a.branch)=(c.provider_url,c.provider_branch)" ()

forgetAdvice :: Database -> IO (Either Problem ())
forgetAdvice db = runWrite db "Clear deployment key advice" clearAdvice

clearAdvice :: Tx ()
clearAdvice = void $ onConnection $ \c -> execute c "DELETE FROM local.provider_key_advice a USING repository.configuration cfg \
  \WHERE (a.provider_url,a.branch)=(cfg.provider_url,cfg.provider_branch)" ()

saveAdvice :: Database -> Int64 -> Maybe Advice -> IO (Either Problem Bool)
saveAdvice db request advice = runWrite db "Save deployment key advice" $ do
  count <- onConnection $ \c -> execute c "UPDATE local.provider_repository_check SET historical=true WHERE request=?" (Only request)
  when (count == 1) $ case advice of
    Nothing -> clearAdvice
    Just details -> change "INSERT INTO local.provider_key_advice(provider_url,branch,public_key,reason,key_file) \
      \SELECT provider_url,provider_branch,?,?,? FROM repository.configuration ON CONFLICT (provider_url,branch) DO UPDATE SET \
      \public_key=excluded.public_key,reason=excluded.reason,key_file=excluded.key_file" details
  pure (count == 1)

invalidateComparison :: Database -> IO (Either Problem ())
invalidateComparison db = runWrite db "Mark the repository comparison as historical" $
  void $ onConnection $ \c -> execute c "UPDATE local.provider_repository_check SET request=request+1,historical=true,failure=NULL" ()
