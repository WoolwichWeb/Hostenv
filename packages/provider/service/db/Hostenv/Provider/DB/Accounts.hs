module Hostenv.Provider.DB.Accounts
  ( Identity(..), InitialAdmin(..), Session(..), Role(..), Credentials(..), Rotation(..), Renewal(..)
  , signIn, changeRole, revokeSession, registerWorkstation, revokeWorkstation, renew, ConnectionId
  , rememberState, consumeState, Token(..), lookupConnection, accessToken
  ) where

import Control.Monad (unless, void, when)
import Control.Monad.Trans.Except (throwE)
import Data.Char (isAsciiUpper,toLower)
import Data.Int (Int64)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime)
import Database.PostgreSQL.Simple (Only(..),execute,execute_)
import Hostenv.Provider.DB.Internal.Access
import Hostenv.Provider.DB.Internal.Connection
import Hostenv.Provider.DB.Internal.Inputs (administrator,providerLock)
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types

data Identity = Identity {host :: Text, externalId :: Int64, username :: Text, displayName :: Text}
data InitialAdmin = InitialAdmin Text Text
data Session = Session {key :: Text, csrf :: Text, expires :: UTCTime}
data Role = Admin | User deriving (Eq,Show)
data Credentials = Credentials
  { access :: Text, refresh :: Maybe Text, expiry :: Maybe UTCTime, scopes :: Text, redirect :: Maybe Text }
data Rotation = Rotated Credentials | Rejected | Uncertain | NotProcessed Bool Text
data Renewal = Renewed | ReconnectionRequired | CheckConnection | AlreadyRenewed | Refused Bool Text deriving (Eq,Show)

rememberState :: Database -> Text -> Text -> UTCTime -> IO (Either Problem ())
rememberState db state host expires = runWrite db "Begin GitLab sign-in" $
  change "INSERT INTO local.oauth_states(state,git_host,expires_at) VALUES (?,?,?)" (state,host,expires)

consumeState :: Database -> Text -> IO (Either Problem (Maybe Text))
consumeState db state = runWrite db "Check GitLab sign-in" $ do
  login <- rows "DELETE FROM local.oauth_states WHERE state=? RETURNING git_host,expires_at>clock_timestamp()" (Only state)
  pure $ case login of
    [(host,True)] -> Just host
    _ -> Nothing

lookupConnection :: Database -> Login -> Maybe Text -> IO (Either Problem (Maybe (Text,Int)))
lookupConnection db login host = readSnapshot db "Find GitLab connection" $ do
  result <- rows "SELECT substr(i.base_url,9),c.connection_number FROM identity.accounts a \
    \JOIN identity.issuers i ON i.id=a.issuer_id JOIN identity.connections c ON c.account_id=a.id \
    \WHERE a.login_number=? AND i.service_type='gitlab' AND i.base_url=coalesce('https://'||?,i.base_url)" (login,host)
  pure $ case result of
    [entry] -> Just entry
    _ -> Nothing

data Token = Current Text | Expiring ConnectionId Int64 Text Text Text | Reconnect Text | Missing

accessToken :: Database -> Int -> IO (Either Problem Token)
accessToken db ident = runWrite db "Read GitLab access" $ do
  -- Wait for any in-flight rotation on this connection, then read the
  -- committed credentials in a fresh statement. A pending reservation
  -- without a completed rotation still requires a new authorisation.
  void (rows @(Only Int) @(Only ConnectionId)
    "SELECT id FROM identity.connections WHERE connection_number=? FOR SHARE" (Only ident))
  result <- rows "SELECT c.id,k.renewal_version,substr(i.base_url,9),k.scopes,k.oauth_redirect_uri, \
    \k.refresh_token IS NOT NULL AND NOT k.renewal_pending,CASE WHEN NOT k.renewal_pending \
    \AND (k.expires_at IS NULL OR k.expires_at>clock_timestamp()+interval '30 seconds') \
    \THEN identity.pgp_sym_decrypt(k.access_token,current_setting('hostenv.credential_key')) END \
    \FROM identity.connections c JOIN identity.accounts a ON a.id=c.account_id \
    \JOIN identity.issuers i ON i.id=a.issuer_id JOIN identity.users u ON u.id=a.user_id \
    \JOIN identity.credentials k ON k.connection_id=c.id JOIN identity.connection_periods t ON t.connection_id=c.id \
    \WHERE c.connection_number=? AND t.revoked_at IS NULL AND u.disabled_at IS NULL AND i.service_type='gitlab'" (Only ident)
  pure $ case result of
    [(_,_,_,_,_,_,Just token)] -> Current token
    [(conn,version,host,scopes,Just redirect,True,_)] -> Expiring conn version host scopes redirect
    [(_,_,host,_,_,_,_)] -> Reconnect host
    _ -> Missing

