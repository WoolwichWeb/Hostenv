module Hostenv.Provider.DB.Progress (confirmedDelivery, reuseTransferred, recordTransferredStart, recordOverlap, recordDelivery, readHistory, reusable, sharePlan, recordProgress, confirmPublication, resumePlan, shareTargets, foldProgress, history) where

import Control.Monad (forM_,unless,void,when)
import Data.Int (Int64)
import Data.Set qualified as Set
import Hostenv.Provider.Decision qualified as Decision
import Hostenv.Provider.DB.Internal.Delivery (lockScheduledClaim,publicationScope)
import Hostenv.Provider.DB.Internal.Claims (requireClaim,append,message)
import Hostenv.Provider.DB.Internal.Inputs (resolveRevision)
import Control.Monad.Trans.Except (throwE)
import Data.Text (Text)
import Data.Text qualified
import Database.PostgreSQL.Simple (Only(..),Query)
import Hostenv.Provider.DB.Internal.History (readProgress,foldRecorded,Recorded(..))
import Database.PostgreSQL.Simple.Types (PGArray(..))
import Hostenv.Provider.Progress qualified as E
import Hostenv.Provider.Protocol.V1 qualified as V
import Hostenv.Provider.DB.Internal.Connection
import Hostenv.Provider.DB.Internal.Progress
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types
import Hostenv.Provider.ObservedProgress qualified as O

recordProgress :: Database -> Work -> O.ObservedProgress -> IO (Either Problem ())
recordProgress db work observed = runWrite db "Record progress" $
  record work (O.progress observed) (O.outputs observed) (O.selection observed)

-- Include shared targets in the same immutable plan as the outstanding
-- work. Only the latter belong to the worker's DeploymentPlanned event.
recordOverlap :: Database -> Work -> O.ObservedProgress -> O.ObservedProgress -> IO (Either Problem ())
recordOverlap db work@(Work c@(Claim p op _ _ n) _ _ _ _ _) planned covered =
  runWrite db "Record outstanding and shared work" $ case (O.progress planned,O.progress covered) of
    (E.DeploymentPlanned store base pending,E.DeploymentPlanned previous _ reused) | previous == store -> do
      record work (E.DeploymentPlanned store base (pending <> reused)) (O.outputs planned <> O.outputs covered) Nothing
      saved <- rows "UPDATE deployment.targets t SET position=NULL FROM deployment.attempt_plans a \
        \WHERE (a.provider_id,a.plan_id)=(t.provider_id,t.plan_id) AND a.provider_id=? AND a.operation_id=? \
        \AND a.attempt_number=? AND t.position>? RETURNING t.server_name,t.profile_name" (p,op,n,length pending)
      unless (Set.fromList [E.Target node name | (node,name) <- saved] == Set.fromList reused) (throwE Incomplete)
      forM_ (O.outputs covered) $ \(t,path) -> record work (E.ProfileInspected t (Just (Data.Text.unpack path))) [] Nothing
      share work reused
      append c ("Already confirmed for " <> Data.Text.pack store <> "  " <>
        Data.Text.intercalate ", " [node <> "." <> name | E.Target node name <- reused])
    _ -> throwE Incomplete

