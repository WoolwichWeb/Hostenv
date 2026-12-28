module Hostenv.Provider.DB.Publication
  ( Pending(..), pending, attemptedFleet, proposalFor, queueRegistration, saveProposal
  , discardProposal, commitProposal, cancelled, completedMove, cancelledNodes
  , preserveBaseline, checkpoint, pushed, ownChanges, confirmedDeployment
  , startedGeneration, acceptedReview, rejectedProjects, recordUpdates ) where

import Control.Monad (forM_, unless, void, when)
import Control.Monad.Trans.Except (throwE)
import Data.Int (Int64)
import Data.List.NonEmpty qualified as NE
import Data.Maybe (listToMaybe)
import Data.Text (Text)
import Database.PostgreSQL.Simple (Only(..),execute,(:.)(..))
import Database.PostgreSQL.Simple.Types (PGArray(..))
import Hostenv.Provider.DB.Internal.Connection
import Hostenv.Provider.DB.Internal.Delivery (retryNow,scheduleService,lockScheduledClaim,publicationScope)
import Hostenv.Provider.DB.Internal.Inputs (providerLock,resolveRevision)
import Hostenv.Provider.DB.Internal.Preparations (matches)
import Hostenv.Provider.DB.Internal.Service
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types
import Hostenv.Provider.Decision qualified as D
import Hostenv.Provider.Generation qualified as G

data Pending = Pending
  { key :: Int64, number :: Int64, url :: Text, branch :: Text, base :: Text
  , proposal :: Text, published :: Maybe Text, requested :: Maybe FilePath, input :: Text
  , targets :: D.Targets, newer :: Bool, held :: Bool }

pending :: Database -> IO (Either Problem (Maybe Pending))
pending db = readSnapshot db "Read project publication" $ do
  result <- rows "SELECT p.event_id,p.generation,p.provider_url,p.provider_branch,p.base_commit,p.proposed_commit,p.deploy_commit,p.requested_generation, \
    \k.flake_input,p.generation>0 AND e.generation>p.generation,p.scope,p.profile_name,p.expected_server,\
    \ARRAY(SELECT server_name::text FROM deployment.publication_servers s WHERE (s.provider_id,s.event_id)=(p.provider_id,p.event_id) ORDER BY position),\
    \EXISTS(SELECT FROM deployment.scheduled_checks q JOIN deployment.holds h USING(provider_id,operation_id) \
    \WHERE (q.provider_id,q.queue_number,q.delivery_number)=(p.provider_id,p.event_id,p.generation) AND h.released_at IS NULL) \
    \FROM deployment.provider_publication p JOIN repository.configuration USING(provider_id) \
    \JOIN deployment.webhook_events e ON (e.provider_id,e.id)=(p.provider_id,p.event_id) \
    \JOIN public.projects k ON (k.provider_id,k.id)=(e.provider_id,e.project_id)" ()
  case result of
    [] -> pure Nothing
    [(key,n,url,branch,base,proposal,published,requested) :. (input,newer,scope,profile,node,PGArray servers,held)] -> do
      targets <- publicationScope scope profile node servers
      unless ((n==0) == (targets==D.PublishOnly)) (throwE Incomplete)
      pure (Just (Pending key n url branch base proposal published requested input targets newer held))
    _ -> throwE Conflict

attemptedFleet :: Database -> IO (Either Problem [Text])
attemptedFleet db = readSnapshot db "Read outstanding fleet deployments" $
  map fromOnly <$> rows "SELECT attempted_commit FROM deployment.provider_branch_deployment JOIN repository.configuration USING(provider_id) WHERE attempted_commit IS NOT NULL" ()

proposalFor :: Database -> Int64 -> IO (Either Problem (Maybe Text))
proposalFor db key = readSnapshot db "Find the publication reference" $
  fromOnly <$> one "SELECT (SELECT proposed_commit FROM deployment.provider_publication JOIN repository.configuration USING(provider_id) WHERE event_id=?)" (Only key)