-- While a move is sealed, renew credentials only after comparing the
-- complete inventory. Hold the affected tables until the new fingerprints
-- commit, so a concurrent edit cannot be mistaken for part of this renewal.
withRenewal :: Bool -> (Text -> Tx a) -> Tx a
withRenewal signingIn action = do
  Only state <- one "SELECT state FROM local.provider_queue_state FOR SHARE" ()
  case state of
    "open" -> action state
    "receiving" -> do
      Only owned <- one "SELECT EXISTS(SELECT FROM local.provider_handoff_destination WHERE restored AND owned AND NOT retired)" ()
      unless owned (throwE Denied)
      action state
    _ -> do
      moves <- rows "SELECT a.provider_id,m.id,m.handoff_id,EXISTS (SELECT FROM handoff.copy_rows c \
        \WHERE c.provider_id=a.provider_id AND c.move_id=m.id) FROM local.authority a JOIN handoff.moves m \
        \ON (m.provider_id,m.id)=(a.provider_id,a.move_id) JOIN repository.configuration cfg ON cfg.provider_id=a.provider_id \
        \WHERE m.closed_at IS NULL AND ((?='buffering' AND a.mode='buffering' AND a.installation_id=m.source_installation_id) \
        \OR (? AND ?='closed' AND a.mode='paused' AND a.installation_id=m.destination_installation_id \
        \AND EXISTS (SELECT FROM local.provider_handoff_destination d WHERE d.handoff_id=m.handoff_id AND d.restored AND NOT d.receipt_received))) \
        \FOR UPDATE OF a,m" (state,signingIn,state)
      case moves of
        [(p,m,ref,True)] -> do
          void $ onConnection $ \c -> execute_ c
            "LOCK TABLE identity.connection_periods,identity.credentials,identity.sessions,handoff.copy_rows IN SHARE ROW EXCLUSIVE MODE"
          checkCopy ref
          result <- action state
          void $ onConnection $ \c -> execute c
            "INSERT INTO handoff.copy_rows SELECT ?,?,* FROM handoff.inventory() \
            \WHERE relation_name IN ('identity.connection_periods','identity.credentials','identity.sessions') \
            \ON CONFLICT (provider_id,move_id,relation_name,key_digest) DO UPDATE SET row_digest=excluded.row_digest"
            (p :: Provider,m :: Move)
          checkCopy ref
          pure result
        [(_,_,_,False)] | state == "buffering" -> action state
        _ -> throwE Denied

signIn :: Database -> InitialAdmin -> Identity -> Session -> Credentials -> IO (Either Problem (Login,ConnectionId))
signIn db admin who session credentials = runWrite db "Sign in" $ withRenewal True $ \state ->
  if state == "open" then firstOrReturning admin who session credentials
  else do
    found <- rows "SELECT m.provider_id,a.login_number,a.user_id,c.id FROM repository.configuration cfg \
      \JOIN identity.provider_memberships m USING(provider_id) JOIN identity.users u ON u.id=m.user_id \
      \JOIN identity.accounts a ON a.user_id=m.user_id JOIN identity.issuers i ON i.id=a.issuer_id \
      \JOIN identity.connections c ON c.account_id=a.id WHERE i.base_url='https://'||? AND i.service_type='gitlab' \
      \AND a.external_account_id=? AND u.disabled_at IS NULL AND m.role='admin' AND (?='receiving' OR \
      \(? AND cfg.git_host=? AND EXISTS(SELECT FROM repository.provider_git_account g WHERE g.provider_id=cfg.provider_id \
      \AND g.provider_url=cfg.provider_url AND g.user_id=a.login_number))) FOR SHARE OF m,u,a FOR UPDATE OF c"
      (who.host,show who.externalId,state,"api" `elem` T.words credentials.scopes,who.host)
    case found of
      [(p,login,person,conn)] -> do
        authorise person conn session credentials
        when (state == "receiving") (retryAccess p conn)
        pure (login,conn)
      _ -> throwE Denied