-- The service observed the move's numbered link, not a new selection of
-- the older generation. Check the receipt, pin and scope again at start.
recordTransferredStart :: Database -> Claim -> O.ObservedProgress -> IO (Either Problem ())
recordTransferredStart db c@(Claim p op _ _ n) observed = runWrite db "Start a retained generation" $ do
  requireClaim c
  (path,number) <- case (O.progress observed,O.selection observed) of
    (E.DeploymentStarted,Just link) -> pure link
    _ -> throwE Incomplete
  targets <- rows "SELECT t.server_name,t.profile_name,coalesce(rs.server_name,ps.server_name), \
    \coalesce(rp.profile_name,pub.profile_name),coalesce(rp.expected_server_name,pub.expected_server) \
    \FROM deployment.transferred_pins pin JOIN deployment.attempt_plans a USING(provider_id,operation_id) \
    \JOIN deployment.publications b USING(provider_id,operation_id,plan_id,generation_id) JOIN deployment.targets t USING(provider_id,plan_id) \
    \LEFT JOIN deployment.requested_servers rs ON (rs.provider_id,rs.deployment_id)=(a.provider_id,a.operation_id) \
    \LEFT JOIN deployment.requested_profiles rp ON (rp.provider_id,rp.deployment_id)=(a.provider_id,a.operation_id) \
    \LEFT JOIN deployment.scheduled_checks q ON (q.provider_id,q.operation_id)=(a.provider_id,a.operation_id) \
    \LEFT JOIN deployment.provider_publication pub ON (pub.provider_id,pub.event_id,pub.generation)=(q.provider_id,q.queue_number,q.delivery_number) \
    \LEFT JOIN deployment.publication_servers ps ON (ps.provider_id,ps.event_id,ps.server_name)=(pub.provider_id,pub.event_id,t.server_name) \
    \WHERE pin.provider_id=? AND pin.operation_id=? AND a.attempt_number=? AND pin.selected_path=? AND pin.generation_number=? \
    \AND b.confirmed_revision_id=pin.revision_id AND NOT EXISTS (SELECT FROM deployment.progress pr JOIN deployment.events e \
    \ON (pr.provider_id,pr.event_id)=(e.provider_id,e.id) WHERE (e.provider_id,e.operation_id,e.attempt_number)=(a.provider_id,a.operation_id,a.attempt_number) \
    \AND pr.tag='DeploymentStarted')" (p,op,n,path,number)
  let permitted (node,name,server,profile,expected) = case (server,profile) of
        (Just authorised,Nothing) -> node == (authorised :: Text)
        (Nothing,Just authorised) -> name == (authorised :: Text) && maybe True (== node) expected
        _ -> False
  when (null targets || not (all permitted targets)) (throwE Denied)
  (ev,_) <- event p op (Just n) "started"
  change "INSERT INTO deployment.progress(provider_id,event_id,tag) VALUES (?,?,'DeploymentStarted')" (p,ev)
  message p ev "Starting the retained generation. The current provider generation remains selected."

-- A project may have confirmed different servers on separate attempts.
-- Only credit this delivery's own targets on the retained generation.
confirmedDelivery :: Database -> Claim -> O.ObservedProgress -> O.ObservedProgress -> IO (Either Problem Bool)
confirmedDelivery db c@(Claim p op _ _ _) observed planned =
  runWrite db "Check previously confirmed project targets" $ do
    lockScheduledClaim c
    (path,number,store) <- case (O.progress observed,O.selection observed,O.progress planned) of
      (E.DeploymentStarted,Just (link,num),E.DeploymentPlanned intended _ _) -> pure (link,num,intended)
      _ -> throwE Incomplete
    results <- rows "SELECT done.server_name,done.profile_name,done.expected_store_path \
      \FROM deployment.transferred_pins pin JOIN deployment.confirmed_profiles done \
      \ON (done.provider_id,done.deployment_id,done.generation_id)=(pin.provider_id,pin.operation_id,pin.generation_id) \
      \JOIN deployment.scheduled_checks q ON (q.provider_id,q.operation_id)=(pin.provider_id,pin.operation_id) \
      \WHERE pin.provider_id=? AND pin.operation_id=? AND pin.selected_path=? AND pin.generation_number=? AND pin.store_path=? \
      \AND NOT EXISTS (SELECT FROM deployment.reassessments x WHERE (x.provider_id,x.target_id)=(done.provider_id,done.target_id) \
      \AND x.resolved_event_id IS NULL)" (p,op,path,number,store)
    let confirmed = Set.fromList [(E.Target node name,output) | (node,name,output) <- results]
    pure (not (null (O.outputs planned)) && all (flip Set.member confirmed) (O.outputs planned))

