module Hostenv.Provider.DB.Deliveries
  ( Hook, Push(..), Publisher(..), DeliveryClaim, Completion(..)
  , subscribe, recordPublisher, receiveDelivery, scheduleCheck, claimDelivery
  , Forward, Acknowledgement, pendingForwards, acceptForward, acknowledgeForward
  , fleetRevisions, recordCheck, claimChecked, deliveryClaim, Scope(..), details, startFleet, reportProject, Report(..)
  , Retry(..), reschedule, Outcome(..), finish, pauseForKeys
  , pollDeliveries, deliveryOperation ) where

import Control.Monad (forM_, unless, void, when)
import Control.Monad.Trans.Except (throwE)
import Data.Text (Text)
import Data.Text qualified as T
import Data.List.NonEmpty (NonEmpty)
import Data.Int (Int64)
import Hostenv.Provider.DB.Worker (Poll(..))
import Hostenv.Provider.DB.Reviews qualified as SSH
import Hostenv.Provider.DB.Internal.Service (pushKey)
import Hostenv.Provider.DB.Internal.Delivery
import Data.Time (UTCTime)
import Database.PostgreSQL.Simple (Only(..),execute,(:.)(..))
import Hostenv.Provider.DB.Internal.Claims
import Hostenv.Provider.DB.Internal.Connection
import Hostenv.Provider.DB.Internal.Inputs (administrator,providerLock,resolveRevision)
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types
import Hostenv.Provider.DB.Repositories (Consumer(..))

data Publisher = Service Text | Local Text | CheckFailed
data DeliveryClaim = DeliveryClaim Claim (Maybe QueueId) DeliveryNumber Text

deliveryOperation :: DeliveryClaim -> Operation
deliveryOperation (DeliveryClaim (Claim _ op _ _ _) _ _ _) = op

source :: Provider -> Tx (Source,Repository)
source p = one "SELECT s.id,s.repository_id FROM repository.configuration c JOIN repository.sources s USING(provider_id,consumer_id) \
  \WHERE c.provider_id=? AND s.valid_until IS NULL" (Only p)

recordPublisher :: Database -> Publisher -> IO (Either Problem ())
recordPublisher db = record db Nothing

fleetRevisions :: Database -> Poll -> IO (Either Problem [(Operation,Text)])
fleetRevisions db (Poll _ fleet _) = readSnapshot db "Read pending provider pushes" $
  rows "SELECT u.operation_id,u.pushed_revision FROM deployment.unchecked u JOIN repository.configuration c USING(provider_id) \
    \JOIN repository.subscriptions s ON (s.provider_id,s.id)=(u.provider_id,u.subscription_id) \
    \WHERE u.queue_number IS NULL AND u.delivery_number<=? AND u.pushed_revision IS NOT NULL AND s.valid_until IS NULL" (Only fleet)

type Comparison = (Operation,Maybe Text)

recordCheck :: Database -> Poll -> Publisher -> Text -> [Comparison] -> IO (Either Problem ())
recordCheck db poll result status checked = record db (Just (poll,status,checked)) result

-- A force push can remove just one of several queued ancestors. Keep
-- that notification for review without attributing it to the deployment.
comparePush :: Provider -> Int64 -> Comparison -> Tx ()
comparePush p number (op,problem) = do
  found <- rows "SELECT h.id FROM deployment.unchecked u JOIN deployment.operations o ON (o.provider_id,o.id)=(u.provider_id,u.operation_id) \
    \LEFT JOIN deployment.holds h ON (h.provider_id,h.operation_id)=(o.provider_id,o.id) AND h.reason='review' AND h.released_at IS NULL \
    \WHERE u.provider_id=? AND u.operation_id=? AND u.queue_number IS NULL AND u.delivery_number<=? FOR NO KEY UPDATE OF o" (p,op,number)
  case (found,problem) of
    ([Only Nothing],Just explanation) -> do
      Only h <- one "INSERT INTO deployment.holds(provider_id,operation_id,reason) VALUES (?,?,'review') RETURNING id" (p,op)
      explainHold p h explanation
      void (event p op Nothing "paused")
    ([Only (Just h)],Nothing) -> do
      (_,seqNo) <- event p op Nothing "released"
      change "UPDATE deployment.holds SET released_at=clock_timestamp(),resolution_sequence=? WHERE provider_id=? AND id=? AND released_at IS NULL" (seqNo,p,h :: Hold)
    _ -> pure ()

