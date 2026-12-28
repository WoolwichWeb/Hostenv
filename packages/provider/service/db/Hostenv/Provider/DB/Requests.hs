module Hostenv.Provider.DB.Requests
  ( Inputs(..), Selection(..), Submission(..), ClaimOutcome(..), Work, Result(..), Completion(..)
  , submitRequest, claimNext, workClaim, workRequest, workTask, workRevision, workPin
  , appendMessage, savePreparation, finishRequest, retryAttempt, resumeRequest, followRequest
  , releaseCleanup, addDependency, withdrawReview, shortenReview
  ) where

import Control.Monad (forM_, unless, void, when)
import Control.Monad.Trans.Except (throwE)
import Data.Text (Text)
import Data.Int (Int64)
import Data.Time (UTCTime)
import Database.PostgreSQL.Simple (Only(..))
import Hostenv.Provider.Generation qualified as G
import Hostenv.Provider.Progress qualified as E
import Hostenv.Provider.Protocol.V1 qualified as V
import Hostenv.Provider.DB.Internal.Access (releaseHold)
import Hostenv.Provider.DB.Internal.Claims
import Hostenv.Provider.DB.Internal.Connection
import Hostenv.Provider.DB.Internal.Inputs
import Hostenv.Provider.DB.Internal.Preparations
import Hostenv.Provider.DB.Internal.Progress (requireEvidence)
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types

submitRequest :: Database -> Login -> RequestId -> Inputs -> Selection -> IO (Either Problem Submission)
submitRequest db login key inputs selected =
  runWrite db "Submit request" (submit login key inputs selected)

claimNext :: Database -> IO (Either Problem ClaimOutcome)
claimNext db = runWrite db "Claim request" claim >>= \case
  Left issue@Broken{} -> runWrite db "Inspect request" (holdIfBroken issue)
  Left err -> pure (Left err)
  Right work -> pure (Right (maybe Idle Ready work))

workClaim :: Work -> Claim
workClaim (Work c _ _ _ _ _) = c

workRequest :: Work -> RequestId
workRequest (Work _ key _ _ _ _) = key

workTask :: Work -> V.Task
workTask (Work _ _ _ _ task _) = task

workRevision :: Work -> Text
workRevision (Work _ _ _ rev _ _) = rev

workPin :: Work -> Maybe Text
workPin (Work _ _ _ _ _ path) = path

appendMessage :: Database -> Claim -> Text -> IO (Either Problem ())
appendMessage db c = runWrite db "Append request message" . append c

savePreparation :: Database -> Claim -> G.Preparation -> IO (Either Problem Text)
savePreparation db c saved = runWrite db "Save preparation" $ do
  requireClaim c
  let Claim p op _ _ _ = c
  Only prior <- one "SELECT EXISTS (SELECT FROM deployment.preparations WHERE provider_id=? AND operation_id=?)" (p,op)
  label <- saveReview c saved
  unless prior (append c (E.describeEvent (E.GenerationPrepared label)))
  pure label

withdrawReview :: Database -> Login -> Text -> IO (Either Problem ())
withdrawReview db login name = editReview db login name Nothing

shortenReview :: Database -> Login -> Text -> UTCTime -> IO (Either Problem ())
shortenReview db login name time = editReview db login name (Just time)

editReview :: Database -> Login -> Text -> Maybe UTCTime -> IO (Either Problem ())
editReview db login name time = runWrite db "Close or shorten review" $ do
  p <- providerLock
  void (administrator p login)
  result <- rows "UPDATE deployment.preparations SET withdrawn_at=CASE WHEN ?::timestamptz IS NULL THEN clock_timestamp() END,\
    \expires_at=coalesce(?,expires_at) WHERE provider_id=? AND public_name=? AND consumed_at IS NULL AND withdrawn_at IS NULL \
    \AND (expires_at IS NULL OR (expires_at>clock_timestamp() AND (?::timestamptz IS NULL OR ?<expires_at))) RETURNING public_name"
    (time,time,p,name,time,time)
  unless (result == [Only name]) (throwE ExpiredReview)
  advanceCounter p

addDependency :: Database -> Login -> Operation -> Operation -> IO (Either Problem ())
addDependency db login op prerequisite = runWrite db "Add request dependency" $ do
  p <- providerLock
  void (administrator p login)
  locked <- rows "SELECT id FROM deployment.operations WHERE provider_id=? AND id IN (?,?) AND outcome IS NULL \
                 \ORDER BY id FOR NO KEY UPDATE" (p,op,prerequisite)
  unless (length (locked :: [Only Operation]) == 2) (throwE Conflict)
  Only blocked <- one "WITH RECURSIVE dependencies(id) AS (SELECT ?::uuid UNION SELECT d.prerequisite_id \
    \FROM deployment.operation_dependencies d JOIN dependencies t ON t.id=d.operation_id WHERE d.provider_id=?) \
    \SELECT EXISTS(SELECT FROM dependencies WHERE id=?) OR EXISTS(SELECT FROM deployment.attempts WHERE provider_id=? AND operation_id=?)"
    (prerequisite,p,op,p,op)
  when blocked (throwE Conflict)
  change "INSERT INTO deployment.operation_dependencies(provider_id,operation_id,prerequisite_id) VALUES (?,?,?)" (p,op,prerequisite)
  advanceCounter p

