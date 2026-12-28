module Main where

import Automatic qualified
import Fixture
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async
import Control.Concurrent.MVar
import Control.Monad (forM_, unless, void)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT, throwE)
import Data.Aeson qualified as A
import Data.ByteString.Lazy qualified as BL
import Data.Text qualified as T
import Data.Time (UTCTime,addUTCTime,getCurrentTime)
import Hostenv.Provider.DB.Accounts qualified as Accounts
import Hostenv.Provider.DB.Permissions qualified as Permissions
import Hostenv.Provider.DB.Service qualified as Service
import Hostenv.Provider.DB.Hooks qualified as Hooks
import Hostenv.Provider.Feed qualified as Feed
import Hostenv.Provider.Subscription qualified as Subscription
import Hostenv.Provider.DB.Repositories qualified as Repos
import Hostenv.Provider.DB.Deliveries qualified as Auto
import Hostenv.Provider.DB.Administration qualified as Admin
import Hostenv.Provider.DB.Worker qualified as Worker
import Hostenv.Provider.DB.Publication qualified as Pub
import Hostenv.Provider.Decision qualified as D
import Hostenv.Provider.DB.Reviews qualified as SSH
import Data.Int (Int64)
import Data.List.NonEmpty (NonEmpty(..))
import Hostenv.Provider.Generation qualified as G
import Hostenv.Provider.GenerationTransfer qualified as Transfer
import Database.PostgreSQL.Simple (Only(..), Query, execute_)
import Hostenv.Provider.DB
import Hostenv.Provider.DB.Internal.Access (releaseHold)
import Hostenv.Provider.DB.Internal.Claims
import Hostenv.Provider.DB.Internal.Transaction hiding (gate)
import Hostenv.Provider.DB.Internal.Types
import Hostenv.Provider.DB.Internal.Progress
import Hostenv.Provider.DB.Requests
import Hostenv.Provider.DB.Snapshot
import Hostenv.Provider.DB.Recovery qualified as Recovery
import Hostenv.Provider.DB.Reports qualified as Reports
import Hostenv.Provider.DB.Handoff qualified as Handoff
import Hostenv.Provider.DB.Moves qualified as Moves
import System.IO (IOMode(..),withBinaryFile)
import Hostenv.Provider.DB.Progress
import Hostenv.Provider.Progress qualified as E
import Hostenv.Provider.Protocol.V1 qualified as V
import System.Environment (getArgs, getExecutablePath, setEnv)
import System.Exit (die)
import System.Process (callProcess)
import Hostenv.Provider.ObservedProgress qualified as O

write, snapshot :: Tx a -> IO (Either Problem a)
write = runWrite db "Test transaction"
snapshot = readSnapshot db "Test observation"

inputs :: V.Task -> Inputs
inputs = Inputs "https://git.example.test/org/provider" "main" (T.replicate 40 "a")

submit :: RequestId -> V.Task -> IO (Either Problem Submission)
submit key taskValue = submitRequest db login1 key (inputs taskValue) Absent

job :: RequestId
job = RequestId "pilot"

profileTask :: V.Task
profileTask = V.Deploy Nothing (V.Environment "shop" (Just "node-a"))

-- These edits simulate a repair made outside the service. The fixture
-- removes and restores a required row without violating a foreign key.
damage :: Operation -> Tx ()
damage op = change "DELETE FROM deployment.requested_profiles t USING repository.configuration c \
                   \WHERE t.provider_id=c.provider_id AND t.deployment_id=?" (Only op)

repair :: Operation -> Tx ()
repair op = change "INSERT INTO deployment.requested_profiles(provider_id,deployment_id,profile_name,expected_server_name) \
                   \SELECT provider_id,?,'shop','node-a' FROM repository.configuration" (Only op)

recheck :: IO Problem
recheck = write claim >>= \case
  Left err@Broken{} -> pure err
  _ -> die "Expected a decoding failure before claim commit"

-- Observe committed effects from a new connection, even while another
-- transaction is paused between attempt closure and recording its result.
counts :: IO (Int,Int,Int,Int,Int,Int,Int)
counts = success $ snapshot $ one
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
  withAsync (write pause) $ \worker -> do
    race (wait worker) (takeMVar entered) >>= \case
      Right () -> during
      Left (Left err) -> die ("Interrupted transaction failed early " <> show err)
      Left (Right ()) -> die "Transaction never paused"
    cancel worker

exercise :: IO ()
exercise = do
  let first = RequestId "repair"
  Created bad <- success (submit first profileTask)
  Created op <- commit db "accept request" "deployment.client_requests" (submit job profileTask)
  submit job profileTask >>= expect "Replay" (Right (Replayed op))
  submit job (V.Deploy Nothing (V.Environment "other" (Just "node-a")))
    >>= expect "Conflicting inputs" (Left Conflict)
  success (write (damage bad))
  err <- recheck
  counts >>= expect "Rolled back claim" (0,0,2,0,0,0,4)
  success (write (repair bad))
  Idle <- success (write (holdIfBroken err))
  success (write (damage bad))
  again <- recheck
  interrupt db "isolate corrupt request" "deployment.holds" (claimNext db)
  (a,b) <- concurrently (success (write (holdIfBroken again))) (success (write (holdIfBroken again)))
  expect "Single inspection hold" [first] [k | Held k _ <- [a,b]]
  counts >>= expect "Unclaimed operation" (0,0,3,1,0,1,5)
  putStrLn "Claim rollback, intervening repair and one inspection hold passed."

  let noWork = success (write claim) >>= \case
        Nothing -> pure ()
        Just _ -> die "A second worker acquired a claim"
  blocking claim $ do
    noWork
    let busy = void (one @() @(Only Installation)
          "SELECT installation_id FROM local.authority FOR UPDATE NOWAIT" ())
    write busy >>= expect "Lock contention" (Left (DatabaseError "Test transaction" "55P03"))
    counts >>= expect "No hold for lock contention" (0,0,3,1,0,1,5)
  Ready work@(Work c@(Claim p actualOp _ _ n) key _ _ _ _) <-
    commit db "claim request" "local.worker_runs" (claimNext db)
  let target = E.Target "node-a" "shop"
  expect "Next eligible operation" op actualOp
  expect "Request" job key
  noWork
  finishRequest db c (Succeeded "Completed.") >>= expect "Premature finish" (Left Incomplete)
  initial <- counts
  let writeEvent = void (event p op (Just n) "progress")
  write (writeEvent >> throwE Incomplete) >>= expect "Typed rollback" (Left Incomplete :: Either Problem ())
  blocking writeEvent (counts >>= expect "Uncommitted event" initial)
  counts >>= expect "No partial message" initial
  -- The temporary FK is deferred until COMMIT, after the transaction body succeeded.
  let deferred = do
        writeEvent
        onConnection $ \conn -> mapM_ (execute_ conn)
          ["CREATE TEMP TABLE parent (id int PRIMARY KEY)",
           "CREATE TEMP TABLE child (parent int REFERENCES parent DEFERRABLE INITIALLY DEFERRED)"]
        change "INSERT INTO child VALUES (1)" ()
  write deferred >>= expect "Commit failure" (Left (DatabaseError "Test transaction" "23503"))
  counts >>= expect "No deferred changes" initial
  putStrLn "Competing claims, cancellation, typed rollback and deferred failure passed."

  let store = "/nix/store/provider"
      planned = E.DeploymentPlanned store Nothing [target]
      save e = do
        observed <- O.observeProgress "." e >>= either (die . show) pure
        commit db ("public progress " <> show e) "deployment.progress" (recordProgress db work observed)
  write (record work planned [] Nothing) >>= expect "Missing output" (Left Incomplete)
  commit db "save plan" "deployment.plans" (write (record work planned [(target,"/nix/store/shop")] Nothing))
  write (record work E.DeploymentStarted [] (Just (store,3))) >>= expect "Unconfirmed publication" (Left Incomplete)
  write (record work (E.Activated target) [] Nothing) >>= expect "No activation before publication" (Left Incomplete)
  confirmPublication db work (T.replicate 40 "b") >>= expect "Different branch tip" (Left Conflict)
  commit db "confirm publication" "deployment.publications" (confirmPublication db work (workRevision work))
  success (confirmPublication db work (workRevision work))
  write (record work (E.Activated target) [] Nothing) >>= expect "No activation before selection" (Left Incomplete)
  write (record work E.DeploymentStarted [] (Just ("/nix/store/other",3))) >>= expect "Wrong selection" (Left Incomplete)
  commit db "confirm selection" "deployment.selections"
    (write (record work E.DeploymentStarted [] (Just (store,3))))
  save (E.ActivationStarted target)
  save (E.Activated target)
  before <- counts
  write (record work (E.TargetConfirmed target) [] Nothing) >>= expect "Missing evidence" (Left Incomplete)
  counts >>= expect "No failed confirmation writes" before
  save (E.VerificationFinished target E.ChecksPassed)
  save (E.TargetConfirmed target)
  write (record work (E.Activated target) [] Nothing) >>= expect "Evidence after confirmation" (Left Incomplete)
  replayed <- success (history db)
  expect "Reconstructed progress" True (E.confirmedAt replayed store target)
  previous <- counts
  blocking (lockClaim c >> closeAttempt c "succeeded") $ do
    counts >>= expect "Invisible attempt closure" previous
    noWork
  counts >>= expect "Interrupted finish" previous
  commit db "finish request" "deployment.request_results" (finishRequest db c (Succeeded "Completed."))
    >>= expect "First finish" Completed
  -- Lose the caller's reply. Only the next process reads the durable result.
  putStrLn "Streamed history and interrupted completion passed. Restarting the reader."

replay :: IO ()
replay = do
  Replayed op <- success (submit job profileTask)
  (p,owner,a,n) <- success $ snapshot $ one
    "SELECT provider_id,installation_id,id,attempt_number FROM deployment.attempts WHERE operation_id=?" (Only op)
  let c = Claim p op owner a n
  saved <- counts
  expect "One closed claim and result" (1,0,13,7,1,1,16) saved
  finishRequest db c (Succeeded "Completed.") >>= expect "Duplicate finish" (Right AlreadyFinished)
  finishRequest db c (Succeeded "Another outcome") >>= expect "Conflicting finish" (Left Conflict)
  finishRequest db (Claim p op owner a (n+1)) (Succeeded "Completed.") >>= expect "Wrong attempt" (Left Stale)
  counts >>= expect "No repeated effects" saved
  replies <- success (followRequest db login1 job 0)
  suffix <- success (followRequest db login1 job 6)
  expect "Event numbers" [3,5,6,7,8,9] [i | V.Progress i _ <- replies]
  expect "Replay suffix" (drop 3 replies) suffix
  expect "Final result" [V.Finished True "Completed."] (drop 6 replies)
  followRequest db (Login 2) job 0 >>= expect "Other login" (Right [V.Missing])
  BL.writeFile "suffix.json" (A.encode suffix)
  BL.writeFile "replies.json" (A.encode replies)
  putStrLn "Restart, duplicate and stale completions, full and resumed Follow passed."
  let resume = resumeRequest db login1 (RequestId "repair")
  Left (Broken _ held _) <- resume
  success $ write $ change "INSERT INTO deployment.requested_profiles(provider_id,deployment_id,profile_name,expected_server_name) \
                           \VALUES (?,?,'other','node-a')" (p,held)
  Left Broken{} <- resume
  success (write (damage held >> repair held))
  commit db "resume repaired request" "deployment.holds" resume
  success (snapshot (eligible p held)) >>= expect "Original profile repaired" True
  Ready repaired <- success (claimNext db)
  void (commit db "fail request" "deployment.request_results"
    (finishRequest db (workClaim repaired) (Failed "Stopped after repair.")))