record :: Database -> Maybe (Poll,Text,[Comparison]) -> Publisher -> IO (Either Problem ())
record db check result = runWrite db "Record publisher check" $ do
  p <- providerLock
  (src,repo) <- source p
  let (publisher,commit) = case result of
        Service hash -> (Just "service",Just hash)
        Local hash -> (Just "local",Just hash)
        CheckFailed -> (Nothing,Nothing)
  rev <- traverse (resolveRevision repo) commit
  Only obs <- one "INSERT INTO deployment.repository_observations(provider_id,source_id,outcome,branch_revision_id,publisher) \
    \VALUES (?,?,?,?,?) RETURNING id" (p,src,maybe "failed" (const "present") rev :: Text,rev,publisher :: Maybe Text)
  when (publisher == Just "service") $ do
    -- A service check authorises one revision. Only supersede an
    -- unstarted check when a newer generation is already waiting.
    obsolete <- rows "UPDATE deployment.operations o SET outcome='superseded',completed_at=clock_timestamp() \
      \FROM deployment.deployments d JOIN deployment.scheduled_checks s USING(provider_id,operation_id) \
      \WHERE (o.provider_id,o.id)=(d.provider_id,d.operation_id) AND o.provider_id=? AND o.outcome IS NULL \
      \AND d.initiating_consumer_id IS NOT NULL AND d.reviewed_revision_id<>? AND EXISTS (SELECT FROM deployment.scheduled_checks later \
      \JOIN deployment.operations next ON (next.provider_id,next.id)=(later.provider_id,later.operation_id) WHERE next.outcome IS NULL \
      \AND later.provider_id=s.provider_id AND later.queue_number IS NOT DISTINCT FROM s.queue_number AND later.delivery_number>s.delivery_number) \
      \AND NOT EXISTS(SELECT FROM deployment.attempts a WHERE a.provider_id=o.provider_id AND a.operation_id=o.id) \
      \AND NOT EXISTS(SELECT FROM deployment.holds h WHERE h.provider_id=o.provider_id AND h.operation_id=o.id AND h.released_at IS NULL) \
      \RETURNING o.id" (p,rev)
    forM_ obsolete $ \(Only op) -> void (event p op Nothing "result")
  when (publisher == Just "local") $ void $ onConnection $ \c -> execute c
    "INSERT INTO deployment.reassessments(provider_id,target_id,observation_id) SELECT provider_id,target_id,? \
    \FROM deployment.server_status WHERE provider_id=? ON CONFLICT DO NOTHING" (obs :: Observation,p)
  change "INSERT INTO deployment.change_counters AS c(provider_id,last_number) VALUES (?,1) ON CONFLICT (provider_id) \
    \DO UPDATE SET last_number=c.last_number+1" (Only p)
  change "UPDATE local.provider_worker SET revision=coalesce(?,''),publisher=?,checked_at=clock_timestamp(),check_requested=false WHERE singleton"
    (commit,publisher)

  forM_ check $ \(Poll started fleet project,status,comparisons) -> do
    forM_ fleet $ \number -> mapM_ (comparePush p number) comparisons
    change "UPDATE local.provider_worker SET heartbeat=now(),status=?,local_since=CASE WHEN publisher='local' THEN now() ELSE local_since END, \
      \recheck_at=CASE WHEN ? AND (wake IS NULL OR wake<=?) THEN clock_timestamp()+interval '30 seconds' END WHERE singleton"
      (status,not (T.null status),started)
    when (publisher == Nothing) $ do
      forM_ fleet $ \number -> void $ onConnection $ \c -> execute c
        "UPDATE deployment.provider_branch_deployment SET status='Could not check the provider branch',details=?,retry_at=clock_timestamp()+interval '30 seconds' \
        \WHERE provider_id=? AND delivery_generation=?" (status,p,number)
      forM_ project $ \(key,number) -> void $ onConnection $ \c -> execute c
        "UPDATE deployment.webhook_events SET failure='Could not check the provider branch',failure_details=?,available_at=clock_timestamp()+interval '30 seconds' \
        \WHERE provider_id=? AND id=? AND generation=?" (status,p,key,number)

-- A check requested by the service has an explicit origin even when it
-- outlives the queue entry. The absence of deliveries cannot imply fleet scope.
scheduleCheck :: Database -> Consumer -> Text -> IO (Either Problem Operation)
scheduleCheck db consumer hash = runWrite db "Schedule service deployment" $ do
  p <- providerLock
  (_,repo) <- source p
  rev <- resolveRevision repo hash
  (key,registration) <- case consumer of
    ProviderConsumer -> one "SELECT consumer_id,NULL::integer FROM repository.configuration WHERE provider_id=?" (Only p)
    ProjectConsumer project -> one "SELECT c.id,r.registration_number FROM repository.consumers c JOIN repository.projects r \
      \ON (r.provider_id,r.id)=(c.provider_id,c.project_id) WHERE c.provider_id=? AND c.project_id=? AND r.retired_at IS NULL" (p,project)
  (queue,number) <- enqueue p registration
  op <- allocate p "deploy" 0
  change "INSERT INTO deployment.deployments(provider_id,operation_id,generation_policy,scope,reviewed_revision_id,initiating_consumer_id) \
    \VALUES (?,?,'at_revision',?,?,?)" (p,op,scope queue,rev,key :: ConsumerId)
  schedule p op queue number
  pure op

