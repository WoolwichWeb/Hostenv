{-# LANGUAGE OverloadedRecordDot, OverloadedStrings, ImportQualifiedPost #-}
module Hostenv.Provider.Queue (enqueue, follow, processQueue, eligibleProjects, workerReady, publisherFor, report, reportOn, Report(..), newHistory, HistoryCache) where

import Control.Concurrent.MVar
import Control.Concurrent (threadDelay)
import Control.Monad (forM_,unless,void,when)
import Control.Monad.Trans.Except (runExceptT)
import Data.Aeson qualified as A
import Data.ByteString.Lazy qualified as BL
import Data.Int (Int64)
import Data.List (foldl',nub)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime)
import Database.PostgreSQL.Simple
import Database.PostgreSQL.Simple.Transaction (TransactionMode(..), IsolationLevel(RepeatableRead), ReadWriteMode(ReadOnly), withTransactionMode)
import Hostenv.Provider.Config (AppConfig(..),ProviderRepository(..),appWorkDir)
import Hostenv.Provider.Generation qualified as Gen
import System.FilePath ((</>),takeFileName)
import Hostenv.Provider.DB
import Hostenv.Provider.Progress qualified as E
import Hostenv.Provider.Handoff (MoveStatus(..),handoffStatus)
import Hostenv.Provider.Protocol.V1 qualified as V
import Hostenv.Provider.Publisher qualified as Publisher
import Hostenv.Provider.Publication
import Hostenv.Provider.Service (WebhookError(..))
import Hostenv.Provider.RepositoryCheck (CheckedBranch(..))
import Hostenv.Provider.Util (trySynchronous, serviceFailure)

enqueue :: AppConfig -> Int -> Text -> Text -> V.Task -> IO (Either Text ())
enqueue cfg owner key revision task = do
  let repo = cfg.appRepository
      payload = TE.decodeUtf8 (BL.toStrict (A.encode task))
      root = appWorkDir cfg </> Gen.localRoot
  -- Resolve the selected link outside the intake transaction. The worker
  -- checks the pin again under the checkout lock before using it.
  selected <- case task of
    V.Deploy (Just _) _ -> runExceptT (Gen.current root)
    _ -> pure (Right Nothing)
  result <- withQueueSettings cfg $ \conn -> do
    existing <- query conn "SELECT TRUE FROM deployment.client_requests WHERE provider_id=repository.provider() AND public_request_id=?" (Only key)
    store <- case task of
      V.Deploy (Just name) _ | existing /= [Only True] -> do
        prepared <- query conn "SELECT store_path,starting_revision_id=(SELECT id FROM repository.revisions WHERE commit_hash=? AND id=starting_revision_id) IS TRUE FROM deployment.open_preparations WHERE provider_id=repository.provider() AND public_name=?" (revision,name)
        published <- case selected of
          Right (Just path) | null prepared && name /= T.pack (takeFileName path) -> query conn
            "SELECT TRUE FROM deployment.published_preparations p JOIN repository.revisions r ON r.id=p.confirmed_revision_id WHERE p.provider_id=repository.provider() AND p.public_name=? AND p.store_path=? AND r.commit_hash=?"
            (name,path,revision)
          _ -> pure []
        pure $ case prepared of
          [(pin,True)] -> Right (Just pin)
          [(_,False)] -> Left "This generation has expired. Compare the provider branch, selected generation and reservations with the saved review. Run deploy --prepare-only again."
          _ -> case selected of
            Right (Just path) | name == T.pack (takeFileName path) -> Right (Just path)
            Right (Just path) | published == [Only True] -> Right (Just path)
            Left err -> Left err
            _ -> Left ("Generation " <> name <> " is neither selected nor prepared at this revision. Check status and prepare the generation again.")
      _ -> pure (Right Nothing)
    case store of
      Left err -> pure (Left err)
      Right pin -> do
        accepted <- query conn "SELECT deployment.submit(?,?,?,?,?,?::jsonb,?)"
          (key,owner,repo.url,repo.branch,revision,payload,pin)
        if accepted == [Only True] then wakeWorker conn >> pure (Right ())
        else pure (Left "This request identifier is already in use. Check status before submitting a different request.")
  pure (result >>= id)

-- Read the terminal state first. All output is committed before the result.
follow :: AppConfig -> Int -> Text -> Int -> IO [V.Reply]
follow cfg owner key cursor = withDb cfg $ \conn -> do
  r <- query conn "SELECT success,result,prepared_generation FROM provider_request r WHERE EXISTS (SELECT FROM users WHERE users.id=r.user_id AND role='admin') AND id=? AND user_id=? AND provider_url=? AND provider_branch=?"
    (key,owner,cfg.appRepository.url,cfg.appRepository.branch)
  case r of
    [(success,result,prepared)] -> do
      rows <- query conn "SELECT sequence,message FROM provider_request_output WHERE request=? AND sequence>? ORDER BY sequence" (key,cursor)
      let outcome = case (success,prepared) of
            (Just True,Just name) -> [V.Prepared name]
            _ -> [V.Finished ok msg | Just ok <- [success], Just msg <- [result]]
      pure ([V.Progress n msg | (n,msg) <- rows] <> outcome)
    _ -> pure [V.Missing]

-- Only the queue worker appends progress. Keep its committed prefix in
-- memory and fold the tail on each subscription poll. A restart rebuilds
-- it once. Presentation data never participates in deployment decisions.
data Recorded = Recorded (Maybe UTCTime) (Maybe UTCTime) (Maybe UTCTime)
data Observations = Observations Int64 E.History (Map.Map E.Target Recorded)
type HistoryCache = MVar Observations

newHistory :: IO HistoryCache
newHistory = newMVar (Observations 0 E.emptyHistory Map.empty)

data Report = Report
  { changeNumber :: Int64
  , reviews :: [(Text,Text)]
  , requests :: [Text]
  , progress :: [Text]
  , pauses :: [(Text,Text)]
  }

-- Never hold this snapshot across a network request. Both views take their
-- cursor, queue and results from the same committed version of the history.
report :: AppConfig -> IO Report
report cfg = do
  cache <- newHistory
  withDb cfg $ \conn -> withTransactionMode (TransactionMode RepeatableRead ReadOnly) conn $
    reportOn cache cfg False conn

reportOn :: HistoryCache -> AppConfig -> Bool -> Connection -> IO Report
reportOn cache cfg savedOnly conn = do
  [Only number] <- query_ conn "SELECT coalesce((SELECT last_number FROM deployment.change_counters WHERE provider_id=repository.provider()),0)"
  saved <- query_ conn "SELECT regexp_replace(store_path,'^.*/',''), public_name FROM deployment.open_preparations WHERE provider_id=repository.provider() ORDER BY public_name"
  held <- if savedOnly then pure [] else query_ conn "SELECT id,pause FROM provider_request WHERE pause IS NOT NULL ORDER BY id"
  work <- deploymentSummary cache cfg savedOnly conn
  events <- if savedOnly then pure [] else recentProgress cfg conn
  pure (Report number saved work events held)

observe :: Observations -> (Int64,UTCTime,Text) -> Either String Observations
observe (Observations _ history dates) (pos,at,raw) = do
  event <- A.eitherDecodeStrict' (TE.encodeUtf8 raw)
  let next = E.advance history event
      change t f = Map.alter (Just . f . maybe (Recorded Nothing Nothing Nothing) id) t dates
      start (Recorded _ _ confirmed) = Recorded (Just at) Nothing confirmed
      stamps = case event of
        E.DeploymentStarted | Just (_,_,targets) <- history.planned ->
          foldl' (\m t -> Map.alter (Just . start . maybe (Recorded Nothing Nothing Nothing) id) t m) dates targets
        E.ActivationStarted t -> change t start
        E.Activated t -> change t start
        E.VerificationFinished t _ -> change t (\(Recorded a _ c) -> Recorded a (Just at) c)
        E.TargetConfirmed t -> Map.intersection
          (change t (\(Recorded a b _) -> Recorded a b (Just at))) next.latest
        _ -> dates
  pure $! Observations pos next stamps

deploymentSummary :: HistoryCache -> AppConfig -> Bool -> Connection -> IO [Text]
deploymentSummary cache cfg savedOnly conn = do
  requests <- describeRequests cfg savedOnly conn
  outcomes <- modifyMVar cache $ \prior@(Observations pos _ _) -> do
    result <- fold conn
      "SELECT p.sequence,p.recorded_at,p.event::text FROM provider_progress p JOIN provider_attempt a ON a.id=p.attempt \
      \WHERE p.sequence>? AND (a.provider_url,a.provider_branch)=(?,?) ORDER BY p.sequence"
      (pos,cfg.appRepository.url,cfg.appRepository.branch) (Right prior)
      (\result row -> pure $! result >>= flip observe row)
    case result of
      Left _ -> pure (prior,["Could not read the deployment history. Check Deployments."])
      Right next@(Observations _ history dates) -> pure
        (next,[describe r (Map.lookup t dates) | (t,r) <- Map.toList history.latest])
  pure (requests <> outcomes)
  where
    stamp = maybe "" (\date -> " at " <> T.pack (show date))
    describe (E.Result node profile generation activated checks confirmed _ pending _) dated =
      let Recorded started verified passed = maybe (Recorded Nothing Nothing Nothing) id dated
      in node <> "." <> profile <> (if activated then "  Activated " else "  Requested ") <>
        T.pack generation <> stamp started <> (if pending then "  Outstanding" else "  Confirmed") <>
        "  Last confirmed " <> maybe "none" T.pack confirmed <> stamp passed <>
        case checks of
          Just (E.ChecksFailed _) -> "  Verification failed" <> stamp verified
          Just E.ChecksPassed -> "  Verification passed" <> stamp verified
          _ -> ""

describeRequests :: AppConfig -> Bool -> Connection -> IO [Text]
describeRequests cfg savedOnly conn = do
  move <- handoffStatus savedOnly conn
  let moving = case move of
        Just (Moving notice) -> [notice]
        Just (Stalled notice) -> [notice]
        Just (Finished notice) -> [notice]
        Nothing -> []
  worker <- query_ conn "SELECT status FROM provider_worker WHERE status <> '' UNION ALL SELECT pause FROM provider_request WHERE pause IS NOT NULL"
  checked <- query_ conn "SELECT success->>'remote',success->>'checked' FROM provider_repository_check WHERE success IS NOT NULL"
  pending <- query conn
    "SELECT r.id,r.revision,r.task::text,r.covered::text,COALESCE(CASE WHEN ? THEN CASE WHEN r.success THEN 'Completed' WHEN NOT r.success THEN 'Failed' END ELSE r.result END, CASE WHEN r.started IS NULL THEN 'Waiting' ELSE 'Running' END), \
    \(SELECT jsonb_agg(p.event ORDER BY p.sequence)::text FROM provider_attempt a JOIN provider_progress p ON p.attempt=a.id \
    \WHERE a.request_id=r.id AND p.event->>'tag' IN ('DeploymentPlanned','DeploymentStarted','SelectionNotMade','TargetConfirmed')) \
    \FROM provider_request r WHERE r.provider_url=? AND r.provider_branch=? ORDER BY r.submitted DESC LIMIT 40"
    (savedOnly,cfg.appRepository.url,cfg.appRepository.branch)
  approvals <- query_ conn
    "SELECT 'Request ' || id FROM provider_request WHERE pending_ssh IS NOT NULL \
    \UNION ALL SELECT 'Delivery ' || id FROM webhook_events WHERE waiting_for_host_key \
    \UNION ALL SELECT 'Provider delivery ' || delivery_generation FROM provider_branch_deployment WHERE pending_ssh IS NOT NULL"
  -- A failure or worker status can contain command output. Derive saved
  -- queue entries from the delivery state, keeping the detailed report online.
  automatic <- if savedOnly then query_ conn
    "SELECT 'Provider branch  ' || COALESCE(attempted_commit,deployed_commit,seen_commit) || '  ' || \
    \CASE WHEN waiting_for_cleanup THEN 'Check cleanup' WHEN pending_ssh IS NOT NULL THEN 'Check SSH access' \
    \WHEN retry_at='infinity' THEN 'Needs review' WHEN retry_at > now() THEN 'Waiting to retry' \
    \WHEN retry_at IS NOT NULL THEN 'Pending' ELSE 'Check Deployments' END \
    \FROM provider_branch_deployment WHERE status <> '' OR retry_at IS NOT NULL \
    \UNION ALL SELECT p.repo_path || '  Update ' || e.generation || '  ' || \
    \CASE WHEN e.waiting_for_cleanup THEN 'Check cleanup' WHEN e.waiting_for_host_key THEN 'Check SSH access' \
    \WHEN e.waiting_for_access THEN 'Check repository access' WHEN e.move_review_generation=e.generation THEN 'Review move' \
    \WHEN e.available_at='infinity' THEN 'Needs review' WHEN e.available_at > now() THEN 'Waiting to retry' \
    \WHEN d.event_id IS NOT NULL THEN 'Check Deployments' ELSE 'Queued' END \
    \FROM webhook_events e JOIN projects p ON p.id=e.project_id \
    \LEFT JOIN provider_project_deployment d ON d.event_id=e.id AND d.generation=e.generation ORDER BY 1"
    else query_ conn "SELECT status FROM provider_branch_deployment WHERE status <> '' UNION ALL SELECT status FROM provider_project_deployment WHERE status <> ''"
  profiles <- query conn
    "SELECT server_name,profile_name,configured_generation,confirmed_generation, \
    \CASE WHEN ? THEN CASE failure_type WHEN 'Dns' THEN 'DNS update failed' WHEN 'Verification' THEN 'Verification failed' \
    \  ELSE CASE WHEN failure IS NOT NULL THEN 'Check Deployments' END END ELSE failure END, \
    \server_outcome,profile_outcome,installed_path \
    \FROM deployment.server_status WHERE provider_id=repository.provider() ORDER BY server_name,profile_name" (Only savedOnly)
  waiting <- if savedOnly then pure [] else query_ conn
    "SELECT e.explanation FROM deployment.hold_explanations e JOIN deployment.holds h ON (h.provider_id,h.id)=(e.provider_id,e.hold_id) JOIN deployment.pending_operations o ON (o.provider_id,o.id)=(h.provider_id,h.operation_id) WHERE h.provider_id=repository.provider() AND h.released_at IS NULL AND h.reason='review' ORDER BY o.accepted_number"
  let status (server,profile,configured,confirmed,failure,observed,installed,path) =
        T.intercalate "  " ([server <> "." <> profile, "Configured " <> configured,
          maybe "Unconfirmed" ("Last confirmed " <>) confirmed, case (observed :: Maybe Text,installed :: Text) of
            (Nothing,_) -> "Awaiting inspection"
            (Just "unreachable",_) -> "Server unreachable. Installed profile unknown."
            (Just "reachable","missing") -> "Server reachable. Profile missing."
            (Just "reachable","installed") -> maybe "Installed profile unknown." ("Installed " <>) path
            _ -> "Inspection failed. Installed profile unknown."] <> maybe [] (pure . ("Failed. " <>)) failure)
      target V.Fleet = "all servers"
      target (V.Server node) = node
      target (V.Environment profile expected) = profile <> maybe "" (" on " <>) expected
      describe V.Prepare = "Prepare generation"
      describe (V.Preview scope) = "Preview " <> target scope
      describe (V.PrepareReview scope) = "Prepare for review on " <> target scope
      describe (V.Deploy _ scope) = "Deploy to " <> target scope
      describe (V.Update preview names) = (if preview then "Preview updates to " else "Update ") <>
        (if null names then "all projects" else T.intercalate ", " names)
      operation raw = either (const "Check the saved request") describe (A.eitherDecodeStrict' (TE.encodeUtf8 raw))
      decode :: A.FromJSON a => Text -> Either String a
      decode = A.eitherDecodeStrict' . TE.encodeUtf8
      outcome covered raw = case (traverse decode covered,traverse decode raw) of
        (Right shared,Right saved) ->
          let events = maybe [] id saved
              history = foldl' E.advance E.emptyHistory events
              targets = Map.elems history.latest
              targetName (E.Target node name) = node <> "." <> name
              describeGroup label group = [label <> T.intercalate ", " (map targetName group) | not (null group)]
              planned = [store | Just (store,_) <- [shared]] <> [store | E.DeploymentPlanned store _ _ <- events]
              reused = maybe [] snd shared
              results pending = [E.Target t.node t.target | t <- targets, t.pending == pending]
          in T.intercalate "  " (map T.pack (nub planned) <> describeGroup "Confirmed " (nub (reused <> results False))
                                        <> describeGroup "Outstanding " (results True))
        _ -> "Check the saved deployment events."
  pure (moving <> ["Last successful branch check  " <> stamp <> "  " <> revision | (revision,stamp) <- checked] <>
        (if savedOnly then ["Deployment worker needs attention" | not (null worker)] else [s | Only s <- worker]) <>
        [s | Only s <- automatic <> waiting] <> map status profiles <>
        [key <> " is waiting for SSH host key approval on Servers." | Only key <- approvals] <>
        [T.unwords [k,T.take 12 rev,operation task,outcome covered events,msg] | (k,rev,task,covered,msg,events) <- pending])

workerReady :: AppConfig -> IO Bool
workerReady cfg = withDb cfg $ \conn -> do
  rows <- query_ conn "SELECT TRUE FROM provider_worker w, provider_queue_state q WHERE q.state='open' AND NOT EXISTS (SELECT FROM provider_request WHERE pause IS NOT NULL) \
    \AND NOT EXISTS (SELECT FROM provider_branch_deployment WHERE waiting_for_cleanup) \
    \AND NOT EXISTS (SELECT FROM webhook_events WHERE waiting_for_cleanup) AND w.heartbeat > now()-interval '30 seconds'"
  pure (rows == [Only True])

-- Only the worker evaluates provider inputs. A status request or readiness
-- probe can ask it to check an idle branch without enqueuing a deployment.
publisherFor :: AppConfig -> Text -> IO (Maybe Text)
publisherFor cfg revision = do
  withDb cfg $ \conn -> void $ execute conn
    "UPDATE provider_worker SET check_requested=true,recheck_at=NULL WHERE NOT check_requested AND EXISTS (SELECT FROM provider_queue_state WHERE state='open') \
    \AND ((revision<>? AND publisher IS NOT NULL) OR ((recheck_at IS NULL OR recheck_at<=now()) \
    \AND (publisher IS NULL OR checked_at < now()-interval '30 seconds')))" (Only revision)
  let poll remaining = do
        rows <- withDb cfg $ \conn -> query_ conn
          "SELECT revision,publisher,check_requested FROM provider_worker"
        case rows of
          [(_,_,True)] | remaining > 0 -> threadDelay 100000 >> poll (remaining-1)
          [(checked,publisher,False)] | checked == revision -> pure publisher
          _ -> pure Nothing
  poll (25 :: Int)

-- Use the same eligibility rules before fetching the branch and when
-- choosing a delivery. Waiting for approval should leave the checkout idle.
eligibleProjects :: Query
eligibleProjects =
  " FROM webhook_events AS event JOIN projects AS project ON project.id = event.project_id LEFT JOIN provider_publication AS publication ON publication.event_id = event.id \
  \WHERE (NOT event.waiting_for_host_key OR (publication.deploy_commit IS NULL AND publication.generation > 0 AND event.generation > publication.generation)) \
  \AND NOT event.waiting_for_cleanup AND NOT event.waiting_for_access AND event.move_review_generation IS DISTINCT FROM event.generation \
  \AND event.available_at <= now() AND (publication.event_id IS NOT NULL OR NOT EXISTS (SELECT FROM provider_publication)) \
  \ORDER BY event.available_at, event.id LIMIT 1"

-- Called with the same checkout lock as the two automatic delivery paths.
-- Only interrupted work can still be marked running after acquiring this lock.
processQueue :: AppConfig -> (Maybe (Int64, CheckedBranch) -> IO Bool) -> IO Bool
processQueue cfg automatic = do
  (pending,project) <- withDb cfg $ \conn -> do
    void (query_ conn "SELECT deployment.recover_claims()" :: IO [Only Int])
    -- Liveness is independent of the last publisher check.
    void $ execute_ conn "INSERT INTO provider_worker (singleton) VALUES (true) ON CONFLICT (singleton) DO UPDATE SET heartbeat=now() WHERE provider_worker.heartbeat < now()-interval '10 seconds'"
    pending <- query_ conn
      "SELECT EXISTS(SELECT FROM deployment.pending_operations o JOIN deployment.client_requests c ON (c.provider_id,c.operation_id)=(o.provider_id,o.id) \
      \WHERE o.provider_id=repository.provider() AND NOT EXISTS(SELECT FROM deployment.blocked_operations b WHERE (b.provider_id,b.operation_id)=(o.provider_id,o.id) AND reason<>'publisher')), \
      \(SELECT delivery_generation FROM provider_branch_deployment WHERE retry_at <= now()),clock_timestamp(),check_requested \
      \FROM provider_worker WHERE (recheck_at IS NULL OR recheck_at<=now()) AND EXISTS (SELECT FROM local.authority WHERE provider_id=repository.provider() AND mode='active')"
    project <- query_ conn ("SELECT event.id,event.generation" <> eligibleProjects)
    pure (pending,project)
  case pending of
    [(interactive,fleet,started,requestedCheck)] | requestedCheck || interactive || isJust fleet || not (null project) -> do
      -- Store the result and its retry time together. A push or submission
      -- during the fetch takes precedence over the delay.
      let recordCheck revision publisher status = withDb cfg $ \conn -> void $ execute conn
            "UPDATE provider_worker SET heartbeat=now(),revision=?,publisher=?,checked_at=now(),check_requested=false,status=?, \
            \recheck_at=CASE WHEN ? AND (wake IS NULL OR wake<=?) THEN clock_timestamp()+interval '30 seconds' END"
            (revision :: Text,publisher :: Maybe Text,status :: Text,not (T.null status),started :: UTCTime)
      checked <- runExceptT (branchPublisher cfg (isJust fleet))
      case checked of
        Left failure -> do
          let details = webhookErrorText failure
          recordCheck "" Nothing ("Deployment paused. " <> details)
          -- Attach the failure to the delivery that triggered the check.
          -- A newer notification can already be waiting for its own check.
          case fleet of
            Just generation -> withDb cfg $ \conn -> void $ execute conn
              "UPDATE provider_branch_deployment SET status='Could not check the provider branch',details=?,retry_at=clock_timestamp()+interval '30 seconds' WHERE delivery_generation=?"
              (details,generation :: Int64)
            Nothing -> forM_ project $ \(event,generation) -> withDb cfg $ \conn -> void $ execute conn
              "UPDATE webhook_events SET failure='Could not check the provider branch',failure_details=?,available_at=clock_timestamp()+interval '30 seconds' WHERE id=? AND generation=?"
              (details,event :: Int64,generation :: Int64)
          pure False
        Right (CheckedBranch rev _,Publisher.Local) -> do
          withDb cfg $ \conn -> void (execute_ conn "UPDATE provider_worker SET local_since=clock_timestamp()")
          recordCheck rev (Just "local") ("Deployment paused. The provider branch selects local deployment at " <> rev <> ".")
          pure False
        Right (branch@(CheckedBranch rev _),Publisher.Hosted) -> do
          recordCheck rev (Just "service") ""
          rows <- withDb cfg $ \conn -> withTransaction conn $ query_ conn
            "SELECT r.id,r.provider_url,r.provider_branch,r.revision,r.task::text,u.role='admin',claimed.resuming, \
            \EXISTS (SELECT FROM provider_move m JOIN provider_handoff_destination d USING (handoff_id) WHERE m.request_id=r.id AND d.retired AND d.reviewed_commit=r.revision),deployment.transferred_pin(r.operation_id),r.proposed_commit \
            \FROM deployment.claim_client() claimed JOIN provider_request r ON r.operation_id=claimed.operation_id JOIN users u ON u.id=r.user_id"
          case rows of
            [] -> automatic (fmap (\generation -> (generation,branch)) fleet)
            [(key,url,branch,requested,task,admin,resuming,initiating,pin,proposal)] -> do
              let finish ok message = withDb cfg $ \conn -> void (execute conn
                    "UPDATE provider_request SET success=?,result=? WHERE id=?" (ok :: Bool,message :: Text,key :: Text))
                  send line = withDb cfg $ \conn -> void (execute conn
                    "INSERT INTO provider_request_output (request,message) VALUES (?,?)" (key,line :: Text))
              if not admin || (url,branch) /= (cfg.appRepository.url,cfg.appRepository.branch)
                then finish False "The account or provider settings changed. Review permissions and the configured branch."
                else if requested /= rev && not initiating && not (isJust pin || isJust proposal)
                  then finish False ("Requested " <> requested <> " but the provider branch is at " <> rev <> ". Review git log before resubmitting.")
                  else case A.eitherDecodeStrict' (TE.encodeUtf8 task) of
                    Left err -> finish False ("Review the stored version 1 request. " <> T.pack err)
                    Right op -> do
                      when resuming (send "The worker restarted. Checking the accepted request and recorded progress before continuing.")
                      result <- trySynchronous (runExceptT (runInteractive cfg key requested (if requested == rev then Nothing else pin) proposal op send))
                      case result of
                        Left err -> finish False (serviceFailure err)
                        Right (Left (WebhookHandoffStarted _)) -> pure ()
                        Right (Left (WebhookWaitingForHostKeys keys)) -> withDb cfg $ \conn -> withTransaction conn $ do
                          void (execute conn "UPDATE provider_request SET pending_ssh=?::jsonb WHERE id=?" (keys,key))
                          void (execute conn "INSERT INTO provider_request_output(request,message) VALUES (?, 'Waiting for SSH host key approval. Compare the fingerprints on Servers.')" (Only key))
                          void (query conn "SELECT deployment.stop_attempt(repository.provider(),attempt_id,'paused') IS NULL FROM provider_attempt WHERE request_id=? AND finished_at IS NULL" (Only key) :: IO [Only Bool])
                        Right (Left (WebhookPaused reason details)) -> withDb cfg $ \conn -> void (execute conn
                          "UPDATE provider_request SET success=false,result=?,pause=? WHERE id=?" (reason <> ". " <> details,reason,key))
                        Right (Left why) -> finish False (webhookErrorText why)
                        Right (Right Nothing) -> finish True "Completed."
                        Right (Right (Just name)) -> finish True ("Prepared generation " <> name)
              pure True
            _ -> pure False
    _ -> pure False