variants :: IO ()
variants = do
  let tasks = [V.Prepare,V.Preview V.Fleet,V.Preview (V.Server "foo"),V.PrepareReview (V.Environment "shop" Nothing),
               V.Update True ["a","b"],V.Update False [],V.Deploy Nothing V.Fleet,V.Deploy Nothing (V.Server "node-a"),
               V.Deploy Nothing (V.Environment "shop" Nothing)]
  forM_ (zip [1::Int ..] tasks) $ \(i,value) -> do
    let key = RequestId ("variant-" <> T.pack (show i))
    (x,y) <- concurrently (success (submit key value)) (success (submit key value))
    case (x,y) of
      (Created a,Replayed b) -> expect "Same operation" a b
      (Replayed a,Created b) -> expect "Same operation" a b
      _ -> die "Concurrent submission did not return one acceptance and one replay."
    Ready work <- success (claimNext db)
    expect "Task round trip" value (workTask work)
    now <- getCurrentTime
    commit db ("schedule retry " <> show (workRequest work)) "deployment.operations"
      (retryAttempt db (workClaim work) (E.Unavailable "Offline") now)
    Ready retry <- success (claimNext db)
    let end = Failed "Stopped."
    success (finishRequest db (workClaim retry) end) >>= expect "Finish retry" Completed
    finishRequest db (workClaim work) end >>= expect "Superseded claim" (Left Stale)
  putStrLn "Concurrent submissions, task reconstruction and stale claims passed."

main :: IO ()
main = getArgs >>= \case
  [] -> getExecutablePath >>= \path -> callProcess "bash" ["test/test-database.sh",path]
  ["reserve"] -> do
    (ticket,proof) <- success $ snapshot $ one "SELECT encode(sha256('ticket'::bytea),'hex'),encode(sha256('proof'::bytea),'hex')" ()
    success $ Moves.reserve db moveRef ticket proof
    success $ Moves.reserve db moveRef ticket proof
  ["transfer"] -> transfer
  ["after-restore"] -> do
    Created _ <- success (submit (RequestId "after-restore") profileTask)
    Idle <- success (claimNext db)
    success (Auto.recordPublisher db (Auto.Service (T.replicate 40 "a")))
    Ready _ <- success (claimNext db)
    pure ()
  ["export"] -> do
    beginMoves
    let seal = Moves.seal db moveRef
        export = withBinaryFile "archive" WriteMode (writeSnapshot db "copy" (T.replicate 40 "a"))
    (conn,version) <- moveConnection
    success (Accounts.renew db conn version (const (pure Accounts.Uncertain))) >>= expect "Lost renewal before sealing" Accounts.CheckConnection
    seal >>= expect "Do not transfer an unresolved renewal" (Left Incomplete)
    authorise db "before-seal"
    (active,n) <- moveConnection
    withRotation active n $ \rotation reply -> withAsync seal $ \copy -> do
      waitForLock "Seal" copy
      reply (Accounts.Rotated (moveCredentials "sealed"))
      wait rotation >>= expect "Renew before sealing" Accounts.Renewed
      wait copy >>= expect "Seal renewed credentials" (Right ())
    withRotation active (n+1) $ \rotation reply -> do
      export >>= expect "A renewal reserved after sealing still prevents export" (Left Incomplete)
      reply (Accounts.Rotated (moveCredentials "after-seal"))
      wait rotation >>= expect "Renew sealed copy" Accounts.Renewed
    success export
  ["import"] -> withBinaryFile "archive" ReadMode (success . restoreSnapshot db "copy" (T.replicate 40 "a"))
  ["mismatch"] -> do
    Left (TransferError diagnostic) <- withBinaryFile "archive" ReadMode (restoreSnapshot db "copy" (T.replicate 40 "a"))
    unless ("same schema" `T.isInfixOf` diagnostic) (die (T.unpack diagnostic))
  ["install"] -> do
    (left,right) <- concurrently (installSchema db) (installSchema db)
    expect "Two installers" (Right (),Right ()) (left,right)
  ["accounts"] -> accounts
  ["write"] -> success (installSchema db) >> exercise
  ["read"] -> success (installSchema db) >> replay
  ["measure"] -> measure
  ["priorities"] -> priorities >> migrationRecovery
  ["automatic"] -> Automatic.progress
  ["retained",fixture] -> Automatic.retained fixture
  ["variants"] -> variants >> reviews >> progressVariants >> overlap >> holds >> deliveries >> sshReviews >> recover >> dnsRetry >> reporting
  ["incompatible"] -> installSchema db >>= expect "Refuse version 1" (Left (IncompatibleSchema [1]))
  ["failed-install"] -> do
    Left (DatabaseError _ "42P06") <- installSchema db
    pure ()
  _ -> die "Run the provider-database-operations test in its isolated cluster."

reviews :: IO ()
reviews = do
  let store = "/nix/store/demo-hostenv-provider"
      saved = G.Preparation Nothing ("# branch.oid " <> T.replicate 40 "a")
        [("state.json",Nothing),("flake.lock",Just (T.replicate 40 "b"))] ["flake.lock","state.json"] store
  Created _ <- success (submit (RequestId "prepare") V.Prepare)
  Ready prep <- success (claimNext db)
  let c = workClaim prep
  name <- success (savePreparation db c saved)
  success (savePreparation db c saved) >>= expect "Same inputs" name
  let changed = saved { G.files = ["state.json"] }
  savePreparation db c changed >>= expect "Different preparation" (Left Conflict)
  void (success (finishRequest db c (Succeeded "Ready.")))
  success (followRequest db login1 (RequestId "prepare") 0) >>= expect "Prepare result"
    [V.Progress 3 (E.describeEvent (E.GenerationPrepared name)),V.Finished True "Ready."]
  let value = V.Deploy (Just name) V.Fleet
      deploy key = submitRequest db login1 key (inputs value)
      first = RequestId "first-review"
      second = RequestId "second-review"
  deploy first (Reviewed changed) >>= expect "Reject a changed file list" (Left ExpiredReview)
  results <- concurrently (deploy first (Reviewed saved)) (deploy second (Reviewed saved))
  (winner,op) <- case results of
    (Right (Created op),Left ExpiredReview) -> pure (first,op)
    (Left ExpiredReview,Right (Created op)) -> pure (second,op)
    _ -> die ("Expected one acceptance. Received " <> show results)
  withdrawReview db login1 name >>= expect "Cannot withdraw accepted review" (Left ExpiredReview)
  deploy winner (LookupFailed "Link removed") >>= expect "Replay before selection" (Right (Replayed op))
  Ready work <- success (claimNext db)
  expect "Accepted deployment" winner (workRequest work)
  expect "Exact pin" (Just (T.pack store)) (workPin work)
  void (success (finishRequest db (workClaim work) (Failed "Stopped.")))
  Created _ <- success (submit (RequestId "prepare-again") V.Prepare)
  Ready again <- success (claimNext db)
  alias <- success (savePreparation db (workClaim again) saved)
  unless (alias /= name) (die "A repeated preparation reused the original public name.")
  void (success (finishRequest db (workClaim again) (Succeeded "Ready.")))
  let deployBy label = V.Deploy (Just label) V.Fleet
      selected key label = submitRequest db login1 (RequestId key) (inputs (deployBy label)) (Selected store)
      waiting = do
        (_,_,paths) <- success (Handoff.history db)
        expect "Retain the store path for a waiting preparation" [store] paths
  Created _ <- success (submitRequest db login1 (RequestId "accept-again") (inputs (deployBy alias)) (Reviewed saved))
  waiting
  Ready publish <- success (claimNext db)
  success (write (record publish (E.DeploymentPlanned store Nothing []) [] Nothing))
  success (confirmPublication db publish (workRevision publish))
  selected "by-store" name >>= expect "Unselected store" (Left ExpiredReview)
  selected "by-alias" alias >>= expect "Unselected alias" (Left ExpiredReview)
  success (write (record publish E.DeploymentStarted [] (Just (store,2))))
  void (success (finishRequest db (workClaim publish) (Succeeded "Selected.")))
  forM_ [("by-store",name),("by-alias",alias)] $ \(key,label) -> do
    let other = Inputs "https://git.example.test/org/provider" "main" (T.replicate 40 "b") (deployBy label)
    submitRequest db login1 (RequestId key) other (Selected store) >>= expect "Different revision" (Left ExpiredReview)
    Created _ <- success (selected key label)
    waiting
    Ready pinned <- success (claimNext db)
    expect "Resolve published generation" (Just (T.pack store)) (workPin pinned)
    void (success (finishRequest db (workClaim pinned) (Failed "Stopped.")))
  Idle <- success (claimNext db)
  putStrLn "Preparation acceptance and immutable file order passed."

progressVariants :: IO ()
progressVariants = do
  earlier <- success (foldProgress db (\n _ -> n+1) 0)
  Created _ <- success (submit (RequestId "progress") (V.Deploy Nothing V.Fleet))
  Created _ <- success (submit (RequestId "overlap") (V.Deploy Nothing V.Fleet))
  Ready work <- success (claimNext db)
  let app = E.Target "node-a" "shop"
      system = E.Target "node-a" "system"
      store = "/nix/store/provider"
      pairs = [("data","123"),("files","567")]
      paths = [(app,"/nix/store/shop"),(system,"/nix/store/os")]
      planned = E.DeploymentPlanned store (Just (T.replicate 40 "b")) [app,system]
      save e = success (write (record work e [] Nothing))
      first = [E.ProfileInspected app Nothing,E.ProfileInspected system (Just "/nix/store/os"),
               E.InspectionFailed app True,E.InspectionFailed app False,E.StepCompleted E.Planning,
               E.RetiredDnsRecord "old.example.test" "example.test"]
      next = [E.RestorePrepared app "node-b" pairs,E.RestoreConfirmed app pairs,
              E.MigrationAccepted app "node-b",E.MigrationCompleted app "node-b",
              E.ActivationStarted app,E.Activated app,E.ApplicationVerified app,
              E.VerificationFinished app E.ChecksPassed,
              E.TargetFailed app (E.Failure E.Dns "Offline")]
      ending = [E.VerificationFinished app E.NoChecksRequired,E.TargetConfirmed app,
                E.ActivationStarted system,E.Activated system,E.VerificationFinished system E.ChecksPassed,E.TargetConfirmed system]
      refuse = write (record work (E.TargetConfirmed app) [] Nothing) >>= expect "Incomplete evidence" (Left Incomplete)
  mapM_ save first
  write (record work planned (reverse paths) Nothing) >>= expect "Mismatched outputs" (Left Incomplete)
  success (write (record work planned paths Nothing))
  success (confirmPublication db work (workRevision work))
  success (write (record work E.DeploymentStarted [] (Just (store,3))))
  write (record work E.DeploymentStarted [] (Just (store,3))) >>= expect "Duplicate selection" (Left Conflict)
  mapM_ save next
  refuse
  save (E.DnsCompleted app)
  let failures = [E.VerificationFinished app E.ChecksSkipped,E.VerificationFinished app (E.ChecksFailed "Failed")]
  forM_ failures $ \failed -> save failed >> refuse
  mapM_ save ending
  allEvents <- reverse <$> success (foldProgress db (flip (:)) [])
  let expected = first <> [planned,E.DeploymentStarted] <> next <> [E.DnsCompleted app] <> failures <> ending
  expect "Progress events and ordered volumes" expected (drop earlier allEvents)
  success (finishRequest db (workClaim work) (Succeeded "Completed.")) >>= expect "Both targets" Completed
  putStrLn "Plan, verification, DNS and migration history passed."

-- Hold the GitLab reply until a second connection reaches its database lock.
withRotation :: ConnectionId -> Int64 -> (Async Accounts.Renewal -> (Accounts.Rotation -> IO ()) -> IO ()) -> IO ()
withRotation conn version test = do
  called <- newEmptyMVar
  reply <- newEmptyMVar
  let rotate _ = putMVar called () >> takeMVar reply
  withAsync (success (Accounts.renew db conn version rotate)) $ \worker ->
    race (wait worker) (takeMVar called) >>= \case
      Left result -> die ("GitLab renewal ended before requesting the token. Check the connection and version. Got " <> show result)
      Right () -> test worker (putMVar reply)