receiveDelivery :: Database -> Hook -> Push -> IO (Either Problem [Operation])
receiveDelivery db hook push = runWrite db "Receive webhook" (acceptDelivery hook push)

pendingForwards :: Database -> IO (Either Problem [Forward])
pendingForwards db = readSnapshot db "Read buffered deliveries" $ do
  pending <- rows "SELECT q.provider_id,q.move_id,q.delivery_id,q.webhook_id,q.external_delivery_id,f.ref,f.before_commit,f.after_commit \
    \FROM local.forwarding_queue q JOIN local.forwarded_pushes f USING(provider_id,delivery_id) JOIN local.authority a USING(provider_id,move_id) \
    \JOIN handoff.receipts r USING(provider_id,move_id) WHERE a.mode='retired' AND q.acknowledged_at IS NULL ORDER BY q.arrival" ()
  pure [Forward p m d h (Push key ref old new) | (p,m,d,h,key,ref,old,new) <- pending]

acceptForward :: Database -> Forward -> IO (Either Problem Acknowledgement)
acceptForward db (Forward p m d h push) = runWrite db "Receive buffered delivery" $ do
  Only state <- one "SELECT state FROM local.provider_queue_state FOR SHARE" ()
  unless (state == ("receiving" :: Text)) (throwE Denied)
  void (one @(Provider,Move) @(Only Installation) "SELECT installation_id FROM local.authority a JOIN handoff.receipts r \
    \USING(provider_id,move_id,ownership_epoch) WHERE provider_id=? AND move_id=? AND a.mode='receiving' AND r.acknowledged_at IS NOT NULL \
    \FOR SHARE OF a" (p,m))
  lockProvider p
  void (receive p (Just d) h push)
  void $ onConnection $ \c -> execute c "INSERT INTO handoff.provider_forwarded_delivery(provider_id,handoff_id,delivery_id) SELECT provider_id,handoff_id,? FROM handoff.moves WHERE provider_id=? AND id=? ON CONFLICT DO NOTHING" (d,p,m)
  pure (Acknowledgement p m d)

acknowledgeForward :: Database -> Acknowledgement -> IO (Either Problem ())
acknowledgeForward db (Acknowledgement p m d) = runWrite db "Acknowledge buffered delivery" $
  change "UPDATE local.forwarding_queue SET acknowledged_at=coalesce(acknowledged_at,clock_timestamp()) \
    \WHERE provider_id=? AND move_id=? AND delivery_id=?" (p,m,d)

claimDelivery :: Database -> Operation -> Text -> IO (Either Problem (Maybe DeliveryClaim))
claimDelivery db scheduled hash = runWrite db "Claim automatic deployment" (claimScheduled scheduled hash)

claimChecked :: Database -> Poll -> Text -> IO (Either Problem (Maybe DeliveryClaim))
claimChecked db (Poll _ fleet project) hash = runWrite db "Claim checked delivery" $ do
  scheduled <- rows "SELECT q.operation_id FROM deployment.next_deliveries q JOIN repository.configuration c USING(provider_id) \
    \WHERE (q.queue_number IS NULL AND q.delivery_number<=?) OR (q.queue_number=? AND q.delivery_number=?)"
    (fleet,fst <$> project,snd <$> project)
  case scheduled of
    [Only op] -> claimScheduled op hash
    _ -> pure Nothing

