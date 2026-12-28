module Hostenv.Provider.DB.Internal.Claims where

import Control.Monad (unless, void)
import Control.Monad.Trans.Except (catchE,throwE)
import Data.Text (Text)
import Database.PostgreSQL.Simple (Only(..))
import Hostenv.Provider.DB.Internal.Inputs
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types

eligible :: Provider -> Operation -> Tx Bool
eligible p op = fromOnly <$> one "SELECT EXISTS (SELECT FROM deployment.eligible_operations \
                               \WHERE provider_id=? AND id=?)" (p,op)

claim :: Tx (Maybe Work)
claim = do
  intake
  authority <- rows "SELECT provider_id,installation_id FROM local.authority JOIN repository.configuration USING(provider_id) WHERE mode='active' \
                    \FOR UPDATE OF authority SKIP LOCKED" ()
  case authority of
    [(p,owner)] -> do
      -- Membership and dependency changes also lock the provider. Re-read
      -- the account after this lock, never from the candidate query.
      lockProvider p
      ops <- rows "SELECT o.id FROM deployment.operations o JOIN deployment.eligible_operations e USING(provider_id,id) \
        \JOIN deployment.client_requests c ON (c.provider_id,c.operation_id)=(o.provider_id,o.id) \
        \WHERE o.provider_id=? ORDER BY o.priority DESC,o.eligible_at,o.accepted_at,o.id \
        \LIMIT 1 FOR NO KEY UPDATE OF o SKIP LOCKED" (Only p)
      case ops of
        [Only op] -> do
          ready <- eligible p op
          if not ready then pure Nothing else do
            c <- startAttempt p op owner
            let Claim _ _ _ a n = c
            (key,rev,commit,task,pin) <- decodeWork p op
            change "INSERT INTO deployment.attempt_inputs(provider_id,attempt_id,revision_id) VALUES (?,?,?)" (p,a,rev)
            void (event p op (Just n) "claimed")
            Only permitted <- one "SELECT m.role='admin' AND u.disabled_at IS NULL FROM deployment.client_requests r \
              \JOIN identity.provider_memberships m USING(provider_id,user_id) JOIN identity.users u ON u.id=m.user_id \
              \WHERE r.provider_id=? AND r.operation_id=? FOR SHARE OF m,u" (p,op)
            if permitted then pure (Just (Work c key rev commit task pin)) else do
              void (closeAttempt c "failed")
              terminal c "failed" "The submitting account no longer has administrator access. Review membership before submitting again."
              pure Nothing
        [] -> pure Nothing
        _ -> throwE UnexpectedRows
    [] -> pure Nothing
    _ -> throwE UnexpectedRows

holdIfBroken :: Problem -> Tx ClaimOutcome
holdIfBroken issue@(Broken p op reason) = do
  intake
  void (one @(Only Provider) @(Only Installation)
    "SELECT installation_id FROM local.authority WHERE provider_id=? AND mode='active' FOR UPDATE" (Only p))
  void (one @(Provider,Operation) @(Only Operation)
    "SELECT id FROM deployment.operations WHERE provider_id=? AND id=? FOR NO KEY UPDATE" (p,op))
  ready <- eligible p op
  if not ready then pure Idle else
    (decodeWork p op >> pure Idle) `catchE` \err ->
      if err /= issue then throwE err else do
        Only h <- one "INSERT INTO deployment.holds(provider_id,operation_id,reason) \
                      \VALUES (?,?,'inspection') RETURNING id" (p,op)
        explainHold p h reason
        (ev,_) <- event p op Nothing "paused"
        change "INSERT INTO deployment.messages(provider_id,event_id,message) VALUES (?,?,?)" (p,ev,reason)
        Only key <- one "SELECT public_request_id FROM deployment.client_requests WHERE provider_id=? AND operation_id=?" (p,op)
        pure (Held key reason)
holdIfBroken other = throwE other

-- The same lock protects progress and completion. A terminal result can
-- only be replayed for the attempt recorded on its result event.
lockClaim :: Claim -> Tx (Maybe (Text,Text))
lockClaim (Claim p op owner a n) = do
  intake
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
    [Only (Just outcome)] -> do
      results <- rows "SELECT r.message FROM deployment.request_results r JOIN deployment.events e \
        \ON (e.provider_id,e.operation_id,e.sequence_number)=(r.provider_id,r.operation_id,r.result_sequence) \
        \JOIN deployment.attempts a ON (a.provider_id,a.operation_id,a.attempt_number)=(e.provider_id,e.operation_id,e.attempt_number) \
        \WHERE r.provider_id=? AND r.operation_id=? AND e.event_type='result' AND a.outcome=? AND a.id=? \
        \AND a.installation_id=? AND a.attempt_number=?" (p,op,outcome,a,owner,n)
      case results of
        [Only msg] -> pure (Just (outcome,msg))
        _ -> throwE Stale
    _ -> throwE Stale

closeAttempt :: Claim -> Text -> Tx Event
closeAttempt (Claim p op owner a n) outcome = do
  change "UPDATE deployment.attempts SET finished_at=clock_timestamp(),outcome=? WHERE provider_id=? \
         \AND id=? AND operation_id=? AND installation_id=? AND attempt_number=? AND finished_at IS NULL" (outcome,p,a,op,owner,n)
  change "UPDATE local.worker_runs SET stopped_at=clock_timestamp() WHERE provider_id=? AND attempt_id=? \
         \AND installation_id=? AND stopped_at IS NULL" (p,a,owner)
  fst <$> event p op (Just n) outcome

requireClaim :: Claim -> Tx ()
requireClaim c = lockClaim c >>= mapM_ (const (throwE Stale))

message :: Provider -> Event -> Text -> Tx ()
message p ev body = change "INSERT INTO deployment.messages(provider_id,event_id,message) VALUES (?,?,?)" (p,ev,body)

append :: Claim -> Text -> Tx ()
append c@(Claim p op _ _ n) body = do
  requireClaim c
  (ev,_) <- event p op (Just n) "progress"
  message p ev body

terminal :: Claim -> Text -> Text -> Tx ()
terminal (Claim p op _ _ n) outcome body = do
  change "UPDATE deployment.operations SET completed_at=clock_timestamp(),outcome=? WHERE provider_id=? AND id=? AND outcome IS NULL"
    (outcome,p,op)
  (_,seqNo) <- event p op (Just n) "result"
  change "INSERT INTO deployment.request_results(provider_id,operation_id,message,result_sequence) VALUES (?,?,?,?)" (p,op,body,seqNo)

startAttempt :: Provider -> Operation -> Installation -> Tx Claim
startAttempt p op owner = do
  (a,n) <- one "INSERT INTO deployment.attempts(provider_id,operation_id,installation_id,attempt_number) \
    \SELECT ?,?,?,coalesce(max(attempt_number),0)+1 FROM deployment.attempts \
    \WHERE provider_id=? AND operation_id=? RETURNING id,attempt_number" (p,op,owner,p,op)
  change "INSERT INTO local.worker_runs(provider_id,installation_id,attempt_id,changes_provider) \
         \SELECT ?,?,?,kind NOT IN ('preview','check') FROM deployment.operations WHERE provider_id=? AND id=?" (p,owner,a,p,op)
  pure (Claim p op owner a n)
