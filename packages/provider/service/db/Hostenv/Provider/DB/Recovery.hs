module Hostenv.Provider.DB.Recovery
  ( InterruptedAttempt, Observations(..), Link(..), Recovery(..)
  , abandoned, interrupted, intendedGeneration, recoverAttempt ) where

import Control.Monad (forM,unless,void,when)
import Control.Monad.Trans.Except (throwE)
import Data.Int (Int64)
import Data.Text (Text)
import Database.PostgreSQL.Simple (Only(..))
import Hostenv.Provider.DB.Internal.Claims
import Hostenv.Provider.DB.Internal.Connection
import Hostenv.Provider.DB.Internal.Progress (recordSelection)
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types
import Hostenv.Provider.Progress qualified as E

data InterruptedAttempt = InterruptedAttempt Claim Int64 (Maybe Hold) PublicationState
data PublicationState = BeforePlan | PublicationState Publication Text (Maybe Text) FilePath Bool (Maybe Int64) Bool deriving Eq
data Observations = Unavailable | Observed Text Link
data Link = Missing | Selected FilePath Int64
data Recovery = RetryOutstanding | NeedsReview deriving (Show,Eq)

intendedGeneration :: InterruptedAttempt -> Maybe FilePath
intendedGeneration (InterruptedAttempt _ _ _ BeforePlan) = Nothing
intendedGeneration (InterruptedAttempt _ _ _ (PublicationState _ _ _ path _ _ _)) = Just path

-- The caller holds the checkout lock across this read, the external
-- observations and the decision. No PostgreSQL lock spans those effects.
interrupted :: Database -> RequestId -> IO (Either Problem (Maybe InterruptedAttempt))
interrupted db key = readSnapshot db "Inspect interrupted deployment" $ do
  running <- rows "SELECT a.provider_id,a.operation_id,a.installation_id,a.id,a.attempt_number,a.hold_id \
    \FROM deployment.recoverable_attempts a JOIN deployment.client_requests r USING(provider_id,operation_id) \
    \JOIN deployment.deployments d USING(provider_id,operation_id) WHERE r.public_request_id=?" (Only key)
  case running of
    [] -> pure Nothing
    [(p,op,owner,a,n,hold)] -> do
      let c = Claim p op owner a n
      (seqNo,pub) <- latest c
      pure (Just (InterruptedAttempt c seqNo hold pub))
    _ -> throwE UnexpectedRows

-- Only call while holding the exclusive checkout lock. Every remaining
-- open run belongs to a worker that stopped before committing its result.
abandoned :: Database -> IO (Either Problem [InterruptedAttempt])
abandoned db = readSnapshot db "Inspect abandoned worker runs" $ do
  running <- rows "SELECT provider_id,operation_id,installation_id,id,attempt_number,hold_id FROM deployment.recoverable_attempts" ()
  forM running $ \(p,op,owner,a,n,hold) -> do
    let c = Claim p op owner a n
    (seqNo,pub) <- latest c
    pure (InterruptedAttempt c seqNo hold pub)

latest :: Claim -> Tx (Int64,PublicationState)
latest (Claim p op _ _ n) = do
  Only planned <- one "SELECT EXISTS(SELECT FROM deployment.attempt_plans WHERE provider_id=? AND operation_id=? AND attempt_number=?)" (p,op,n)
  if planned then publication p op n else do
    Only seqNo <- one "SELECT max(sequence_number) FROM deployment.events WHERE provider_id=? AND operation_id=?" (p,op)
    pure (seqNo,BeforePlan)

publication :: Provider -> Operation -> Int64 -> Tx (Int64,PublicationState)
publication p op n = do
  (seqNo,pub,revision,base,path,confirmed,number,uncertain) <- one
    "SELECT (SELECT max(sequence_number) FROM deployment.events WHERE provider_id=b.provider_id AND operation_id=b.operation_id),\
    \b.id,coalesce(pin.reviewed_commit,r.commit_hash),old.commit_hash,coalesce(pin.selected_path,g.store_path),b.confirmed_at IS NOT NULL,coalesce(pin.generation_number,s.generation_number),\
    \EXISTS(SELECT FROM deployment.targets t JOIN deployment.target_events te ON (te.provider_id,te.target_id)=(t.provider_id,t.id) \
    \JOIN deployment.progress pr ON (pr.provider_id,pr.event_id)=(te.provider_id,te.event_id) \
    \WHERE (t.provider_id,t.plan_id)=(b.provider_id,b.plan_id) AND pr.tag IN ('RestorePrepared','MigrationAccepted') AND NOT EXISTS (SELECT FROM deployment.confirmations f \
    \WHERE (f.provider_id,f.target_id)=(t.provider_id,t.id)) AND NOT EXISTS (SELECT FROM deployment.migration_events initial \
    \JOIN deployment.migration_events done USING(provider_id,source_server,destination_server) \
    \JOIN deployment.target_events other ON (other.provider_id,other.event_id)=(done.provider_id,done.event_id) \
    \JOIN deployment.progress outcome ON (outcome.provider_id,outcome.event_id)=(done.provider_id,done.event_id) \
    \WHERE (initial.provider_id,initial.event_id,other.target_id)=(te.provider_id,te.event_id,te.target_id) \
    \AND outcome.sequence>pr.sequence AND outcome.tag=CASE pr.tag WHEN 'RestorePrepared' THEN 'RestoreConfirmed' ELSE 'MigrationCompleted' END)) \
    \FROM deployment.attempt_plans a JOIN deployment.publications b USING(provider_id,operation_id,plan_id) \
    \JOIN repository.revisions r ON r.id=b.proposed_revision_id LEFT JOIN repository.revisions old ON old.id=b.base_revision_id \
    \JOIN deployment.generations g ON (g.provider_id,g.id)=(b.provider_id,b.generation_id) \
    \LEFT JOIN deployment.selections s ON (s.provider_id,s.publication_id)=(b.provider_id,b.id) \
    \LEFT JOIN deployment.transferred_pins pin ON (pin.provider_id,pin.operation_id,pin.generation_id,pin.revision_id) \
    \=(b.provider_id,b.operation_id,b.generation_id,b.proposed_revision_id) \
    \WHERE a.provider_id=? AND a.operation_id=? AND a.attempt_number=?" (p,op,n)
  pure (seqNo,PublicationState pub revision base path confirmed number uncertain)