-- An interruption after the final confirmation can leave the request
-- unfinished. Link its existing plan to this attempt without copying
-- credit or making a second selection.
reuseTransferred :: Database -> Claim -> O.ObservedProgress -> O.ObservedProgress -> IO (Either Problem Bool)
reuseTransferred db c@(Claim p op _ _ n) observed planned =
  runWrite db "Check the retained deployment result" $ do
    requireClaim c
    (path,number,store) <- case (O.progress observed,O.selection observed,O.progress planned) of
      (E.DeploymentStarted,Just (link,num),E.DeploymentPlanned intended _ _) -> pure (link,num,intended)
      _ -> throwE Incomplete
    results <- rows "WITH latest AS (SELECT pl.* FROM deployment.plans pl WHERE pl.provider_id=? AND pl.deployment_id=? \
      \ORDER BY pl.plan_number DESC LIMIT 1) \
      \SELECT l.id,l.provider_revision_id,t.server_name,t.profile_name,t.expected_store_path,done.target_id IS NOT NULL AND NOT EXISTS \
      \(SELECT FROM deployment.reassessments x WHERE (x.provider_id,x.target_id)=(t.provider_id,t.id) AND x.resolved_event_id IS NULL) \
      \FROM latest l JOIN deployment.transferred_pins pin ON (pin.provider_id,pin.operation_id,pin.generation_id,pin.revision_id) \
      \=(l.provider_id,l.deployment_id,l.generation_id,l.provider_revision_id) JOIN deployment.targets t ON (t.provider_id,t.plan_id)=(l.provider_id,l.id) \
      \LEFT JOIN deployment.confirmed_profiles done ON (done.provider_id,done.target_id)=(t.provider_id,t.id) \
      \WHERE pin.selected_path=? AND pin.generation_number=? AND pin.store_path=?" (p,op,path,number,store)
    let verified = [(E.Target node name,output) | (_,_,node,name,output,True) <- results]
    case results of
      (prior,revision,_,_,_,_):_ | length verified == length results && Set.fromList verified == Set.fromList (O.outputs planned) -> do
        change "INSERT INTO deployment.attempt_plans(provider_id,operation_id,attempt_number,plan_id) VALUES (?,?,?,?)" (p,op,n,prior :: Plan)
        forM_ verified $ \(t,output) -> recordFor c revision Nothing (const False)
          (E.ProfileInspected t (Just (Data.Text.unpack output))) [] Nothing
        append c "Verified the retained generation on all requested targets. The original attempt confirmed the deployment."
        pure True
      _ -> pure False

-- Planning records the intended push. Only an observation of the reviewed
-- commit on the provider branch can confirm that publication.
confirmPublication :: Database -> Work -> Text -> IO (Either Problem ())
confirmPublication db (Work c@(Claim p op _ _ n) _ rev expected _ _) observed =
  runWrite db "Confirm publication" $ do
    requireClaim c
    unless (observed == expected) (throwE Conflict)
    (pub,confirmed) <- one "SELECT b.id,b.confirmed_at IS NOT NULL FROM deployment.publications b \
      \JOIN deployment.attempt_plans a USING(provider_id,operation_id,plan_id) JOIN deployment.plans pl \
      \ON (pl.provider_id,pl.id,pl.generation_id)=(b.provider_id,b.plan_id,b.generation_id) \
      \WHERE b.provider_id=? AND b.operation_id=? AND a.attempt_number=? AND b.proposed_revision_id=? \
      \AND b.proposed_revision_id=pl.provider_revision_id FOR UPDATE OF b" (p,op,n,rev)
    unless confirmed $ do
      change "UPDATE deployment.publications SET confirmed_revision_id=proposed_revision_id,confirmed_at=clock_timestamp() \
        \WHERE provider_id=? AND id=? AND confirmed_at IS NULL" (p,pub :: Publication)
      _ <- event p op (Just n) "confirmed"
      pure ()

-- A retry of an unchanged plan can use its earlier evidence. The new
-- attempt acquires no credit for targets confirmed by the original one.
resumePlan :: Database -> Work -> IO (Either Problem [E.Target])
resumePlan db (Work c@(Claim p op _ _ n) _ rev _ task pin) =
  runWrite db "Resume deployment plan" $ do
    requireClaim c
    scope <- case task of
      V.Deploy _ value -> pure value
      _ -> throwE Denied
    (previous,path,revision) <- one "SELECT pl.id,g.store_path,pl.provider_revision_id FROM deployment.plans pl \
      \JOIN deployment.generations g ON (g.provider_id,g.id)=(pl.provider_id,pl.generation_id) \
      \JOIN deployment.attempt_plans ap ON (ap.provider_id,ap.plan_id)=(pl.provider_id,pl.id) \
      \WHERE pl.provider_id=? AND pl.deployment_id=? AND ap.attempt_number<? ORDER BY pl.plan_number DESC LIMIT 1 FOR SHARE OF pl" (p,op,n)
    unless (Just path == pin && revision == rev) (throwE Conflict)
    targets <- rows "SELECT t.server_name,t.profile_name,c.id IS NULL FROM deployment.targets t \
      \LEFT JOIN deployment.confirmations c ON (t.provider_id,t.id)=(c.provider_id,c.target_id) \
      \WHERE t.provider_id=? AND t.plan_id=? ORDER BY t.position" (p,previous :: Plan)
    unless (all (\(node,profile,_) -> allowed scope (E.Target node profile)) targets) (throwE Denied)
    change "INSERT INTO deployment.attempt_plans(provider_id,operation_id,attempt_number,plan_id) VALUES (?,?,?,?)" (p,op,n,previous)
    _ <- event p op (Just n) "started"
    pure [E.Target node profile | (node,profile,True) <- targets]