queueRegistration :: Database -> Int -> Text -> Text -> D.Targets -> IO (Either Problem ())
queueRegistration db project base proposal targets = runWrite db "Queue project registration" $ do
  p <- providerLock
  Only key <- one "INSERT INTO deployment.webhook_events AS q(provider_id,project_id,generation) VALUES (?,?,0) \
    \ON CONFLICT (provider_id,project_id) DO UPDATE SET available_at=least(q.available_at,now()) RETURNING id" (p,project)
  prior <- rows "DELETE FROM deployment.provider_publication WHERE provider_id=? AND event_id=? AND generation=0 AND deploy_commit IS NULL RETURNING event_id" (p,key)
  case prior of
    [] -> do
      op <- allocate p "check" 1
      scheduleService p op (Just key) (DeliveryNumber 0)
    [Only previous] | previous == key -> retryNow p (Just key)
    _ -> throwE UnexpectedRows
  save p key (DeliveryNumber 0) base proposal targets

save :: Provider -> QueueId -> DeliveryNumber -> Text -> Text -> D.Targets -> Tx ()
save p key number base proposal targets = do
  unless ((number == DeliveryNumber 0) == (targets == D.PublishOnly) && D.checkedTargets targets == Right targets) (throwE Incomplete)
  let (scope,profile,node,servers) = case targets of
        D.PublishOnly -> ("PublishOnly",Nothing,Nothing,[])
        D.WholeFleet -> ("WholeFleet",Nothing,Nothing,[])
        D.Servers nodes -> ("Servers",Nothing,Nothing,NE.toList nodes)
        D.OneProfile name server -> ("OneProfile",Just name,Just server,[])
  change "INSERT INTO deployment.provider_publication(provider_id,singleton,event_id,generation,provider_url,provider_branch,base_commit,proposed_commit,scope,profile_name,expected_server) \
    \SELECT provider_id,true,?,?,provider_url,provider_branch,?,?,?,?,? FROM repository.configuration WHERE provider_id=?"
    (key,number,base,proposal,scope :: Text,profile,node,p)
  forM_ (zip [1::Int ..] servers) $ \(i,server) -> change
    "INSERT INTO deployment.publication_servers(provider_id,event_id,position,server_name) VALUES (?,?,?,?)" (p,key,i,server)

projectClaim :: Claim -> Tx (Provider,QueueId,DeliveryNumber)
projectClaim c@(Claim p op _ _ _) = do
  lockScheduledClaim c
  (key,n) <- one "SELECT queue_number,delivery_number FROM deployment.scheduled_checks WHERE provider_id=? AND operation_id=?" (p,op)
  pure (p,key,n)

saveProposal :: Database -> Claim -> Text -> Text -> D.Targets -> IO (Either Problem ())
saveProposal db c base proposal targets = runWrite db "Save project proposal" $ do
  (p,key,n) <- projectClaim c
  save p key n base proposal targets

discardProposal :: Database -> Claim -> IO (Either Problem ())
discardProposal db c = runWrite db "Discard unpublished project proposal" $ do
  (p,key,n) <- projectClaim c
  change "DELETE FROM deployment.provider_publication WHERE provider_id=? AND event_id=? AND generation=? AND deploy_commit IS NULL" (p,key,n)

commitProposal :: Database -> Claim -> Text -> Text -> Text -> Text -> IO (Either Problem ())
commitProposal db c path ref base commit = runWrite db "Confirm project publication" $ do
  (p,key,n) <- projectClaim c
  change "UPDATE deployment.provider_publication SET deploy_commit=? WHERE provider_id=? AND event_id=? AND generation=? AND proposed_commit=? AND base_commit=?" (commit,p,key,n,commit,base)
  recordProviderPushTx path ref base commit

cancelled :: Database -> Int64 -> Text -> IO (Either Problem Bool)
cancelled db key destination = readSnapshot db "Check the cancelled move" $
  fromOnly <$> one "SELECT EXISTS(SELECT FROM deployment.webhook_events JOIN repository.configuration USING(provider_id) WHERE id=? AND cancelled_destination=?)" (key,destination)