data Result = Succeeded Text | Failed Text | CleanupFailed Text deriving (Eq,Show)

finishRequest :: Database -> Claim -> Result -> IO (Either Problem Completion)
finishRequest db c@(Claim p op _ _ n) result = runWrite db "Finish request" $ do
  let (outcome,body,cleanup) = case result of
        Succeeded text -> ("succeeded",text,False)
        Failed text -> ("failed",text,False)
        CleanupFailed text -> ("failed",text,True)
  lockClaim c >>= \case
    Just previous -> do
      Only held <- one "SELECT EXISTS (SELECT FROM deployment.holds WHERE provider_id=? AND operation_id=? AND reason='cleanup')" (p,op)
      if previous == (outcome,body) && held == cleanup then pure AlreadyFinished else throwE Conflict
    Nothing -> do
      when (outcome == "succeeded") $ do
        (complete,deploy) <- one "SELECT CASE o.kind WHEN 'deploy' THEN EXISTS (SELECT FROM deployment.attempt_plans a \
          \WHERE a.provider_id=o.provider_id AND a.operation_id=o.id AND a.attempt_number=?) \
          \WHEN 'prepare' THEN EXISTS (SELECT FROM deployment.preparations r WHERE r.provider_id=o.provider_id AND r.operation_id=o.id) \
          \ELSE true END,o.kind='deploy' FROM deployment.operations o WHERE o.provider_id=? AND o.id=?" (n,p,op)
        unless complete (throwE Incomplete)
        when deploy (checkTargets p op n)
      ev <- closeAttempt c outcome
      when (outcome == "failed") $ failure p ev body False
      when cleanup $ do
        Only h <- one "INSERT INTO deployment.holds(provider_id,operation_id,reason) VALUES (?,?,'cleanup') RETURNING id" (p,op)
        explainHold p h body
      terminal c outcome body
      pure Completed

-- Profile-only verification can finish while the server still owes DNS
-- work. Its evidence must be current, just as for target confirmation.
checkTargets :: Provider -> Operation -> Int64 -> Tx ()
checkTargets p op n = do
  pending <- rows "SELECT t.id,EXISTS (SELECT FROM deployment.requested_profiles pr WHERE \
    \(pr.provider_id,pr.deployment_id,pr.profile_name)=(a.provider_id,a.operation_id,t.profile_name) \
    \AND (pr.expected_server_name IS NULL OR pr.expected_server_name=t.server_name)) AND \
    \coalesce((SELECT x.tag='ApplicationVerified' FROM deployment.target_events te JOIN deployment.progress x \
    \USING(provider_id,event_id) WHERE (te.provider_id,te.target_id,te.attempt_number)=(t.provider_id,t.id,a.attempt_number) \
    \ORDER BY x.sequence DESC LIMIT 1),false) AND EXISTS (SELECT FROM deployment.targets previous \
    \JOIN deployment.requirements dns ON (dns.provider_id,dns.target_id)=(previous.provider_id,previous.id) \
    \WHERE previous.provider_id=t.provider_id AND previous.server_name=t.server_name AND previous.profile_name=t.profile_name AND dns.requirement_type='dns' \
    \AND NOT EXISTS(SELECT FROM deployment.confirmations z WHERE z.provider_id=previous.provider_id AND z.target_id=previous.id)) \
    \FROM deployment.attempt_plans a JOIN deployment.targets t USING(provider_id,plan_id) \
    \LEFT JOIN deployment.confirmations f ON (f.provider_id,f.target_id)=(t.provider_id,t.id) \
    \WHERE a.provider_id=? AND a.operation_id=? AND a.attempt_number=? AND f.id IS NULL \
    \AND (NOT EXISTS (SELECT FROM deployment.requirements WHERE provider_id=t.provider_id AND target_id=t.id) \
    \OR EXISTS (SELECT FROM deployment.requirements r LEFT JOIN deployment.fulfilments x \
    \ON (x.provider_id,x.requirement_id)=(r.provider_id,r.id) WHERE r.provider_id=t.provider_id AND r.target_id=t.id AND x.requirement_id IS NULL)) \
    \FOR UPDATE OF t" (p,op,n)
  forM_ pending $ \(item,verified) -> do
    unless verified (throwE Incomplete)
    requireEvidence p item