history :: Database -> IO (Either Problem E.History)
history db = foldProgress db E.advance E.emptyHistory

foldProgress :: Database -> (a -> E.ProgressEvent -> a) -> a -> IO (Either Problem a)
foldProgress db advance initial = readSnapshot db "Read progress" $ do
  Only p <- one "SELECT provider_id FROM repository.configuration" ()
  readProgress p advance initial

-- The checkout worker inspects the installed paths before asking to reuse
-- work. Keep the original confirmation and its attempt as the only source
-- of credit. Refuse the entire set if even one path or policy differs.
shareTargets :: Database -> Work -> [E.Target] -> IO (Either Problem ())
shareTargets db work requested = runWrite db "Share confirmations" (share work requested)

-- Both planning and crediting a result read these facts. Run the query
-- again under the claim lock before saving any fulfilments.
candidates :: Query
candidates = "WITH candidates AS (SELECT t.*,o.accepted_number \
  \FROM deployment.confirmed_profiles t JOIN deployment.operations o ON o.provider_id=t.provider_id \
  \JOIN deployment.deployments d ON (d.provider_id,d.operation_id)=(o.provider_id,o.id) \
  \JOIN deployment.deployments original ON (original.provider_id,original.operation_id)=(t.provider_id,t.deployment_id) \
  \JOIN deployment.targets prior ON (prior.provider_id,prior.id)=(t.provider_id,t.target_id) \
  \JOIN deployment.plans pl ON (pl.provider_id,pl.id)=(t.provider_id,prior.plan_id) \
  \WHERE o.provider_id=? AND o.id=? AND pl.provider_revision_id=? \
  \AND (d.scope='profile' OR t.profile_name='system' OR EXISTS (SELECT FROM deployment.requirements r \
  \WHERE r.provider_id=t.provider_id AND r.target_id=t.target_id AND r.requirement_type='dns')) \
  \AND (original.build_policy,original.verification_policy,original.migration_failure_policy)=(d.build_policy,d.verification_policy,d.migration_failure_policy) \
  \AND NOT EXISTS (SELECT FROM deployment.reassessments x WHERE x.provider_id=t.provider_id AND x.target_id=t.target_id AND x.resolved_event_id IS NULL)) "

canReuse :: Operation -> Operation -> Int64 -> Int64 -> Bool
canReuse op origin number accepted = Decision.canShare (Decision.Attempt (origin == op) (number > accepted))

