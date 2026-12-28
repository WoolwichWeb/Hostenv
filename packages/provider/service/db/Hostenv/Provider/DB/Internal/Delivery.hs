module Hostenv.Provider.DB.Internal.Delivery (Forward(..),Acknowledgement(..),acceptDelivery,Push(..), eventKind, receive, enqueue, schedule, scheduleService, scope, subscribeHook, scheduleFleetCheck, lockClaimProvider, lockQueue, lockScheduledClaim, retryNow, publicationScope, releaseObsoleteKeys, supersedeUnpublished) where

import Control.Monad (forM_, unless, void, when)
import Control.Monad.Trans.Except (throwE)
import Data.List.NonEmpty qualified as NE
import Hostenv.Provider.Decision qualified as D
import Data.Text (Text)
import Data.Text qualified as T
import Database.PostgreSQL.Simple (Only(..), execute)
import Hostenv.Provider.DB.Internal.Claims (requireClaim)
import Hostenv.Provider.DB.Internal.Inputs (providerLock,resolveRevision)
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types

data Push = Push { identifier :: Text, ref :: Text, before :: Maybe Text, after :: Maybe Text }

-- Claiming takes authority before the provider and queue. Every writer
-- that needs the same locks must take them in this order.
lockClaimProvider :: Claim -> Tx ()
lockClaimProvider (Claim p _ owner _ _) = do
  intake
  authority <- rows "SELECT installation_id FROM local.authority WHERE provider_id=? AND mode='active' FOR SHARE" (Only p)
  unless (authority == [Only owner]) (throwE Stale)
  lockProvider p

-- Lock the queue before the operation. A completed project may have lost
-- its row by the time its worker reconnects.
lockQueue :: Provider -> Maybe QueueId -> Tx (Maybe DeliveryNumber)
lockQueue p queue = do
  found <- case queue of
    Nothing -> rows "SELECT delivery_generation FROM deployment.provider_branch_deployment WHERE provider_id=? AND singleton FOR UPDATE" (Only p)
    Just key -> rows "SELECT generation FROM deployment.webhook_events WHERE provider_id=? AND id=? FOR UPDATE" (p,key)
  case found of
    [] -> pure Nothing
    [Only n] -> pure (Just n)
    _ -> throwE UnexpectedRows

-- SSH approval may also pause an operator request without a delivery.
lockScheduledClaim :: Claim -> Tx ()
lockScheduledClaim c@(Claim p op _ _ _) = do
  lockClaimProvider c
  scheduled <- rows "SELECT queue_number,delivery_number FROM deployment.scheduled_checks WHERE provider_id=? AND operation_id=?" (p,op)
  forM_ scheduled $ \(queue,number) -> do
    current <- lockQueue p queue
    unless (current >= Just number) (throwE Stale)
  requireClaim c

publicationScope :: Text -> Maybe Text -> Maybe Text -> [Text] -> Tx D.Targets
publicationScope name profile node servers = do
  targets <- case (name,profile,node,servers) of
    ("PublishOnly",Nothing,Nothing,[]) -> pure D.PublishOnly
    ("WholeFleet",Nothing,Nothing,[]) -> pure D.WholeFleet
    ("Servers",Nothing,Nothing,x:xs) -> pure (D.Servers (x NE.:| xs))
    ("OneProfile",Just app,Just server,[]) -> pure (D.OneProfile app server)
    _ -> throwE Incomplete
  unless (D.checkedTargets targets == Right targets) (throwE Incomplete)
  pure targets

-- Only bring forward the operation at the head of a queue that the
-- administrator actually released. Other holds and queues stay intact.
retryNow :: Provider -> Maybe QueueId -> Tx ()
retryNow p key = void $ onConnection $ \c -> execute c
    "UPDATE deployment.operations o SET eligible_at=now() FROM deployment.next_deliveries q \
    \WHERE (o.provider_id,o.id)=(q.provider_id,q.operation_id) AND q.provider_id=? AND q.queue_number IS NOT DISTINCT FROM ? \
    \AND o.kind='deploy' AND o.outcome IS NULL AND o.eligible_at>now()" (p,key)

