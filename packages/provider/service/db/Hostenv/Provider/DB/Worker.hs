module Hostenv.Provider.DB.Worker
  ( Poll(..), hasFleet, poll, ready, restart, requestCheck, publisher, pendingUpdate, transferredGeneration
  , retryInspection ) where

import Control.Monad (void)
import Data.Int (Int64)
import Data.Text (Text)
import Data.Time (UTCTime)
import Database.PostgreSQL.Simple (Only(..), execute)
import Hostenv.Provider.DB.Internal.Connection
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types
import Hostenv.Provider.DB.Requests (workClaim)

data Poll = Poll UTCTime (Maybe Int64) (Maybe (Int64,Int64))

hasFleet :: Poll -> Bool
hasFleet (Poll _ fleet _) = maybe False (const True) fleet

restart :: Database -> IO (Either Problem ())
restart db = runWrite db "Start the deployment worker" $
  void $ onConnection $ \c -> execute c "UPDATE local.provider_worker SET recheck_at=NULL WHERE publisher='local'" ()

ready :: Database -> IO (Either Problem Bool)
ready db = readSnapshot db "Check the deployment worker" $
  fromOnly <$> one "SELECT EXISTS (SELECT FROM local.provider_worker w,local.provider_queue_state q,repository.configuration c \
    \WHERE q.state='open' AND w.heartbeat>now()-interval '30 seconds' AND NOT EXISTS (SELECT FROM deployment.holds h \
    \WHERE h.provider_id=c.provider_id AND h.reason='cleanup' AND h.released_at IS NULL) \
    \AND NOT EXISTS (SELECT FROM deployment.provider_branch_deployment WHERE provider_id=c.provider_id AND waiting_for_cleanup) \
    \AND NOT EXISTS (SELECT FROM deployment.webhook_events WHERE provider_id=c.provider_id AND waiting_for_cleanup))" ()

requestCheck :: Database -> Text -> IO (Either Problem ())
requestCheck db rev = runWrite db "Request a publisher check" $ void $ onConnection $ \c -> execute c
  "UPDATE local.provider_worker SET check_requested=true,recheck_at=NULL WHERE NOT check_requested AND EXISTS (SELECT FROM local.provider_queue_state WHERE state='open') \
  \AND ((revision<>? AND publisher IS NOT NULL) OR ((recheck_at IS NULL OR recheck_at<=now()) \
  \AND (publisher IS NULL OR checked_at < now()-interval '30 seconds')))" (Only rev)

publisher :: Database -> IO (Either Problem (Maybe (Text,Maybe Text,Bool)))
publisher db = readSnapshot db "Read the publisher" $ do
  checked <- rows "SELECT revision,publisher,check_requested FROM local.provider_worker" ()
  pure $ case checked of [result] -> Just result; _ -> Nothing

-- Capture the eligible generation before checking Git. A push arriving
-- during the check needs its own observation before a worker may claim it.
poll :: Database -> IO (Either Problem (Maybe Poll))
poll db = runWrite db "Poll deployment work" $ do
  void $ onConnection $ \c -> execute c
    "INSERT INTO local.provider_worker (singleton) VALUES (true) ON CONFLICT (singleton) DO UPDATE SET heartbeat=now() \
    \WHERE provider_worker.heartbeat < now()-interval '10 seconds'" ()
  pending <- rows "SELECT a.provider_id,clock_timestamp(),w.check_requested OR EXISTS (SELECT FROM deployment.pending_operations o \
    \JOIN deployment.client_requests r ON (o.provider_id,o.id)=(r.provider_id,r.operation_id) WHERE o.provider_id=a.provider_id \
    \AND NOT EXISTS (SELECT FROM deployment.blocked_operations b WHERE (b.provider_id,b.operation_id)=(o.provider_id,o.id) AND b.reason<>'publisher')) \
    \FROM local.provider_worker w,local.authority a JOIN repository.configuration cfg USING(provider_id) \
    \WHERE a.mode='active' AND (w.recheck_at IS NULL OR w.recheck_at<=now()) \
    \AND NOT EXISTS (SELECT FROM deployment.holds h WHERE h.provider_id=a.provider_id AND h.reason='cleanup' AND h.released_at IS NULL) \
    \AND NOT EXISTS (SELECT FROM deployment.provider_branch_deployment WHERE provider_id=a.provider_id AND waiting_for_cleanup) \
    \AND NOT EXISTS (SELECT FROM deployment.webhook_events WHERE provider_id=a.provider_id AND waiting_for_cleanup)" ()
  case pending of
    [(p,at,requested)] -> do
      work <- rows "SELECT q.queue_number,q.delivery_number FROM deployment.next_deliveries q \
        \LEFT JOIN deployment.webhook_events e ON (e.provider_id,e.id)=(q.provider_id,q.queue_number) \
        \WHERE q.provider_id=? AND NOT EXISTS (SELECT FROM deployment.blocked_operations b \
        \WHERE (b.provider_id,b.operation_id)=(q.provider_id,q.operation_id) AND b.reason<>'publisher') \
        \AND (q.queue_number IS NULL OR NOT EXISTS (SELECT FROM deployment.provider_publication pub \
        \WHERE pub.provider_id=q.provider_id AND pub.event_id<>q.queue_number)) \
        \ORDER BY q.queue_number IS NOT NULL,e.available_at,e.id LIMIT 1" (Only (p :: Provider))
      pure $ case work of
        [(Nothing,generation)] -> Just (Poll at (Just generation) Nothing)
        [(Just key,generation)] -> Just (Poll at Nothing (Just (key,generation)))
        _ | requested -> Just (Poll at Nothing Nothing)
          | otherwise -> Nothing
    _ -> pure Nothing

retryInspection :: Work -> Bool
retryInspection work = case workClaim work of Claim _ _ _ _ attempt -> attempt > 1

pendingUpdate :: Database -> Work -> IO (Either Problem (Maybe Text))
pendingUpdate db (Work (Claim p op _ _ _) _ _ _ _ _) =
  readSnapshot db "Read the proposed provider update" $ fromOnly <$> one
    "SELECT (SELECT r.commit_hash FROM deployment.update_proposals u JOIN repository.revisions r ON r.id=u.revision_id \
    \WHERE u.provider_id=? AND u.operation_id=?)" (p,op)

transferredGeneration :: Database -> Claim -> IO (Either Problem (Maybe FilePath))
transferredGeneration db (Claim p op _ _ _) = readSnapshot db "Read the generation retained for the move" $
  fromOnly <$> one "SELECT (SELECT g.store_path FROM handoff.moves m JOIN local.provider_handoff_destination d USING(handoff_id) \
    \JOIN deployment.generations g ON (g.provider_id,g.id)=(m.provider_id,m.generation_id) \
    \WHERE m.provider_id=? AND m.deployment_id=? AND m.closed_at IS NOT NULL AND d.owned AND d.retired \
    \UNION SELECT store_path FROM deployment.transferred_pins WHERE provider_id=? AND operation_id=?)" (p,op,p,op)
