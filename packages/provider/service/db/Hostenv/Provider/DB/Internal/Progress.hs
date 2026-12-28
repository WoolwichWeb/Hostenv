module Hostenv.Provider.DB.Internal.Progress where

import Control.Monad (unless, void, when)
import Control.Monad.Trans.Except (throwE)
import Data.Int (Int64)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Database.PostgreSQL.Simple (Only(..), execute)
import Database.PostgreSQL.Simple.Types (PGArray(..))
import Hostenv.Provider.DB.Internal.Claims
import Hostenv.Provider.DB.Internal.Inputs (resolveRevision)
import Hostenv.Provider.DB.Internal.Preparations
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types
import Hostenv.Provider.Progress qualified as E
import Hostenv.Provider.Protocol.V1 qualified as V
import System.FilePath (isAbsolute, splitDirectories)

allowed :: V.Target -> E.Target -> Bool
allowed V.Fleet _ = True
allowed (V.Server server) t = server == t.serverName
allowed (V.Environment profile server) t =
  profile == t.profileName && maybe True (== t.serverName) server

plan :: Claim -> Revision -> Maybe Text -> (E.Target -> Bool) -> FilePath -> Maybe Text -> [E.Target] -> [(E.Target,Text)] -> Tx ()
plan (Claim p op _ _ n) rev pin permitted store base targets outputs = do
  let path = T.pack store
      valid value = isAbsolute value && all (`notElem` ["..","."]) (splitDirectories value)
  unless (valid store && targets == map fst outputs &&
          length targets == Set.size (Set.fromList targets) && all (valid . T.unpack . snd) outputs) (throwE Incomplete)
  unless (all permitted targets) (throwE Denied)
  Only repo <- one "SELECT repository_id FROM repository.revisions WHERE id=?" (Only rev)
  baseRev <- traverse (resolveRevision repo) base
  gen <- generation p path
  case pin of
    Nothing -> change "INSERT INTO deployment.pinned_generations(provider_id,deployment_id,generation_id) VALUES (?,?,?)" (p,op,gen)
    Just original | original /= path -> do
      -- Only an automatic retry can use a compatible generation. Preserve the old plan and every exact or transferred pin.
      replaced <- rows "UPDATE deployment.pinned_generations b SET generation_id=? FROM deployment.deployments d \
        \JOIN deployment.scheduled_checks q USING(provider_id,operation_id) \
        \WHERE (b.provider_id,b.deployment_id)=(d.provider_id,d.operation_id) AND d.provider_id=? AND d.operation_id=? \
        \AND d.generation_policy='compatible' AND EXISTS(SELECT FROM deployment.delivery_operations l \
        \WHERE (l.provider_id,l.operation_id)=(d.provider_id,d.operation_id)) AND EXISTS(SELECT FROM deployment.plans old \
        \WHERE (old.provider_id,old.deployment_id,old.generation_id)=(b.provider_id,b.deployment_id,b.generation_id) \
        \) AND NOT EXISTS(SELECT FROM handoff.moves m \
        \WHERE (m.provider_id,m.deployment_id)=(b.provider_id,b.deployment_id)) AND NOT EXISTS(SELECT FROM deployment.provider_publication pub \
        \WHERE (pub.provider_id,pub.event_id)=(q.provider_id,q.queue_number) AND pub.requested_generation IS NOT NULL) RETURNING b.generation_id"
        (gen,p,op)
      unless (replaced == [Only gen]) (throwE Incomplete)
    _ -> pure ()
  Only planId <- one "INSERT INTO deployment.plans(provider_id,deployment_id,generation_id,provider_revision_id,base_revision_id,\
    \plan_number,supersedes_plan_id,reason) SELECT ?,?,?,?,?,coalesce(last_plan.plan_number,0)+1,last_plan.id,'Reviewed deployment inputs' \
    \FROM (VALUES (1)) seed LEFT JOIN LATERAL (SELECT id,plan_number FROM deployment.plans WHERE provider_id=? AND deployment_id=? \
    \ORDER BY plan_number DESC LIMIT 1) last_plan ON true RETURNING id" (p,op,gen,rev,baseRev,p,op)
  change "INSERT INTO deployment.attempt_plans(provider_id,operation_id,attempt_number,plan_id) VALUES (?,?,?,?)"
    (p,op,n,planId :: Plan)
  let systems = Set.fromList [node | E.Target node "system" <- targets]
      dns t = t.profileName /= "system" && Set.member t.serverName systems
  -- Derive requirements from the returned keys. INSERT RETURNING does not
  -- guarantee the same order as the supplied target list.
  saved <- rows "WITH input AS (SELECT * FROM unnest(?::text[],?::text[],?::text[],?::boolean[]) \
    \WITH ORDINALITY i(node,profile,path,dns,pos)), inserted AS (\
    \INSERT INTO deployment.targets(provider_id,plan_id,server_name,profile_name,action,expected_store_path,position) \
    \SELECT ?,?,node,profile,'install',path,pos FROM input RETURNING provider_id,id,position) \
    \INSERT INTO deployment.requirements(provider_id,target_id,requirement_number,requirement_type,subject) \
    \SELECT t.provider_id,t.id,r.n,r.kind,r.subject FROM inserted t JOIN input i ON t.position=i.pos \
    \CROSS JOIN LATERAL (VALUES (1,'activation',i.path),(2,'verification','profile'),(3,'dns','hostnames')) r(n,kind,subject) \
    \WHERE r.n<3 OR i.dns RETURNING target_id,requirement_number"
    (PGArray (map (.serverName) targets),PGArray (map (.profileName) targets),PGArray (map snd outputs),
     PGArray (map dns targets),p,planId)
  unless (length (saved :: [(Item,Int64)]) == 2 * length targets + length (filter dns targets)) (throwE UnexpectedRows)
  change "INSERT INTO deployment.publications(provider_id,operation_id,generation_id,base_revision_id,proposed_revision_id,plan_id) \
         \VALUES (?,?,?,?,?,?)" (p,op,gen,baseRev,rev,planId)