enqueue :: Provider -> Maybe Registration -> Tx (Maybe QueueId,DeliveryNumber)
-- A new push can retry a failed branch observation immediately. Keep
-- the deadline of a claimed deployment that is waiting to retry.
enqueue p Nothing = do
  Only number <- one "INSERT INTO deployment.provider_branch_deployment AS q(provider_id,singleton,provider_url,provider_branch,seen_commit,retry_at,delivery_generation) \
    \SELECT provider_id,true,provider_url,provider_branch,'',now(),1 FROM repository.configuration WHERE provider_id=? \
    \ON CONFLICT (provider_id,singleton) DO UPDATE SET delivery_generation=q.delivery_generation+1, \
    \retry_at=CASE WHEN q.retry_at>now() AND EXISTS (SELECT FROM deployment.scheduled_checks s \
    \JOIN deployment.operations o ON (o.provider_id,o.id)=(s.provider_id,s.operation_id) WHERE s.provider_id=q.provider_id \
    \AND s.queue_number IS NULL AND o.kind='deploy' AND o.outcome IS NULL AND o.eligible_at=q.retry_at) \
    \THEN q.retry_at ELSE now() END RETURNING delivery_generation" (Only p)
  pure (Nothing,number)
enqueue p (Just registration) = do
  (key,number) <- one "INSERT INTO deployment.webhook_events AS q(provider_id,project_id) VALUES (?,?) \
    \ON CONFLICT (provider_id,project_id) DO UPDATE SET generation=q.generation+1 RETURNING id,generation" (p,registration)
  releaseObsoleteKeys p
  supersedeUnpublished p key
  -- New contents may correct a failed input or repository check. Keep
  -- the wait intact when a published revision still needs deployment.
  void $ onConnection $ \c -> execute c
    "UPDATE deployment.webhook_events q SET available_at=clock_timestamp(),waiting_for_access=false,access_scope=NULL \
    \WHERE q.provider_id=? AND q.id=? AND q.available_at='infinity' AND NOT q.waiting_for_cleanup AND NOT q.waiting_for_host_key \
    \AND NOT EXISTS (SELECT FROM deployment.provider_publication pub WHERE (pub.provider_id,pub.event_id)=(q.provider_id,q.id) \
    \AND (pub.deploy_commit IS NOT NULL OR pub.generation=0))" (p,key)
  pure (Just key,number)

-- A later push may correct an SSH address in a proposal that has never
-- been published. Recheck the proposal in Git without approving any key.
releaseObsoleteKeys :: Provider -> Tx ()
releaseObsoleteKeys p = do
  held <- rows "SELECT h.id,h.operation_id FROM deployment.holds h JOIN deployment.webhook_events q ON (q.provider_id,q.ssh_hold_id)=(h.provider_id,h.id) \
    \JOIN deployment.provider_publication b ON (b.provider_id,b.event_id)=(q.provider_id,q.id) \
    \WHERE q.provider_id=? AND h.reason='ssh' AND h.released_at IS NULL AND q.generation>b.generation \
    \AND b.generation>0 AND b.deploy_commit IS NULL ORDER BY h.id FOR UPDATE OF h" (Only p)
  forM_ held $ \(h,op) -> do
    (_,seqNo) <- event p op Nothing "superseded"
    change "UPDATE deployment.holds SET released_at=clock_timestamp(),resolution_sequence=? WHERE provider_id=? AND id=?" (seqNo,p,h :: Hold)
    change "UPDATE deployment.webhook_events SET available_at=now(),waiting_for_host_key=false,ssh_hold_id=NULL WHERE provider_id=? AND ssh_hold_id=?" (p,h)