claimScheduled :: Operation -> Text -> Tx (Maybe DeliveryClaim)
claimScheduled scheduled hash = do
  intake
  authority <- rows "SELECT provider_id,installation_id FROM local.authority JOIN repository.configuration USING(provider_id) \
    \WHERE mode='active' FOR UPDATE OF authority SKIP LOCKED" ()
  case authority of
    [] -> pure Nothing
    [(p,owner)] -> do
      lockProvider p
      (queue,number) <- one "SELECT queue_number,delivery_number FROM deployment.scheduled_checks WHERE provider_id=? AND operation_id=?" (p,scheduled)
      latest <- lockQueue p queue
      locked <- rows "SELECT kind FROM deployment.operations WHERE provider_id=? AND id=? AND outcome IS NULL FOR NO KEY UPDATE SKIP LOCKED" (p,scheduled)
      ready <- eligible p scheduled
      Only publisher <- one "SELECT EXISTS(SELECT FROM deployment.current_publisher c JOIN repository.revisions r ON r.id=c.branch_revision_id \
        \WHERE c.provider_id=? AND c.publisher='service' AND r.commit_hash=?) AND NOT EXISTS \
        \(SELECT FROM local.worker_runs WHERE provider_id=? AND changes_provider AND stopped_at IS NULL)" (p,hash,p)
      Only next <- one "SELECT EXISTS(SELECT FROM deployment.next_deliveries WHERE provider_id=? AND operation_id=?)" (p,scheduled)
      if not ready || not next || not publisher || null (locked :: [Only Text]) || latest < Just number then pure Nothing else do
        (_,repo) <- source p
        rev <- resolveRevision repo hash
        op <- case locked of
          [Only "deploy"] -> do
            (origin,revision) <- one "SELECT (d.generation_policy='at_revision' AND c.id IS NOT NULL AND \
              \((c.kind='provider' AND q.queue_number IS NULL) OR (c.kind='project' AND e.project_id=r.registration_number))) OR \
              \(d.generation_policy='compatible' AND d.initiating_consumer_id IS NULL AND EXISTS(SELECT FROM deployment.delivery_operations l \
              \WHERE l.provider_id=d.provider_id AND l.operation_id=d.operation_id)),coalesce(d.reviewed_revision_id=?,true) \
              \FROM deployment.deployments d JOIN deployment.scheduled_checks q USING(provider_id,operation_id) \
              \LEFT JOIN repository.consumers c ON (c.provider_id,c.id)=(d.provider_id,d.initiating_consumer_id) \
              \LEFT JOIN repository.projects r ON (r.provider_id,r.id)=(c.provider_id,c.project_id) \
              \LEFT JOIN deployment.webhook_events e ON (e.provider_id,e.id)=(q.provider_id,q.queue_number) \
              \WHERE d.provider_id=? AND d.operation_id=? AND d.scope=?" (rev,p,scheduled,scope queue)
            unless origin (throwE Incomplete)
            unless revision (throwE Stale)
            pure scheduled
          [Only "check"] -> convertChecks p queue number rev
          _ -> throwE Incomplete
        c@(Claim _ _ _ a n) <- startAttempt p op owner
        change "INSERT INTO deployment.attempt_inputs(provider_id,attempt_id,revision_id,queue_number,delivery_number) VALUES (?,?,?,?,?)" (p,a,rev,queue,number)
        void (event p op (Just n) "claimed")
        pure (Just (DeliveryClaim c queue number hash))
    _ -> throwE UnexpectedRows

convertChecks :: Provider -> Maybe QueueId -> DeliveryNumber -> Revision -> Tx Operation
convertChecks p queue number rev = do
  service <- rows "SELECT o.id,c.id FROM deployment.scheduled_checks s JOIN deployment.operations o ON (o.provider_id,o.id)=(s.provider_id,s.operation_id) \
    \JOIN repository.consumers c ON (c.provider_id,c.id)=(s.provider_id,s.initiating_consumer_id) \
    \LEFT JOIN repository.projects r ON (r.provider_id,r.id)=(c.provider_id,c.project_id) \
    \LEFT JOIN deployment.webhook_events e ON (e.provider_id,e.project_id)=(r.provider_id,r.registration_number) \
    \AND e.id=s.queue_number WHERE ((c.kind='provider' AND s.queue_number IS NULL) OR (c.kind='project' AND e.id IS NOT NULL AND r.retired_at IS NULL)) \
    \AND s.provider_id=? AND s.queue_number IS NOT DISTINCT FROM ? AND s.delivery_number<=? AND o.kind='check' AND o.outcome IS NULL \
    \AND NOT EXISTS (SELECT FROM deployment.delivery_operations d WHERE (d.provider_id,d.operation_id)=(o.provider_id,o.id)) \
    \ORDER BY o.id FOR NO KEY UPDATE OF o" (p,queue,number)
  checks <- rows "SELECT c.operation_id,c.delivery_id,c.subscription_id FROM deployment.unchecked c \
    \JOIN deployment.operations o ON (o.provider_id,o.id)=(c.provider_id,c.operation_id) \
    \JOIN repository.subscriptions s ON (s.provider_id,s.id)=(c.provider_id,c.subscription_id) \
    \JOIN repository.deliveries d ON (d.provider_id,d.id,d.webhook_id)=(c.provider_id,c.delivery_id,s.webhook_id) \
    \JOIN repository.consumers k ON (k.provider_id,k.id)=(s.provider_id,s.consumer_id) \
    \LEFT JOIN repository.projects r ON (r.provider_id,r.id)=(k.provider_id,k.project_id) \
    \LEFT JOIN deployment.webhook_events q ON (q.provider_id,q.id)=(c.provider_id,c.queue_number) \
    \WHERE c.provider_id=? AND c.queue_number IS NOT DISTINCT FROM ? AND c.delivery_number<=? AND o.kind='check' \
    \AND NOT EXISTS (SELECT FROM deployment.holds h WHERE (h.provider_id,h.operation_id)=(o.provider_id,o.id) AND h.reason='review' AND h.released_at IS NULL) \
    \AND s.valid_until IS NULL AND ((k.kind='provider' AND c.queue_number IS NULL) OR q.project_id=r.registration_number) \
    \ORDER BY o.id FOR NO KEY UPDATE OF o" (p,queue,number)
  let pending = map fst service <> [check | (check,_,_) <- checks]
  Only count <- one "SELECT count(*) FROM deployment.scheduled_checks s JOIN deployment.operations o ON (o.provider_id,o.id)=(s.provider_id,s.operation_id) \
    \WHERE s.provider_id=? AND s.queue_number IS NOT DISTINCT FROM ? AND s.delivery_number<=? AND o.kind='check' AND o.outcome IS NULL \
    \AND NOT EXISTS (SELECT FROM deployment.holds h WHERE (h.provider_id,h.operation_id)=(o.provider_id,o.id) AND h.reason='review' AND h.released_at IS NULL)" (p,queue,number)
  when (null pending || count /= length pending) (throwE Incomplete)
  forM_ pending $ \check -> eligible p check >>= \ok -> unless ok (throwE Stale)
  op <- allocate p "deploy" 0
  if null checks then do
    consumer <- case service of
      (_,origin):_ | all ((== origin) . snd) service -> pure origin
      _ -> throwE Incomplete
    change "INSERT INTO deployment.deployments(provider_id,operation_id,generation_policy,scope,reviewed_revision_id,initiating_consumer_id) VALUES (?,?,'at_revision',?,?,?)"
      (p,op,scope queue,rev,consumer :: ConsumerId)
  else change "INSERT INTO deployment.deployments(provider_id,operation_id,generation_policy,scope) VALUES (?,?,'compatible',?)" (p,op,scope queue)
  forM_ checks $ \(_,delivery,sub) ->
    change "INSERT INTO deployment.delivery_operations(provider_id,delivery_id,subscription_id,operation_id) VALUES (?,?,?,?)"
      (p,delivery :: Delivery,sub :: Subscription,op)
  forM_ pending $ \check -> succeedOperation p check Nothing
  schedule p op queue number
  pure op