completedMove :: Database -> IO (Either Problem [(Text,Text,Text,Text)])
completedMove db = readSnapshot db "Read the completed move" $
  rows "SELECT m.handoff_id,d.reviewed_commit,s.server_name,t.server_name FROM handoff.moves m JOIN repository.configuration USING(provider_id) \
    \JOIN local.provider_handoff_destination d USING(handoff_id) JOIN handoff.installations s ON (s.provider_id,s.id)=(m.provider_id,m.source_installation_id) \
    \JOIN handoff.installations t ON (t.provider_id,t.id)=(m.provider_id,m.destination_installation_id) WHERE d.owned AND d.retired" ()

cancelledNodes :: Database -> IO (Either Problem [Text])
cancelledNodes db = readSnapshot db "Read cancelled destinations" $
  map fromOnly <$> rows "SELECT node FROM handoff.provider_cancelled_destination JOIN repository.configuration USING(provider_id)" ()

preserveBaseline :: Database -> Claim -> Text -> IO (Either Problem ())
preserveBaseline db c@(Claim p _ _ _ _) hash = runWrite db "Record the starting revision" $ do
  lockScheduledClaim c
  void $ onConnection $ \conn -> execute conn "UPDATE deployment.provider_branch_deployment SET seen_commit=? WHERE provider_id=? AND seen_commit=''" (hash,p)

checkpoint :: Database -> IO (Either Problem (Maybe Text))
checkpoint db = readSnapshot db "Read the last checked revision" $
  fmap (fmap fromOnly . listToMaybe) (rows "SELECT seen_commit FROM deployment.provider_branch_deployment JOIN repository.configuration USING(provider_id) WHERE seen_commit<>''" ())

pushed :: Database -> Claim -> IO (Either Problem [Text])
pushed db (Claim p op _ _ _) = readSnapshot db "Read revisions in the provider delivery" $
  map fromOnly <$> rows "SELECT DISTINCT r.commit_hash FROM deployment.delivery_operations w JOIN repository.pushes push USING(provider_id,delivery_id) \
    \JOIN repository.revisions r ON r.id=push.after_revision_id WHERE w.provider_id=? AND w.operation_id=?" (p,op)

ownChanges :: Database -> Text -> Text -> IO (Either Problem [(Text,Text)])
ownChanges db path ref = readSnapshot db "Read provider publications" $ do
  project <- pushKey path
  rows "SELECT before_commit,after_commit FROM deployment.provider_published_push d JOIN repository.configuration c USING(provider_id) \
    \WHERE repository_host=c.git_host AND repository_id=? AND ref=? UNION SELECT base_commit,proposed_commit FROM deployment.provider_publication \
    \JOIN repository.configuration USING(provider_id) UNION SELECT old.commit_hash,new.commit_hash FROM deployment.client_requests r \
    \JOIN repository.configuration USING(provider_id) JOIN deployment.update_proposals u USING(provider_id,operation_id) \
    \JOIN repository.revisions old ON old.id=r.submitted_revision_id JOIN repository.revisions new ON new.id=u.revision_id" (snd <$> project,ref)

-- A committed confirmation survives a failed attempt to retire the
-- delivery. A separate operator deployment counts only after acceptance.
confirmedDeployment :: Database -> Claim -> Text -> IO (Either Problem Bool)
confirmedDeployment db (Claim p op _ _ _) hash = readSnapshot db "Check confirmations for the delivery" $
  fromOnly <$> one "SELECT EXISTS (SELECT FROM deployment.confirmed_profiles c JOIN deployment.targets t \
    \ON (t.provider_id,t.id)=(c.provider_id,c.target_id) JOIN deployment.plans pl ON (pl.provider_id,pl.id)=(t.provider_id,t.plan_id) \
    \JOIN repository.revisions r ON r.id=pl.provider_revision_id JOIN deployment.operations o ON o.provider_id=c.provider_id \
    \LEFT JOIN deployment.client_requests cr ON (cr.provider_id,cr.operation_id)=(c.provider_id,c.deployment_id) \
    \WHERE c.provider_id=? AND o.id=? AND r.commit_hash=? AND (c.deployment_id=o.id OR \
    \(cr.operation_id IS NOT NULL AND c.change_number>o.accepted_number)))" (p,op,hash)