-- Only the two competing operations use this fixture database. Observing
-- a blocker avoids passing just because a worker has not yet started.
waitForLock :: String -> Async a -> IO ()
waitForLock stage worker = race (wait worker) blocked >>= \case
  Left _ -> die (stage <> " did not wait for the in-flight GitLab renewal.")
  Right () -> pure ()
  where
    blocked = do
      Only waiting <- success $ snapshot $ one "SELECT EXISTS(SELECT FROM pg_stat_activity \
        \WHERE datname=current_database() AND cardinality(pg_blocking_pids(pid))>0)" ()
      unless waiting (threadDelay 10000 >> blocked)

accounts :: IO ()
accounts = do
  expiry <- addUTCTime 600 <$> getCurrentTime
  let url = "https://git.example.test/org/provider"
      host = "git.example.test"
      install = initialise db url "main" host "test"
      admin = Accounts.InitialAdmin "https://git.example.test" "One"
      creds = Accounts.Credentials "test" (Just "old") (Just expiry) "api" Nothing
      signIn key = success $ Accounts.signIn db admin (Accounts.Identity host 1 "one" "Operator")
        (Accounts.Session key "test" expiry) creds
  (a,b) <- concurrently (success install) (success install)
  expect "Initialisation" a b
  success (bindCheckout db "first" "/checkout")
  bindCheckout db "another" "/replacement" >>= expect "Checkout conflict" (Left Conflict)
  (first@(login,conn),second) <- concurrently (signIn "session-a") (signIn "session-b")
  expect "Shared login and connection" first second
  let auditCount = success (snapshot (one @() @(Only Int) "SELECT count(*) FROM deployment.access_events" ()))
  auditCount >>= expect "One membership decision" (Only 1)
  success (Accounts.registerWorkstation db login "workstation" expiry)
  success (Accounts.revokeWorkstation db login "workstation")
  success (Accounts.revokeSession db "session-a")
  let location = Repos.Location host 123 "org/shop"
      source = Repos.ProjectSource location "main" "https://git.example.test/org/shop"
      register = success (Repos.registerProject db login "org" "shop" "shop" source)
  (project,again) <- concurrently register register
  expect "One project" project again
  let grant = Repos.grantAccess db login (Repos.ProjectConsumer project) location Repos.ReadAccess conn
  (x,y) <- concurrently grant grant
  case (x,y) of
    (Left Conflict,Right _) -> pure ()
    (Right _,Left Conflict) -> pure ()
    _ -> die ("Unexpected competing grants " <> show (x,y))
  other <- success (Repos.grantAccess db login Repos.ProviderConsumer location Repos.ReadAccess conn)
  let rotate token = do
        expect "Refresh input" "old" token
        pure (Accounts.Rotated (creds { Accounts.refresh = Just "fresh" }))
      renew = success (Accounts.renew db conn 2 rotate)
  (r,s) <- concurrently renew renew
  expect "One rotation" 1 (length (filter (== Accounts.Renewed) [r,s]))
  let viewer = Reports.BrowserSession "session-b"
      view names = V.Snapshot "service" "main" Nothing [] Nothing [] [] [] Nothing names [] []
  watch <- watchClient viewer
  [V.View cursor _,V.Current _] <- success (watch (pure (view ["old"])) Nothing)
  once <- newMVar ()
  let observe = tryTakeMVar once >>= \case
        Just () -> success (Repos.withdrawAccess db login other) >> pure (view ["stale"])
        Nothing -> pure (view ["current"])
  [V.View _ latest,V.Current _] <- success (watch observe (Just cursor))
  expect "Reload after permissions change" (view ["current"]) latest
  auditCount >>= expect "Only one withdrawal" (Only 4)
  let active = success (snapshot (one @() @(Only Int) "SELECT count(*) FROM repository.access_grants WHERE revoked_at IS NULL" ()))
  active >>= expect "Other consumer retains access" (Only 1)
  success (Repos.changeProjectSource db login project (source { Repos.location = Repos.Location host 123 "org/renamed" }))
  active >>= expect "Closed path loses its grant" (Only 0)
  auditCount >>= expect "Recorded path withdrawal" (Only 5)
  grant >>= expect "Old path" (Left Denied)
  success (Repos.retireProject db login project)
  replacement <- success (Repos.registerProject db login "org" "shop" "shop"
    (source { Repos.location = Repos.Location host 456 "org/shop" }))
  whenEqual project replacement
  active >>= expect "Replacement has no grants" (Only 0)
  success (Accounts.renew db conn 3 (\token -> expect "New token" "fresh" token >> pure Accounts.Rejected))
    >>= expect "Rejected refresh" Accounts.ReconnectionRequired
  success (Accounts.renew db conn 3 (\_ -> die "Retried a rejected refresh")) >>= expect "Committed rejection" Accounts.ReconnectionRequired
  void (signIn "session-c")
  let unresolved version = success (Accounts.renew db conn version (\_ -> die "Reused a possibly spent token"))
  success (Accounts.renew db conn 5 (const (pure Accounts.Uncertain))) >>= expect "Lost GitLab reply" Accounts.CheckConnection
  unresolved 5 >>= expect "Unresolved rotation" Accounts.CheckConnection
  void (signIn "session-d")
  withRotation conn 6 $ \worker _ -> cancel worker
  unresolved 6 >>= expect "Interrupted rotation" Accounts.CheckConnection
  void (signIn "session-e")
  Just (_,connectionNumber) <- success (Accounts.lookupConnection db login (Just host))
  withRotation conn 7 $ \rotation reply ->
    withAsync (success (Accounts.accessToken db connectionNumber)) $ \reader -> do
      waitForLock "Reading a shared credential" reader
      reply (Accounts.Rotated (creds { Accounts.access = "renewed" }))
      wait rotation >>= expect "New authorisation" Accounts.Renewed
      wait reader >>= \case
        Accounts.Current "renewed" -> pure ()
        _ -> die "The second consumer did not receive the committed credential."
  serviceAccess
  putStrLn "First sign-in, simultaneous registration, grants, path reuse and rejected renewal passed."
  where
    whenEqual a b = unless (a /= b) (die "The replacement inherited the retired project.")

-- Use the operations called by the OAuth callback and access review.
-- The approval must still belong to a live session after GitLab replies.
serviceAccess :: IO ()
serviceAccess = do
  now <- getCurrentTime
  let host = "git.example.test"
      initial = Accounts.InitialAdmin "https://git.example.test" "One"
      expires = addUTCTime 300 now
      loginAs external name key end = success (Accounts.signIn db initial (Accounts.Identity host external name name)
        (Accounts.Session key "nonce" end) (Accounts.Credentials "access" (Just "refresh") (Just expires)
          "api read_repository" (Just "https://provider.example.test/return")))
      decide session decision = Permissions.decide db session [] "revision" "" [decision]
      choice = Permissions.Choice "imported__alias" host "org/site" "git.example.test/org/site" 987
      auditCount = fromOnly <$> success (snapshot (one @() @(Only Int) "SELECT count(*) FROM deployment.access_events" ()))
      pending = success (snapshot (one @() @(Only Int) "SELECT count(*) FROM repository.repository_approvals" ()))
      ddl sql = success (write (onConnection (\c -> void (execute_ c sql))))
  success (Accounts.rememberState db "expired" host now)
  success (Accounts.consumeState db "expired") >>= expect "Expired OAuth state" Nothing
  success (Accounts.rememberState db "fresh" host expires)
  (oneUse,repeatedUse) <- concurrently (success (Accounts.consumeState db "fresh")) (success (Accounts.consumeState db "fresh"))
  expect "Single-use OAuth state" 1 (length (filter (== Just host) [oneUse,repeatedUse]))
  (admin,_) <- loginAs 1 "one" "approval" expires
  (member,_) <- loginAs 2 "two" "ordinary" expires
  Just session <- success (Service.sessionInfo db "approval")
  Just ordinary <- success (Service.sessionInfo db "ordinary")
  Just (_,key) <- success (Accounts.lookupConnection db admin (Just host))
  Just (_,foreignKey) <- success (Accounts.lookupConnection db member (Just host))
  let allow = choice Nothing (Permissions.Allow key 987)
  decide session (choice Nothing (Permissions.Allow key 988)) >>= expect "Reviewed project ID changed" (Left Stale)
  decide ordinary (choice Nothing (Permissions.Allow foreignKey 987)) >>= expect "Ordinary user granting access" (Left Denied)
  decide session (choice Nothing (Permissions.Allow foreignKey 987)) >>= expect "Another user's connection" (Left Denied)
  decide (session {Service.sessionCsrf="wrong"}) allow >>= expect "Changed review token" (Left Denied)
  Permissions.decide db session [(1,2,"other")] "revision" "" [allow] >>= expect "Waiting set changed" (Left Stale)
  void (loginAs 1 "one" "expired" now)
  decide (session {Service.sessionId="expired"}) allow >>= expect "Expired session" (Left Denied)
  success (decide session (choice Nothing (Permissions.RetryLater "choice")))
  pending >>= expect "Pending decision" (Only 1)
  ddl "UPDATE local.provider_queue_state SET state='closed'"
  Accounts.revokeSession db "approval" >>= expect "A sealed copy cannot revoke a session" (Left Denied)
  pending >>= expect "Sealed pending approval retained" (Only 1)
  ddl "UPDATE local.provider_queue_state SET state='open'"
  before <- auditCount
  ddl "ALTER TABLE deployment.access_events ADD CONSTRAINT refuse_audit CHECK(grant_id IS NULL) NOT VALID"
  Left (DatabaseError _ "23514") <- decide session allow
  ddl "ALTER TABLE deployment.access_events DROP CONSTRAINT refuse_audit"
  pending >>= expect "Audit failure preserves pending approval" (Only 1)
  success (Permissions.savedPermissions db) >>= expect "Audit failure rolls back grant" []
  auditCount >>= expect "No partial audit event" before
  (grant,logout) <- concurrently (decide session allow) (Accounts.revokeSession db "approval")
  expect "Logout during review" (Right ()) logout
  success (Accounts.revokeSession db "approval")
  pending >>= expect "Logout discards pending approval" (Only 0)
  decide session allow >>= expect "Revoked session" (Left Denied)
  void (loginAs 1 "one" "fresh" expires)
  Just signedIn <- success (Service.sessionInfo db "fresh")
  case grant of
    Right () -> pure ()
    Left Denied -> success (decide signedIn allow)
    _ -> die ("Unexpected approval outcome " <> show grant)
  auditCount >>= expect "One grant after concurrent logout" (before+1)
  Just saved <- success (Permissions.permission db "imported__alias" host "org/site" "git.example.test/org/site")
  let remove = decide signedIn (choice (Just saved) Permissions.Remove)
  (a,b) <- concurrently remove remove
  unless ((a,b)==(Right (),Left Stale) || (a,b)==(Left Stale,Right ())) $
    die ("Unexpected competing withdrawals " <> show (a,b))
  auditCount >>= expect "One withdrawal" (before+2)
  success (decide signedIn allow)
  remove >>= expect "A previous approval cannot revoke its replacement" (Left Stale)
  success (Permissions.checked db saved False Nothing) >>= expect "Stale access check" False
  let source = Repos.ProjectSource (Repos.Location host 987 "org/site") "main" "https://git.example.test/org/site.git"
      register = success (Repos.saveRegistration db admin "org" "site" "imported__alias" source ("project-"<>T.replicate 48 "a") Nothing)
  ((project,address),(again,againAddress)) <- concurrently register register
  expect "Reviewed alias uses the plan's project" ("org","site","imported__alias")
    (project.projectOrg,project.projectName,project.projectFlakeInput)
  expect "Registration retains webhook address" (project.projectId,address) (again.projectId,againAddress)
  prepared <- success (Hooks.prepare db admin (Just project.projectId) host 987 "candidate" address)
  repeated <- success (Hooks.prepare db admin (Just project.projectId) host 987 "other" address)
  unless (prepared.secret == repeated.secret) (die "Retry replaced the unconfirmed webhook secret.")
  success (Hooks.confirm db repeated 500)
  Hooks.confirm db prepared 501 >>= expect "Stale webhook confirmation" (Left UnexpectedRows)
  success (snapshot (one @() @(Only Bool) "SELECT EXISTS (SELECT FROM repository.active_reads a \
    \JOIN repository.access_grants g ON (g.provider_id,g.id)=(a.provider_id,a.grant_id) \
    \JOIN repository.sources s ON (s.provider_id,s.consumer_id)=(g.provider_id,g.consumer_id) \
    \JOIN repository.subscriptions h ON (h.provider_id,h.consumer_id)=(s.provider_id,s.consumer_id) \
    \WHERE a.repo_id=987 AND s.valid_until IS NULL AND h.valid_until IS NULL)" ())) >>= expect "Shared consumer" (Only True)
  -- Sign-in can invalidate a webhook update while GitLab is replying.
  -- The retry may use the same connection number and destination.
  let destination = ("org/provider","new.example.test","new.example.test")
      claimUpdate = success (Hooks.nextUpdate db destination)
  Just old <- claimUpdate
  void (loginAs 1 "one" "renew-hook" expires)
  success (Hooks.finishUpdate db old (Left (False,"HTTP 401")))
  Just retry <- claimUpdate
  success (Hooks.finishUpdate db old (Right ()))
  success (Hooks.finishUpdate db retry (Left (False,"HTTP 403")))
  [(_,_,_,problem)] <- success (Hooks.pendingUpdates db destination)
  expect "Only the current webhook attempt can record a result" (Just "HTTP 403") problem
  void (loginAs 1 "one" "retry-hook" expires)
  Just final <- claimUpdate
  success (Hooks.finishUpdate db final (Right ()))
  success (Hooks.pendingUpdates db destination) >>= expect "Confirmed webhook address" []
  putStrLn "OAuth state, access review, revocation, audit rollback and webhook registration passed."