-- A newer notification replaces a failed project check only before it
-- has produced a proposal. Retain the old delivery and its attempt history.
supersedeUnpublished :: Provider -> QueueId -> Tx ()
supersedeUnpublished p key = do
  stale <- rows "UPDATE deployment.operations o SET outcome='superseded',completed_at=clock_timestamp() \
    \FROM deployment.scheduled_checks s JOIN deployment.webhook_events q ON (q.provider_id,q.id)=(s.provider_id,s.queue_number) \
    \WHERE (o.provider_id,o.id)=(s.provider_id,s.operation_id) AND q.provider_id=? AND q.id=? AND o.outcome IS NULL AND o.kind='deploy' \
    \AND s.delivery_number>0 AND s.delivery_number<q.generation AND (q.waiting_for_access OR q.available_at='infinity') AND NOT q.waiting_for_cleanup AND NOT q.waiting_for_host_key \
    \AND NOT EXISTS(SELECT FROM deployment.provider_publication b WHERE (b.provider_id,b.event_id)=(q.provider_id,q.id)) \
    \AND NOT EXISTS(SELECT FROM deployment.holds h WHERE (h.provider_id,h.operation_id)=(o.provider_id,o.id) AND h.released_at IS NULL) \
    \AND NOT EXISTS(SELECT FROM deployment.attempts a WHERE (a.provider_id,a.operation_id)=(o.provider_id,o.id) AND a.finished_at IS NULL) \
    \AND EXISTS(SELECT FROM deployment.delivery_operations d WHERE (d.provider_id,d.operation_id)=(o.provider_id,o.id)) RETURNING o.id" (p,key)
  forM_ stale $ \(Only op) -> do
    void (event p op Nothing "superseded")
    void $ onConnection $ \c -> execute c "INSERT INTO deployment.delivery_decisions(provider_id,delivery_id,subscription_id,reason) \
      \SELECT provider_id,delivery_id,subscription_id,'Replaced by a newer project push' FROM deployment.delivery_operations WHERE provider_id=? AND operation_id=?" (p,op)
    change "UPDATE deployment.webhook_events SET available_at=now(),waiting_for_access=false,access_scope=NULL WHERE provider_id=? AND id=?" (p,key)

scope :: Maybe QueueId -> Text
scope Nothing = "fleet"
scope (Just _) = "project"

schedule :: Provider -> Operation -> Maybe QueueId -> DeliveryNumber -> Tx ()
schedule p op queue number = do
  change "INSERT INTO deployment.scheduled_checks(provider_id,operation_id,queue_number,delivery_number) VALUES (?,?,?,?)" (p,op,queue,number)
  void (event p op Nothing "accepted")
  wake

-- A service check has a named origin before any Git lookup. A check
-- whose delivery links have been lost cannot acquire that authority.
scheduleService :: Provider -> Operation -> Maybe QueueId -> DeliveryNumber -> Tx ()
scheduleService p op queue number = do
  schedule p op queue number
  change "UPDATE deployment.scheduled_checks s SET initiating_consumer_id=c.id FROM repository.consumers c \
    \LEFT JOIN repository.projects r ON (r.provider_id,r.id)=(c.provider_id,c.project_id) \
    \LEFT JOIN deployment.webhook_events e ON (e.provider_id,e.project_id)=(r.provider_id,r.registration_number) \
    \WHERE s.provider_id=? AND s.operation_id=? AND c.provider_id=s.provider_id \
    \AND ((c.kind='provider' AND s.queue_number IS NULL) OR (c.kind='project' AND e.id=s.queue_number AND r.retired_at IS NULL))" (p,op)

eventKind :: Push -> Text
eventKind push = if "refs/tags/" `T.isPrefixOf` push.ref then "tag_push" else "push"

