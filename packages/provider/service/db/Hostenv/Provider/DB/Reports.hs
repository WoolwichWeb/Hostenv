module Hostenv.Provider.DB.Reports
  ( Viewer(..), Audience, currentAudience
  , Dashboard(..), RequestLine(..), Recorded(..), dashboard, reviewPath ) where

import Hostenv.Provider.DB.Internal.Service (ProjectRow,loadProjectsTx)
import Database.PostgreSQL.Simple.Types (PGArray(..),(:.)(..))
import System.FilePath (takeFileName)
import Control.Monad.Trans.Except (throwE)
import Data.Text qualified as T
import Data.Int (Int64)
import Data.Text (Text)
import Database.PostgreSQL.Simple (Only(..))
import Hostenv.Provider.DB.Internal.Connection
import Hostenv.Provider.DB.Internal.History
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types
import Hostenv.Provider.Progress qualified as E

data Viewer = BrowserSession Text | Workstation Text
data Audience = Audience Provider Person Int64 Int64 deriving Eq

currentAudience :: Database -> Viewer -> IO (Either Problem Audience)
currentAudience db viewer = readSnapshot db "Check subscription access" $ do
  let (session,device) = case viewer of
        BrowserSession key -> (Just key,Nothing)
        Workstation key -> (Nothing,Just key)
  authorised <- rows "SELECT m.provider_id,m.user_id,auth.ownership_epoch, \
    \coalesce((SELECT max(o.accepted_number) FROM deployment.access_events x JOIN deployment.events e \
    \ON (e.provider_id,e.id)=(x.provider_id,x.event_id) JOIN deployment.operations o ON (o.provider_id,o.id)=(e.provider_id,e.operation_id) \
    \WHERE x.provider_id=m.provider_id AND (x.user_id=m.user_id OR x.grant_id IS NOT NULL)),0) \
    \FROM identity.provider_memberships m JOIN local.authority auth USING(provider_id) \
    \JOIN repository.configuration cfg USING(provider_id) JOIN identity.users u ON u.id=m.user_id \
    \WHERE auth.mode<>'retired' AND m.role='admin' AND u.disabled_at IS NULL \
    \AND (EXISTS (SELECT FROM identity.sessions s WHERE s.user_id=m.user_id AND s.session_key=? \
    \AND s.revoked_at IS NULL AND s.expires_at>now()) OR EXISTS (SELECT FROM identity.workstations w WHERE w.user_id=m.user_id \
    \AND w.device=? AND w.revoked_at IS NULL AND (w.expires_at IS NULL OR w.expires_at>now())))" (session,device)
  case authorised of
    [(p,who,epoch,access)] -> pure (Audience p who epoch access)
    _ -> throwE Denied

reviewPath :: Database -> Text -> IO (Either Problem (Maybe FilePath))
reviewPath db name = readSnapshot db "Look up the saved generation" $
  fromOnly <$> one "SELECT (SELECT store_path FROM deployment.open_preparations JOIN repository.configuration USING(provider_id) WHERE public_name=?)" (Only name)

data RequestLine = RequestLine Text Text Text (Maybe Text) (Maybe Text) [Text] Bool Text [Text] [Text] [Text]
data Dashboard a = Dashboard Int64 [(ProjectRow,Bool)] [(Text,Text)] [(Text,Text)]
  [Text] [(Text,Text,Text,Maybe Text,Maybe Text,Maybe Text,Text,Maybe Text)] [RequestLine] a

