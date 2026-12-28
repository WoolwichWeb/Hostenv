module Hostenv.Provider.DB.Internal.History (readProgress,foldRecorded,Recorded(..)) where

import Control.Monad.Trans.Except (throwE)
import Data.Text (Text)
import Data.Time (UTCTime)
import Data.Int (Int64)
import Database.PostgreSQL.Simple.Types ((:.)(..))
import Data.Text qualified as T
import Database.PostgreSQL.Simple (fold)
import Database.PostgreSQL.Simple.FromRow (FromRow(..),field)
import Database.PostgreSQL.Simple.Types (PGArray(..))
import Hostenv.Provider.Progress qualified as E
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types

-- Each row represents one event. Aggregate the two ordered collections
-- separately so neither duplicates a target or a snapshot.
data ProgressRow = ProgressRow
  { tag :: Text, store :: Maybe FilePath, base :: Maybe Text
  , nodes :: Maybe (PGArray Text), profiles :: Maybe (PGArray Text)
  , node :: Maybe Text, profile :: Maybe Text, status :: Maybe Text, installed :: Maybe FilePath
  , result :: Maybe Text, detail :: Maybe Text, source :: Maybe Text
  , volumes :: Maybe (PGArray Text), snapshots :: Maybe (PGArray Text)
  , step :: Maybe Text, hostname :: Maybe Text, destination :: Maybe Text
  , failure :: Maybe Text, explanation :: Maybe Text, subject :: Maybe Text
  , published :: Maybe (PGArray Text), rejected :: Maybe (PGArray Text)
  }

instance FromRow ProgressRow where
  fromRow = ProgressRow <$> field <*> field <*> field <*> field <*> field
    <*> field <*> field <*> field <*> field <*> field <*> field <*> field
    <*> field <*> field <*> field <*> field <*> field <*> field <*> field
    <*> field <*> field <*> field

decode :: ProgressRow -> Maybe E.ProgressEvent
decode r = case r.tag of
  "DeploymentPlanned" -> E.DeploymentPlanned <$> r.store <*> pure r.base <*> pairs E.Target r.nodes r.profiles
  "DeploymentStarted" -> pure E.DeploymentStarted
  "SelectionNotMade" -> pure E.SelectionNotMade
  "ActivationStarted" -> E.ActivationStarted <$> target
  "Activated" -> E.Activated <$> target
  "VerificationFinished" -> E.VerificationFinished <$> target <*> case r.result of
    Just "passed" -> pure E.ChecksPassed
    Just "failed" -> E.ChecksFailed <$> r.detail
    Just "unnecessary" -> pure E.NoChecksRequired
    Just "skipped" -> pure E.ChecksSkipped
    _ -> Nothing
  "ApplicationVerified" -> E.ApplicationVerified <$> target
  "DnsCompleted" -> E.DnsCompleted <$> target
  "ProfileInspected" | r.status == Just "reachable" -> E.ProfileInspected <$> target <*> pure r.installed
  "InspectionFailed" | r.status `elem` [Just "unreachable",Just "failed"] ->
    E.InspectionFailed <$> target <*> pure (r.status == Just "unreachable")
  "TargetConfirmed" -> E.TargetConfirmed <$> target
  "TargetFailed" -> E.TargetFailed <$> target <*> problem
  "StepCompleted" -> E.StepCompleted <$> (r.step >>= readStep)
  "RetiredDnsRecord" -> E.RetiredDnsRecord <$> r.hostname <*> r.destination
  "RestorePrepared" -> E.RestorePrepared <$> target <*> r.source <*> files
  "RestoreConfirmed" -> E.RestoreConfirmed <$> target <*> files
  "MigrationAccepted" -> E.MigrationAccepted <$> target <*> r.source
  "MigrationCompleted" -> E.MigrationCompleted <$> target <*> r.source
  _ -> Nothing
  where
    target = E.Target <$> r.node <*> r.profile
    files = pairs (,) r.volumes r.snapshots
    pairs _ Nothing Nothing = Just []
    pairs f (Just (PGArray a)) (Just (PGArray b)) | length a == length b = Just (zipWith f a b)
    pairs _ _ _ = Nothing
    readStep name = lookup name [(T.pack (show s),s) | s <-
      [E.Authority,E.RepositoryAccess,E.SourcePin,E.Planning,E.Validation,E.Publication,E.Activation,
       E.Verification,E.Dns,E.Migration,E.Cleanup,E.Recording]]
    problem = case r.failure of
      Just "Review" -> E.Review <$> r.explanation
      Just "Unavailable" -> E.Unavailable <$> r.explanation
      Just "Cancelled" -> E.Cancelled <$> r.explanation
      Just "AccessRequired" -> E.AccessRequired <$> r.subject <*> r.explanation
      Just "ProjectsRejected" -> E.ProjectsRejected <$> (fromPGArray <$> r.published) <*> (fromPGArray <$> r.rejected)
      _ -> E.Failure <$> (r.failure >>= readStep) <*> r.explanation