overlap :: IO ()
overlap = do
  let system = E.Target "node-a" "system"
      app = E.Target "node-a" "shop"
      paths = [(app,"/nix/store/shop"),(system,"/nix/store/os")]
      prepare work = success (write (record work (E.DeploymentPlanned "/nix/store/provider" Nothing [app,system]) paths Nothing))
      inspect work t path = success (write (record work (E.ProfileInspected t (Just path)) [] Nothing))
      finish work = finishRequest db (workClaim work) (Succeeded "Shared.")
  Ready work <- success (claimNext db)
  prepare work
  inspect work app "/nix/store/shop"
  inspect work system "/nix/store/different"
  shareTargets db work [app,system] >>= expect "Partially matching outputs" (Left Incomplete)
  success (snapshot (one @() @(Only Int) "SELECT count(*) FROM deployment.fulfilments" ())) >>= expect "No partial credit" (Only 0)
  inspect work system "/nix/store/os"
  let Claim p op _ _ _ = workClaim work
      policy value = success (write (change "UPDATE deployment.deployments SET verification_policy=? WHERE provider_id=? AND operation_id=?"
                                      (value :: T.Text,p,op)))
  policy "stricter"
  shareTargets db work [app,system] >>= expect "A stricter review requires fresh evidence" (Left Incomplete)
  success (reusable db work) >>= expect "Plan fresh work for stricter checks" []
  policy "required"
  success (reusable db work) >>= expect "Offer both matching targets" 2 . length
  success (shareTargets db work [app,system])
  success (finish work) >>= expect "All requirements shared" Completed
  Created _ <- success (submit (RequestId "redeploy") (V.Deploy Nothing V.Fleet))
  Ready later <- success (claimNext db)
  prepare later
  inspect later app "/nix/store/shop"
  inspect later system "/nix/store/os"
  shareTargets db later [app,system] >>= expect "Deliberate redeployment" (Left Incomplete)
  finish later >>= expect "Missing evidence" (Left Incomplete)
  void (success (finishRequest db (workClaim later) (Failed "Stopped.")))
  -- A profile deployment confirms the application without updating DNS.
  -- It can cover another profile request, but cannot cover a whole server.
  Created _ <- success (submit (RequestId "profile-alone") profileTask)
  Created _ <- success (submit (RequestId "needs-dns") (V.Deploy Nothing V.Fleet))
  Created _ <- success (submit (RequestId "same-profile") profileTask)
  Ready profile <- success (claimNext db)
  let store = "/nix/store/provider"
      save e = success (write (record profile e [] Nothing))
  success (write (record profile (E.DeploymentPlanned store Nothing [app]) [(app,"/nix/store/shop")] Nothing))
  success (confirmPublication db profile (workRevision profile))
  success (write (record profile E.DeploymentStarted [] (Just (store,3))))
  mapM_ save [E.ActivationStarted app,E.Activated app,E.VerificationFinished app E.ChecksPassed,E.TargetConfirmed app]
  success (finish profile) >>= expect "Profile confirmed" Completed
  Ready fleet <- success (claimNext db)
  success (reusable db fleet) >>= expect "Server deployment still needs DNS" []
  success (write (record fleet (E.DeploymentPlanned store Nothing [app]) [(app,"/nix/store/shop")] Nothing))
  inspect fleet app "/nix/store/shop"
  shareTargets db fleet [app] >>= expect "Locked fleet reuse still needs DNS" (Left Incomplete)
  void (success (finishRequest db (workClaim fleet) (Failed "Stopped.")))
  Ready same <- success (claimNext db)
  success (reusable db same) >>= expect "Profile-only deployment can share the check" [app]
  void (success (finishRequest db (workClaim same) (Failed "Stopped.")))
  putStrLn "Only complete overlapping work received shared credit."

holds :: IO ()
holds = do
  let first = RequestId "cleanup"
      second = RequestId "waiting"
  Created _ <- success (submit first (V.Preview V.Fleet))
  Created _ <- success (submit second (V.Preview V.Fleet))
  Ready work <- success (claimNext db)
  let c = workClaim work
  appendMessage db c "Cleaning up" >>= expect "Worker output" (Right ())
  void (commit db "cleanup failure" "deployment.holds"
    (finishRequest db c (CleanupFailed "Clean the checkout.")))
  Idle <- success (claimNext db)
  before <- success (followRequest db login1 first 0)
  commit db "release cleanup" "deployment.holds" (releaseCleanup db login1 first)
  success (followRequest db login1 first 0) >>= expect "Cleanup result remains terminal" before
  appendMessage db c "Late" >>= expect "Late worker output" (Left Stale)
  Ready waiting <- success (claimNext db)
  expect "Next after cleanup" second (workRequest waiting)
  void (success (finishRequest db (workClaim waiting) (Succeeded "Completed.")))
  Created _ <- success (submit (RequestId "revoked") V.Prepare)
  success (write (change "UPDATE identity.provider_memberships SET role='user' WHERE role='admin'" ()))
  Idle <- success (claimNext db)
  success (followRequest db login1 (RequestId "revoked") 0) >>= expect "Access withdrawn" [V.Missing]
  success (write (change "UPDATE identity.provider_memberships SET role='admin' WHERE role='user'" ()))
  [V.Finished False _] <- success (followRequest db login1 (RequestId "revoked") 0)
  putStrLn "Cleanup blocked other work and revoked membership prevented execution."