-- A notification can be lost while the worker is stopped. The queue
-- generation prevents an older check from hiding a more recent push.
pollDeliveries :: Database -> IO (Either Problem [Operation])
pollDeliveries db = readSnapshot db "Poll automatic deployments" $
  map fromOnly <$> rows "SELECT e.id FROM deployment.eligible_operations e JOIN deployment.next_deliveries s \
    \ON (s.provider_id,s.operation_id)=(e.provider_id,e.id) JOIN repository.configuration cfg ON cfg.provider_id=e.provider_id \
    \JOIN deployment.current_publisher pub ON pub.provider_id=e.provider_id AND pub.publisher='service' \
    \LEFT JOIN deployment.webhook_events q ON (q.provider_id,q.id)=(s.provider_id,s.queue_number) \
    \LEFT JOIN deployment.provider_branch_deployment f ON f.provider_id=s.provider_id AND s.queue_number IS NULL \
    \WHERE s.delivery_number<=coalesce(q.generation,f.delivery_generation) AND EXISTS (SELECT FROM local.provider_queue_state WHERE state='open') \
    \ORDER BY e.priority DESC,e.eligible_at,e.accepted_number" ()

data Outcome = Deployed | DeployedWithFleet Int64 Int64 Text | Unchanged | Manual Text | Replaced