firstOrReturning :: InitialAdmin -> Identity -> Session -> Credentials -> Tx (Login,ConnectionId)
firstOrReturning (InitialAdmin url initial) who session credentials = do
  p <- providerLock
  origin <- issuer who.host
  existing <- rows "SELECT id,user_id,login_number FROM identity.accounts WHERE issuer_id=? AND external_account_id=? FOR UPDATE"
    (origin,show who.externalId)
  (account,person,login) <- case existing of
    [] -> do
      Only user <- one "INSERT INTO identity.users(display_name) VALUES (?) RETURNING id" (Only who.displayName)
      (a,l) <- one "INSERT INTO identity.accounts(user_id,issuer_id,external_account_id,username) VALUES (?,?,?,?) RETURNING id,login_number"
        (user,origin,show who.externalId,who.username)
      pure (a,user,l)
    [ids@(a,user,_)] -> do
      enabled <- rows "UPDATE identity.users SET display_name=? WHERE id=? AND disabled_at IS NULL RETURNING id" (who.displayName,user)
      unless (enabled == [Only user]) (throwE Denied)
      change "UPDATE identity.accounts SET username=?,updated_at=clock_timestamp() WHERE id=?" (who.username,a)
      pure ids
    _ -> throwE UnexpectedRows
  let foldName = T.map (\c -> if isAsciiUpper c then toLower c else c)
  first <- if url == "https://" <> who.host && foldName initial == foldName who.username
    then onConnection $ \c -> execute c
      "INSERT INTO identity.initial_admin_claim(provider_id) SELECT ? WHERE NOT EXISTS \
      \(SELECT FROM identity.provider_memberships WHERE provider_id=? AND role='admin') ON CONFLICT DO NOTHING" (p,p)
    else pure 0
  roles <- rows "INSERT INTO identity.provider_memberships AS m(provider_id,user_id,role) VALUES (?,?,?) \
    \ON CONFLICT (provider_id,user_id) DO UPDATE SET role=excluded.role WHERE m.role<>excluded.role AND excluded.role='admin' RETURNING role"
    (p,person,if first == 1 then "admin" else "user" :: Text)
  when ("api" `elem` T.words credentials.scopes) $ void $ onConnection $ \c -> execute c
    "INSERT INTO repository.provider_git_account(provider_id,provider_url,user_id) SELECT cfg.provider_id,cfg.provider_url,? \
    \FROM repository.configuration cfg JOIN identity.provider_memberships m USING(provider_id) \
    \WHERE cfg.provider_id=? AND m.user_id=? AND m.role='admin' AND cfg.git_host=? ON CONFLICT DO NOTHING"
    (login,p,person,who.host)
  void $ onConnection $ \c -> execute c
    "INSERT INTO identity.connections(account_id) VALUES (?) ON CONFLICT (account_id) DO NOTHING" (Only (account :: Account))
  Only conn <- one "SELECT id FROM identity.connections WHERE account_id=? FOR UPDATE" (Only account)
  authorise person conn session credentials
  retryAccess p conn
  mapM_ (audit p Nothing . Membership person . fromOnly) roles
  pure (login,conn)

authorise :: Person -> ConnectionId -> Session -> Credentials -> Tx ()
authorise person conn session credentials = do
  change "INSERT INTO identity.sessions(session_key,user_id,csrf_token,expires_at) VALUES (?,?,?,?)"
    (session.key,person,session.csrf,session.expires)
  void $ onConnection $ \c -> execute c
    "UPDATE identity.connection_periods SET revoked_at=clock_timestamp() WHERE connection_id=? AND revoked_at IS NULL" (Only conn)
  change "INSERT INTO identity.connection_periods(connection_id) VALUES (?)" (Only conn)
  saveCredentials conn credentials

retryAccess :: Provider -> ConnectionId -> Tx ()
retryAccess p conn = onConnection $ \c -> do
  void $ execute c "UPDATE repository.hook_registrations h SET update_token_id=NULL FROM identity.connections a \
    \WHERE h.provider_id=? AND a.id=? AND h.update_token_id=a.connection_number" (p,conn)
  void $ execute c "UPDATE repository.grant_checks k SET retry_at=now() FROM repository.access_grants g \
    \WHERE (g.provider_id,g.id)=(k.provider_id,k.grant_id) AND g.provider_id=? AND g.connection_id=? \
    \AND g.revoked_at IS NULL AND k.problem IS NOT NULL" (p,conn)

saveCredentials :: ConnectionId -> Credentials -> Tx ()
saveCredentials conn value = change
  "INSERT INTO identity.credentials AS k(connection_id,access_token,refresh_token,expires_at,scopes,oauth_redirect_uri) \
  \VALUES (?,identity.pgp_sym_encrypt(?,current_setting('hostenv.credential_key')),\
  \identity.pgp_sym_encrypt(?,current_setting('hostenv.credential_key')),?,?,?) \
  \ON CONFLICT (connection_id) DO UPDATE SET access_token=excluded.access_token,refresh_token=excluded.refresh_token,\
  \expires_at=excluded.expires_at,scopes=excluded.scopes,oauth_redirect_uri=excluded.oauth_redirect_uri,\
  \updated_at=clock_timestamp(),renewal_pending=false,renewal_version=k.renewal_version+1"
  (conn,value.access,value.refresh,value.expiry,value.scopes,value.redirect)