deliveries :: IO ()
deliveries = do
  let hash = T.replicate 40 "a"
  project <- Automatic.register
  let checkQueue consumer name = do
        hook <- success (Auto.subscribe db login1 consumer name "https://service.test/hook" "reference" True)
        let push key = Auto.receiveDelivery db hook (Auto.Push key "refs/heads/main" Nothing (Just hash))
            receive = success . push
        [scheduled] <- commit db ("receive " <> show name) "deployment.delivery_operations" (push "d1")
        receive "d1" >>= expect "Duplicate delivery" []
        success (Auto.recordPublisher db (Auto.Local hash))
        Nothing <- success (Auto.claimDelivery db scheduled hash)
        success (Auto.recordPublisher db (Auto.Service hash))
        let withoutLink op = do
              (provider,delivery,sub) <- success $ write $ one "DELETE FROM deployment.delivery_operations WHERE operation_id=? \
                \RETURNING provider_id,delivery_id,subscription_id" (Only op)
              Left Incomplete <- Auto.claimDelivery db op hash
              success $ write $ change "INSERT INTO deployment.delivery_operations(provider_id,delivery_id,subscription_id,operation_id) \
                \VALUES (?,?,?,?)" (provider :: Provider,delivery :: Delivery,sub :: Subscription,op)
        withoutLink scheduled
        let attempt = success (Auto.claimDelivery db scheduled hash)
        interrupt db ("automatic initial claim " <> show name) "local.worker_runs"
          (Auto.claimDelivery db scheduled hash)
        claims <- concurrently attempt attempt
        original <- case claims of
          (Just oneClaim,Nothing) -> pure oneClaim
          (Nothing,Just oneClaim) -> pure oneClaim
          _ -> die "Expected one worker to claim the delivery."
        case consumer of
          Repos.ProjectConsumer current -> do
            Repos.retireProject db login1 current >>= expect "Retire while claimed" (Left Conflict)
            Repos.changeProjectSource db login1 current (Automatic.source { Repos.branch = "replacement" }) >>= expect "Replace while claimed" (Left Conflict)
          _ -> pure ()
        let permit = case consumer of
              Repos.ProviderConsumer -> Admin.retryFleet db login1
              Repos.ProjectConsumer _ -> Admin.retryProjects db login1
            checkDeadline delivery = do
              let op = Auto.deliveryOperation delivery
              Only delayed <- success $ snapshot $ one "SELECT o.eligible_at>now() AND o.eligible_at=coalesce(q.available_at,f.retry_at) \
                \FROM deployment.operations o JOIN deployment.scheduled_checks s ON (s.provider_id,s.operation_id)=(o.provider_id,o.id) \
                \LEFT JOIN deployment.webhook_events q ON (q.provider_id,q.id)=(s.provider_id,s.queue_number) \
                \LEFT JOIN deployment.provider_branch_deployment f ON f.provider_id=s.provider_id AND s.queue_number IS NULL \
                \WHERE o.id=?" (Only op)
              expect "Operation and queue share the deadline" True delayed
              success (Worker.restart db)
              success (Worker.poll db) >>= \case
                Nothing -> pure ()
                Just (Worker.Poll _ Nothing Nothing) -> pure ()
                _ -> die "The worker selected an automatic retry before its deadline."
              Nothing <- success (Auto.claimDelivery db op hash)
              commit db ("administrator retry " <> show name) "deployment.operations" permit
                >>= expect "Administrator brought the retry forward" True
        void (success (Auto.details db original "org/provider"))
        [] <-
          commit db ("automatic retry " <> show name) "deployment.attempts" (Auto.reschedule db original Auto.Temporary "Try again" "")
        checkDeadline original
        withoutLink (Auto.deliveryOperation original)
        Just retry <-
          commit db ("automatic reclaim " <> show name) "local.worker_runs" (Auto.claimDelivery db (Auto.deliveryOperation original) hash)
        Auto.finish db original Auto.Deployed >>= expect "Stale delivery" (Left Stale)
        -- A result is written after closing the attempt, before retiring
        -- the queue. Interrupt that write for each kind of delivery.
        let ddl sql = success $ write $ void $ onConnection $ \conn -> execute_ conn sql
        before <- counts
        ddl "ALTER TABLE deployment.events ADD CONSTRAINT interrupt_completion CHECK(event_type<>'result') NOT VALID"
        Left (DatabaseError _ "23514") <- Auto.finish db retry Auto.Deployed
        ddl "ALTER TABLE deployment.events DROP CONSTRAINT interrupt_completion"
        counts >>= expect "Failed completion changed the attempt or event stream" before
        Nothing <- success (Auto.claimDelivery db (Auto.deliveryOperation retry) hash)
        [later] <- receive "d2"
        commit db ("automatic finish " <> show name) "deployment.attempt_inputs"
          (Auto.finish db retry Auto.Deployed)
          >>= expect "First delivery" Completed
        success (Auto.finish db retry Auto.Deployed) >>= expect "Lost completion reply" AlreadyFinished
        Auto.finish db retry Auto.Unchanged >>= expect "Conflicting automatic result" (Left Conflict)
        Auto.finish db original Auto.Deployed >>= expect "Replay through a superseded attempt" (Left Stale)
        Nothing <- success (Auto.claimDelivery db scheduled hash)
        Just next <- success (Auto.claimDelivery db later hash)
        let queue = case consumer of
              Repos.ProjectConsumer _ -> "deployment.webhook_events"
              Repos.ProviderConsumer -> "deployment.provider_branch_deployment"
        commit db ("retire queue " <> show name) queue (Auto.finish db next Auto.Deployed)
          >>= expect "Newer push" Completed
        let pollQueue = success (Auto.pollDeliveries db)
        forM_ ["before","after"] $ \position -> do
          [first] <- receive (position <> "-original")
          Just running <- success (Auto.claimDelivery db first hash)
          void (success (Auto.details db running "org/provider"))
          let failAttempt = success (Auto.reschedule db running Auto.Temporary "Retry this generation." "")
              newer = receive (position <> "-newer")
          [queued] <- if position == "before" then newer <* failAttempt else failAttempt >> newer
          pollQueue >>= expect "A newer push cannot bypass the retry delay" []
          checkDeadline running
          pollQueue >>= expect "Retry retains priority" [Auto.deliveryOperation running]
          Nothing <- success (Auto.claimDelivery db queued hash)
          Just nextPoll <- success (Worker.poll db)
          Just resumed <- success (Auto.claimChecked db nextPoll hash)
          expect "The worker resumed the original operation" (Auto.deliveryOperation running) (Auto.deliveryOperation resumed)
          void (success (Auto.finish db resumed Auto.Deployed))
          pollQueue >>= expect "Preserve the newer generation" [queued]
          Just remaining <- success (Auto.claimDelivery db queued hash)
          void (success (Auto.finish db remaining Auto.Deployed))
        op <- success (Auto.scheduleCheck db consumer hash)
        Just direct <- success (Auto.claimDelivery db op hash)
        success (Auto.finish db direct Auto.Deployed) >>= expect "Initial check" Completed
        Only saved <- success $ snapshot $ one "SELECT c.kind FROM deployment.deployments d JOIN repository.consumers c \
          \ON (c.provider_id,c.id)=(d.provider_id,d.initiating_consumer_id) WHERE d.operation_id=?" (Only op)
        expect "Origin survives completion" name saved
        outdated <- success (Auto.scheduleCheck db consumer hash)
        [changed] <- receive "new-branch"
        let revision = T.replicate 40 "b"
        success (Auto.recordPublisher db (Auto.Service revision))
        Nothing <- success (Auto.claimDelivery db outdated revision)
        pollQueue >>= expect "New revision supersedes unstarted service check" [changed]
        Just replacement <- success (Auto.claimDelivery db changed revision)
        void (success (Auto.finish db replacement Auto.Deployed))
        success (Auto.recordPublisher db (Auto.Service hash))
  checkQueue (Repos.ProjectConsumer project) "project"
  checkQueue Repos.ProviderConsumer "provider"
  -- Replacing a pending initial registration releases its existing retry.
  Only registration <- success $ snapshot $ one "SELECT registration_number FROM repository.projects WHERE id=?" (Only project)
  let register revision = success (Pub.queueRegistration db registration hash revision D.PublishOnly)
  register (T.replicate 40 "c")
  Just firstPoll <- success (Worker.poll db)
  Just initial <- success (Auto.claimChecked db firstPoll hash)
  void (success (Auto.details db initial "org/provider"))
  [] <- success (Auto.reschedule db initial Auto.Temporary "Review the registration." "")
  register (T.replicate 40 "d")
  Just secondPoll <- success (Worker.poll db)
  Just amended <- success (Auto.claimChecked db secondPoll hash)
  expect "Registration keeps its operation" (Auto.deliveryOperation initial) (Auto.deliveryOperation amended)
  void (success (Auto.finish db amended Auto.Deployed))
  let push hook name revision = success (Auto.receiveDelivery db hook (Auto.Push name "refs/heads/main" Nothing (Just revision)))
      lookupHook name = fromOnly <$> success (snapshot (one "SELECT id FROM repository.webhooks WHERE external_hook_id=?" (Only (name :: T.Text))))
      pendingChecks = success (Auto.pollDeliveries (database "" (Just "fixture")))
  application <- lookupHook "project"
  fleet <- lookupHook "provider"
  [covered] <- push application "covered" hash
  [scheduled] <- push fleet "fleet" hash
  pendingChecks >>= expect "Restart sees both checks" [covered,scheduled]
  Just projectClaim <- success (Auto.claimDelivery db covered hash)
  Auto.ProjectPush key generation _ _ _ _ <- success (Auto.details db projectClaim "org/provider")
  let base = T.replicate 40 "c"
  success (Pub.saveProposal db (Auto.deliveryClaim projectClaim) base hash D.WholeFleet)
  [] <- success (Auto.reschedule db projectClaim Auto.Temporary "Review hostnames." "")
  success (Handoff.approve db base) >>= expect "Another revision cannot release a retry" False
  Nothing <- success (Auto.claimDelivery db (Auto.deliveryOperation projectClaim) hash)
  success (Handoff.approve db hash) >>= expect "A matching approval releases the retry" True
  Just published <- success (Auto.claimDelivery db (Auto.deliveryOperation projectClaim) hash)
  void (success (Auto.details db published "org/provider"))
  success (Pub.commitProposal db (Auto.deliveryClaim published) "org/provider" "refs/heads/main" base hash)
  [] <- success (Auto.reschedule db published Auto.Temporary "Retry the published project." "")
  Just fleetClaim <- success (Auto.claimDelivery db scheduled hash)
  [newer] <- push application "later" (T.replicate 40 "b")
  let finishFleet n revision = Auto.finish db fleetClaim (Auto.DeployedWithFleet key n revision)
  finishFleet generation (T.replicate 40 "b") >>= expect "Mismatched project revision" (Left Conflict)
  finishFleet (generation+1) hash >>= expect "Mismatched project generation" (Left Conflict)
  commit db "fleet covers project" "deployment.delivery_decisions" (finishFleet generation hash)
    >>= expect "Covered project" Completed
  success (finishFleet generation hash) >>= expect "Replayed fleet" AlreadyFinished
  finishFleet generation (T.replicate 40 "b") >>= expect "Different revision on replay" (Left Conflict)
  finishFleet (generation+1) hash >>= expect "Different replay" (Left Conflict)
  pendingChecks >>= expect "Only newer push stays queued" [newer]
  Just next <- success (Auto.claimDelivery db newer hash)
  void (success (Auto.finish db next Auto.Deployed))
  pendingChecks >>= expect "Empty queue" []
  [obsolete] <- push application "old-source" hash
  success (Repos.changeProjectSource db login1 project (Automatic.source { Repos.branch = "replacement" }))
  Nothing <- success (Auto.claimDelivery db obsolete hash)
  pendingChecks >>= expect "Old source retired" []
  void (success (Auto.subscribe db login1 (Repos.ProjectConsumer project) "project" "https://service.test/hook" "reference" True))
  putStrLn "Automatic checks, competing workers, retry, newer pushes and both queue scopes passed."

sshReviews :: IO ()
sshReviews = do
  success $ write $ change "INSERT INTO identity.sessions(user_id,session_key,csrf_token,expires_at) \
    \SELECT user_id,'test-session','csrf',now()+interval '1 hour' FROM identity.accounts WHERE login_number=1" ()
  Created operation <- success (submit (RequestId "keys") profileTask)
  Ready work <- success (claimNext db)
  let connection = SSH.Connection "node-a" "root@node-a" ["-o","BatchMode=yes"]
      trusted = SSH.Connection "node-b" "root@node-b" []
      offer name = SSH.Offer "node-a" 22 "ed25519" name name (T.replicate 64 name)
  hold <-
    commit db "SSH wait" "deployment.holds" (SSH.pauseForApproval db (workClaim work) (connection :| [trusted]) "Check the host key.")
  Idle <- success (claimNext db)
  scope <- success (SSH.scope db connection)
  let compareKeys name = SSH.compareOffers db connection scope (pure (offer name))
      compareKey name = do
        commit db ("compare SSH " <> show name) "deployment.ssh_reviews" (compareKeys name Nothing)
        success $ snapshot $ fromOnly <$> one "SELECT id FROM deployment.reviews WHERE hold_id=? AND subject_digest=decode(?,'hex')"
          (hold,T.replicate 64 name)
      decide key name = SSH.decideKey db "test-session" hold key (T.replicate 64 name)
  first <- compareKey "a"
  -- Model a repository access review outstanding on the same request.
  let Claim provider _ _ _ _ = workClaim work
      compete = concurrently (success (claimNext db)) (success (claimNext db))
  Only access <- success $ write $ one "INSERT INTO deployment.holds(provider_id,operation_id,reason) \
    \VALUES (?,?,'repository') RETURNING id" (provider,operation)
  (Idle,Idle) <- compete
  success $ write $ do
    Only actor <- one "SELECT user_id FROM identity.accounts WHERE login_number=1" ()
    releaseHold provider actor operation access
  (Idle,Idle) <- compete
  second <- compareKey "b"
  decide first "a" SSH.Approve >>= expect "Superseded key" (Left Stale)
  commit db "SSH Reject" "deployment.review_decisions" (decide second "b" SSH.Reject)
  decide second "b" SSH.Approve >>= expect "Rejected key" (Left Stale)
  third <- compareKey "c"
  commit db "SSH Cancel" "deployment.review_decisions" (decide third "c" SSH.Cancel)
  decide third "c" SSH.Approve >>= expect "Cancelled key" (Left Stale)
  SSH.resumeConnected db hold [connection,trusted] >>= expect "No approval" (Left Denied)
  compareKeys "d" (Just ("missing-session",T.replicate 64 "d")) >>= expect "Unknown reviewer" (Left Denied)
  let approve = compareKeys "d" (Just ("test-session",T.replicate 64 "d"))
  interrupt db "compare and approve SSH" "deployment.ssh_reviews" approve
  commit db "SSH Approve" "deployment.review_decisions" approve
  SSH.resumeConnected db hold [SSH.Connection "node-a" "other" [],trusted] >>= expect "Changed connection" (Left Stale)
  SSH.resumeConnected db hold [connection] >>= expect "Missing sign-in on trusted server" (Left Stale)
  commit db "resume SSH" "deployment.holds" (SSH.resumeConnected db hold [connection,trusted])
  resumed <- compete >>= \case
    (Ready winner,Idle) -> pure winner
    (Idle,Ready winner) -> pure winner
    _ -> die "Expected one worker to resume the request after both holds cleared."
  expect "Same request after approval" (workRequest work) (workRequest resumed)
  void (success (finishRequest db (workClaim resumed) (Failed "Stopped.")))
  putStrLn "SSH approval rejected superseded keys, old decisions and changed connections."

retainedPath :: FilePath
retainedPath = "/nix/store/retained-hostenv-provider"

retainedTask :: V.Task
retainedTask = V.Deploy (Just "retained-hostenv-provider") (V.Environment "shop" (Just "node-a"))

moveRef :: Moves.MoveRef
moveRef = Moves.MoveRef "copy" (T.replicate 40 "a")

moveCredentials :: T.Text -> Accounts.Credentials
moveCredentials token = Accounts.Credentials token (Just "refresh") Nothing "api" (Just "redirect")

authorise :: Database -> T.Text -> IO ()
authorise site token = do
  expiry <- addUTCTime 600 <$> getCurrentTime
  void $ success $ Accounts.signIn site (Accounts.InitialAdmin "https://git.example.test" "one")
    (Accounts.Identity "git.example.test" 1 "one" "Operator") (Accounts.Session token "csrf" expiry) (moveCredentials token)

moveConnection :: IO (ConnectionId,Int64)
moveConnection = success $ snapshot $ one "SELECT connection_id,renewal_version FROM identity.credentials" ()