recordSelection :: Provider -> Operation -> Maybe Int64 -> Publication -> Int64 -> Tx ()
recordSelection p op attempt pub number = do
  created <- rows "INSERT INTO deployment.selections(provider_id,publication_id,generation_number) VALUES (?,?,?) \
    \ON CONFLICT (provider_id,publication_id) DO NOTHING RETURNING generation_number" (p,pub,number)
  unless (created == [Only number]) (throwE Conflict)
  (ev,_) <- event p op attempt "selection"
  change "INSERT INTO deployment.progress(provider_id,event_id,tag) VALUES (?,?,'DeploymentStarted')" (p,ev)
  message p ev (E.describeEvent E.DeploymentStarted)

record :: Work -> E.ProgressEvent -> [(E.Target,Text)] -> Maybe (FilePath,Int64) -> Tx ()
record (Work c _ rev _ task pin) = recordFor c rev pin (case task of
  V.Deploy _ scope -> allowed scope
  _ -> const False)

recordFor :: Claim -> Revision -> Maybe Text -> (E.Target -> Bool) -> E.ProgressEvent -> [(E.Target,Text)] -> Maybe (FilePath,Int64) -> Tx ()
recordFor c@(Claim p op _ _ n) rev pin permitted progress outputs selected = do
  requireClaim c
  let save label tag = do
        (ev,_) <- event p op (Just n) label
        change "INSERT INTO deployment.progress(provider_id,event_id,tag) VALUES (?,?,?)" (p,ev,tag :: Text)
        message p ev (E.describeEvent progress)
        pure ev
      target t kind tag action requirement = do
        items <- rows "SELECT ap.plan_id,t.id,s.id IS NOT NULL,b.generation_id,b.confirmed_revision_id FROM deployment.attempt_plans ap JOIN deployment.targets t USING(provider_id,plan_id) \
          \JOIN deployment.publications b USING(provider_id,plan_id,operation_id) LEFT JOIN deployment.selections s \
          \ON (s.provider_id,s.publication_id)=(b.provider_id,b.id) \
          \WHERE b.confirmed_at IS NOT NULL AND ap.provider_id=? AND ap.operation_id=? AND ap.attempt_number=? AND t.server_name=? AND t.profile_name=? \
          \AND NOT EXISTS(SELECT FROM deployment.confirmations f WHERE (f.provider_id,f.target_id)=(t.provider_id,t.id)) \
          \AND NOT EXISTS(SELECT FROM deployment.fulfilments f JOIN deployment.requirements r ON (r.provider_id,r.id)=(f.provider_id,f.requirement_id) \
          \WHERE (r.provider_id,r.target_id)=(t.provider_id,t.id)) FOR UPDATE OF t"
          (p,op,n,t.serverName,t.profileName)
        (planId,item,hasSelection,generationId,revision) <- case items of
          [row] -> pure row
          _ -> throwE Incomplete
        -- Plan the transfer query only when this publication has no
        -- selection of its own. Ordinary progress never needs the move.
        unless hasSelection $ do
          Only retained <- one "SELECT EXISTS (SELECT FROM deployment.transferred_pins pin JOIN deployment.events e USING(provider_id,operation_id) \
            \JOIN deployment.progress pr ON (pr.provider_id,pr.event_id)=(e.provider_id,e.id) \
            \WHERE (pin.provider_id,pin.operation_id,pin.generation_id,pin.revision_id)=(?,?,?,?) \
            \AND e.attempt_number=? AND pr.tag='DeploymentStarted')" (p,op,generationId :: Generation,revision :: Revision,n)
          unless retained (throwE Incomplete)
        ev <- save kind tag
        change "INSERT INTO deployment.target_events(provider_id,event_id,target_id,requirement_number,action,operation_id,attempt_number,plan_id) \
               \VALUES (?,?,?,?,?,?,?,?)" (p,ev,item :: Item,requirement :: Maybe Int64,action :: Text,op,n,planId :: Plan)
        pure (item,ev)
      evidence (item,ev) number =
        change "INSERT INTO deployment.requirement_evidence(provider_id,requirement_id,event_id) \
               \SELECT provider_id,id,? FROM deployment.requirements WHERE provider_id=? AND target_id=? AND requirement_number=?"
               (ev,p,item,number :: Int64)
      inspect t tag status path = do
        ev <- save "observed" tag
        Only obs <- one "INSERT INTO deployment.server_observations(provider_id,server_name,outcome) VALUES (?,?,?) RETURNING id"
          (p,t.serverName,status :: Text)
        change "INSERT INTO deployment.profile_observations(provider_id,observation_id,profile_name,outcome,installed_path) VALUES (?,?,?,?,?)"
          (p,obs :: Observation,t.profileName,if status /= "reachable" then "unknown" else if path == Nothing then "missing" else "installed" :: Text,path :: Maybe FilePath)
        change "INSERT INTO deployment.inspections(provider_id,event_id,observation_id) VALUES (?,?,?)" (p,ev,obs)
      migration :: E.Target -> Text -> Maybe Text -> [(Text,Text)] -> Tx ()
      migration t tag source pairs = do
        (item,ev) <- target t "migration" tag "succeeded" Nothing
        node <- case source of
          Just server -> pure server
          Nothing -> do
            (original,prior) <- one "SELECT m.source_server,m.event_id FROM deployment.migration_events m \
              \JOIN deployment.target_events te USING(provider_id,event_id) JOIN deployment.progress pr USING(provider_id,event_id) \
              \WHERE te.provider_id=? AND te.target_id=? AND pr.tag='RestorePrepared' ORDER BY pr.sequence DESC LIMIT 1" (p,item)
            expected <- rows "SELECT volume,snapshot FROM deployment.snapshots WHERE provider_id=? AND event_id=? ORDER BY position"
              (p,prior :: Event)
            unless (expected == pairs) (throwE Incomplete)
            pure original
        change "INSERT INTO deployment.migration_events(provider_id,event_id,source_server,destination_server) VALUES (?,?,?,?)"
          (p,ev,node :: Text,t.serverName)
        count <- onConnection $ \conn -> execute conn
          "INSERT INTO deployment.snapshots(provider_id,event_id,position,volume,snapshot) \
          \SELECT ?,?,i,v,s FROM unnest(?::text[],?::text[]) WITH ORDINALITY a(v,s,i)"
          (p,ev,PGArray (map fst pairs),PGArray (map snd pairs))
        unless (fromIntegral (length pairs) == count) (throwE UnexpectedRows)
  case progress of
    E.GenerationPrepared{} -> throwE Incomplete
    E.DeploymentPlanned store base targets -> do
      plan c rev pin permitted store base targets outputs
      void (save "publication" "DeploymentPlanned")
    E.DeploymentStarted -> case selected of
      Just (path,number) | number > 0 -> do
        pubs <- rows "SELECT b.id FROM deployment.publications b JOIN deployment.attempt_plans ap \
          \ON (b.provider_id,b.operation_id)=(ap.provider_id,ap.operation_id) JOIN deployment.plans pl \
          \ON (pl.provider_id,pl.id,pl.generation_id)=(ap.provider_id,ap.plan_id,b.generation_id) JOIN deployment.generations g \
          \ON (g.provider_id,g.id)=(b.provider_id,b.generation_id) WHERE b.provider_id=? AND b.operation_id=? \
          \AND ap.attempt_number=? AND g.store_path=? AND b.confirmed_at IS NOT NULL AND b.plan_id=pl.id AND b.confirmed_revision_id=pl.provider_revision_id \
          \ORDER BY b.started_at DESC LIMIT 1 FOR SHARE OF b" (p,op,n,path)
        case pubs of
          [Only pub] -> recordSelection p op (Just n) pub number
          _ -> throwE Incomplete
      _ -> throwE Incomplete
    E.SelectionNotMade -> void (save "selection" "SelectionNotMade")
    E.ProfileInspected t path -> inspect t "ProfileInspected" "reachable" path
    E.InspectionFailed t unreachable -> inspect t "InspectionFailed" (if unreachable then "unreachable" else "failed") Nothing
    E.ActivationStarted t -> void (target t "activation" "ActivationStarted" "intended" (Just 1))
    E.Activated t -> target t "activation" "Activated" "succeeded" (Just 1) >>= flip evidence 1
    E.ApplicationVerified t -> void (target t "verification" "ApplicationVerified" "observed" Nothing)
    E.DnsCompleted t -> target t "dns" "DnsCompleted" "succeeded" (Just 3) >>= flip evidence 3
    E.VerificationFinished t checks -> do
      let (action,result,detail) = case checks of
            E.ChecksPassed -> ("succeeded","passed",Nothing)
            E.NoChecksRequired -> ("unnecessary","unnecessary",Nothing)
            E.ChecksFailed why -> ("failed","failed",Just why)
            E.ChecksSkipped -> ("skipped","skipped",Nothing)
      pair@(_,ev) <- target t "verification" "VerificationFinished" action (Just 2)
      change "INSERT INTO deployment.verification_results(provider_id,event_id,check_name,result,explanation) VALUES (?,?,'profile',?,?)"
        (p,ev,result :: Text,detail)
      when (action `elem` ["succeeded","unnecessary"]) (evidence pair 2)
      mapM_ (saveFailure p ev . E.Failure E.Verification) detail
    E.TargetConfirmed t -> do
      (item,ev) <- target t "confirmed" "TargetConfirmed" "confirmed" Nothing
      confirm p item ev
    E.TargetFailed t problem -> do
      let req = case problem of
            E.Failure E.Dns _ -> Just 3
            E.Failure E.Verification _ -> Just 2
            E.Failure E.Activation _ -> Just 1
            _ -> Nothing
      (_,ev) <- target t "failed" "TargetFailed" "failed" req
      saveFailure p ev problem
    E.RestorePrepared t from pairs -> migration t "RestorePrepared" (Just from) pairs
    E.RestoreConfirmed t pairs -> migration t "RestoreConfirmed" Nothing pairs
    E.MigrationAccepted t from -> migration t "MigrationAccepted" (Just from) []
    E.MigrationCompleted t from -> migration t "MigrationCompleted" (Just from) []
    E.StepCompleted step -> do
      ev <- save "progress" "StepCompleted"
      change "INSERT INTO deployment.step_results(provider_id,event_id,step) VALUES (?,?,?)" (p,ev,show step)
    E.RetiredDnsRecord host destination -> do
      ev <- save "dns" "RetiredDnsRecord"
      change "INSERT INTO deployment.retired_records(provider_id,event_id,hostname,destination) VALUES (?,?,?,?)" (p,ev,host,destination)