dashboard :: Database -> Bool -> Int64 -> (a -> Recorded -> E.ProgressEvent -> a) -> a -> IO (Either Problem (Dashboard a))
dashboard db savedOnly after advance initial = readSnapshot db "Read deployment history and queue" $ do
  (p,number) <- one "SELECT cfg.provider_id,coalesce(c.last_number,0) FROM repository.configuration cfg LEFT JOIN deployment.change_counters c USING(provider_id)" ()
  registered <- if savedOnly then loadProjectsTx else pure []
  saved <- rows "SELECT store_path,public_name FROM deployment.open_preparations WHERE provider_id=? ORDER BY public_name" (Only p)
  held <- if savedOnly then pure [] else rows "SELECT r.public_request_id,e.explanation FROM deployment.holds h JOIN deployment.client_requests r USING(provider_id,operation_id) \
    \JOIN deployment.hold_explanations e ON (e.provider_id,e.hold_id)=(h.provider_id,h.id) \
    \WHERE h.provider_id=? AND h.reason IN ('inspection','cleanup') AND h.released_at IS NULL ORDER BY r.public_request_id" (Only p)
  worker <- rows "SELECT status FROM local.provider_worker WHERE status<>''" ()
  checked <- rows "SELECT success->>'remote',success->>'checked' FROM local.provider_repository_check WHERE success IS NOT NULL" ()
  queue <- if savedOnly then rows
    "SELECT 'Provider branch  ' || coalesce(attempted_commit,deployed_commit,seen_commit) || '  ' || \
    \CASE WHEN waiting_for_cleanup THEN 'Check cleanup' WHEN ssh_hold_id IS NOT NULL THEN 'Check SSH access' \
    \WHEN retry_at='infinity' THEN 'Needs review' WHEN retry_at > now() THEN 'Waiting to retry' \
    \WHEN retry_at IS NOT NULL THEN 'Pending' ELSE 'Check Deployments' END \
    \FROM deployment.provider_branch_deployment WHERE provider_id=? AND (status<>'' OR retry_at IS NOT NULL) \
    \UNION ALL SELECT k.repo_path || '  Update ' || e.generation || '  ' || \
    \CASE WHEN e.waiting_for_cleanup THEN 'Check cleanup' WHEN e.waiting_for_host_key THEN 'Check SSH access' \
    \WHEN e.waiting_for_access THEN 'Check repository access' WHEN e.move_review_generation=e.generation THEN 'Review move' \
    \WHEN e.available_at='infinity' THEN 'Needs review' WHEN e.available_at>now() THEN 'Waiting to retry' \
    \WHEN d.event_id IS NOT NULL THEN 'Check Deployments' ELSE 'Queued' END \
    \FROM deployment.webhook_events e JOIN public.projects k ON (k.provider_id,k.id)=(e.provider_id,e.project_id) \
    \LEFT JOIN deployment.provider_project_deployment d ON (d.provider_id,d.event_id,d.generation)=(e.provider_id,e.id,e.generation) WHERE e.provider_id=? ORDER BY 1" (p,p)
    else rows "SELECT status FROM deployment.provider_branch_deployment WHERE provider_id=? AND status<>'' \
      \UNION ALL SELECT status FROM deployment.provider_project_deployment WHERE provider_id=? AND status<>''" (p,p)
  waits <- rows "SELECT CASE WHEN h.reason='ssh' THEN coalesce('Request ' || r.public_request_id,'Delivery ' || s.queue_number,'Provider delivery ' || s.delivery_number) || ' is waiting for SSH host key approval on Servers.' \
    \WHEN ? THEN coalesce(r.public_request_id,'Delivery') || ' needs review on Deployments.' ELSE e.explanation END \
    \FROM deployment.holds h LEFT JOIN deployment.client_requests r USING(provider_id,operation_id) LEFT JOIN deployment.scheduled_checks s USING(provider_id,operation_id) \
    \LEFT JOIN deployment.hold_explanations e ON (e.provider_id,e.hold_id)=(h.provider_id,h.id) \
    \WHERE h.provider_id=? AND h.released_at IS NULL AND (h.reason='ssh' OR e.explanation IS NOT NULL) ORDER BY h.created_at" (savedOnly,p)
  statuses <- rows "SELECT server_name,profile_name,configured_generation,confirmed_generation, \
    \CASE WHEN ? THEN CASE failure_type WHEN 'Dns' THEN 'DNS update failed' WHEN 'Verification' THEN 'Verification failed' \
    \ELSE CASE WHEN failure IS NOT NULL THEN 'Check Deployments' END END ELSE failure END, \
    \server_outcome,profile_outcome,installed_path FROM deployment.server_status WHERE provider_id=? ORDER BY server_name,profile_name" (savedOnly,p)
  work <- rows "WITH recent AS (SELECT r.*,o.kind,o.outcome,o.accepted_number FROM deployment.client_requests r JOIN deployment.operations o \
    \ON (o.provider_id,o.id)=(r.provider_id,r.operation_id) WHERE r.provider_id=? ORDER BY o.accepted_number DESC LIMIT 40), \
    \targets AS (SELECT r.operation_id,g.store_path,t.server_name || '.' || t.profile_name AS name, \
    \(c.id IS NOT NULL OR EXISTS (SELECT FROM deployment.requirements req JOIN deployment.fulfilments f ON (f.provider_id,f.requirement_id)=(req.provider_id,req.id) \
    \WHERE (req.provider_id,req.target_id)=(t.provider_id,t.id))) AS done FROM recent r \
    \JOIN LATERAL (SELECT plan_id FROM deployment.attempt_plans ap WHERE (ap.provider_id,ap.operation_id)=(r.provider_id,r.operation_id) \
    \ORDER BY ap.attempt_number DESC LIMIT 1) latest ON true \
    \JOIN deployment.plans pl ON (pl.provider_id,pl.id)=(r.provider_id,latest.plan_id) JOIN deployment.generations g ON (g.provider_id,g.id)=(pl.provider_id,pl.generation_id) \
    \JOIN deployment.targets t ON (t.provider_id,t.plan_id)=(pl.provider_id,pl.id) LEFT JOIN deployment.confirmations c ON (c.provider_id,c.target_id)=(t.provider_id,t.id)) \
    \SELECT r.public_request_id,rev.commit_hash,CASE WHEN r.kind='prepare' AND v.operation_id IS NOT NULL THEN 'review' ELSE r.kind END,\
    \coalesce(v.server_name,pr.expected_server_name,s.server_name),coalesce(v.profile_name,pr.profile_name), \
    \ARRAY(SELECT input_name::text FROM deployment.update_inputs i WHERE (i.provider_id,i.operation_id)=(r.provider_id,r.operation_id) ORDER BY position),coalesce(u.preview,false),\
    \coalesce(CASE WHEN ? THEN CASE WHEN r.outcome='succeeded' THEN 'Completed' WHEN r.outcome IS NOT NULL THEN 'Failed' END ELSE result.message END,\
    \CASE WHEN EXISTS(SELECT FROM deployment.attempts a WHERE (a.provider_id,a.operation_id)=(r.provider_id,r.operation_id)) THEN 'Running' ELSE 'Waiting' END),\
    \ARRAY(SELECT DISTINCT store_path::text FROM targets t WHERE t.operation_id=r.operation_id ORDER BY 1),\
    \ARRAY(SELECT DISTINCT name FROM targets t WHERE t.operation_id=r.operation_id AND done ORDER BY 1),\
    \ARRAY(SELECT DISTINCT name FROM targets t WHERE t.operation_id=r.operation_id AND NOT done ORDER BY 1) \
    \FROM recent r JOIN repository.revisions rev ON rev.id=r.submitted_revision_id \
    \LEFT JOIN deployment.previews v USING(provider_id,operation_id) LEFT JOIN deployment.update_requests u USING(provider_id,operation_id) \
    \LEFT JOIN deployment.request_results result USING(provider_id,operation_id) \
    \LEFT JOIN deployment.requested_servers s ON (s.provider_id,s.deployment_id)=(r.provider_id,r.operation_id) \
    \LEFT JOIN deployment.requested_profiles pr ON (pr.provider_id,pr.deployment_id)=(r.provider_id,r.operation_id) ORDER BY r.accepted_number DESC" (p,savedOnly)
  events <- foldRecorded p after advance initial
  let pending = [RequestLine k rev kind node profile inputs preview result paths done open |
                  (k,rev,kind,node,profile,PGArray inputs) :. (preview,result,PGArray paths,PGArray done,PGArray open) <- work]
      notes = ["Last successful branch check  " <> stamp <> "  " <> revision | (revision,stamp) <- checked] <>
        (if savedOnly then ["Deployment worker needs attention" | not (null worker)] else map fromOnly worker) <>
        map fromOnly (queue <> waits)
  pure (Dashboard number registered [(T.pack (takeFileName path),name) | (path,name) <- saved] held notes statuses pending events)
