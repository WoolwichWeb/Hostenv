module Hostenv.Provider.DB.Internal.Access where

import Control.Monad (unless,void,when)
import Control.Monad.Trans.Except (throwE)
import Data.Text (Text)
import Database.PostgreSQL.Simple (Only(..),execute)
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types

-- The new owner can repair access before retiring the source.
lockAccess :: Tx (Provider,Text)
lockAccess = do
  permitted <- rows "SELECT state='open' OR (state='receiving' AND EXISTS \
    \(SELECT FROM local.provider_handoff_destination WHERE restored AND owned AND NOT retired)) \
    \FROM local.provider_queue_state FOR SHARE" ()
  unless (permitted == [Only True]) (throwE Denied)
  one "SELECT provider_id,provider_url FROM repository.configuration cfg JOIN repository.providers p \
      \ON cfg.provider_id=p.id FOR NO KEY UPDATE OF p" ()

issuer :: Text -> Tx Issuer
issuer host = do
  void $ onConnection $ \c -> execute c
    "INSERT INTO identity.issuers(base_url,service_type) VALUES ('https://'||?,'gitlab') ON CONFLICT (base_url) DO NOTHING" (Only host)
  fromOnly <$> one "SELECT id FROM identity.issuers WHERE base_url='https://'||? AND service_type='gitlab' FOR NO KEY UPDATE" (Only host)

repository :: Issuer -> Text -> Tx Repository
repository origin external = do
  void $ onConnection $ \c -> execute c
    "INSERT INTO repository.repositories(issuer_id,external_repository_id) VALUES (?,?) \
    \ON CONFLICT (issuer_id,external_repository_id) DO NOTHING" (origin,external)
  fromOnly <$> one "SELECT id FROM repository.repositories WHERE issuer_id=? AND external_repository_id=? FOR NO KEY UPDATE" (origin,external)

data Decision = Membership Person Text | Permission Grant Bool

audit :: Provider -> Maybe Person -> Decision -> Tx ()
audit p actor decision = do
  op <- allocate p "admin" 0
  change "UPDATE deployment.operations SET completed_at=clock_timestamp(),outcome='succeeded' WHERE provider_id=? AND id=? AND outcome IS NULL" (p,op)
  (ev,_) <- actorEvent p op Nothing "membership" actor
  let (person,role,grant,withdrawn) = case decision of
        Membership user value -> (Just user,Just value,Nothing,False)
        Permission key ended -> (Nothing,Nothing,Just key,ended)
  change "INSERT INTO deployment.access_events(provider_id,event_id,user_id,role,grant_id,withdrawn) VALUES (?,?,?,?,?,?)"
    (p,ev,person,role,grant,withdrawn)

-- Locking the issuer serialises the two sides of a rename, including
-- a different repository taking over the previous path.
assign :: Provider -> Issuer -> Repository -> Text -> Tx [Grant]
assign p origin repo path = do
  prior <- rows "SELECT r.id,rp.id,rp.path FROM repository.repository_paths rp JOIN repository.repositories r ON r.id=rp.repository_id \
    \WHERE r.issuer_id=? AND rp.valid_until IS NULL AND (r.id=? OR rp.path=?) ORDER BY r.id FOR UPDATE OF rp" (origin,repo,path)
  case prior of
    [(r,_,current)] | r == repo && current == path -> pure []
    _ -> do
      revoked <- mapM closePath prior
      change "INSERT INTO repository.repository_paths(repository_id,path) VALUES (?,?)" (repo,path)
      pure (concat revoked)
  where
    closePath (r,assignment,_) = do
      Only elsewhere <- one "SELECT EXISTS (SELECT FROM repository.access_grants WHERE provider_id<>? AND repository_id=? \
        \AND approved_path_id=? AND revoked_at IS NULL)" (p,r,assignment :: Assignment)
      when elsewhere (throwE Conflict)
      grants <- rows "UPDATE repository.access_grants SET revoked_at=clock_timestamp() WHERE provider_id=? AND repository_id=? \
        \AND approved_path_id=? AND revoked_at IS NULL RETURNING id" (p,r,assignment)
      change "UPDATE repository.repository_paths SET valid_until=clock_timestamp() WHERE repository_id=? AND id=? AND valid_until IS NULL" (r,assignment)
      pure (map fromOnly grants)


releaseHold :: Provider -> Person -> Operation -> Hold -> Tx ()
releaseHold p actor op held = do
  (_,seqNo) <- actorEvent p op Nothing "released" (Just actor)
  change "UPDATE deployment.holds SET released_at=clock_timestamp(),resolution_sequence=? \
    \WHERE provider_id=? AND operation_id=? AND id=? AND released_at IS NULL" (seqNo,p,op,held)