share :: Work -> [E.Target] -> Tx ()
share (Work c@(Claim p op _ _ n) _ rev _ _ _) requested = do
  requireClaim c
  let wanted = Set.fromList requested
  when (Set.null wanted || Set.size wanted /= length requested) (throwE Incomplete)
  facts <- rows (candidates <> ", inspected AS (SELECT DISTINCT ON (so.server_name,po.profile_name) so.server_name,po.profile_name,po.installed_path \
    \FROM deployment.inspections i JOIN deployment.events e ON (e.provider_id,e.id)=(i.provider_id,i.event_id) \
    \JOIN deployment.server_observations so ON (so.provider_id,so.id)=(i.provider_id,i.observation_id) \
    \JOIN deployment.profile_observations po ON (po.provider_id,po.observation_id)=(so.provider_id,so.id) \
    \WHERE e.provider_id=? AND e.operation_id=? AND e.attempt_number=? ORDER BY so.server_name,po.profile_name,e.sequence_number DESC) \
    \SELECT t.server_name,t.profile_name,r.id,done.confirmation_id,done.deployment_id,done.change_number,done.accepted_number,\
    \prior.id IS NOT NULL AND obs.installed_path IS NOT DISTINCT FROM t.expected_store_path AND obs.installed_path IS NOT NULL \
    \FROM deployment.attempt_plans a JOIN deployment.plans pl ON (pl.provider_id,pl.id)=(a.provider_id,a.plan_id) \
    \JOIN deployment.targets t ON (t.provider_id,t.plan_id)=(pl.provider_id,pl.id) \
    \JOIN deployment.requirements r ON (r.provider_id,r.target_id)=(t.provider_id,t.id) \
    \JOIN candidates done ON (done.provider_id,done.server_name,done.profile_name,done.generation_id,done.action,done.expected_store_path) \
    \=(t.provider_id,t.server_name,t.profile_name,pl.generation_id,t.action,t.expected_store_path) \
    \JOIN inspected obs ON (obs.server_name,obs.profile_name)=(t.server_name,t.profile_name) \
    \LEFT JOIN deployment.requirements prior ON (prior.provider_id,prior.target_id,prior.requirement_type,prior.subject) \
    \=(t.provider_id,done.target_id,r.requirement_type,r.subject) \
    \WHERE a.provider_id=? AND a.operation_id=? AND a.attempt_number=? AND NOT EXISTS \
    \(SELECT FROM deployment.target_events te WHERE te.provider_id=t.provider_id AND te.target_id=t.id)") (p,op,rev,p,op,n,p,op,n)
  let matches = [(E.Target node profile,r,f,ok && canReuse op origin number accepted) |
                   (node,profile,r,f,origin,number,accepted,ok) <- facts,Set.member (E.Target node profile) wanted]
  unless (Set.fromList [t | (t,_,_,True) <- matches] == wanted && all (\(_,_,_,ok) -> ok) matches) (throwE Incomplete)
  let pairs = [(r :: Requirement,f :: Confirmation) | (_,r,f,_) <- matches]
  stored <- rows "INSERT INTO deployment.fulfilments(provider_id,requirement_id,confirmation_id) \
    \SELECT ?,r,f FROM unnest(?::uuid[],?::uuid[]) i(r,f) RETURNING requirement_id,confirmation_id"
    (p,PGArray (map fst pairs),PGArray (map snd pairs))
  unless (Set.fromList stored == Set.fromList pairs) (throwE UnexpectedRows)
  advanceCounter p

readHistory :: Database -> IO (Either Problem (E.History,Maybe E.History))
readHistory db = readSnapshot db "Read deployment history" $ do
  (p,local) <- one "SELECT provider_id,EXISTS(SELECT FROM local.provider_worker WHERE local_since IS NOT NULL) FROM repository.configuration" ()
  let apply (allEvents,current) (Recorded _ _ _ _ recent) progress =
        let older = E.advance allEvents progress
            newer = if recent then E.advance current progress else current
        in older `seq` newer `seq` (older,newer)
  (allEvents,current) <- foldRecorded p 0 apply (E.emptyHistory,E.emptyHistory)
  pure (allEvents,if local then Just current else Nothing)