recoverAttempt :: Database -> InterruptedAttempt -> Observations -> IO (Either Problem Recovery)
recoverAttempt db (InterruptedAttempt c@(Claim p op owner attempt n) seqNo hold saved) observation =
  runWrite db "Reconcile interrupted deployment" $ do
    case hold of
      Nothing -> requireClaim c
      Just h -> do
        intake
        found <- rows "SELECT h.id FROM deployment.recoverable_attempts a JOIN deployment.operations o \
          \ON (o.provider_id,o.id)=(a.provider_id,a.operation_id) JOIN deployment.holds h \
          \ON (h.provider_id,h.id)=(a.provider_id,a.hold_id) JOIN local.authority l ON l.provider_id=a.provider_id \
          \WHERE (a.provider_id,a.operation_id,a.installation_id,a.id,a.attempt_number,a.hold_id)=(?,?,?,?,?,?) \
          \FOR NO KEY UPDATE OF o,h FOR SHARE OF l" (p,op,owner,attempt,n,h)
        unless (found == [Only h]) (throwE Stale)
    current <- latest c
    unless (current == (seqNo,saved)) (throwE Stale)
    let retry = do
          case hold of
            Nothing -> void (closeAttempt c "interrupted")
            Just h -> do
              (_,resolution) <- event p op Nothing "released"
              change "UPDATE deployment.holds SET released_at=clock_timestamp(),resolution_sequence=? \
                \WHERE provider_id=? AND id=? AND released_at IS NULL" (resolution,p,h)
          void (event p op Nothing "retry")
          wake
          pure RetryOutstanding
        pause :: Text -> Tx Recovery
        pause reason = do
          when (hold == Nothing) $ do
            void (closeAttempt c "interrupted")
            (ev,paused) <- event p op (Just n) "paused"
            Only h <- one "INSERT INTO deployment.holds(provider_id,operation_id,reason,recovery_sequence) VALUES (?,?,'operator',?) RETURNING id" (p,op,paused)
            explainHold p h reason
            message p ev reason
          pure NeedsReview
        -- The deployment engine always inspects installed profiles before
        -- activation. It cannot infer a migration outcome from those profiles.
        previous link = do
          selections <- rows "SELECT g.store_path,s.generation_number FROM deployment.selections s \
            \JOIN deployment.publications b ON (b.provider_id,b.id)=(s.provider_id,s.publication_id) \
            \JOIN deployment.generations g ON (g.provider_id,g.id)=(b.provider_id,b.generation_id) \
            \WHERE s.provider_id=? ORDER BY s.selected_at DESC LIMIT 1" (Only p)
          let matches = case link of
                Missing -> null selections
                Selected path number -> selections == [(path,number)]
          if not matches then pause "Compare the numbered provider profile with the last recorded selection before retrying." else do
            (ev,_) <- event p op (if hold == Nothing then Just n else Nothing) "selection"
            change "INSERT INTO deployment.progress(provider_id,event_id,tag) VALUES (?,?,'SelectionNotMade')" (p,ev)
            message p ev (E.describeEvent E.SelectionNotMade)
            retry
    case saved of
      BeforePlan -> retry
      PublicationState pub proposed base path confirmed selection uncertain
        | uncertain -> pause "Check the installed profiles and outstanding verification, DNS and migration work before retrying."
        | otherwise -> case observation of
            Unavailable -> pause "Hostenv could not inspect the provider branch or numbered profile. Check Git access and the profile links before retrying."
            Observed revision (Selected actual number)
              | revision == proposed && actual == path && number > 0 && maybe True (==number) selection -> do
                  unless confirmed $ change "UPDATE deployment.publications SET confirmed_at=clock_timestamp(),confirmed_revision_id=proposed_revision_id \
                    \WHERE provider_id=? AND id=? AND confirmed_at IS NULL" (p,pub)
                  when (selection == Nothing) $ recordSelection p op (if hold == Nothing then Just n else Nothing) pub number
                  retry
            Observed revision link
              | selection == Nothing && (revision == proposed || (not confirmed && Just revision == base)) -> previous link
            _ -> pause "Compare the provider branch and selected generation with the saved deployment plan before retrying."