beginMoves :: IO ()
beginMoves = do
  let revision = T.replicate 40 "a"
      base = T.replicate 40 "b"
      cancelled = Moves.MoveRef "cancelled" revision
      target = E.Target "node-a" "shop"
      store = "/nix/store/retained"
      begin key ref trigger = do
        (ticket,deadline) <- success $ snapshot $ one "SELECT encode(sha256('ticket'::bytea),'hex'),now()+interval '1 hour'" ()
        (digest,_,paths) <- success (Handoff.history db)
        Just manifest <- pure (Transfer.reviewedManifest (Transfer.Description [(11,store),(10,retainedPath)] (Just 11) [] paths "/nix/store/move" []))
        let movePlan = Moves.MovePlan ref "destination" deadline ticket "proof" digest
            pause = Moves.beginReviewed db trigger "source" base base movePlan manifest
        authorise db key
        (conn,version) <- moveConnection
        withRotation conn version $ \rotation reply -> withAsync pause $ \moving -> do
          waitForLock "Starting a move" moving
          case trigger of
            Moves.ManualMove -> cancel rotation
            _ -> do
              reply Accounts.Uncertain
              wait rotation >>= expect "Lost GitLab reply at move start" Accounts.CheckConnection
          wait moving >>= expect "Unresolved rotation at move start" (Left Incomplete)
        success (Accounts.renew db conn version (\_ -> die "Reused an unresolved token after a move attempt"))
          >>= expect "Keep unresolved token reserved" Accounts.CheckConnection
        authorise db (key <> "-retry")
        interrupt db ("begin move " <> show key) "handoff.moves" pause
        (fresh,n) <- moveConnection
        withRotation fresh n $ \rotation reply -> withAsync pause $ \moving -> do
          waitForLock "Starting a move after signing in" moving
          reply (Accounts.Rotated (moveCredentials "refreshed"))
          wait rotation >>= expect "Renew before moving" Accounts.Renewed
          wait moving >>= expect "Move after renewal" (Right ())
        -- Recover the saved review after a lost reply. Do not start another move.
        pause >>= expect "Already paused" (Left Stale)
        success (Handoff.saved db ref) >>= expect ("Saved move " <> T.unpack key) (manifest,digest)
      expireMove ref observed = Moves.cancelExpired db ref observed "preparing" Nothing
      prepare w path = success $ write $ record w (E.DeploymentPlanned path (Just base) [target]) [(target,"/nix/store/shop")] Nothing
  Created _ <- success (submit (RequestId "cancel-move") (V.Deploy Nothing V.Fleet))
  Ready initial <- success (claimNext db)
  prepare initial "/nix/store/move"
  now <- getCurrentTime
  success (retryAttempt db (workClaim initial) (E.Failure E.Publication "Retry before publishing.") now)
  Ready work <- success (claimNext db)
  prepare work "/nix/store/move"
  begin "cancel-move" cancelled (Moves.OperatorRequest (workClaim work) "cancel-move" Nothing)
  appendMessage db (workClaim work) "stale" >>= expect "Intake paused" (Left Denied)
  Only hook <- success $ snapshot $ one "SELECT id FROM repository.webhooks WHERE external_hook_id='project'" ()
  [] <- success (Auto.receiveDelivery db hook (Auto.Push "cancel" "refs/heads/main" Nothing (Just revision)))
  expireMove cancelled base >>= expect "Ticket has not expired" (Left Stale)
  success $ write $ change "UPDATE local.provider_handoff_source SET deadline=now()-interval '1 second'" ()
  expireMove cancelled revision >>= expect "Wrong cancellation branch" (Left Stale)
  commit db "cancel move" "handoff.moves" (expireMove cancelled base)
  success (expireMove cancelled base)
  replies <- success (followRequest db login1 (RequestId "cancel-move") 0)
  expect "Cancelled result" [False] [ok | V.Finished ok _ <- replies]
  success (Auto.pollDeliveries db) >>= expect "Recheck publisher after cancellation" []
  success (Auto.recordPublisher db (Auto.Service revision))
  [queued] <- success (Auto.pollDeliveries db)
  Just replayed <- success (Auto.claimDelivery db queued revision)
  void (success (Auto.finish db replayed Auto.Deployed))
  expiry <- addUTCTime 600 <$> getCurrentTime
  success (Accounts.registerWorkstation db login1 "moved-device" expiry)
  -- Stop after selecting an exact generation. The next owner must check
  -- the transferred selection before it can release this request.
  Created _ <- success (submitRequest db login1 (RequestId "pinned") (inputs retainedTask) (Selected retainedPath))
  Ready pinned <- success (claimNext db)
  prepare pinned retainedPath
  success (confirmPublication db pinned revision)
  success $ write $ record pinned E.DeploymentStarted [] (Just (retainedPath,10))
  Just stopped <- success (Recovery.interrupted db (workRequest pinned))
  success (Recovery.recoverAttempt db stopped Recovery.Unavailable) >>= expect "Review before moving" Recovery.NeedsReview
  -- A profile request is not authorised to move the fleet. Publish it
  -- first, then retain its unfinished work across a separate manual move.
  Created _ <- success (submit (RequestId "moved-request") profileTask)
  Ready pending <- success (claimNext db)
  prepare pending store
  (digest,_,paths) <- success (Handoff.history db)
  Just manifest <- pure (Transfer.reviewedManifest (Transfer.Description [] Nothing [] paths store []))
  let invalidRequest = Moves.OperatorRequest (workClaim pending) "moved-request" Nothing
      invalidMove = Moves.MovePlan moveRef "destination" expiry "unused" "unused" digest
  Moves.beginReviewed db invalidRequest "source" base base invalidMove manifest >>= expect "A profile cannot move the service" (Left Denied)
  success (confirmPublication db pending revision)
  success $ write $ record pending E.DeploymentStarted [] (Just (store,11))
  success (retryAttempt db (workClaim pending) (E.Unavailable "Retry the profile.") now)
  begin "manual" moveRef Moves.ManualMove
  void (success (Reports.currentAudience db (Reports.Workstation "moved-device")))
  putStrLn "Move pause, cancellation, replay and buffered delivery passed."

-- Hold the insert after earlier changes in the receipt transaction. Observe
-- both servers while it waits, then disconnect just that writer and recheck.
interruptReceipt :: Database -> Query -> IO (Either Problem a) -> IO () -> IO ()
interruptReceipt storage lock writer observe = do
  start <- newEmptyMVar
  withAsync (takeMVar start >> writer) $ \worker -> do
    success $ runWrite storage "Interrupt receipt writer" $ do
      void $ onConnection $ \c -> execute_ c lock
      liftIO (putMVar start ())
      let blocked 0 = liftIO $ die ("No receipt writer blocked by " <> show lock)
          blocked n = rows "SELECT pid FROM pg_locks WHERE NOT granted AND mode='RowExclusiveLock' \
                           \AND pg_backend_pid()=ANY(pg_blocking_pids(pid))" () >>= \case
            [] -> liftIO (threadDelay 10000) >> blocked (n-1)
            [Only pid] -> pure (pid :: Int)
            _ -> liftIO $ die "Multiple blocked receipt writers"
      pid <- blocked (500 :: Int)
      liftIO observe
      Only stopped <- one "SELECT pg_terminate_backend(?,5000)" (Only pid)
      liftIO $ expect "Receipt writer disconnected" True stopped
    Left DatabaseError{} <- wait worker
    observe

