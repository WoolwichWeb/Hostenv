module Hostenv.Provider.DB.Status (loadQueue,approvalImpact) where

import Data.Text qualified as T
import Database.PostgreSQL.Simple (Only(..),(:.)(..))
import Hostenv.Provider.Protocol.V1.Admin (Queue(..),Impact(..),Deployment(..))
import Hostenv.Provider.DB.Internal.Connection
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types (Provider,Problem)

loadQueue :: Database -> IO (Either Problem Queue)
loadQueue db = readSnapshot db "Read queue status" $ do
  Only provider <- one @() @(Only Provider) "SELECT provider_id FROM repository.configuration" ()
  -- Source failures wait indefinitely. A scope (including the empty scope
  -- for a joint review) identifies a permission request. Other source
  -- failures need a corrected pin. A retry clears the hold.
  branch <- rows
    "SELECT status, COALESCE(attempted_commit, deployed_commit, seen_commit), details, \
    \(waiting_for_cleanup OR COALESCE(retry_at > now(), false)), \
    \CASE WHEN retry_at='infinity' THEN access_scope END, \
    \COALESCE(retry_at='infinity' AND access_scope IS NULL, false), \
    \CASE WHEN isfinite(retry_at) THEN to_char(retry_at AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI:SS UTC') END, deployed_commit \
    \FROM deployment.provider_branch_deployment WHERE provider_id=?" (Only provider)
  -- The worker can clear a temporary error while retaining the last deployment.
  let fleet = [deployment job | job :. _ <- branch, not (T.null (deployment job).status)]
      deployed = case branch of
        [_ :. Only revision] -> revision
        _ -> Nothing
  -- A later push can share the active event ID. Show it as queued until
  -- the worker starts its generation. A failure already describes its job.
  projects <- rows
    "SELECT status, '', details, retry, scope, bad_pin, scheduled FROM (\
    \ SELECT e.id, COALESCE(e.failure, 'Project ' || p.org || '/' || p.project || \
    \   CASE WHEN e.waiting_for_host_key THEN ' is waiting for SSH access.' ELSE ' is queued.' END) AS status, \
    \ COALESCE(e.failure_details, '') AS details, e.failure IS NOT NULL AND (e.waiting_for_cleanup OR (e.available_at > now() AND NOT e.waiting_for_host_key)) AS retry, \
    \ CASE WHEN e.waiting_for_access THEN COALESCE(e.access_scope, '') END AS scope, \
    \ e.failure IS NOT NULL AND e.available_at='infinity' AND NOT (e.waiting_for_access OR e.waiting_for_host_key OR e.waiting_for_cleanup) AS bad_pin, \
    \ CASE WHEN e.failure IS NOT NULL AND isfinite(e.available_at) AND NOT (e.waiting_for_host_key OR e.waiting_for_cleanup OR e.waiting_for_access) \
    \ THEN to_char(e.available_at AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI:SS UTC') END AS scheduled \
    \ FROM deployment.webhook_events e JOIN public.projects p ON (p.provider_id,p.id)=(e.provider_id,e.project_id) \
    \ WHERE e.provider_id=? AND (e.failure IS NOT NULL OR (e.move_review_generation IS DISTINCT FROM e.generation AND NOT EXISTS \
    \ (SELECT FROM deployment.provider_project_deployment d WHERE d.provider_id=e.provider_id AND d.event_id=e.id AND (d.generation IS NULL OR d.generation=e.generation)))) \
    \ UNION ALL SELECT NULL, status, details, false, NULL, false, NULL FROM deployment.provider_project_deployment AS job \
    \ WHERE job.provider_id=? AND NOT EXISTS (SELECT FROM deployment.webhook_events WHERE provider_id=job.provider_id AND id = job.event_id AND failure IS NOT NULL)\
    \) AS jobs ORDER BY id NULLS LAST" (provider,provider)
  notices <- rows "SELECT event_id, generation, details FROM deployment.provider_project_manual_notice WHERE provider_id=? ORDER BY event_id DESC, generation DESC" (Only provider)
  moves <- rows
    "SELECT e.id, e.generation, p.org || '/' || p.project, e.cancelled_destination FROM deployment.webhook_events e \
    \JOIN public.projects p ON (p.provider_id,p.id)=(e.provider_id,e.project_id) WHERE e.provider_id=? AND e.generation = e.move_review_generation AND e.cancelled_destination IS NOT NULL" (Only provider)
  pure (Queue fleet deployed (map (separateOutput . deployment) projects) notices moves)
  where
    deployment (a,b,c,d,e,f,g) = Deployment a b c d e f g
    -- A scheduled retry can include the original command output after
    -- its summary. Keep that output in the deployment details.
    separateOutput :: Deployment -> Deployment
    separateOutput d = case T.breakOn "\n" d.status of
      (_, "") -> d
      (message, rest) -> d{status=message, output=T.strip (rest <> "\n" <> d.output)}

approvalImpact :: Database -> IO (Either Problem Impact)
approvalImpact db = readSnapshot db "Check approval impact" $ do
  (allowed,paused,waiting,ssh) <- one
    "WITH jobs AS (SELECT waiting_for_access AS access, waiting_for_host_key AS ssh, waiting_for_cleanup AS paused \
    \FROM deployment.webhook_events JOIN repository.configuration USING(provider_id) \
    \UNION ALL SELECT retry_at='infinity' AND access_scope IS NOT NULL, ssh_hold_id IS NOT NULL, waiting_for_cleanup \
    \FROM deployment.provider_branch_deployment JOIN repository.configuration USING(provider_id) \
    \UNION ALL SELECT false,false,true FROM deployment.holds JOIN repository.configuration USING(provider_id) \
    \WHERE released_at IS NULL AND reason IN ('cleanup','inspection')) \
    \SELECT EXISTS(SELECT FROM local.provider_queue_state WHERE state='open' OR (state='receiving' AND EXISTS \
    \(SELECT FROM local.provider_handoff_destination WHERE restored AND owned AND NOT retired))), \
    \NOT EXISTS(SELECT FROM local.provider_queue_state WHERE state='open') OR EXISTS(SELECT FROM jobs WHERE paused), \
    \count(*) FILTER (WHERE access AND NOT ssh), count(*) FILTER (WHERE ssh) FROM jobs" ()
  pure (Impact allowed paused waiting ssh)