readProgress :: Provider -> (a -> E.ProgressEvent -> a) -> a -> Tx a
readProgress p advance = foldRecorded p 0 (\a _ -> advance a)

data Recorded = Recorded Int64 UTCTime (Maybe Text) (Maybe Text) Bool

foldRecorded :: Provider -> Int64 -> (a -> Recorded -> E.ProgressEvent -> a) -> a -> Tx a
foldRecorded p after advance initial = do
  result <- onConnection $ \conn -> fold conn
    "WITH targets AS (SELECT provider_id,plan_id,array_agg(server_name::text ORDER BY position) nodes,\
    \array_agg(profile_name::text ORDER BY position) profiles FROM deployment.targets WHERE provider_id=? AND position IS NOT NULL GROUP BY provider_id,plan_id),\
    \files AS (SELECT provider_id,event_id,array_agg(volume ORDER BY position) volumes,array_agg(snapshot ORDER BY position) snapshots \
    \FROM deployment.snapshots WHERE provider_id=? GROUP BY provider_id,event_id) \
    \SELECT x.sequence,e.occurred_at,c.public_request_id,rev.commit_hash,\
    \coalesce(a0.started_at>=w.local_since,true),x.tag,g.store_path,b.commit_hash,ts.nodes,ts.profiles,coalesce(t.server_name,so.server_name),\
    \coalesce(t.profile_name,po.profile_name),so.outcome,po.installed_path,v.result,v.explanation,m.source_server,\
    \files.volumes,files.snapshots,s.step,h.hostname,h.destination,f.failure_type,f.explanation,f.subject,f.published_projects,f.rejected_projects \
    \FROM deployment.progress x JOIN deployment.events e ON (e.provider_id,e.id)=(x.provider_id,x.event_id) \
    \LEFT JOIN deployment.attempts a0 ON (a0.provider_id,a0.operation_id,a0.attempt_number)=(e.provider_id,e.operation_id,e.attempt_number) \
    \LEFT JOIN deployment.attempt_inputs ai ON (ai.provider_id,ai.attempt_id)=(a0.provider_id,a0.id) \
    \LEFT JOIN repository.revisions rev ON rev.id=ai.revision_id LEFT JOIN local.provider_worker w ON w.singleton \
    \LEFT JOIN deployment.client_requests c ON (c.provider_id,c.operation_id)=(e.provider_id,e.operation_id) \
    \LEFT JOIN deployment.attempt_plans a ON (a.provider_id,a.operation_id,a.attempt_number)=(e.provider_id,e.operation_id,e.attempt_number) \
    \AND x.tag='DeploymentPlanned' LEFT JOIN deployment.plans pl ON (pl.provider_id,pl.id)=(a.provider_id,a.plan_id) \
    \LEFT JOIN deployment.generations g ON (g.provider_id,g.id)=(pl.provider_id,pl.generation_id) \
    \LEFT JOIN repository.revisions b ON b.id=pl.base_revision_id LEFT JOIN targets ts ON (ts.provider_id,ts.plan_id)=(a.provider_id,a.plan_id) \
    \LEFT JOIN deployment.target_events te ON (te.provider_id,te.event_id)=(x.provider_id,x.event_id) \
    \LEFT JOIN deployment.targets t ON (t.provider_id,t.id)=(te.provider_id,te.target_id) \
    \LEFT JOIN deployment.inspections i ON (i.provider_id,i.event_id)=(x.provider_id,x.event_id) \
    \LEFT JOIN deployment.server_observations so ON (so.provider_id,so.id)=(i.provider_id,i.observation_id) \
    \LEFT JOIN deployment.profile_observations po ON (po.provider_id,po.observation_id)=(i.provider_id,i.observation_id) \
    \LEFT JOIN deployment.verification_results v ON (v.provider_id,v.event_id)=(x.provider_id,x.event_id) \
    \LEFT JOIN deployment.migration_events m ON (m.provider_id,m.event_id)=(x.provider_id,x.event_id) \
    \LEFT JOIN files ON (files.provider_id,files.event_id)=(x.provider_id,x.event_id) \
    \LEFT JOIN deployment.step_results s ON (s.provider_id,s.event_id)=(x.provider_id,x.event_id) \
    \LEFT JOIN deployment.retired_records h ON (h.provider_id,h.event_id)=(x.provider_id,x.event_id) \
    \LEFT JOIN deployment.failures f ON (f.provider_id,f.event_id)=(x.provider_id,x.event_id) \
    \WHERE x.provider_id=? AND x.sequence>? ORDER BY x.sequence" (p,p,p,after) (Right initial)
    (\acc ((pos,at,request,revision,recent) :. row) -> pure $! do
      previous <- acc
      progress <- maybe (Left Incomplete) Right (decode row)
      pure $! advance previous (Recorded pos at request revision recent) progress)
  either throwE pure result