transfer :: IO ()
transfer = do
  let destination = database "dbname=restored" (Just "fixture")
      alter = success . runWrite destination "Change restored fixture"
      check = success . readSnapshot destination "Check restored fixture"
  let currentToken = check $ one "SELECT identity.pgp_sym_decrypt(access_token,current_setting('hostenv.credential_key')) \
        \FROM identity.credentials JOIN identity.connection_periods USING(connection_id) WHERE revoked_at IS NULL" ()
      receiveGrants = Moves.importCredentials destination moveRef
      revision = T.replicate 40 "a"
  (ticket,proof) <- success $ snapshot $ one "SELECT token_hash,encode(sha256(ownership_proof::bytea),'hex') FROM local.provider_handoff_source" ()
  success (Moves.staged db moveRef "ticket")
  alter $ change "UPDATE local.provider_handoff_destination SET ownership_hash='wrong'" ()
  success (Handoff.ticket destination moveRef ticket (Just proof)) >>= expect "Reject mismatched owner before push" Nothing
  alter $ change "UPDATE local.provider_handoff_destination SET ownership_hash=?" (Only proof)
  success (Handoff.ticket destination moveRef ticket (Just proof)) >>= expect "Reserved owner" (Just False)
  Moves.readyCopy destination moveRef "/nix/store/wrong" >>= expect "Wrong generation" (Left Stale)
  success (Moves.readyCopy destination moveRef "/nix/store/move")
  success (Handoff.beginPublication db moveRef ticket (T.replicate 40 "b"))
  Moves.cancelExpired db moveRef (T.replicate 40 "b") "preparing" Nothing >>= expect "Publication prevents cancellation" (Left Stale)
  success (Moves.publishMove db moveRef revision)
  success (Moves.publishMove db moveRef revision)
  prior <- success (Moves.credentials db)
  authorise db "renewed"
  renewed <- success (Moves.credentials db)
  alter $ change "UPDATE identity.credentials SET scopes='changed'" ()
  Left CopyChanged{} <- receiveGrants renewed
  Left CopyChanged{} <- withBinaryFile "archive" ReadMode (restoreSnapshot destination "copy" revision)
  alter $ change "UPDATE identity.credentials SET scopes='api'" ()
  success (receiveGrants renewed)
  success (receiveGrants prior)
  currentToken >>= expect "Older credential ignored" (Only ("renewed" :: T.Text))
  -- The two servers close the same active period at different times.
  Only started <- check $ one "SELECT authorised_at FROM identity.connection_periods WHERE revoked_at IS NULL" ()
  let revoked = check $ one "SELECT revoked_at FROM identity.connection_periods WHERE authorised_at=?" (Only (started :: UTCTime))
  authorise db "source"
  authorise destination "destination"
  Only closed <- revoked
  success (Moves.credentials db) >>= success . receiveGrants
  currentToken >>= expect "Destination authorisation wins on a tie" (Only ("destination" :: T.Text))
  Only hook <- success $ snapshot $ one "SELECT id FROM repository.webhooks WHERE external_hook_id='project'" ()
  let buffer = Auto.receiveDelivery db hook (Auto.Push "buffered" "refs/heads/main" Nothing (Just (T.replicate 40 "b")))
  success buffer >>= expect "Buffered" []
  success buffer >>= expect "Duplicate while buffering" []
  Left Denied <- Moves.issueReceipt db moveRef "another-ticket"
  success $ write $ change "UPDATE local.provider_handoff_source SET deadline=now()-interval '1 second'" ()
  Left Denied <- Moves.issueReceipt db moveRef "ticket"
  success $ write $ change "UPDATE local.provider_handoff_source SET deadline=now()+interval '1 hour'" ()
  authorise db "newer source"
  let issue = Moves.issueReceipt db moveRef "ticket"
      sourceState expected = success (snapshot $ one
        "SELECT mode,ownership_epoch,state,phase,consumed_at IS NOT NULL,(SELECT count(*) FROM handoff.receipts) \
        \FROM local.authority a JOIN local.transfer_credentials USING(provider_id,move_id) \
        \JOIN handoff.moves m ON (a.provider_id,a.installation_id,a.move_id)=(m.provider_id,m.source_installation_id,m.id) \
        \CROSS JOIN local.provider_queue_state CROSS JOIN local.provider_handoff_source WHERE revoked_at IS NULL" ())
        >>= expect "Source ownership" (expected :: (T.Text,Int,T.Text,T.Text,Bool,Int))
      destinationState expected = check (one
        "SELECT mode,ownership_epoch,state,receipt_received,(SELECT count(*) FROM handoff.receipts) \
        \FROM local.authority a JOIN handoff.moves m ON (a.provider_id,a.installation_id,a.move_id)=(m.provider_id,m.destination_installation_id,m.id) \
        \CROSS JOIN local.provider_queue_state CROSS JOIN local.provider_handoff_destination" ())
        >>= expect "Destination ownership" (expected :: (T.Text,Int,T.Text,Bool,Int))
      transferred queue = sourceState ("retired",1,queue,"transferred",True,1)
      receiving queue = destinationState ("receiving",2,queue,True,1)
      paused = do
        destinationState ("paused",1,"closed",False,0)
        currentToken >>= expect "Retain the destination authorisation" (Only "destination")
  interruptReceipt db "LOCK TABLE handoff.receipts IN SHARE MODE" issue $ do
    sourceState ("buffering",1,"buffering","published",False,0)
    paused
  original <- success issue
  transferred "buffering"
  success $ write $ change "UPDATE local.provider_handoff_source SET deadline=now()-interval '1 second'" ()
  receipt <- success issue
  unless (Moves.receiptFields original == Moves.receiptFields receipt) (die "Replaying the transfer changed its receipt")
  grants <- success (Moves.credentials db)
  let accept = Moves.rememberReceipt destination moveRef (Moves.receiptFields receipt) grants
  interruptReceipt destination "LOCK TABLE local.provider_worker IN SHARE MODE" accept $ do
    transferred "buffering"
    paused
  alter $ change "UPDATE identity.credentials SET scopes='changed'" ()
  Left CopyChanged{} <- accept
  alter $ change "UPDATE identity.credentials SET scopes='api'" ()
  paused
  success accept
  receiving "closed"
  success accept
  receiving "closed"
  currentToken >>= expect "New source authorisation supersedes the active destination period" (Only "newer source")
  revoked >>=
    expect "Keep the recorded revocation on the destination" (Only (closed :: UTCTime))
  success (Handoff.cutover destination) >>= expect "No intake before the profile switch" "closed"
  let select = Moves.selectMove destination moveRef "/nix/store/move"
  Moves.selectMove destination moveRef "/nix/store/wrong" 12 >>= expect "Wrong selection" (Left UnexpectedRows)
  select 11 >>= expect "Cannot reuse an earlier profile number" (Left Conflict)
  alter $ change "UPDATE identity.credentials SET scopes='changed'" ()
  Left CopyChanged{} <- select 12
  alter $ change "UPDATE identity.credentials SET scopes='api'" ()
  success (select 12)
  success (Handoff.cutover destination) >>= expect "Selection permits forwarded deliveries" "receiving"
  Only bufferedId <- success (snapshot (one "SELECT delivery_id FROM local.forwarding_queue WHERE external_delivery_id='buffered'" ()))
  let during = Auto.Push "during" "refs/heads/main" Nothing (Just revision)
  [] <- success (Auto.receiveDelivery db hook during)
  [_] <- success (Auto.receiveDelivery destination hook during)
  let refOnly = Auto.Push "ref-only" "refs/heads/main" Nothing Nothing
  [] <- success (Auto.receiveDelivery db hook refOnly)
  [_] <- success (Auto.receiveDelivery destination hook refOnly)
  success (Moves.closeEndpoint db moveRef receipt)
  success (Moves.closeEndpoint db moveRef receipt)
  Auto.receiveDelivery db hook during >>= expect "Closed old endpoint" (Left Denied)
  Left Incomplete <- Moves.finishForwarding db moveRef
  [forward,duplicate,branchOnly] <- success (Auto.pendingForwards db)
  void (success (Auto.acceptForward destination branchOnly))
  success (Auto.acceptForward destination branchOnly) >>= success . Auto.acknowledgeForward db
  ack <- success (Auto.acceptForward destination duplicate)
  success (Auto.acknowledgeForward db ack)
  void (success (Auto.acceptForward destination forward))
  acknowledgement <- success (Auto.acceptForward destination forward)
  success (Auto.acknowledgeForward db acknowledgement)
  success (Auto.acknowledgeForward db acknowledgement)
  [] <- success (Auto.pendingForwards db)
  check (one "SELECT id FROM repository.deliveries WHERE external_delivery_id='buffered'" ()) >>= expect "Forwarded identity" (Only (bufferedId :: Delivery))
  check (one "SELECT count(*) FROM repository.deliveries WHERE external_delivery_id='buffered'" ()) >>= expect "One delivery" (Only (1 :: Int))
  transferred "closed"
  receiving "receiving"
  source <- success (Moves.requireDrained db moveRef)
  let finish = Handoff.finish destination moveRef ticket source "destination"
      retire n = Moves.retireMove destination moveRef revision n "destination" "/checkout"
  retire 12 >>= expect "Cannot retire before the forwarding acknowledgement" (Left Stale)
  success finish
  success (Moves.finishForwarding db moveRef)
  retire 11 >>= expect "Wrong selected link" (Left Stale)
  success (retire 12)
  success (retire 12)
  success finish
  Moves.retireMove destination moveRef revision 12 "destination" "/wrong" >>= expect "Changed checkout on replay" (Left Conflict)
  let movedDevice = Reports.Workstation "moved-device"
  void (success (Reports.currentAudience destination movedDevice))
  success (Accounts.revokeWorkstation destination login1 "moved-device")
  Left Denied <- Reports.currentAudience destination movedDevice
  Left Denied <- Reports.currentAudience db movedDevice
  success (followRequest db login1 (RequestId "moved-request") 0) >>= expect "Retired source" [V.Missing]
  Idle <- success (claimNext destination)
  success (Auto.recordPublisher destination (Auto.Service revision))
  let resume key task path = do
        Ready retry <- success (claimNext destination)
        expect "Same request at destination" key (workRequest retry)
        expect "Same generation" (Just (T.pack path)) (workPin retry)
        expect "Same restricted scope" task (workTask retry)
        let target = E.Target "node-a" "shop"
        success (resumePlan destination retry) >>= expect "Outstanding target" [target]
        forM_ [E.ActivationStarted target,E.Activated target,E.VerificationFinished target E.ChecksPassed,E.TargetConfirmed target] $ \e ->
          alter (record retry e [] Nothing)
        success (finishRequest destination (workClaim retry) (Succeeded "Moved.")) >>= expect "Moved profile" Completed
  resume (RequestId "moved-request") profileTask "/nix/store/retained"
  -- A review raised by the previous owner survives the transfer. Recheck
  -- the receipt when applying an observation obtained before it changed.
  let inspect = success (Recovery.abandoned destination)
      selected path number = Recovery.Observed revision (Recovery.Selected path number)
      active = selected "/nix/store/move" 12
      stale attempt = do
        [] <- inspect
        Recovery.recoverAttempt destination attempt active >>= expect "Changed ownership" (Left Stale)
  [interrupted] <- inspect
  expect "Review the current profile" (Just "/nix/store/move") (Recovery.intendedGeneration interrupted)
  Only acknowledged <- check $ one "SELECT acknowledged_at FROM handoff.receipts" ()
  alter $ change "UPDATE handoff.receipts SET acknowledged_at=NULL" ()
  stale interrupted
  alter $ change "UPDATE handoff.receipts SET acknowledged_at=?" (Only (acknowledged :: UTCTime))
  [restored] <- inspect
  Only owner <- check $ one "SELECT source_installation_id FROM handoff.moves WHERE handoff_id='copy'" ()
  alter $ do
    change "INSERT INTO handoff.installations(provider_id,server_name) SELECT provider_id,'wrong' FROM local.authority" ()
    change "UPDATE handoff.moves SET source_installation_id=(SELECT id FROM handoff.installations WHERE server_name='wrong') \
      \WHERE handoff_id='copy'" ()
  stale restored
  alter $ change "UPDATE handoff.moves SET source_installation_id=? WHERE handoff_id='copy'" (Only (owner :: Installation))
  [verified] <- inspect
  let reconcile = Recovery.recoverAttempt destination verified
  success (reconcile (selected retainedPath 10)) >>= expect "Old selection" Recovery.NeedsReview
  Idle <- success (claimNext destination)
  commit destination "recover transferred work" "deployment.holds" (reconcile active)
    >>= expect "Acknowledged transfer" Recovery.RetryOutstanding
  [] <- inspect
  resume (RequestId "pinned") retainedTask retainedPath
  putStrLn "Ownership transfer, receipt replay, changed credentials and renewal order passed."

recover :: IO ()
recover = do
  let key = RequestId "reconcile"
      target = E.Target "node-a" "shop"
      store = "/nix/store/reconcile"
      intended = E.DeploymentPlanned store (Just (T.replicate 40 "b")) [target]
      readAttempt = success (Recovery.interrupted db key)
      decide attempt = Recovery.recoverAttempt db attempt
  Created _ <- success (submit key profileTask)
  Ready initial <- success (claimNext db)
  Just early <- readAttempt
  expect "No publication before planning" Nothing (Recovery.intendedGeneration early)
  commit db "recover before planning" "deployment.attempts" (decide early Recovery.Unavailable)
    >>= expect "Interrupted before planning" Recovery.RetryOutstanding
  Ready work <- success (claimNext db)
  expect "Same deployment" (workRequest initial) (workRequest work)
  success (write (record work intended [(target,"/nix/store/shop")] Nothing))
  Just stale <- readAttempt
  success (appendMessage db (workClaim work) "The push started.")
  decide stale Recovery.Unavailable >>= expect "Newer event invalidates observation" (Left Stale)
  Just started <- readAttempt
  commit db "uncertain recovery" "deployment.holds" (decide started Recovery.Unavailable)
    >>= expect "Failed lookup" Recovery.NeedsReview
  Idle <- success (claimNext db)
  let Claim p op _ _ _ = workClaim work
  Only separate <- success $ write $ one "INSERT INTO deployment.holds(provider_id,operation_id,reason) \
    \VALUES (?,?,'operator') RETURNING id" (p,op)
  Just held <- readAttempt
  let observe path = Recovery.Observed (workRevision work) (Recovery.Selected path 9)
  success (decide held (observe "/nix/store/other")) >>= expect "Changed selection" Recovery.NeedsReview
  commit db "recover selection" "deployment.selections" (decide held (observe store))
    >>= expect "Verified selection" Recovery.RetryOutstanding
  recovered <- success (foldProgress db (flip (:)) [])
  expect "Recovered selection" [E.DeploymentStarted,intended] (take 2 recovered)
  replies <- success (followRequest db login1 key 0)
  expect "One recovered selection message" [E.describeEvent E.DeploymentStarted]
    [msg | V.Progress _ msg <- replies,msg == E.describeEvent E.DeploymentStarted]
  decide held (observe store) >>= expect "Recovery already committed" (Left Stale)
  Idle <- success (claimNext db)
  success $ write $ do
    (_,released) <- event p op Nothing "released"
    change "UPDATE deployment.holds SET released_at=clock_timestamp(),resolution_sequence=? WHERE provider_id=? AND id=? \
      \AND recovery_sequence IS NULL AND released_at IS NULL" (released,p,separate :: Hold)
  Ready retry <- success (claimNext db)
  expect "Original generation" (Just (T.pack store)) (workPin retry)
  void (success (finishRequest db (workClaim retry) (Failed "Stopped.")))
  putStrLn "Interrupted push and selection held until verified. Stale recovery refused."

-- Advance past the snapshot cache on each observation without sleeping.
watchClient :: Reports.Viewer -> IO (IO V.Snapshot -> Maybe T.Text -> IO (Either Problem [V.Reply]))
watchClient viewer = do
  feed <- Subscription.new
  ticks <- newMVar 0
  let clock = modifyMVar ticks (\n -> pure (n+1000000000,n))
      access = ExceptT (Reports.currentAudience db viewer)
  pure $ \load cursor -> do
    replies <- newMVar []
    result <- runExceptT $ Subscription.publish clock feed access (liftIO load) cursor $ \reply ->
      modifyMVar_ replies (pure . (reply:))
    sent <- reverse <$> readMVar replies
    case result of
      Left issue -> expect "No unauthorised replies" [] sent >> pure (Left issue)
      Right _ -> pure (Right sent)

