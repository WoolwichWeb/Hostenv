{-# LANGUAGE OverloadedRecordDot, OverloadedStrings, ImportQualifiedPost #-}
module Hostenv.Provider.Queue (enqueue, follow, processQueue, eligibleProjects, workerReady, publisherFor, summary) where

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
import Hostenv.Provider.Config (AppConfig(..),ProviderRepository(..))
import Hostenv.Provider.DB
import Hostenv.Provider.Progress qualified as E
import Hostenv.Provider.Handoff (MoveStatus(..),sourceHandoffStatus)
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
      fields = (key,owner,repo.url,repo.branch,revision,payload)
  result <- withQueueSettings cfg $ \conn -> do
    void $ execute conn "INSERT INTO provider_request (id,user_id,provider_url,provider_branch,revision,task) VALUES (?,?,?,?,?,?::jsonb) ON CONFLICT (id) DO NOTHING" fields
    identical <- query conn "SELECT TRUE FROM provider_request WHERE (id,user_id,provider_url,provider_branch,revision,task) = (?,?,?,?,?,?::jsonb)" fields
    let matches = identical == [Only True]
    when matches (wakeWorker conn)
    pure matches
  pure $ result >>= \ok -> unless ok (Left "This request identifier is already in use. Check status before submitting a different request.")

-- Read the terminal state first. All output is committed before the result.
follow :: AppConfig -> Int -> Text -> Int -> IO [V.Reply]
follow cfg owner key cursor = withDb cfg $ \conn -> do
  r <- query conn "SELECT success,result FROM provider_request WHERE id=? AND user_id=? AND provider_url=? AND provider_branch=?"
    (key,owner,cfg.appRepository.url,cfg.appRepository.branch)
  case r of
    [(success,result)] -> do
      rows <- query conn "SELECT sequence,message FROM provider_request_output WHERE request=? AND sequence>? ORDER BY sequence" (key,cursor)
      pure ([V.Progress n msg | (n,msg) <- rows] <> [V.Finished ok msg | Just ok <- [success], Just msg <- [result]])
    _ -> pure [V.Refused "No request with this identifier belongs to this account. Check status and the provider address."]

summary :: AppConfig -> IO [Text]
summary cfg = withDb cfg $ \conn -> do
  move <- sourceHandoffStatus cfg
  let moving = case move of
        Just (Moving notice) -> [notice]
        Just (Stalled notice) -> [notice]
        Just (Finished notice) -> [notice]
        Nothing -> []
  worker <- query_ conn "SELECT status FROM provider_worker WHERE status <> '' UNION ALL SELECT pause FROM provider_request WHERE pause IS NOT NULL"
  checked <- query_ conn "SELECT success->>'remote',success->>'checked' FROM provider_repository_check WHERE success IS NOT NULL"
  pending <- query conn
    "SELECT r.id,r.revision,r.task::text,r.covered::text,COALESCE(r.result, CASE WHEN r.started IS NULL THEN 'Waiting' ELSE 'Running' END), \
    \(SELECT jsonb_agg(p.event ORDER BY p.sequence)::text FROM provider_attempt a JOIN provider_progress p ON p.attempt=a.id \
    \WHERE a.request_id=r.id AND p.event->>'tag' IN ('DeploymentPlanned','DeploymentStarted','SelectionNotMade','TargetConfirmed')) \
    \FROM provider_request r WHERE r.provider_url=? AND r.provider_branch=? ORDER BY r.submitted DESC LIMIT 40"
    (cfg.appRepository.url,cfg.appRepository.branch)
  approvals <- query_ conn
    "SELECT 'Request ' || id FROM provider_request WHERE pending_ssh IS NOT NULL \
    \UNION ALL SELECT 'Delivery ' || id FROM webhook_events WHERE waiting_for_host_key \
    \UNION ALL SELECT 'Provider delivery ' || delivery_generation FROM provider_branch_deployment WHERE pending_ssh IS NOT NULL"
  automatic <- query_ conn "SELECT status FROM provider_branch_deployment WHERE status <> '' UNION ALL SELECT status FROM provider_project_deployment WHERE status <> ''"
  let target V.Fleet = "all servers"
      target (V.Server node) = node
      target (V.Environment profile expected) = profile <> maybe "" (" on " <>) expected
      describe V.Prepare = "Prepare generation"
      describe (V.Preview scope) = "Preview " <> target scope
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
        [s | Only s <- worker <> automatic] <>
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
  \AND event.move_review_generation IS DISTINCT FROM event.generation \
  \AND event.available_at <= now() AND (publication.event_id IS NOT NULL OR NOT EXISTS (SELECT FROM provider_publication)) \
  \ORDER BY event.available_at, event.id LIMIT 1"

-- Called with the same checkout lock as the two automatic delivery paths.
-- Only interrupted work can still be marked running after acquiring this lock.
processQueue :: AppConfig -> (Maybe (Int64, CheckedBranch) -> IO Bool) -> IO Bool
processQueue cfg automatic = do
  (pending,project) <- withDb cfg $ \conn -> do
    -- An update may already have reached Git. Leave its push intent in
    -- place for webhook reconciliation and never replay it as a new update.
    void $ execute_ conn "UPDATE provider_request SET success=false,result= \
      \'The worker stopped during publication. Check whether ' || proposed_commit || ' reached ' || provider_branch || ' before retrying the update.' \
      \WHERE success IS NULL AND proposed_commit IS NOT NULL"
    let interrupted = E.Failure E.Recording "The worker stopped during this attempt. Check the subsequent attempts for the result."
    void $ execute conn "UPDATE provider_attempt a SET finished_at=now(),failure=?::jsonb FROM provider_request r \
      \WHERE a.request_id=r.id AND r.success IS NULL AND r.started IS NOT NULL AND a.finished_at IS NULL"
      (Only (TE.decodeUtf8 (BL.toStrict (A.encode interrupted))))
    -- Liveness is independent of the last publisher check.
    void $ execute_ conn "INSERT INTO provider_worker (singleton) VALUES (true) ON CONFLICT (singleton) DO UPDATE SET heartbeat=now() WHERE provider_worker.heartbeat < now()-interval '10 seconds'"
    pending <- query_ conn
      "SELECT EXISTS(SELECT FROM provider_request WHERE success IS NULL), \
      \(SELECT delivery_generation FROM provider_branch_deployment WHERE retry_at <= now()),clock_timestamp(),check_requested \
      \FROM provider_worker WHERE recheck_at IS NULL OR recheck_at<=now()"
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
          rows <- withDb cfg $ \conn -> query_ conn
            "SELECT r.id,r.provider_url,r.provider_branch,r.revision,r.task::text,u.role='admin',r.started IS NOT NULL, \
            \EXISTS (SELECT FROM provider_move m JOIN provider_handoff_destination d USING (handoff_id) WHERE m.request_id=r.id AND d.retired AND d.reviewed_commit=r.revision) \
            \FROM provider_request r JOIN users u ON u.id=r.user_id WHERE r.success IS NULL ORDER BY r.started NULLS LAST,r.submitted LIMIT 1"
          case rows of
            [] -> automatic (fmap (\generation -> (generation,branch)) fleet)
            [(key,url,branch,requested,task,admin,resuming,transferred)] -> do
              let finish ok message = withDb cfg $ \conn -> void (execute conn
                    "UPDATE provider_request SET success=?,result=? WHERE id=?" (ok :: Bool,message :: Text,key :: Text))
                  send line = withDb cfg $ \conn -> void (execute conn
                    "INSERT INTO provider_request_output (request,message) VALUES (?,?)" (key,line :: Text))
              if not admin || (url,branch) /= (cfg.appRepository.url,cfg.appRepository.branch)
                then finish False "The account or provider settings changed. Review permissions and the configured branch."
                else if requested /= rev && not transferred
                  then finish False ("Requested " <> requested <> " but the provider branch is at " <> rev <> ". Review git log before resubmitting.")
                  else case A.eitherDecodeStrict' (TE.encodeUtf8 task) of
                    Left err -> finish False ("Review the stored version 1 request. " <> T.pack err)
                    Right op -> do
                      withDb cfg $ \conn -> void (execute conn "UPDATE provider_request SET started=COALESCE(started,now()) WHERE id=?" (Only key))
                      when resuming (send "The worker restarted. Checking the accepted request and recorded progress before continuing.")
                      result <- trySynchronous (runExceptT (runInteractive cfg key requested op send))
                      case result of
                        Left err -> finish False (serviceFailure err)
                        Right (Left (WebhookHandoffStarted _)) -> pure ()
                        Right (Left (WebhookPaused reason details)) -> withDb cfg $ \conn -> void (execute conn
                          "UPDATE provider_request SET success=false,result=?,pause=? WHERE id=?" (reason <> ". " <> details,reason,key))
                        Right (Left why) -> finish False (webhookErrorText why)
                        Right (Right ()) -> finish True "Completed."
              pure True
            _ -> pure False
    _ -> pure False