receive :: Provider -> Maybe Delivery -> Hook -> Push -> Tx [Operation]
receive p forwarded hook push = do
  Only repo <- one "SELECT repository_id FROM repository.webhooks WHERE provider_id=? AND id=? AND disabled_at IS NULL FOR SHARE" (p,hook)
  let kind = eventKind push
  subscriptions <- rows "SELECT s.id,c.kind,r.registration_number,s.automatic FROM repository.subscriptions s JOIN repository.consumers c \
    \ON (c.provider_id,c.id)=(s.provider_id,s.consumer_id) LEFT JOIN repository.projects r ON (r.provider_id,r.id)=(c.provider_id,c.project_id) \
    \WHERE s.provider_id=? AND s.webhook_id=? AND s.event_type=? AND s.ref IN ('*',?) AND s.valid_until IS NULL \
    \AND s.purpose=c.kind AND r.retired_at IS NULL ORDER BY r.registration_number NULLS FIRST FOR SHARE OF s" (p,hook,kind,push.ref)
  inserted <- rows "INSERT INTO repository.deliveries(provider_id,id,webhook_id,external_delivery_id,event_type,ignored_reason) \
    \VALUES (?,coalesce(?,gen_random_uuid()),?,?,?,CASE WHEN ? THEN 'No current subscription for '||? END) \
    \ON CONFLICT (provider_id,webhook_id,external_delivery_id) DO NOTHING RETURNING id" (p,forwarded,hook,push.identifier,kind,null subscriptions,push.ref)
  case inserted of
    [] -> do
      -- During DNS cutover a duplicate can reach the new owner first.
      -- Acknowledge the source ID only for the identical delivery.
      forM_ forwarded $ \_ -> do
        Only same <- one "SELECT EXISTS(SELECT FROM repository.deliveries d LEFT JOIN repository.pushes u \
          \ON (u.provider_id,u.delivery_id)=(d.provider_id,d.id) LEFT JOIN repository.revisions old ON old.id=u.before_revision_id \
          \LEFT JOIN repository.revisions new ON new.id=u.after_revision_id WHERE d.provider_id=? AND d.webhook_id=? \
          \AND d.external_delivery_id=? AND d.event_type=? AND u.ref=? AND old.commit_hash IS NOT DISTINCT FROM ? \
          \AND new.commit_hash IS NOT DISTINCT FROM ?)" (p,hook,push.identifier,kind,push.ref,push.before,push.after)
        unless same (throwE Conflict)
      pure []
    [Only delivery] -> do
      oldRevision <- traverse (resolveRevision repo) push.before
      newRevision <- traverse (resolveRevision repo) push.after
      change "INSERT INTO repository.pushes(provider_id,delivery_id,ref,before_revision_id,after_revision_id) VALUES (?,?,?,?,?)"
          (p,delivery :: Delivery,push.ref,oldRevision,newRevision)
      Only own <- one "SELECT EXISTS (SELECT FROM deployment.provider_published_push x JOIN repository.hook_registrations h USING(provider_id) \
        \LEFT JOIN public.projects pr ON (pr.provider_id,pr.id)=(h.provider_id,h.project_id) \
        \WHERE h.provider_id=? AND h.hook_id=? AND (x.repository_host,x.repository_id)=(coalesce(h.provider_host,pr.git_host),coalesce(h.provider_repo_id,pr.repo_id::text)) \
        \AND (x.ref,x.before_commit,x.after_commit)=(?,?,?))" (p,hook,push.ref,push.before,push.after)
      fmap concat $ mapM (schedulePush own delivery) subscriptions
    _ -> throwE UnexpectedRows
  where
    schedulePush :: Bool -> Delivery -> (Subscription,Text,Maybe Registration,Bool) -> Tx [Operation]
    schedulePush own delivery (sub,kind,registration,automatic) = do
      unless ((kind == "provider") == (registration == Nothing)) (throwE Incomplete)
      if own || not automatic then do
        change "INSERT INTO deployment.delivery_decisions(provider_id,delivery_id,subscription_id,reason) VALUES (?,?,?,CASE WHEN ? THEN 'Hostenv published this commit' ELSE 'Automatic deployment is disabled' END)"
          (p,delivery,sub,own)
        pure []
      else do
        (queue,number) <- enqueue p registration
        forM_ queue $ \key -> change
          "INSERT INTO deployment.webhook_event_push(provider_id,event_id,ref,before_commit,after_commit,generation) VALUES (?,?,?,coalesce(?,''),coalesce(?,''),?) \
          \ON CONFLICT (provider_id,event_id,ref,before_commit,after_commit) DO UPDATE SET generation=excluded.generation"
          (p,key,push.ref,push.before,push.after,number)
        op <- allocate p "check" 0
        change "INSERT INTO deployment.delivery_operations(provider_id,delivery_id,subscription_id,operation_id) VALUES (?,?,?,?)"
          (p,delivery,sub,op)
        schedule p op queue number
        pure [op]