reporting :: IO ()
reporting = do
  let browser = Reports.BrowserSession "test-session"
      query viewer = runExceptT $ Subscription.authorised (ExceptT (Reports.currentAudience db viewer)) $ do
        Reports.Dashboard n projects _ _ _ profiles requests _ <-
          ExceptT (Reports.dashboard db True 0 (\() _ _ -> ()) ())
        pure (n,[(p.projectOrg,p.projectName) | (p,_) <- projects],profiles,
              [(RequestId k,kind,result) | Reports.RequestLine k _ kind _ _ _ _ result _ _ _ <- requests])
  (position,projects,profiles,requests) <- success (query browser)
  Only number <- success $ snapshot $ one "SELECT last_number FROM deployment.change_counters" ()
  expect "Report cursor" number position
  unless (elem (job,"deploy","Completed") requests) $
    die "The report lost the original deployment outcome."
  unless (elem ("org","app") projects && not (null profiles)) $
    die "Check the registered projects and server profiles in this report."
  expires <- addUTCTime 600 <$> getCurrentTime
  success (Accounts.registerWorkstation db login1 "workstation" expires)
  let expiry = success $ snapshot $ one "SELECT expires_at FROM identity.workstations WHERE device='workstation'" ()
      queue state = success $ write $ change "UPDATE local.provider_queue_state SET state=?" (Only (state :: T.Text))
  Only before <- expiry
  queue "buffering"
  success (Service.workstation db "workstation") >>= expect "Read workstation during transfer" [1]
  expiry >>= expect "No renewal while copying" (Only (before :: UTCTime))
  queue "open"
  success (Service.workstation db "workstation") >>= expect "Read workstation after cancellation" [1]
  Only renewed <- expiry
  unless (renewed > before) (die "The receiving worker could not renew a workstation after reopening intake.")
  let client = query (Reports.Workstation "workstation")
  (_,_,otherProfiles,otherRequests) <- success client
  expect "Client requests" requests otherRequests
  expect "Client profiles" profiles otherProfiles
  let view values = V.Snapshot "service" "branch" Nothing [] Nothing [] [] [] Nothing values [] []
      subscribe values cursor = do
        (n,_,_,_) <- success (query browser)
        pure (snd (Subscription.subscribe cursor (T.pack (show n) <> "-",view values)))
  V.View cursor _ <- subscribe ["a"] Nothing
  subscribe ["a"] (Just cursor) >>= expect "Unchanged subscription" (V.Current cursor)
  V.View updated _ <- subscribe ["a","b"] (Just cursor)
  unless (cursor /= updated) (die "A changed external observation reused the previous cursor.")
  watch <- watchClient browser
  let observe values = success . watch (pure (view values))
  [V.View start _,V.Current _] <- observe ["a","b"] Nothing
  [V.Changes _ current [V.Set V.Projects 1 Nothing],V.Current _] <- observe ["a"] (Just start)
  [V.Changes _ middle _,V.Changes middle' end _,V.Current _] <- observe [] (Just start)
  expect "Consecutive edits" (current,current) (middle,middle')
  [V.View _ replaced,V.Current _] <- observe [] (Just "missing")
  expect "Gap replaces the old copy" (view []) replaced
  restarted <- watchClient browser
  [V.View _ _,V.Current _] <- success (restarted (pure (view [])) (Just end))
  let (initial,first,_) = Feed.advance (Feed.empty "test") (view []) Nothing
      next entries i = let (newer,_,_) = Feed.advance entries (view [T.pack (show i)]) Nothing in newer
      expired = foldl next initial [1..129 :: Int]
      (_,_,reset) = Feed.advance expired (view ["129"]) (Just first)
  expect "Expired cursor" [V.View "test.130" (view ["129"])] reset
  let revoke = success (Accounts.revokeSession db "test-session") >> pure (view ["late"])
  watch revoke (Just start) >>= expect "Withdrawn during observation" (Left Denied)
  watch (pure (view [])) (Just end) >>= expect "Withdrawn before replay" (Left Denied)
  Left Denied <- query browser
  void (success client)
  success (Accounts.revokeWorkstation db login1 "workstation")
  Left Denied <- client
  putStrLn "Both reports agreed. Revoked sessions and workstations lost access."

dnsRetry :: IO ()
dnsRetry = do
  let app = E.Target "node-a" "shop"
      system = E.Target "node-a" "system"
      planned = E.DeploymentPlanned "/nix/store/retry-provider" Nothing [system,app]
      paths = [(system,"/nix/store/system"),(app,"/nix/store/retry-shop")]
      save work e = success (write (record work e [] Nothing))
      failed = E.Failure E.Dns "Could not update DNS."
      key = RequestId "retry-dns"
  Created op <- success (submit key (V.Deploy Nothing V.Fleet))
  Ready original <- success (claimNext db)
  success (write (record original planned paths Nothing))
  success (confirmPublication db original (workRevision original))
  success (write (record original E.DeploymentStarted [] (Just ("/nix/store/retry-provider",10))))
  mapM_ (save original)
    [E.Activated system,E.VerificationFinished system E.NoChecksRequired,E.TargetConfirmed system,
     E.Activated app,E.VerificationFinished app E.ChecksPassed,E.TargetFailed app failed]
  now <- getCurrentTime
  success (retryAttempt db (workClaim original) failed now)
  let restarted = database "" (Just "fixture")
  Ready retry <- success (claimNext restarted)
  success (resumePlan restarted retry) >>= expect "Only DNS target outstanding" [app]
  write (record retry (E.TargetConfirmed app) [] Nothing) >>= expect "Retry still needs DNS" (Left Incomplete)
  save retry (E.DnsCompleted app)
  save retry (E.TargetConfirmed app)
  void (success (finishRequest restarted (workClaim retry) (Succeeded "Done.")))
  credited <- success $ snapshot $ rows "SELECT attempt_number,profile_name FROM deployment.deployment_history \
    \WHERE operation_id=? AND confirmation_id IS NOT NULL ORDER BY attempt_number" (Only op)
  expect "Credit the confirming attempt only" [(1 :: Int,"system" :: T.Text),(2,"shop")] credited
  putStrLn "DNS retry preserved health checks and credited each confirmation to its own attempt."

-- Run only against the separate cluster created by costs.sh.
measure :: IO ()
measure = forM_ [1..20 :: Int] $ \i -> do
  let key = RequestId ("cost-" <> T.pack (show i))
      stage label action = setEnv "PGAPPNAME" ("cost-" <> label) >> success action
      app = E.Target "node-a" "shop"
      path = "/nix/store/provider"
      planned = E.DeploymentPlanned path Nothing [app]
  Created _ <- stage "submit" (submit key profileTask)
  Ready work <- stage "claim" (claimNext db)
  let save label e = stage label (write (record work e [] Nothing))
  stage "plan" (write (record work planned [(app,"/nix/store/shop")] Nothing))
  stage "publish" (confirmPublication db work (workRevision work))
  stage "select" (write (record work E.DeploymentStarted [] (Just (path,fromIntegral i))))
  save "activation" (E.ActivationStarted app)
  save "activated" (E.Activated app)
  save "verify" (E.VerificationFinished app E.ChecksPassed)
  save "confirm" (E.TargetConfirmed app)
  Completed <- stage "finish" (finishRequest db (workClaim work) (Succeeded "Done"))
  replies <- stage "follow" (followRequest db login1 key 0)
  expect "Follow length" 7 (length replies)
  result <- stage "history" (history db)
  unless (E.confirmedAt result path app) (die "Could not reconstruct the confirmed deployment.")

-- Set priorities in the fixture as an operator. Only the public claim
-- and completion operations decide whether each request can run.
priorities :: IO ()
priorities = do
  let enqueue name priority = do
        Created op <- success (submit (RequestId name) (V.Preview V.Fleet))
        success (write (change "UPDATE deployment.operations SET priority=? WHERE id=?" (priority :: Int,op)))
        pure op
      takeNext conn key = do
        Ready work <- success (claimNext conn)
        expect "Order of eligible work" (RequestId key) (workRequest work)
        pure (workClaim work)
      complete conn c = success (finishRequest conn c (Succeeded "Previewed.")) >>= expect "Preview completion" Completed
  _ <- enqueue "ordinary" 0
  prerequisite <- enqueue "prerequisite" 5
  high <- enqueue "dependent" 10
  _ <- enqueue "delayed" 20
  success (addDependency db login1 high prerequisite)
  addDependency db login1 prerequisite high >>= expect "Dependency cycle" (Left Conflict)
  delayed <- takeNext db "delayed"
  later <- addUTCTime 3600 <$> getCurrentTime
  success (retryAttempt db delayed (E.Failure E.Publication "Try later.") later)
  let eligibleNow = success (snapshot (rows @() @(Only Operation) "SELECT id FROM deployment.eligible_operations ORDER BY id" ()))
  before <- eligibleNow
  success (write (change "UPDATE deployment.failures SET diagnostic='{}'" ()))
  success (write (change "UPDATE deployment.failures SET diagnostic=NULL" ()))
  eligibleNow >>= expect "Diagnostics do not control eligibility" before
  takeNext db "prerequisite" >>= complete db
  let restarted = database "" (Just "fixture")
  takeNext restarted "dependent" >>= complete restarted
  takeNext restarted "ordinary" >>= complete restarted
  Idle <- success (claimNext restarted)
  success (write (change "UPDATE deployment.operations SET eligible_at=now() WHERE eligible_at>now()" ()))
  takeNext restarted "delayed" >>= complete restarted
  putStrLn "Priority, prerequisites, restart, diagnostic removal and retry time passed."

migrationRecovery :: IO ()
migrationRecovery = do
  let app = E.Target "node-a" "shop"
      node = E.Target "node-a" "system"
      store = "/nix/store/migration"
      key = RequestId "completed-migration"
      pairs = [("volume","snapshot")]
      persist w e = success (write (record w e [] Nothing))
      prepare w targets = do
        success (write (record w (E.DeploymentPlanned store Nothing targets) [(t,"/nix/store/output") | t <- targets] Nothing))
        success (confirmPublication db w (workRevision w))
        success (write (record w E.DeploymentStarted [] (Just (store,1))))
  Created _ <- success (submit key (V.Deploy Nothing V.Fleet))
  Ready fleet <- success (claimNext db)
  prepare fleet [node,app]
  mapM_ (persist fleet) [E.Activated node,E.VerificationFinished node E.NoChecksRequired,E.TargetConfirmed node,
    E.RestorePrepared app "node-b" pairs,E.Activated app,E.RestoreConfirmed app pairs,
    E.VerificationFinished app E.ChecksPassed,E.MigrationAccepted app "node-b",E.MigrationCompleted app "node-b"]
  Just stopped <- success (Recovery.interrupted db key)
  success (Recovery.recoverAttempt db stopped (Recovery.Observed (workRevision fleet) (Recovery.Selected store 1))) >>=
    expect "Completed migration still needs DNS" Recovery.RetryOutstanding
  Ready outstanding <- success (claimNext db)
  success (resumePlan db outstanding) >>= expect "Keep system confirmation" [app]
  let failed = E.Failure E.Dns "DNS unavailable"
  persist outstanding (E.TargetFailed app failed)
  void (success (finishRequest db (workClaim outstanding) (Failed "DNS unavailable")))
  Created _ <- success (submit (RequestId "profile-check") profileTask)
  Ready profile <- success (claimNext db)
  prepare profile [app]
  let verify = persist profile
      finish = finishRequest db (workClaim profile) (Succeeded "Profile verified.")
      passed = E.VerificationFinished app E.ChecksPassed
  mapM_ verify [E.Activated app,passed,E.ApplicationVerified app,E.VerificationFinished app (E.ChecksFailed "failed")]
  finish >>= expect "Failed check supersedes profile evidence" (Left Incomplete)
  mapM_ verify [passed,E.ApplicationVerified app,E.ActivationStarted app]
  finish >>= expect "New activation supersedes profile evidence" (Left Incomplete)
  mapM_ verify [E.Activated app,passed,E.ApplicationVerified app]
  success finish >>= expect "Current profile verification" Completed
  putStrLn "Migration recovery preserved the system confirmation and rejected stale application checks."