failure :: Provider -> Event -> Text -> Bool -> Tx ()
failure p ev body retry = change
  "INSERT INTO deployment.failures(provider_id,event_id,failure_type,explanation,retryable,next_step) \
  \VALUES (?,?,'request',?,?,'Check the failed step and the checkout before retrying.')" (p,ev,body,retry)

retryAttempt :: Database -> Claim -> E.Problem -> UTCTime -> IO (Either Problem ())
retryAttempt db c@(Claim p op _ _ n) problem next = runWrite db "Schedule request retry" $ do
  requireClaim c
  ev <- closeAttempt c "failed"
  failure p ev (E.problemText problem) True
  change "UPDATE deployment.operations SET eligible_at=? WHERE provider_id=? AND id=? AND outcome IS NULL" (next,p,op)
  (retry,_) <- event p op (Just n) "retry"
  message p retry (E.problemText problem)
  wake

-- An inspection hold protects an unfinished request belonging to the
-- caller. A failed cleanup can block the whole queue after a result has
-- been delivered, so any administrator may confirm its repair.
resumeRequest :: Database -> Login -> RequestId -> IO (Either Problem ())
resumeRequest = releaseRequest True

releaseCleanup :: Database -> Login -> RequestId -> IO (Either Problem ())
releaseCleanup = releaseRequest False

releaseRequest :: Bool -> Database -> Login -> RequestId -> IO (Either Problem ())
releaseRequest inspect db login key = runWrite db "Release request hold" $ do
  p <- providerLock
  (user,_) <- administrator p login
  locked <- rows "SELECT o.id,h.id,h.reason='inspection' FROM deployment.operations o JOIN deployment.client_requests r \
    \ON (r.provider_id,r.operation_id)=(o.provider_id,o.id) JOIN deployment.holds h \
    \ON (h.provider_id,h.operation_id)=(o.provider_id,o.id) WHERE o.provider_id=? AND r.public_request_id=? \
    \AND h.released_at IS NULL AND ((o.outcome='failed' AND h.reason='cleanup') OR \
    \(? AND o.outcome IS NULL AND r.user_id=? AND h.reason='inspection')) FOR UPDATE OF o,h" (p,key,inspect,user)
  case locked of
    [(op,h,needsCheck)] -> do
      when needsCheck (void (decodeWork p op))
      releaseHold p user op h
      wake
    _ -> throwE Stale

followRequest :: Database -> Login -> RequestId -> Int -> IO (Either Problem [V.Reply])
followRequest db login key cursor = readSnapshot db "Follow request" $ do
  when (cursor < 0) (throwE Incomplete)
  matchesKey <- rows "SELECT r.provider_id,r.operation_id,o.outcome,f.message,prep.public_name FROM deployment.client_requests r \
    \JOIN repository.configuration cfg USING(provider_id) JOIN local.authority auth USING(provider_id) JOIN identity.accounts a ON a.user_id=r.user_id \
    \JOIN identity.users u ON u.id=r.user_id AND u.disabled_at IS NULL \
    \JOIN identity.provider_memberships m ON (m.provider_id,m.user_id)=(r.provider_id,r.user_id) \
    \JOIN deployment.operations o ON (o.provider_id,o.id)=(r.provider_id,r.operation_id) \
    \LEFT JOIN deployment.request_results f ON (f.provider_id,f.operation_id)=(r.provider_id,r.operation_id) \
    \LEFT JOIN deployment.preparations prep ON (prep.provider_id,prep.operation_id)=(r.provider_id,r.operation_id) \
    \AND EXISTS(SELECT FROM deployment.previews v WHERE (v.provider_id,v.operation_id)=(r.provider_id,r.operation_id)) \
    \WHERE auth.mode<>'retired' AND a.login_number=? AND m.role='admin' AND r.public_request_id=?" (login,key)
  case matchesKey of
    [(p,op,outcome,body,prepared)] -> do
      messages <- rows "SELECT e.sequence_number,m.message FROM deployment.events e JOIN deployment.messages m \
                       \ON (e.provider_id,e.id)=(m.provider_id,m.event_id) WHERE e.provider_id=? AND e.operation_id=? \
                       \AND e.sequence_number>? ORDER BY e.sequence_number" (p :: Provider,op :: Operation,cursor)
      finalReply <- case (outcome :: Maybe Text,body,prepared) of
        (Nothing,Nothing,_) -> pure []
        (Just "succeeded",Just _,Just name) -> pure [V.Prepared name]
        (Just status,Just msg,_) -> pure [V.Finished (status == "succeeded") msg]
        _ -> throwE Incomplete
      pure (map (uncurry V.Progress) messages <> finalReply)
    [] -> pure [V.Missing]
    _ -> throwE UnexpectedRows