-- Only the observed publication can supply the selected plan. A published
-- project can have advanced the provider beyond the revision first fetched.
recordDelivery :: Database -> Claim -> Decision.Targets -> Text -> O.ObservedProgress -> IO (Either Problem ())
recordDelivery db c@(Claim p op _ attempt n) scope hash observed = runWrite db "Record automatic deployment progress" $ do
  lockScheduledClaim c
  (repository,pin,project,published,name,profile,node,PGArray servers,requested) <- one
    "SELECT r.repository_id,g.store_path,q.queue_number IS NOT NULL,pub.deploy_commit IS NOT NULL,pub.scope,pub.profile_name,pub.expected_server, \
    \ARRAY(SELECT server_name::text FROM deployment.publication_servers s WHERE (s.provider_id,s.event_id)=(pub.provider_id,pub.event_id) ORDER BY position),pub.requested_generation \
    \FROM deployment.attempt_inputs i JOIN repository.revisions r ON r.id=i.revision_id \
    \JOIN deployment.scheduled_checks q ON (q.provider_id,q.operation_id)=(i.provider_id,?) \
    \LEFT JOIN deployment.pinned_generations pin ON (pin.provider_id,pin.deployment_id)=(q.provider_id,q.operation_id) \
    \LEFT JOIN deployment.generations g ON (g.provider_id,g.id)=(pin.provider_id,pin.generation_id) \
    \LEFT JOIN deployment.provider_publication pub ON (pub.provider_id,pub.event_id,pub.generation)=(q.provider_id,q.queue_number,q.delivery_number) \
    \WHERE i.provider_id=? AND i.attempt_id=? AND (r.commit_hash=? OR pub.deploy_commit=?)"
    (op,p,attempt,hash,hash)
  authorised <- case name of
    Just label | project && published -> publicationScope label profile node servers
    Nothing | not project -> pure Decision.WholeFleet
    _ -> throwE Denied
  case (requested,O.progress observed) of
    (Just path,E.DeploymentPlanned store _ _) | path /= store -> throwE Denied
    _ -> pure ()
  rev <- resolveRevision repository hash
  let permits t limit = case limit of
        Decision.PublishOnly -> False
        Decision.WholeFleet -> True
        Decision.Servers nodes -> elem t.serverName nodes
        Decision.OneProfile app server -> t == E.Target server app
      permitted t = permits t authorised && permits t scope
  recordFor c rev pin permitted (O.progress observed) (O.outputs observed) (O.selection observed)
  case O.progress observed of
    E.DeploymentPlanned{} -> do
      confirmPlan c rev
      void (event p op (Just n) "confirmed")
    _ -> pure ()

-- A partial plan leaves covered servers out of the deployment. Exclude
-- incompatible confirmations here as well as rechecking them in share.
-- Deploying an application alone does not check the server's DNS.
reusable :: Database -> Work -> IO (Either Problem [E.Target])
reusable db (Work (Claim p op _ _ _) _ rev _ _ _) = readSnapshot db "Check overlapping deployments" $ do
  targets <- rows (candidates <> "SELECT server_name,profile_name,deployment_id,change_number,accepted_number FROM candidates") (p,op,rev)
  pure [E.Target node name | (node,name,origin,number,accepted) <- targets,canReuse op origin number accepted]

-- The caller checked every installed output against this exact store.
-- A concurrent change must invalidate the entire decision.
sharePlan :: Database -> Work -> O.ObservedProgress -> O.ObservedProgress -> Text -> IO (Either Problem ())
sharePlan db work@(Work c@(Claim p op _ _ n) _ rev _ _ _) planned selected body = runWrite db "Reuse a confirmed deployment" $ do
  targets <- case O.progress planned of
    E.DeploymentPlanned store base ts -> do
      requireClaim c
      case work of
        Work _ _ _ _ (V.Deploy _ scope) pin -> plan c rev pin (allowed scope) store base ts (O.outputs planned)
        _ -> throwE Denied
      pure ts
    _ -> throwE Incomplete
  confirmPlan c rev
  unless (O.progress selected == E.DeploymentStarted) (throwE Incomplete)
  case O.selection selected of
    Just (path,number) -> change "INSERT INTO deployment.selections(provider_id,publication_id,generation_number) \
      \SELECT b.provider_id,b.id,? FROM deployment.publications b JOIN deployment.attempt_plans a USING(provider_id,operation_id,plan_id) \
      \JOIN deployment.generations g ON (g.provider_id,g.id)=(b.provider_id,b.generation_id) \
      \WHERE a.provider_id=? AND a.operation_id=? AND a.attempt_number=? AND g.store_path=?" (number,p,op,n,path)
    _ -> throwE Incomplete
  forM_ (O.outputs planned) $ \(t,path) -> record work (E.ProfileInspected t (Just (showPath path))) [] Nothing
  share work targets
  append c body
  where showPath = Data.Text.unpack

confirmPlan :: Claim -> Revision -> Tx ()
confirmPlan (Claim p op _ _ n) rev =
  change "UPDATE deployment.publications b SET confirmed_revision_id=b.proposed_revision_id,confirmed_at=clock_timestamp() \
    \FROM deployment.attempt_plans a WHERE (b.provider_id,b.operation_id,b.plan_id)=(a.provider_id,a.operation_id,a.plan_id) \
    \AND a.provider_id=? AND a.operation_id=? AND a.attempt_number=? AND b.proposed_revision_id=?" (p,op,n,rev)