startedGeneration :: Database -> Claim -> IO (Either Problem (Maybe FilePath))
startedGeneration db (Claim p op _ _ _) = readSnapshot db "Read the selected generation" $
  fmap (fmap fromOnly . listToMaybe) $ rows "SELECT g.store_path FROM deployment.publications b JOIN deployment.selections s \
    \ON (s.provider_id,s.publication_id)=(b.provider_id,b.id) JOIN deployment.generations g ON (g.provider_id,g.id)=(b.provider_id,b.generation_id) \
    \WHERE b.provider_id=? AND b.operation_id=? ORDER BY s.selected_at DESC LIMIT 1" (p,op)

acceptedReview :: Database -> Claim -> Maybe G.Preparation -> IO (Either Problem Bool)
acceptedReview db (Claim p op _ _ _) saved = readSnapshot db "Compare the accepted review" $ do
  reviews <- rows "SELECT id FROM deployment.preparations WHERE provider_id=? AND accepting_operation_id=?" (p,op)
  case reviews of
    [] -> pure True
    [Only review] -> maybe (pure False) (matches p review) saved
    _ -> throwE Conflict

rejectedProjects :: Database -> Claim -> IO (Either Problem [Text])
rejectedProjects db (Claim p op _ _ _) = readSnapshot db "Find rejected projects" $
  map fromOnly <$> rows "SELECT DISTINCT p.flake_input FROM deployment.project_update_results u JOIN repository.projects p \
    \ON (p.provider_id,p.id)=(u.provider_id,u.project_id) WHERE u.provider_id=? AND u.operation_id=? AND u.outcome='failed'" (p,op)

recordUpdates :: Database -> Claim -> Text -> Text -> Text -> Text -> [(Text,Text)] -> [(Text,Text)] -> [Text] -> IO (Either Problem ())
recordUpdates db c@(Claim p op _ _ n) path ref base commit old new failed = runWrite db "Record project updates" $ do
  lockScheduledClaim c
  projects <- rows "SELECT k.id,k.flake_input,s.repository_id FROM deployment.project_updates u \
    \JOIN repository.projects k ON (k.provider_id,k.id)=(u.provider_id,u.project_id) JOIN repository.consumers c ON (c.provider_id,c.project_id)=(k.provider_id,k.id) \
    \LEFT JOIN repository.sources s ON (s.provider_id,s.consumer_id)=(c.provider_id,c.id) AND s.valid_until IS NULL \
    \WHERE u.provider_id=? AND u.operation_id=?" (p,op)
  forM_ projects $ \(project,input,repo) -> do
    let revision pins = traverse (uncurry resolveRevision) ((,) <$> repo <*> lookup input pins)
        rejected = input `elem` failed
    previous <- revision old
    proposed <- if rejected then pure Nothing else revision new
    let result | rejected = "failed"
               | previous == proposed = "unchanged"
               | otherwise = "succeeded"
    change "INSERT INTO deployment.project_update_results(provider_id,operation_id,attempt_number,project_id,previous_revision_id,proposed_revision_id,outcome,explanation) \
      \VALUES (?,?,?,?,?,?,?,?)" (p,op,n,project :: Project,previous,proposed,result :: Text,
        if rejected then Just ("Evaluation failed for " <> input <> ". Review its changes and retry the update.") else Nothing)
  when (commit /= base) $ do
    Only repo <- one "SELECT r.repository_id FROM deployment.client_requests c JOIN repository.revisions r ON r.id=c.submitted_revision_id \
      \WHERE c.provider_id=? AND c.operation_id=? AND r.commit_hash=?" (p,op,base)
    proposal <- resolveRevision repo commit
    void $ onConnection $ \conn -> execute conn "INSERT INTO deployment.update_proposals(provider_id,operation_id,revision_id) VALUES (?,?,?) ON CONFLICT DO NOTHING" (p,op,proposal)
    Only saved <- one "SELECT revision_id FROM deployment.update_proposals WHERE provider_id=? AND operation_id=?" (p,op)
    unless (saved == proposal) (throwE Conflict)
    recordProviderPushTx path ref base commit
  void (event p op (Just n) "publication")