-- Commit the reservation before contacting GitLab. If the worker dies
-- or the response is lost, only a fresh authorisation can replace the
-- possibly spent token. The second lock excludes sign-in during rotation.
renew :: Database -> ConnectionId -> Int64 -> (Text -> IO Rotation) -> IO (Either Problem Renewal)
renew db conn expected rotate = do
  reserved <- runWrite db "Reserve GitLab renewal" $ withRenewal False $ \_ -> do
    lock
    current <- rows "SELECT renewal_version,renewal_pending,refresh_token IS NOT NULL \
      \FROM identity.credentials JOIN identity.connection_periods USING(connection_id) WHERE connection_id=? AND revoked_at IS NULL"
      (Only conn)
    case current of
      [(version,_,_)] | version /= expected -> pure (Just AlreadyRenewed)
      [(_,True,_)] -> pure (Just CheckConnection)
      [(_,False,True)] -> do
        change "UPDATE identity.credentials SET renewal_pending=true WHERE connection_id=? AND renewal_version=? AND NOT renewal_pending"
          (conn,expected)
        pure Nothing
      _ -> pure (Just ReconnectionRequired)
  case reserved of
    Left issue -> pure (Left issue)
    Right (Just outcome) -> pure (Right outcome)
    Right Nothing -> runWrite db "Renew GitLab connection" $ withRenewal False $ \_ -> do
      lock
      current <- rows "SELECT identity.pgp_sym_decrypt(refresh_token,current_setting('hostenv.credential_key')) \
        \FROM identity.credentials JOIN identity.connection_periods USING(connection_id) \
        \WHERE connection_id=? AND revoked_at IS NULL AND renewal_version=? AND renewal_pending" (conn,expected)
      case current of
        [] -> pure AlreadyRenewed
        [Only token] -> do
          decision <- onConnection (const (rotate token))
          case decision of
            Rotated fresh -> saveCredentials conn fresh >> pure Renewed
            Uncertain -> pure CheckConnection
            NotProcessed retry reason -> do
              change "UPDATE identity.credentials SET renewal_pending=false WHERE connection_id=? AND renewal_version=? AND renewal_pending"
                (conn,expected)
              pure (Refused retry reason)
            Rejected -> do
              change "UPDATE identity.credentials SET refresh_token=NULL,renewal_pending=false,renewal_version=renewal_version+1,\
                     \updated_at=clock_timestamp() WHERE connection_id=? AND renewal_version=?" (conn,expected)
              change "UPDATE identity.connection_periods SET revoked_at=clock_timestamp() WHERE connection_id=? AND revoked_at IS NULL" (Only conn)
              pure ReconnectionRequired
        _ -> throwE UnexpectedRows
  where
    lock = do
      void (one @(Only ConnectionId) @(Only ConnectionId) "SELECT id FROM identity.connections WHERE id=? FOR UPDATE" (Only conn))

changeRole :: Database -> Login -> Login -> Role -> IO (Either Problem ())
changeRole db actor target role = runWrite db "Change membership" $ do
  p <- providerLock
  (user,_) <- administrator p actor
  let value = case role of Admin -> "admin"; User -> "user"
  Only member <- one "SELECT user_id FROM identity.accounts WHERE login_number=?" (Only target)
  updated <- rows "UPDATE identity.provider_memberships SET role=? WHERE provider_id=? AND user_id=? AND role<>? RETURNING user_id"
    (value,p,member :: Person,value)
  mapM_ (\(Only person) -> audit p (Just user) (Membership person value)) updated

revokeSession :: Database -> Text -> IO (Either Problem ())
revokeSession db key = runWrite db "Revoke session" $ do
  (p,_) <- lockAccess
  onConnection $ \c -> do
    void $ execute c "DELETE FROM repository.repository_approvals WHERE provider_id=? AND session_id=?" (p,key)
    void $ execute c "UPDATE identity.sessions SET revoked_at=clock_timestamp() WHERE session_key=? AND revoked_at IS NULL" (Only key)

registerWorkstation :: Database -> Login -> Text -> UTCTime -> IO (Either Problem ())
registerWorkstation db login device expiry = runWrite db "Register workstation" $ do
  p <- providerLock
  (person,_) <- administrator p login
  change "INSERT INTO identity.workstations AS w(user_id,name,device,expires_at) VALUES (?,?,?,?) \
         \ON CONFLICT (device) DO UPDATE SET expires_at=excluded.expires_at,authorised_at=clock_timestamp(),revoked_at=NULL WHERE w.user_id=excluded.user_id"
    (person,device,device,expiry)

revokeWorkstation :: Database -> Login -> Text -> IO (Either Problem ())
revokeWorkstation db login device = runWrite db "Revoke workstation" $ do
  p <- providerLock
  (person,_) <- administrator p login
  change "UPDATE identity.workstations SET revoked_at=clock_timestamp() WHERE user_id=? AND device=? AND revoked_at IS NULL" (person,device)