finish :: Database -> DeliveryClaim -> Outcome -> IO (Either Problem Completion)
finish db (DeliveryClaim c@(Claim p op owner attempt n) queue number hash) result = runWrite db "Complete automatic deployment" $ do
  lockClaimProvider c
  current <- lockQueue p queue
  let decision :: (Text,Maybe Text,Maybe Int64,Maybe Int64,Maybe Text)
      decision = case result of
        Deployed -> ("deployed",Nothing,Nothing,Nothing,Nothing)
        DeployedWithFleet key generation revision -> ("shared",Nothing,Just key,Just generation,Just revision)
        Manual body -> ("manual",Just body,Nothing,Nothing,Nothing)
        Unchanged -> ("unchanged",Nothing,Nothing,Nothing,Nothing)
        Replaced -> ("replaced",Nothing,Nothing,Nothing,Nothing)
  Only outcome <- one "SELECT outcome FROM deployment.operations WHERE provider_id=? AND id=? FOR NO KEY UPDATE" (p,op)
  case outcome :: Maybe Text of
    Just "succeeded" -> do
      Only same <- one "SELECT EXISTS(SELECT FROM deployment.attempts WHERE provider_id=? AND id=? AND operation_id=? AND installation_id=? \
        \AND attempt_number=? AND outcome='succeeded')" (p,attempt,op,owner,n)
      unless same (throwE Stale)
      saved <- one "SELECT delivery_result,notice,covered_queue,covered_generation,covered_revision FROM deployment.attempt_inputs WHERE provider_id=? AND attempt_id=?" (p,attempt)
      unless (decision == saved) (throwE Conflict)
      pure AlreadyFinished
    Just _ -> throwE Stale
    Nothing -> do
      requireClaim c
      unless (current >= Just number) (throwE Stale)
      case result of
        DeployedWithFleet key generation revision -> do
          unless (queue == Nothing) (throwE Conflict)
          coverPublication p op (QueueId key) (DeliveryNumber generation) revision
        Manual body -> case queue of
          Just key -> do
            change "INSERT INTO deployment.provider_project_manual_notice(provider_id,event_id,generation,project_id,details) \
              \SELECT provider_id,id,?,project_id,? FROM deployment.webhook_events WHERE provider_id=? AND id=?" (number,body,p,key)
            change "DELETE FROM deployment.provider_project_deployment WHERE provider_id=? AND event_id=?" (p,key)
          Nothing -> throwE Conflict
        _ -> pure ()
      void (closeAttempt c "succeeded")
      change "UPDATE deployment.attempt_inputs SET delivery_result=?,notice=?,covered_queue=?,covered_generation=?,covered_revision=? \
        \WHERE provider_id=? AND attempt_id=? AND delivery_result IS NULL" (decision :. (p,attempt))
      succeedOperation p op (Just n)
      let reason :: Text
          reason = case result of
            Manual _ -> "An external runner is required"
            Replaced -> "Replaced by a newer project push"
            Unchanged -> "No changes require deployment"
            _ -> "Deployment completed"
      decisions p op reason
      case queue of
        Nothing -> case result of
          Unchanged -> change "UPDATE deployment.provider_branch_deployment SET seen_commit=?,attempted_commit=NULL,ssh_hold_id=NULL,\
            \retry_at=CASE WHEN delivery_generation=? OR NOT EXISTS(SELECT FROM deployment.next_deliveries next WHERE next.queue_number IS NULL AND next.provider_id=provider_branch_deployment.provider_id) THEN NULL ELSE retry_at END,status=CASE WHEN status='Could not check the provider branch' THEN '' ELSE status END,\
            \details=CASE WHEN status='Could not check the provider branch' THEN '' ELSE details END WHERE provider_id=? AND delivery_generation>=?" (hash,number,p,number)
          _ -> do
            change "UPDATE deployment.provider_branch_deployment SET seen_commit=?,attempted_commit=NULL,deployed_commit=?,status='Fleet deployment succeeded',details='',\
              \access_scope=NULL,retry_at=CASE WHEN delivery_generation=? OR NOT EXISTS(SELECT FROM deployment.next_deliveries next WHERE next.queue_number IS NULL AND next.provider_id=provider_branch_deployment.provider_id) THEN NULL ELSE retry_at END WHERE provider_id=? AND delivery_generation>=?" (hash,hash,number,p,number)
            change "UPDATE local.provider_worker SET local_since=NULL WHERE singleton" ()
        Just key -> retireProject p key number current
      pure Completed

retireProject :: Provider -> QueueId -> DeliveryNumber -> Maybe DeliveryNumber -> Tx ()
retireProject p key number current = do
  void $ onConnection $ \conn -> execute conn "DELETE FROM deployment.webhook_event_push WHERE provider_id=? AND event_id=? AND generation<=?" (p,key,number)
  void $ onConnection $ \conn -> execute conn "DELETE FROM deployment.provider_publication WHERE provider_id=? AND event_id=? AND generation=?" (p,key,number)
  when (current > Just number) $
    change "UPDATE deployment.webhook_events SET available_at=clock_timestamp(),failure=NULL,failure_details=NULL,waiting_for_access=false,access_scope=NULL WHERE provider_id=? AND id=?" (p,key)
  when (current == Just number) $
    change "DELETE FROM deployment.webhook_events WHERE provider_id=? AND id=? AND generation=?" (p,key,number)

subscribe :: Database -> Login -> Consumer -> Text -> Text -> Text -> Bool -> IO (Either Problem Hook)
subscribe db login consumer external endpoint reference automatic = runWrite db "Register webhook subscription" $ do
  p <- providerLock
  void (administrator p login)
  let projectId = case consumer of
        ProviderConsumer -> Nothing
        ProjectConsumer pr -> Just pr
  subscribeHook p projectId external endpoint reference automatic

deliveryClaim :: DeliveryClaim -> Claim
deliveryClaim (DeliveryClaim c _ _ _) = c

data Scope = Fleet Text | ProjectPush Int64 Int64 Text Text Bool Bool