saveFailure :: Provider -> Event -> E.Problem -> Tx ()
saveFailure p ev problem = do
  let (kind,detail,subject,published,rejected) = case problem of
        E.Failure step why -> (T.pack (show step),why,Nothing,[],[])
        E.Review why -> ("Review",why,Nothing,[],[])
        E.Unavailable why -> ("Unavailable",why,Nothing,[],[])
        E.Cancelled why -> ("Cancelled",why,Nothing,[],[])
        E.AccessRequired repo why -> ("AccessRequired",why,Just repo,[],[])
        E.ProjectsRejected ok bad -> ("ProjectsRejected",E.problemText problem,Nothing,ok,bad)
  change "INSERT INTO deployment.failures(provider_id,event_id,failure_type,explanation,subject,published_projects,rejected_projects,retryable,next_step) \
    \VALUES (?,?,?,?,?,?,?,true,'Check the failed target before retrying.')" (p,ev,kind,detail,subject,PGArray published,PGArray rejected)

requireEvidence :: Provider -> Item -> Tx ()
requireEvidence p item = do
  facts <- rows "SELECT DISTINCT ON (r.requirement_number) r.requirement_type,te.action,x.event_id IS NOT NULL,v.result,e.sequence_number \
    \FROM deployment.requirements r LEFT JOIN deployment.target_events te USING(provider_id,target_id,requirement_number) \
    \LEFT JOIN deployment.events e ON (e.provider_id,e.id)=(te.provider_id,te.event_id) \
    \LEFT JOIN deployment.verification_results v ON (v.provider_id,v.event_id)=(te.provider_id,te.event_id) \
    \LEFT JOIN deployment.requirement_evidence x ON (x.provider_id,x.requirement_id,x.event_id)=(r.provider_id,r.id,e.id) \
    \WHERE r.provider_id=? AND r.target_id=? ORDER BY r.requirement_number,e.sequence_number DESC" (p,item)
  case facts :: [(Text,Maybe Text,Bool,Maybe Text,Maybe Int64)] of
    ("activation",Just "succeeded",True,_,Just a):("verification",Just action,True,Just result,Just v):rest
      | a < v && (action,result) `elem` [("succeeded","passed"),("unnecessary","unnecessary")] &&
        (null rest || case rest of
          [("dns",Just "succeeded",True,_,Just d)] -> d > a
          _ -> False) -> pure ()
    _ -> throwE Incomplete

confirm :: Provider -> Item -> Event -> Tx ()
confirm p item ev = do
  requireEvidence p item
  change "WITH n AS (UPDATE deployment.change_counters SET last_number=last_number+1 \
    \WHERE provider_id=? RETURNING provider_id,last_number) \
    \INSERT INTO deployment.confirmations(provider_id,target_id,event_id,change_number) \
    \SELECT provider_id,?,?,last_number FROM n" (p,item,ev)
  void $ onConnection $ \c -> execute c
    "UPDATE deployment.reassessments r SET resolved_event_id=? FROM deployment.targets previous JOIN deployment.targets current \
    \USING(provider_id,server_name,profile_name) WHERE (previous.provider_id,previous.id)=(r.provider_id,r.target_id) \
    \AND current.provider_id=? AND current.id=? AND r.resolved_event_id IS NULL" (ev,p,item)
