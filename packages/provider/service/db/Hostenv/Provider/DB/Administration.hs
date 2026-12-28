module Hostenv.Provider.DB.Administration
  ( workstations, retryFleet, retryProjects, retryMove, dismissNotice ) where

import Control.Monad (forM_,void,when)
import Data.Int (Int64)
import Data.Text (Text)
import Database.PostgreSQL.Simple (Only(..))
import Hostenv.Provider.DB.Internal.Access (releaseHold)
import Hostenv.Provider.DB.Internal.Delivery (retryNow)
import Hostenv.Provider.DB.Internal.Connection
import Hostenv.Provider.DB.Internal.Inputs (administrator,providerLock)
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types

workstations :: Database -> Login -> IO (Either Problem [(Text,Text)])
workstations db login = readSnapshot db "List workstations" $
  rows "SELECT w.device,to_char(w.expires_at AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI UTC') \
    \FROM identity.workstations w JOIN identity.accounts a USING(user_id) WHERE a.login_number=? \
    \AND w.expires_at>clock_timestamp() AND w.revoked_at IS NULL ORDER BY w.expires_at DESC" (Only login)

retry :: Database -> Login -> (Provider -> Person -> Tx [Only (Maybe QueueId)]) -> IO (Either Problem Bool)
retry db actor update = runWrite db "Retry deployments" $ do
  p <- providerLock
  (user,_) <- administrator p actor
  queues <- update p user
  forM_ queues (retryNow p . fromOnly)
  when (not (null queues)) wake
  pure (not (null queues))

-- Match the cleanup hold to its scheduled operation, including when
-- another delivery has advanced the same queue entry.
release :: Provider -> Person -> Bool -> Tx ()
release p user fleet = do
  holds <- rows "SELECT o.id,h.id FROM deployment.holds h JOIN deployment.scheduled_checks s USING(provider_id,operation_id) \
    \JOIN deployment.operations o ON (o.provider_id,o.id)=(h.provider_id,h.operation_id) \
    \LEFT JOIN deployment.webhook_events q ON (q.provider_id,q.id)=(s.provider_id,s.queue_number) \
    \LEFT JOIN deployment.provider_branch_deployment f ON f.provider_id=s.provider_id AND s.queue_number IS NULL \
    \WHERE h.provider_id=? AND h.reason='cleanup' AND h.released_at IS NULL AND o.outcome IS NULL \
    \AND (CASE WHEN ? THEN f.waiting_for_cleanup ELSE q.waiting_for_cleanup AND q.failure IS NOT NULL END) \
    \ORDER BY o.id FOR UPDATE OF o,h" (p,fleet)
  forM_ holds (uncurry (releaseHold p user))

retryFleet :: Database -> Login -> IO (Either Problem Bool)
retryFleet db actor = retry db actor $ \p user -> do
  release p user True
  rows "UPDATE deployment.provider_branch_deployment SET retry_at=now(),waiting_for_cleanup=false,access_scope=NULL \
    \WHERE provider_id=? AND (waiting_for_cleanup OR retry_at>now()) RETURNING NULL::bigint" (Only p)

retryProjects :: Database -> Login -> IO (Either Problem Bool)
retryProjects db actor = retry db actor $ \p user -> do
  release p user False
  rows "UPDATE deployment.webhook_events SET available_at=now(),waiting_for_cleanup=false,waiting_for_access=false,access_scope=NULL \
    \WHERE provider_id=? AND failure IS NOT NULL AND (waiting_for_cleanup OR (available_at>now() AND NOT waiting_for_host_key)) RETURNING id" (Only p)

retryMove :: Database -> Login -> Int64 -> Int64 -> IO (Either Problem Bool)
retryMove db actor queue generation = retry db actor $ \p _ -> rows
  "UPDATE deployment.webhook_events SET cancelled_destination=NULL,move_review_generation=NULL,available_at=now() \
  \WHERE provider_id=? AND id=? AND generation=? AND move_review_generation=generation RETURNING id" (p,queue,generation)

dismissNotice :: Database -> Login -> Int64 -> Int64 -> IO (Either Problem ())
dismissNotice db actor queue generation = runWrite db "Dismiss deployment notice" $ do
  p <- providerLock
  void (administrator p actor)
  change "DELETE FROM deployment.provider_project_manual_notice WHERE provider_id=? AND event_id=? AND generation=?" (p,queue,generation)