acceptDelivery :: Hook -> Push -> Tx [Operation]
acceptDelivery hook push = do
  Only state <- one "SELECT state FROM local.provider_queue_state FOR SHARE" ()
  case state :: Text of
    "open" -> providerLock >>= \p -> receive p Nothing hook push
    "receiving" -> do
      Only p <- one "SELECT a.provider_id FROM local.authority a JOIN repository.providers p ON a.provider_id=p.id \
        \JOIN handoff.receipts r USING(provider_id,move_id,ownership_epoch) WHERE a.mode='receiving' AND r.acknowledged_at IS NOT NULL \
        \FOR NO KEY UPDATE OF p" ()
      receive p Nothing hook push
    "buffering" -> do
      (p,m) <- one "SELECT a.provider_id,a.move_id FROM local.authority a JOIN repository.webhooks w USING(provider_id) \
        \WHERE w.id=? AND w.disabled_at IS NULL AND a.mode IN ('buffering','retired') FOR SHARE OF a,w" (Only hook)
      received <- rows "SELECT id FROM repository.deliveries WHERE provider_id=? AND webhook_id=? AND external_delivery_id=?"
        (p,hook,push.identifier)
      buffered <- if null (received :: [Only Delivery]) then rows "INSERT INTO local.forwarding_queue(provider_id,move_id,webhook_id,external_delivery_id,event_type) \
        \VALUES (?,?,?,?,?) ON CONFLICT (provider_id,webhook_id,external_delivery_id) DO NOTHING RETURNING delivery_id"
        (p :: Provider,m :: Move,hook,push.identifier,eventKind push) else pure []
      forM_ buffered $ \(Only delivery) -> change "INSERT INTO local.forwarded_pushes(provider_id,delivery_id,ref,before_commit,after_commit) \
        \VALUES (?,?,?,?,?)" (p,delivery :: Delivery,push.ref,push.before,push.after)
      pure []
    _ -> throwE Denied

data Forward = Forward Provider Move Delivery Hook Push
data Acknowledgement = Acknowledgement Provider Move Delivery

scheduleFleetCheck :: Provider -> Tx Operation
scheduleFleetCheck p = do
  (_,number) <- enqueue p Nothing
  op <- allocate p "check" 0
  scheduleService p op Nothing number
  pure op

subscribeHook :: Provider -> Maybe Project -> Text -> Text -> Text -> Bool -> Tx Hook
subscribeHook p projectId external endpoint reference automatic = do
  (key,kind,repo,branch) <- one "SELECT c.id,c.kind,s.repository_id,s.branch FROM repository.consumers c \
    \JOIN repository.sources s ON (s.provider_id,s.consumer_id)=(c.provider_id,c.id) \
    \WHERE c.provider_id=? AND c.project_id IS NOT DISTINCT FROM ? AND s.valid_until IS NULL FOR SHARE OF c,s" (p,projectId)
  Only hook <- one "INSERT INTO repository.webhooks(provider_id,repository_id,external_hook_id,endpoint,secret_reference) VALUES (?,?,?,?,?) \
    \ON CONFLICT (provider_id,repository_id,external_hook_id) DO UPDATE SET endpoint=excluded.endpoint,secret_reference=excluded.secret_reference,disabled_at=NULL RETURNING id"
    (p,repo :: Repository,external,endpoint,reference)
  let subscriptions :: [(Text,Text)]
      subscriptions = case projectId of
        Nothing -> [("push","refs/heads/" <> branch)]
        Just _ -> [("push","*"),("tag_push","*")]
  Only busy <- one "SELECT EXISTS(SELECT FROM repository.subscriptions s JOIN deployment.unchecked u \
    \ON (u.provider_id,u.subscription_id)=(s.provider_id,s.id) WHERE s.provider_id=? AND s.consumer_id=? \
    \AND NOT EXISTS(SELECT FROM deployment.holds h WHERE (h.provider_id,h.operation_id)=(u.provider_id,u.operation_id) \
    \AND h.reason='review' AND h.released_at IS NULL) AND s.valid_until IS NULL AND (s.webhook_id<>? OR s.automatic<>?))" (p,key :: ConsumerId,hook,automatic)
  when busy (throwE Conflict)
  void $ onConnection $ \c -> execute c
    "UPDATE repository.subscriptions SET valid_until=clock_timestamp() WHERE provider_id=? AND consumer_id=? AND valid_until IS NULL \
    \AND (webhook_id<>? OR automatic<>?)" (p,key :: ConsumerId,hook,automatic)
  forM_ subscriptions $ \(eventType,ref) -> void $ onConnection $ \c -> execute c
    "INSERT INTO repository.subscriptions(provider_id,webhook_id,consumer_id,event_type,ref,purpose,automatic) \
    \VALUES (?,?,?,?,?,?,?) ON CONFLICT DO NOTHING" (p,hook,key,eventType :: Text,ref,kind :: Text,automatic)
  pure hook
