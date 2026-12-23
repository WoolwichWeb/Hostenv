{-# LANGUAGE DerivingStrategies, GeneralizedNewtypeDeriving, OverloadedStrings #-}
{-# LANGUAGE OverloadedRecordDot, ScopedTypeVariables, TypeApplications #-}
-- Isolated pilot for a single profile at a reviewed revision. The tests below
-- can reach private operations so they can interrupt real transactions.
module Hostenv.Provider.DB (main) where

import Control.Concurrent.Async
import Control.Concurrent.MVar
import Control.Exception (Exception, bracket, catch, throwIO)
import Control.Monad (unless, void)
import Control.Monad.IO.Class
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except
import Control.Monad.Trans.Reader
import Crypto.Hash (Digest, SHA256, hash)
import Data.Aeson qualified as A
import Data.ByteArray (convert)
import Data.ByteString (ByteString)
import Data.ByteString.Lazy qualified as BL
import Data.Int (Int64)
import Data.Text (Text)
import Data.Text qualified as T
import Data.UUID.Types (UUID)
import Database.PostgreSQL.Simple
import Database.PostgreSQL.Simple.FromField (FromField)
import Database.PostgreSQL.Simple.ToField (ToField(..))
import Database.PostgreSQL.Simple.ToRow (ToRow(..))
import Database.PostgreSQL.Simple.Transaction
import Hostenv.Provider.Progress qualified as E
import Hostenv.Provider.Protocol.V1 qualified as V
import System.Environment (getArgs)
import System.Exit (die)

newtype Provider = Provider UUID deriving stock (Eq,Show) deriving newtype (FromField,ToField)
newtype Operation = Operation UUID deriving stock (Eq,Show) deriving newtype (FromField,ToField)
newtype Installation = Installation UUID deriving stock (Eq,Show) deriving newtype (FromField,ToField)
newtype Attempt = Attempt UUID deriving stock (Eq,Show) deriving newtype (FromField,ToField)
newtype Event = Event UUID deriving newtype (FromField,ToField)
newtype Revision = Revision UUID deriving newtype (FromField,ToField)
newtype RequestId = RequestId Text deriving stock (Eq,Show) deriving newtype (FromField,ToField)
newtype Person = Person UUID deriving newtype (FromField,ToField)
newtype Account = Account UUID deriving newtype (FromField,ToField)
newtype Source = Source UUID deriving newtype (FromField,ToField)
newtype Login = Login Int deriving newtype ToField
data Claim = Claim Provider Operation Installation Attempt Int64 deriving (Eq,Show)
data Work = Work Claim RequestId Revision E.Target
data Completion = Completed | AlreadyFinished deriving (Eq,Show)

data Problem = Conflict | Stale | Incomplete | Denied | UnexpectedRows
             | Broken Provider Operation Text | DatabaseError ByteString | Injected
             deriving (Eq,Show)
newtype Abort = Abort Problem deriving Show
instance Exception Abort

type Tx = ExceptT Problem (ReaderT Connection IO)

-- Only this private exception turns a typed Left into a rollback. The driver
-- handles cleanup before the outer catch. Cancellation still escapes.
run :: TransactionMode -> Tx a -> IO (Either Problem a)
run mode tx = bracket (connectPostgreSQL "") close (\c ->
    withTransactionMode mode c $ do
      result <- runReaderT (runExceptT tx) c
      either (throwIO . Abort) (pure . Right) result)
  `catch` (\(Abort reason) -> pure (Left reason))
  `catch` (\err -> pure (Left (DatabaseError (sqlState err))))

runWrite :: Tx a -> IO (Either Problem a)
runWrite = run (TransactionMode ReadCommitted ReadWrite)

readSnapshot :: Tx a -> IO (Either Problem a)
readSnapshot = run (TransactionMode RepeatableRead ReadOnly)

onConnection :: (Connection -> IO a) -> Tx a
onConnection use = lift ask >>= liftIO . use

rows :: (ToRow p, FromRow r) => Query -> p -> Tx [r]
rows q p = onConnection (\c -> query c q p)

one :: (ToRow p, FromRow r) => Query -> p -> Tx r
one q p = rows q p >>= \case
  [r] -> pure r
  _ -> throwE UnexpectedRows

change :: ToRow p => Query -> p -> Tx ()
change q p = do
  count <- onConnection (\c -> execute c q p)
  unless (count == 1) (throwE UnexpectedRows)

event :: Provider -> Operation -> Maybe Int64 -> Text -> Tx (Event,Int64)
event p op n label = do
  change "UPDATE deployment.change_counters SET last_number=last_number+1 WHERE provider_id=?" (Only p)
  one "INSERT INTO deployment.events(provider_id,operation_id,attempt_number,event_type,sequence_number) \
      \SELECT ?,?,?,?,coalesce(max(sequence_number),0)+1 FROM deployment.events \
      \WHERE provider_id=? AND operation_id=? RETURNING id,sequence_number" (p,op,n,label,p,op)

-- A fixed provider checkout and a single task variant keep the fixture small.
url, branch, revision :: Text
url = "https://git.example.test/org/provider"
branch = "main"
revision = T.replicate 40 "a"

digestFor :: Text -> Text -> ByteString
digestFor profile node = convert (hash (BL.toStrict (A.encode
  (url,branch,revision,"Deploy" :: Text,Nothing :: Maybe Text,
   "Environment" :: Text,profile,Just node))) :: Digest SHA256)

data RequestRow = RequestRow
  { provider :: Provider, operation :: Operation, request :: RequestId, person :: Person
  , input :: Revision, digest :: ByteString, account :: Account, source :: Source }

instance ToRow RequestRow where
  toRow r = [toField r.provider,toField r.operation,toField r.request,toField r.person,
             toField r.input,toField (Binary r.digest),toField r.account,toField r.source]

submit :: Login -> RequestId -> V.Task -> Tx Operation
submit login key (V.Deploy Nothing (V.Environment profile (Just node))) = do
  Only open <- one "SELECT state='open' FROM local.provider_queue_state FOR SHARE" ()
  unless open (throwE Denied)
  Only p <- one "SELECT p.id FROM repository.providers p JOIN repository.configuration c \
                \ON c.provider_id=p.id WHERE c.provider_url=? AND c.provider_branch=? \
                \FOR NO KEY UPDATE OF p" (url,branch)
  let submissionDigest = digestFor profile node
  admin <- rows "SELECT a.user_id,a.id FROM identity.accounts a JOIN identity.users u ON u.id=a.user_id \
                \JOIN identity.provider_memberships m ON m.user_id=u.id WHERE a.login_number=? \
                \AND m.provider_id=? AND m.role='admin' AND u.disabled_at IS NULL FOR SHARE OF u,m" (login,p)
  (user,accountId) <- case admin :: [(Person,Account)] of
    [ids] -> pure ids
    _ -> throwE Denied
  previous <- rows "SELECT operation_id,user_id=? AND request_digest=? FROM deployment.client_requests \
                   \WHERE provider_id=? AND public_request_id=?" (user,Binary submissionDigest,p,key)
  case previous of
    [(op,True)] -> pure op
    [] -> do
      (sourceId,rev) <- one "SELECT s.id,r.id FROM repository.configuration c JOIN repository.sources s \
                          \USING(provider_id,consumer_id) JOIN repository.revisions r USING(repository_id) \
                          \WHERE c.provider_id=? AND s.valid_until IS NULL AND r.commit_hash=?" (p,revision)
      Only op <- one "WITH n AS (INSERT INTO deployment.change_counters AS c VALUES (?,1) \
                     \ON CONFLICT (provider_id) DO UPDATE SET last_number=c.last_number+1 RETURNING last_number) \
                     \INSERT INTO deployment.operations(provider_id,kind,priority,accepted_number) \
                     \SELECT ?,'deploy',10,last_number FROM n RETURNING id" (p,p)
      change "INSERT INTO deployment.client_requests(provider_id,operation_id,public_request_id,user_id,\
             \submitted_revision_id,request_digest,account_id,source_id) VALUES (?,?,?,?,?,?,?,?)"
             RequestRow{provider=p,operation=op,request=key,person=user,input=rev,
                        digest=submissionDigest,account=accountId,source=sourceId}
      change "INSERT INTO deployment.deployments(provider_id,operation_id,generation_policy,scope,reviewed_revision_id) \
             \VALUES (?,?,'at_revision','profile',?)" (p,op,rev)
      change "INSERT INTO deployment.requested_profiles(provider_id,deployment_id,profile_name,expected_server_name) \
             \VALUES (?,?,?,?)" (p,op,profile,node)
      void (event p op Nothing "accepted")
      change "UPDATE local.provider_worker SET wake=clock_timestamp(),recheck_at=NULL WHERE singleton" ()
      pure op
    _ -> throwE Conflict
submit _ _ _ = throwE Conflict

-- Returning the work with the claim avoids a second read after commit.
decodeWork :: Provider -> Operation -> Tx (RequestId,Revision,E.Target)
decodeWork p op = do
  work <- rows "SELECT c.public_request_id,r.id,t.expected_server_name,t.profile_name,c.request_digest \
    \FROM deployment.client_requests c JOIN deployment.deployments d USING(provider_id,operation_id) \
    \JOIN repository.configuration cfg USING(provider_id) JOIN repository.sources s \
    \ON (s.provider_id,s.id,s.consumer_id)=(c.provider_id,c.source_id,cfg.consumer_id) \
    \JOIN repository.revisions r ON (r.id,r.repository_id)=(c.submitted_revision_id,s.repository_id) \
    \JOIN deployment.requested_profiles t ON (t.provider_id,t.deployment_id)=(c.provider_id,c.operation_id) \
    \WHERE c.provider_id=? AND c.operation_id=? AND d.scope='profile' AND d.generation_policy='at_revision' \
    \AND d.reviewed_revision_id=r.id AND r.commit_hash=? AND s.clone_url=? AND s.branch=? \
    \AND c.requested_generation_name IS NULL AND d.initiating_consumer_id IS NULL" (p,op,revision,url,branch)
  case work of
    [(key,rev,Just node,profile,Binary stored)]
      | stored == digestFor profile node -> pure (key,rev,E.Target node profile)
      | otherwise -> throwE (Broken p op "The profile differs from the accepted request. Compare the saved review.")
    _ -> throwE (Broken p op "Check the saved profile, provider source and revision. Repair the request and resume it.")

eligible :: Provider -> Operation -> Tx Bool
eligible p op = fromOnly <$> one "SELECT EXISTS (SELECT FROM deployment.eligible_operations \
                               \WHERE provider_id=? AND id=?)" (p,op)

claim :: Tx (Maybe Work)
claim = do
  authority <- rows "SELECT provider_id,installation_id FROM local.authority WHERE mode='active' \
                    \FOR UPDATE SKIP LOCKED" ()
  case authority of
    [(p,owner)] -> do
      ops <- rows "SELECT o.id FROM deployment.operations o JOIN deployment.eligible_operations e USING(provider_id,id) \
        \JOIN deployment.client_requests c ON (c.provider_id,c.operation_id)=(o.provider_id,o.id) \
        \WHERE o.provider_id=? ORDER BY o.priority DESC,o.eligible_at,o.accepted_at,o.id \
        \LIMIT 1 FOR NO KEY UPDATE OF o SKIP LOCKED" (Only p)
      case ops of
        [Only op] -> do
          ready <- eligible p op
          if not ready then pure Nothing else do
            (a,n) <- one "INSERT INTO deployment.attempts(provider_id,operation_id,installation_id,attempt_number) \
              \SELECT ?,?,?,coalesce(max(attempt_number),0)+1 FROM deployment.attempts \
              \WHERE provider_id=? AND operation_id=? RETURNING id,attempt_number" (p,op,owner,p,op)
            change "INSERT INTO local.worker_runs(provider_id,installation_id,attempt_id,changes_provider) \
                   \VALUES (?,?,?,true)" (p,owner,a)
            (key,rev,target) <- decodeWork p op
            change "INSERT INTO deployment.attempt_inputs(provider_id,attempt_id,revision_id) VALUES (?,?,?)" (p,a,rev)
            void (event p op (Just n) "claimed")
            pure (Just (Work (Claim p op owner a n) key rev target))
        [] -> pure Nothing
        _ -> throwE UnexpectedRows
    [] -> pure Nothing
    _ -> throwE UnexpectedRows

holdIfBroken :: Problem -> Tx Bool
holdIfBroken issue@(Broken p op reason) = do
  void (one @(Only Provider) @(Only Installation)
    "SELECT installation_id FROM local.authority WHERE provider_id=? AND mode='active' FOR UPDATE" (Only p))
  void (one @(Provider,Operation) @(Only Operation)
    "SELECT id FROM deployment.operations WHERE provider_id=? AND id=? FOR NO KEY UPDATE" (p,op))
  ready <- eligible p op
  if not ready then pure False else
    (decodeWork p op >> pure False) `catchE` \err ->
      if err /= issue then throwE err else do
        Only h <- one "INSERT INTO deployment.holds(provider_id,operation_id,reason) \
                      \VALUES (?,?,'inspection') RETURNING id" (p,op)
        change "INSERT INTO deployment.hold_explanations(provider_id,hold_id,explanation) VALUES (?,?,?)"
               (p,h :: UUID,reason)
        (ev,_) <- event p op Nothing "paused"
        change "INSERT INTO deployment.messages(provider_id,event_id,message) VALUES (?,?,?)" (p,ev,reason)
        pure True
holdIfBroken other = throwE other

-- The caller resolves output paths and observes the selected Nix link before
-- starting a transaction. These variants describe the one-profile scenario.
data Observed = Planned E.Target Text Text | Started Int64 | Activating E.Target
              | Activated E.Target | Verified E.Target | Confirmed E.Target
              deriving Show

observe :: E.ProgressEvent -> [(E.Target,Text)] -> Maybe Int64 -> Either Problem Observed
observe (E.DeploymentPlanned store Nothing [t]) [(target,path)] Nothing
  | t == target && "/nix/store/" `T.isPrefixOf` path && "/nix/store/" `T.isPrefixOf` T.pack store =
      Right (Planned t (T.pack store) path)
observe E.DeploymentStarted [] (Just n) | n > 0 = Right (Started n)
observe (E.ActivationStarted t) [] Nothing = Right (Activating t)
observe (E.Activated t) [] Nothing = Right (Activated t)
observe (E.VerificationFinished t E.ChecksPassed) [] Nothing = Right (Verified t)
observe (E.TargetConfirmed t) [] Nothing = Right (Confirmed t)
observe _ _ _ = Left Incomplete

-- The same lock protects progress and completion. A terminal result can
-- only be replayed for the attempt recorded on its result event.
lockClaim :: Claim -> Tx (Maybe Text)
lockClaim (Claim p op owner a n) = do
  active <- rows "SELECT installation_id FROM local.authority WHERE provider_id=? AND mode='active' \
                 \FOR SHARE" (Only p)
  unless (active == [Only owner]) (throwE Stale)
  locked <- rows "SELECT outcome FROM deployment.operations WHERE provider_id=? AND id=? \
                 \FOR NO KEY UPDATE" (p,op)
  case locked :: [Only (Maybe Text)] of
    [Only Nothing] -> do
      runRows <- rows "SELECT a.id FROM deployment.attempts a JOIN local.worker_runs w \
        \ON (w.provider_id,w.attempt_id,w.installation_id)=(a.provider_id,a.id,a.installation_id) \
        \JOIN local.authority auth ON (auth.provider_id,auth.installation_id)=(w.provider_id,w.installation_id) \
        \WHERE a.provider_id=? AND a.operation_id=? AND a.attempt_number=? AND a.installation_id=? \
        \AND a.finished_at IS NULL AND w.stopped_at IS NULL AND auth.mode='active'" (p,op,n,owner)
      unless (runRows == [Only a]) (throwE Stale)
      pure Nothing
    [Only (Just "succeeded")] -> do
      results <- rows "SELECT r.message FROM deployment.request_results r JOIN deployment.events e \
        \ON (e.provider_id,e.operation_id,e.sequence_number)=(r.provider_id,r.operation_id,r.result_sequence) \
        \JOIN deployment.attempts a ON (a.provider_id,a.operation_id,a.attempt_number)=(e.provider_id,e.operation_id,e.attempt_number) \
        \WHERE r.provider_id=? AND r.operation_id=? AND e.event_type='result' AND a.id=? \
        \AND a.installation_id=? AND a.attempt_number=?" (p,op,a,owner,n)
      case results of
        [Only msg] -> pure (Just msg)
        _ -> throwE Stale
    _ -> throwE Stale

record :: Work -> Observed -> Tx ()
record (Work c@(Claim p op _ _ n) _ rev target) observed = do
  lockClaim c >>= mapM_ (const (throwE Stale))
  let save label tag progress = do
        (ev,_) <- event p op (Just n) label
        change "INSERT INTO deployment.progress(provider_id,event_id,tag) VALUES (?,?,?)" (p,ev,tag :: Text)
        change "INSERT INTO deployment.messages(provider_id,event_id,message) VALUES (?,?,?)"
               (p,ev,E.describeEvent progress)
        pure ev
      forTarget t kind tag progress action requirement = do
        unless (t == target) (throwE Incomplete)
        ev <- save kind tag progress
        (plan,item) <- one "SELECT ap.plan_id,t.id FROM deployment.attempt_plans ap \
          \JOIN deployment.targets t USING(provider_id,plan_id) WHERE ap.provider_id=? AND ap.operation_id=? \
          \AND ap.attempt_number=? AND t.server_name=? AND t.profile_name=? FOR UPDATE OF t"
          (p,op,n,t.serverName,t.profileName)
        change "INSERT INTO deployment.target_events(provider_id,event_id,target_id,requirement_number,action,\
               \operation_id,attempt_number,plan_id) VALUES (?,?,?,?,?,?,?,?)"
               (p,ev,item :: UUID,requirement :: Maybe Int64,action :: Text,op,n,plan :: UUID)
        pure (item,ev)
      evidence (item,ev) number =
        change "INSERT INTO deployment.requirement_evidence(provider_id,requirement_id,event_id) \
               \SELECT provider_id,id,? FROM deployment.requirements \
               \WHERE provider_id=? AND target_id=? AND requirement_number=?" (ev,p,item,number :: Int64)
  case observed of
    Planned t store path -> do
      unless (t == target) (throwE Incomplete)
      void (save "publication" "DeploymentPlanned" (E.DeploymentPlanned (T.unpack store) Nothing [t]))
      Only gen <- one "INSERT INTO deployment.generations(provider_id,store_path,entry_point) \
                      \VALUES (?,?,'deploy') RETURNING id" (p,store)
      change "INSERT INTO deployment.pinned_generations(provider_id,deployment_id,generation_id) VALUES (?,?,?)"
             (p,op,gen :: UUID)
      Only plan <- one "INSERT INTO deployment.plans(provider_id,deployment_id,generation_id,provider_revision_id,\
                       \plan_number,reason) VALUES (?,?,?,?,1,'Initial evaluation') RETURNING id" (p,op,gen,rev)
      change "INSERT INTO deployment.attempt_plans(provider_id,operation_id,attempt_number,plan_id) \
             \VALUES (?,?,?,?)" (p,op,n,plan :: UUID)
      Only item <- one "INSERT INTO deployment.targets(provider_id,plan_id,server_name,profile_name,action,\
                       \expected_store_path,position) VALUES (?,?,?,?,'install',?,1) RETURNING id"
                       (p,plan,t.serverName,t.profileName,path)
      change "INSERT INTO deployment.requirements(provider_id,target_id,requirement_number,requirement_type,subject) \
             \VALUES (?,?,1,'activation',?)" (p,item :: UUID,path)
      change "INSERT INTO deployment.requirements(provider_id,target_id,requirement_number,requirement_type,subject) \
             \VALUES (?,?,2,'verification','profile')" (p,item)
      change "INSERT INTO deployment.publications(provider_id,operation_id,generation_id,proposed_revision_id,\
             \confirmed_revision_id,confirmed_at) VALUES (?,?,?,?,?,clock_timestamp())" (p,op,gen,rev,rev)
    Started number -> do
      void (save "selection" "DeploymentStarted" E.DeploymentStarted)
      change "INSERT INTO deployment.selections(provider_id,publication_id,generation_number) \
        \SELECT b.provider_id,b.id,? FROM deployment.publications b JOIN deployment.pinned_generations g \
        \ON (b.provider_id,b.operation_id,b.generation_id)=(g.provider_id,g.deployment_id,g.generation_id) \
        \WHERE b.provider_id=? AND b.operation_id=? AND b.confirmed_at IS NOT NULL" (number,p,op)
    Activating t -> void (forTarget t "activation" "ActivationStarted" (E.ActivationStarted t) "intended" (Just 1))
    Activated t -> forTarget t "activation" "Activated" (E.Activated t) "succeeded" (Just 1) >>= flip evidence 1
    Verified t -> do
      pair@(_,ev) <- forTarget t "verification" "VerificationFinished"
        (E.VerificationFinished t E.ChecksPassed) "succeeded" (Just 2)
      change "INSERT INTO deployment.verification_results(provider_id,event_id,check_name,result) \
             \VALUES (?,?,'profile','passed')" (p,ev)
      evidence pair 2
    Confirmed t -> do
      (item,ev) <- forTarget t "confirmed" "TargetConfirmed" (E.TargetConfirmed t) "confirmed" Nothing
      facts <- rows "SELECT DISTINCT ON (r.requirement_number) r.requirement_type,te.action,x.event_id IS NOT NULL \
        \FROM deployment.requirements r LEFT JOIN deployment.target_events te USING(provider_id,target_id,requirement_number) \
        \LEFT JOIN deployment.events e ON (e.provider_id,e.id)=(te.provider_id,te.event_id) \
        \LEFT JOIN deployment.requirement_evidence x ON (x.provider_id,x.requirement_id,x.event_id)=(r.provider_id,r.id,e.id) \
        \WHERE r.provider_id=? AND r.target_id=? ORDER BY r.requirement_number,e.sequence_number DESC" (p,item)
      unless ((facts :: [(Text,Maybe Text,Bool)]) ==
          [("activation",Just "succeeded",True),("verification",Just "succeeded",True)]) (throwE Incomplete)
      change "WITH n AS (UPDATE deployment.change_counters SET last_number=last_number+1 \
        \WHERE provider_id=? RETURNING provider_id,last_number) \
        \INSERT INTO deployment.confirmations(provider_id,target_id,event_id,change_number) \
        \SELECT provider_id,?,?,last_number FROM n" (p,item,ev)

closeAttempt :: Claim -> Tx ()
closeAttempt (Claim p op owner a n) = do
  change "UPDATE deployment.attempts SET finished_at=clock_timestamp(),outcome='succeeded' WHERE provider_id=? \
         \AND id=? AND operation_id=? AND installation_id=? AND attempt_number=? AND finished_at IS NULL" (p,a,op,owner,n)
  change "UPDATE local.worker_runs SET stopped_at=clock_timestamp() WHERE provider_id=? AND attempt_id=? \
         \AND installation_id=? AND stopped_at IS NULL" (p,a,owner)
  void (event p op (Just n) "succeeded")

finish :: Claim -> Text -> Tx Completion
finish c@(Claim p op _ _ n) message = lockClaim c >>= \case
  Just previous | previous == message -> pure AlreadyFinished
                | otherwise -> throwE Conflict
  Nothing -> do
    -- This pilot has one required target, with no shared fulfilments.
    Only confirmed <- one "SELECT EXISTS (SELECT FROM deployment.attempt_plans a \
      \JOIN deployment.targets t USING(provider_id,plan_id) JOIN deployment.confirmations f \
      \ON (f.provider_id,f.target_id)=(t.provider_id,t.id) \
      \WHERE a.provider_id=? AND a.operation_id=? AND a.attempt_number=?)" (p,op,n)
    unless confirmed (throwE Incomplete)
    closeAttempt c
    change "UPDATE deployment.operations SET completed_at=clock_timestamp(),outcome='succeeded' \
           \WHERE provider_id=? AND id=? AND outcome IS NULL" (p,op)
    (_,sequenceNo) <- event p op (Just n) "result"
    change "INSERT INTO deployment.request_results(provider_id,operation_id,message,result_sequence) \
           \VALUES (?,?,?,?)" (p,op,message,sequenceNo)
    pure Completed

-- Stream typed rows through the same history calculation as the worker.
history :: Claim -> Tx E.History
history (Claim p op _ _ _) = do
  result <- onConnection $ \c -> fold c
    "SELECT g.store_path,t.server_name,t.profile_name,x.tag,v.result FROM deployment.progress x \
    \JOIN deployment.events e ON (e.provider_id,e.id)=(x.provider_id,x.event_id) \
    \JOIN deployment.attempt_plans a ON (a.provider_id,a.operation_id,a.attempt_number)=(e.provider_id,e.operation_id,e.attempt_number) \
    \JOIN deployment.targets t ON (t.provider_id,t.plan_id)=(a.provider_id,a.plan_id) \
    \JOIN deployment.pinned_generations b ON (b.provider_id,b.deployment_id)=(e.provider_id,e.operation_id) \
    \JOIN deployment.generations g ON (g.provider_id,g.id)=(b.provider_id,b.generation_id) \
    \LEFT JOIN deployment.verification_results v ON (v.provider_id,v.event_id)=(x.provider_id,x.event_id) \
    \WHERE e.provider_id=? AND e.operation_id=? ORDER BY e.sequence_number" (p,op) (Right E.emptyHistory)
    (\acc (store,node,profile,tag,check) -> pure $! do
      previous <- acc
      let t = E.Target node profile
      progress <- case (tag :: Text,check :: Maybe Text) of
        ("DeploymentPlanned",_) -> pure (E.DeploymentPlanned store Nothing [t])
        ("DeploymentStarted",_) -> pure E.DeploymentStarted
        ("ActivationStarted",_) -> pure (E.ActivationStarted t)
        ("Activated",_) -> pure (E.Activated t)
        ("VerificationFinished",Just "passed") -> pure (E.VerificationFinished t E.ChecksPassed)
        ("TargetConfirmed",_) -> pure (E.TargetConfirmed t)
        _ -> Left Incomplete
      pure $! E.advance previous progress)
  either throwE pure result

follow :: Login -> RequestId -> Int -> Tx [V.Reply]
follow login key cursor = do
  matches <- rows "SELECT r.provider_id,r.operation_id,o.outcome,f.message FROM deployment.client_requests r \
    \JOIN repository.configuration cfg USING(provider_id) JOIN identity.accounts a ON a.user_id=r.user_id \
    \JOIN identity.provider_memberships m ON (m.provider_id,m.user_id)=(r.provider_id,r.user_id) \
    \JOIN deployment.operations o ON (o.provider_id,o.id)=(r.provider_id,r.operation_id) \
    \LEFT JOIN deployment.request_results f ON (f.provider_id,f.operation_id)=(r.provider_id,r.operation_id) \
    \WHERE a.login_number=? AND m.role='admin' AND r.public_request_id=?" (login,key)
  case matches of
    [(p,op,outcome,message)] -> do
      messages <- rows "SELECT e.sequence_number,m.message FROM deployment.events e JOIN deployment.messages m \
                       \ON (e.provider_id,e.id)=(m.provider_id,m.event_id) WHERE e.provider_id=? AND e.operation_id=? \
                       \AND e.sequence_number>? ORDER BY e.sequence_number" (p :: Provider,op :: Operation,cursor)
      terminal <- case (outcome :: Maybe Text,message) of
        (Nothing,Nothing) -> pure []
        (Just "succeeded",Just msg) -> pure [V.Finished True msg]
        _ -> throwE Incomplete
      pure (map (uncurry V.Progress) messages <> terminal)
    [] -> pure [V.Missing]
    _ -> throwE UnexpectedRows

expect :: (Eq a,Show a) => String -> a -> a -> IO ()
expect label expected actual = unless (actual == expected) $
  die (label <> " expected " <> show expected <> ", got " <> show actual)

success :: IO (Either Problem a) -> IO a
success action = action >>= either (die . show) pure

login1 :: Login
login1 = Login 1

job :: RequestId
job = RequestId "pilot"

task :: V.Task
task = V.Deploy Nothing (V.Environment "shop" (Just "node-a"))

obtain :: IO Work
obtain = success (runWrite claim) >>= maybe (die "Expected an eligible request") pure

-- These edits simulate a repair made outside the service. The fixture
-- removes and restores a required row without violating a foreign key.
damage :: Operation -> Tx ()
damage op = change "DELETE FROM deployment.requested_profiles t USING repository.configuration c \
                   \WHERE t.provider_id=c.provider_id AND t.deployment_id=?" (Only op)

repair :: Operation -> Tx ()
repair op = change "INSERT INTO deployment.requested_profiles(provider_id,deployment_id,profile_name,expected_server_name) \
                   \SELECT provider_id,?,'shop','node-a' FROM repository.configuration" (Only op)

recheck :: IO Problem
recheck = runWrite claim >>= \case
  Left err@Broken{} -> pure err
  _ -> die "Expected a decoding failure before claim commit"

-- Observe committed effects from a new connection, even while another
-- transaction is paused between attempt closure and recording its result.
counts :: IO (Int,Int,Int,Int,Int,Int,Int)
counts = success $ readSnapshot $ one
  "SELECT (SELECT count(*) FROM deployment.attempts),\
  \(SELECT count(*) FROM local.worker_runs WHERE stopped_at IS NULL),\
  \(SELECT count(*) FROM deployment.events),(SELECT count(*) FROM deployment.messages),\
  \(SELECT count(*) FROM deployment.request_results),(SELECT count(*) FROM deployment.holds),\
  \(SELECT last_number FROM deployment.change_counters)" ()

blocking :: Tx a -> IO () -> IO ()
blocking before during = do
  entered <- newEmptyMVar
  gate <- newEmptyMVar
  let pause = before >> liftIO (putMVar entered () >> takeMVar gate)
  withAsync (runWrite pause) $ \worker -> do
    race (wait worker) (takeMVar entered) >>= \case
      Right () -> during
      Left (Left err) -> die ("Interrupted transaction failed early " <> show err)
      Left (Right ()) -> die "Transaction never paused"
    cancel worker

exercise :: IO ()
exercise = do
  let first = RequestId "repair"
  bad <- success (runWrite (submit login1 first task))
  op <- success (runWrite (submit login1 job task))
  runWrite (submit login1 job task) >>= expect "Replay" (Right op)
  runWrite (submit login1 job (V.Deploy Nothing (V.Environment "other" (Just "node-a"))))
    >>= expect "Conflicting inputs" (Left Conflict)
  success (runWrite (damage bad))
  err <- recheck
  counts >>= expect "Rolled back claim" (0,0,2,0,0,0,4)
  success (runWrite (repair bad))
  runWrite (holdIfBroken err) >>= expect "Repair before recheck" (Right False)
  success (runWrite (damage bad))
  again <- recheck
  runWrite (holdIfBroken again) >>= expect "Persistent error" (Right True)
  runWrite (holdIfBroken again) >>= expect "Duplicate hold" (Right False)
  counts >>= expect "Unclaimed operation" (0,0,3,1,0,1,5)
  putStrLn "Claim rollback, intervening repair and one inspection hold passed."

  let noWork = success (runWrite claim) >>= \case
        Nothing -> pure ()
        Just _ -> die "A second worker acquired a claim"
  blocking claim $ do
    noWork
    let busy = void (one @() @(Only Installation)
          "SELECT installation_id FROM local.authority FOR UPDATE NOWAIT" ())
    runWrite busy >>= expect "Lock contention" (Left (DatabaseError "55P03"))
    counts >>= expect "No hold for lock contention" (0,0,3,1,0,1,5)
  work@(Work c@(Claim p actualOp _ _ n) key _ target) <- obtain
  expect "Next eligible operation" op actualOp
  expect "Request" job key
  noWork
  runWrite (finish c "Completed.") >>= expect "Premature finish" (Left Incomplete)
  initial <- counts
  let writeEvent = void (event p op (Just n) "progress")
  runWrite (writeEvent >> throwE Injected) >>= expect "Typed rollback" (Left Injected :: Either Problem ())
  counts >>= expect "No partial message" initial
  -- The temporary FK is deferred until COMMIT, after the transaction body succeeded.
  let deferred = do
        writeEvent
        onConnection $ \conn -> mapM_ (execute_ conn)
          ["CREATE TEMP TABLE parent (id int PRIMARY KEY)",
           "CREATE TEMP TABLE child (parent int REFERENCES parent DEFERRABLE INITIALLY DEFERRED)"]
        change "INSERT INTO child VALUES (1)" ()
  runWrite deferred >>= expect "Commit failure" (Left (DatabaseError "23503"))
  counts >>= expect "No deferred changes" initial
  putStrLn "Competing claims, cancellation, typed rollback and deferred failure passed."

  let store = "/nix/store/provider"
      planned = E.DeploymentPlanned store Nothing [target]
      observed = [observe planned [(target,"/nix/store/shop")] Nothing,
                  observe E.DeploymentStarted [] (Just 3),
                  observe (E.ActivationStarted target) [] Nothing,
                  observe (E.Activated target) [] Nothing,
                  observe (E.VerificationFinished target E.ChecksPassed) [] Nothing,
                  observe (E.TargetConfirmed target) [] Nothing]
  case observe planned [] Nothing of
    Left Incomplete -> pure ()
    _ -> die "Accepted a plan without its output"
  let save input = either (die . show) (success . runWrite . record work) input
  mapM_ save (take 4 observed)
  before <- counts
  runWrite (record work (Confirmed target)) >>= expect "Missing evidence" (Left Incomplete)
  counts >>= expect "No failed confirmation writes" before
  mapM_ save (drop 4 observed)
  replayed <- success (readSnapshot (history c))
  expect "Reconstructed progress" True (E.confirmedAt replayed store target)
  previous <- counts
  blocking (lockClaim c >> closeAttempt c) $ do
    counts >>= expect "Invisible attempt closure" previous
    noWork
  counts >>= expect "Interrupted finish" previous
  success (runWrite (finish c "Completed.")) >>= expect "First finish" Completed
  -- Lose the caller's reply. Only the next process reads the durable result.
  putStrLn "Streamed history and interrupted completion passed. Restarting the reader."

replay :: IO ()
replay = do
  op <- success (runWrite (submit login1 job task))
  (p,owner,a,n) <- success $ readSnapshot $ one
    "SELECT provider_id,installation_id,id,attempt_number FROM deployment.attempts WHERE operation_id=?" (Only op)
  let c = Claim p op owner a n
  saved <- counts
  expect "One closed claim and result" (1,0,12,7,1,1,15) saved
  runWrite (finish c "Completed.") >>= expect "Duplicate finish" (Right AlreadyFinished)
  runWrite (finish c "Another outcome") >>= expect "Conflicting finish" (Left Conflict)
  runWrite (finish (Claim p op owner a (n+1)) "Completed.") >>= expect "Wrong attempt" (Left Stale)
  counts >>= expect "No repeated effects" saved
  replies <- success (readSnapshot (follow login1 job 0))
  suffix <- success (readSnapshot (follow login1 job 5))
  expect "Event numbers" [3..8] [i | V.Progress i _ <- replies]
  expect "Replay suffix" (drop 3 replies) suffix
  expect "Final result" [V.Finished True "Completed."] (drop 6 replies)
  readSnapshot (follow (Login 2) job 0) >>= expect "Other login" (Right [V.Missing])
  BL.writeFile "suffix.json" (A.encode suffix)
  BL.writeFile "replies.json" (A.encode replies)
  putStrLn "Restart, duplicate and stale completions, full and resumed Follow passed."
  let release = do
        Only open <- one "SELECT state='open' FROM local.provider_queue_state FOR SHARE" ()
        unless open (throwE Denied)
        Only held <- one "SELECT o.id FROM deployment.operations o JOIN deployment.client_requests r \
          \ON (r.provider_id,r.operation_id)=(o.provider_id,o.id) JOIN identity.provider_memberships m \
          \ON (m.provider_id,m.user_id)=(r.provider_id,r.user_id) JOIN identity.accounts a ON a.user_id=m.user_id \
          \WHERE r.provider_id=? AND r.public_request_id='repair' AND o.outcome IS NULL AND m.role='admin' \
          \AND a.login_number=? FOR NO KEY UPDATE OF o" (p,login1)
        void (decodeWork p held)
        (_,seqNo) <- event p held Nothing "released"
        change "UPDATE deployment.holds SET released_at=clock_timestamp(),resolution_sequence=? \
               \WHERE provider_id=? AND operation_id=? AND reason='inspection' AND released_at IS NULL" (seqNo,p,held)
        change "UPDATE local.provider_worker SET wake=clock_timestamp(),recheck_at=NULL WHERE singleton" ()
        pure held
  runWrite release >>= \case
    Left (Broken _ held _) -> do
      success $ runWrite $ change "INSERT INTO deployment.requested_profiles(provider_id,deployment_id,profile_name,expected_server_name) \
                                 \VALUES (?,?,'other','node-a')" (p,held)
      runWrite release >>= \case
        Left Broken{} -> success (runWrite (damage held >> repair held))
        _ -> die "Accepted a different profile during repair"
    _ -> die "Released an unreadable request"
  recovered <- success (runWrite release)
  success (readSnapshot (eligible p recovered)) >>= expect "Repaired request" True
  putStrLn "Only the repaired request became eligible on resume."

main :: IO ()
main = getArgs >>= \case
  ["write"] -> exercise
  ["read"] -> replay
  _ -> die "Run the Stage 4b evidence script from the repository root."