details :: Database -> DeliveryClaim -> Text -> IO (Either Problem Scope)
details db (DeliveryClaim c@(Claim p _ _ _ _) queue number _) path = runWrite db "Inspect automatic deployment" $ do
  lockScheduledClaim c
  case queue of
    Nothing -> Fleet . fromOnly <$> one "SELECT seen_commit FROM deployment.provider_branch_deployment WHERE provider_id=?" (Only p)
    Just key@(QueueId eventId) -> do
      project <- pushKey path
      (name,input,pending,own) <- one "SELECT k.org || '/' || k.project,k.flake_input,pub.event_id IS NOT NULL,\
        \coalesce((SELECT bool_and(push.repository_id IS NOT NULL) FROM deployment.webhook_event_push d \
        \LEFT JOIN deployment.provider_published_push push ON (push.provider_id,push.ref,push.before_commit,push.after_commit)=\
        \(d.provider_id,d.ref,d.before_commit,d.after_commit) AND push.repository_host=k.git_host AND push.repository_host=cfg.git_host \
        \AND push.repository_id=? AND k.repo_id=? WHERE d.provider_id=q.provider_id AND d.event_id=q.id AND d.generation<=?),false) \
        \FROM deployment.webhook_events q JOIN repository.configuration cfg USING(provider_id) \
        \JOIN public.projects k ON (k.provider_id,k.id)=(q.provider_id,q.project_id) \
        \LEFT JOIN deployment.provider_publication pub ON (pub.provider_id,pub.event_id,pub.generation)=(q.provider_id,q.id,?) \
        \WHERE q.provider_id=? AND q.id=?" (snd <$> project,fst <$> project,number,number,p,key)
      change "INSERT INTO deployment.provider_project_deployment(provider_id,singleton,event_id,generation,status) VALUES (?,true,?,?,?) \
        \ON CONFLICT (provider_id,singleton) DO UPDATE SET event_id=excluded.event_id,generation=excluded.generation,status=excluded.status,details=''"
        (p,key,number,"Project " <> name <> " is being prepared or deployed.")
      let DeliveryNumber n = number
      pure (ProjectPush eventId n name input pending own)

startFleet :: Database -> DeliveryClaim -> Text -> IO (Either Problem ())
startFleet db (DeliveryClaim c@(Claim p _ _ _ _) queue _ revision) body = runWrite db "Start the fleet deployment" $ do
  lockScheduledClaim c
  unless (queue == Nothing) (throwE Conflict)
  change "UPDATE deployment.provider_branch_deployment SET attempted_commit=?,access_scope=NULL,status='Preparing or deploying the fleet',details=? WHERE provider_id=?" (revision,body,p)

data Report = Status Text | Details Text | Append Text

reportProject :: Database -> DeliveryClaim -> Report -> IO (Either Problem ())
reportProject db (DeliveryClaim c@(Claim p _ _ _ _) key number _) update = runWrite db "Record the project deployment" $ do
  lockScheduledClaim c
  case update of
    Status body -> change "UPDATE deployment.provider_project_deployment SET status=? WHERE provider_id=? AND event_id=? AND generation=?" (body,p,key,number)
    Details body -> change "UPDATE deployment.provider_project_deployment SET details=? WHERE provider_id=? AND event_id=? AND generation=?" (body,p,key,number)
    Append body -> change "UPDATE deployment.provider_project_deployment SET details=details || ? WHERE provider_id=? AND event_id=? AND generation=?" ("\n" <> body,p,key,number)

data Retry = Temporary | SourceIssue (Maybe Text) | Cleanup | MoveReview | External deriving Eq

reschedule :: Database -> DeliveryClaim -> Retry -> Text -> Text -> IO (Either Problem [Text])
reschedule db (DeliveryClaim c@(Claim p op _ _ _) queue number _) retry status body = runWrite db "Defer the deployment" $ do
  lockClaimProvider c
  current <- lockQueue p queue
  unless (current >= Just number) (throwE Stale)
  requireClaim c
  let close outcome = do
        ev <- closeAttempt c outcome
        message p ev (T.unwords [status,body])
        pure ev
  case retry of
    Temporary -> do
      ev <- close "failed"
      change "INSERT INTO deployment.failures(provider_id,event_id,failure_type,explanation,retryable,next_step) \
        \VALUES (?,?,'delivery',?,true,'Retry the outstanding deployment.')" (p,ev,status)
      void (event p op Nothing "retry")
      -- A later push can wake the queue. The failed operation keeps its
      -- own deadline and must finish before that push can be claimed.
      Only next <- one "UPDATE deployment.operations SET eligible_at=clock_timestamp()+interval '30 seconds' \
        \WHERE provider_id=? AND id=? AND outcome IS NULL RETURNING eligible_at" (p,op)
      case queue of
        Nothing -> change "UPDATE deployment.provider_branch_deployment SET status=?,details=?,access_scope=NULL, \
          \waiting_for_cleanup=false,retry_at=? WHERE provider_id=?" (status,body,next :: UTCTime,p)
        Just key -> change "UPDATE deployment.webhook_events q SET failure=?,failure_details=d.details,available_at=?, \
          \waiting_for_cleanup=false,waiting_for_access=false,access_scope=NULL,move_review_generation=NULL \
          \FROM deployment.provider_project_deployment d WHERE (d.provider_id,d.event_id)=(q.provider_id,q.id) \
          \AND q.provider_id=? AND q.id=? AND d.generation=?" (status,next,p,key,number)
      pure []
    _ -> do
      void (close "paused")
      case retry of
        Cleanup -> do
          Only hold <- one "INSERT INTO deployment.holds(provider_id,operation_id,reason) VALUES (?,?,'cleanup') RETURNING id" (p,op)
          explainHold p hold status
        _ -> pure ()
      let access = case retry of SourceIssue grant -> grant; _ -> Nothing
      case queue of
        Nothing -> do
          change "UPDATE deployment.provider_branch_deployment SET status=?,details=?,access_scope=?,waiting_for_cleanup=?, \
            \retry_at=CASE WHEN ? THEN NULL WHEN delivery_generation<>? THEN retry_at ELSE 'infinity' END WHERE provider_id=?"
            (status,body,access,retry == Cleanup,retry == Cleanup || retry == External,number,p)
          when (retry == External) $ do
            change "UPDATE deployment.operations SET outcome='failed',completed_at=clock_timestamp() WHERE provider_id=? AND id=? AND outcome IS NULL" (p,op)
            void (event p op Nothing "result")
            decisions p op status
          pure []
        Just key -> do
          let review = retry == MoveReview
          change "UPDATE deployment.provider_project_deployment SET status=?,details=? WHERE provider_id=? AND event_id=? AND generation=?" (status,body,p,key,number)
          change "UPDATE deployment.webhook_events q SET waiting_for_cleanup=?,waiting_for_access=?::text IS NOT NULL,access_scope=?, \
            \failure=?,failure_details=?,move_review_generation=?,available_at=CASE WHEN ? OR (q.generation<>? AND NOT EXISTS \
            \(SELECT FROM deployment.provider_publication pub WHERE (pub.provider_id,pub.event_id)=(q.provider_id,q.id) \
            \AND (pub.deploy_commit IS NOT NULL OR pub.generation=0))) THEN now() ELSE 'infinity' END WHERE provider_id=? AND id=?"
            (retry == Cleanup,access,access,if review then Nothing else Just status,body,if review then Just number else Nothing,
             review || retry == Cleanup,number,p,key)
          supersedeUnpublished p key
          if review then map fromOnly <$> rows "DELETE FROM deployment.provider_publication WHERE provider_id=? AND event_id=? AND deploy_commit IS NULL RETURNING proposed_commit" (p,key) else pure []

decisions :: Provider -> Operation -> Text -> Tx ()
decisions p op reason = void $ onConnection $ \conn -> execute conn
  "INSERT INTO deployment.delivery_decisions(provider_id,delivery_id,subscription_id,reason) \
  \SELECT provider_id,delivery_id,subscription_id,? FROM deployment.delivery_operations WHERE provider_id=? AND operation_id=?" (reason,p,op)

pauseForKeys :: Database -> Claim -> NonEmpty (Text,Text,[Text]) -> Text -> IO (Either Problem ())
pauseForKeys db c connections body = fmap void $
  SSH.pauseForApproval db c (fmap (\(name,destination,args) -> SSH.Connection name destination args) connections) body

-- The worker checked the publication against the deployed fleet. Recheck
-- its revision and generation under the queue lock before retiring it.
coverPublication :: Provider -> Operation -> QueueId -> DeliveryNumber -> Text -> Tx ()
coverPublication p fleet key number revision = do
  current <- lockQueue p (Just key)
  unless (current >= Just number) (throwE Stale)
  projects <- rows "SELECT o.id FROM deployment.scheduled_checks s JOIN deployment.operations o ON (o.provider_id,o.id)=(s.provider_id,s.operation_id) \
    \JOIN deployment.provider_publication pub ON (pub.provider_id,pub.event_id,pub.generation)=(s.provider_id,s.queue_number,s.delivery_number) \
    \WHERE s.provider_id=? AND s.queue_number=? AND s.delivery_number=? AND o.kind='deploy' AND o.outcome IS NULL AND pub.requested_generation IS NULL \
    \AND coalesce(pub.deploy_commit,pub.proposed_commit)=? \
    \AND NOT EXISTS(SELECT FROM deployment.holds h WHERE h.provider_id=o.provider_id AND h.operation_id=o.id AND h.released_at IS NULL) \
    \AND NOT EXISTS(SELECT FROM deployment.attempts a WHERE a.provider_id=o.provider_id AND a.operation_id=o.id AND a.finished_at IS NULL) FOR NO KEY UPDATE OF o" (p,key,number,revision)
  project <- case projects of
    [Only active] -> pure active
    _ -> throwE Conflict
  void $ onConnection $ \conn -> execute conn "INSERT INTO deployment.delivery_operations(provider_id,delivery_id,subscription_id,operation_id) \
    \SELECT provider_id,delivery_id,subscription_id,? FROM deployment.delivery_operations WHERE provider_id=? AND operation_id=?" (fleet,p,project)
  succeedOperation p project Nothing
  void $ onConnection $ \conn -> execute conn "UPDATE deployment.provider_project_deployment SET status='Project update deployed with the fleet' WHERE provider_id=? AND event_id=?" (p,key)
  retireProject p key number current
