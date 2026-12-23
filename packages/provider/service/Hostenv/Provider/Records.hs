{-# LANGUAGE DuplicateRecordFields, OverloadedStrings, OverloadedRecordDot, NoFieldSelectors, ScopedTypeVariables #-}
-- Select only fields that the operator can use in this session. A connection
-- identifier lets the browser compare SSH settings without receiving options.
module Hostenv.Provider.Records where

import Control.Monad.Trans.Except (runExceptT)
import Data.Text (Text)
import qualified Data.Text as T
import Database.PostgreSQL.Simple (Connection, query, query_)
import Database.PostgreSQL.Simple.Types (Only(..), (:.)(..))
import Hostenv.Provider.Config (AppConfig(..), appWorkDir)
import qualified Hostenv.Provider.Config as Config
import qualified Hostenv.Provider.DB as DB
import Hostenv.Provider.DB (SessionInfo(..), loadProjects, queueIsOpen, repositoryChangesAllowed, withDb)
import Hostenv.Provider.Handoff (sourceHandoffStatus)
import qualified Hostenv.Provider.HostKeys as K
import Hostenv.Provider.Migration (ReviewedChange, reviewedKeyState)
import qualified Hostenv.Provider.Queue as Requests
import Hostenv.Provider.Publication (publicationStatus, recentProgress)
import qualified Hostenv.Provider.RepositoryAccess as Access
import Hostenv.Provider.Protocol.V1.Admin hiding (Connection)
import qualified Hostenv.Provider.Protocol.V1.Admin as A
import qualified Hostenv.Provider.Sources as Sources
import Hostenv.Provider.WebhookHost (pendingWebhookUpdates)

providerInfo :: AppConfig -> ProviderInfo
providerInfo cfg = ProviderInfo (provider cfg.appRepository) cfg.appGitlabHosts cfg.appFlakeRoot cfg.appDataDir

provider :: Config.ProviderRepository -> ProviderRepository
provider repo = ProviderRepository repo.url repo.branch repo.projectPath

projectsFor :: [(DB.ProjectRow,Bool)] -> [(ProjectRow,Bool)]
projectsFor rows = [(ProjectRow p.projectRepoId p.projectRepoPath p.projectGitHost p.projectFlakeInput,active)
                   | (p,active) <- rows]

permissions :: Access.Review -> Review
permissions review = Review review.version (map entry review.entries) (map entry review.obsolete) review.revision
  where
    repo r = Repository (Sources.host r) (Sources.path r)
    use Sources.Provider = Provider
    use (Sources.Project name) = Project name
    access (g :: Access.Grant) = Grant g.ownerAddress g.connection g.username g.checked g.failure g.retry
    pin (p :: Sources.Pin) = Pin p.name p.project p.revision
    entry (e :: Access.Entry) = Entry (repo e.repo) (use e.use) (map pin e.pins) e.account
      (access <$> e.grant) e.anonymous e.problem (repo <$> e.owner) e.sourceId e.pending e.retryDiscovery
      (Access.scope e.repo e.use) (Access.identifier e)

deploymentKey :: K.DeploymentIdentity -> DeploymentIdentity
deploymentKey K.GenerateIdentity = GenerateIdentity
deploymentKey K.ExistingIdentity = ExistingIdentity
deploymentKey (K.ManagedIdentity key) = ManagedIdentity key

serverAccess :: (Text -> Text) -> K.Access -> Access
serverAccess sign access = Access (map server access.servers) jobs access.queueOpen
  where
    connection (c :: K.Connection) = A.Connection c.node c.destination (K.connectionId c)
    jobs = [Waiting j.event j.description (map connection j.required) | j <- access.waiting]
    server (s :: K.Server) = Server (connection s.connection) s.address trust s.lastSuccess
      where
        key (k :: K.HostKey) = let review = K.reviewId access.waiting s k
                               in HostKey k.algorithm k.fingerprint review (sign review)
        trust = case s.trust of
          K.Connected -> Connected
          K.Refused why -> Refused why
          K.ConnectionProblem why -> ConnectionProblem why
          K.NeedsReview changed -> NeedsReview changed
          K.ReviewKey host old new -> ReviewKey host (map key old) (fmap key new)

-- The public view uses opaque identifiers for the complete SSH destination.
configuration :: RepositoryStatus -> RepositoryStatus
configuration status = status{result = current status.result, problem = fmap failure status.problem}
  where
    current (Latest c) = Latest (check c)
    current (Historical c) = Historical (check c)
    current Unchecked = Unchecked
    check c = c{keys = [k{sshOpts = [K.connectionId (K.Connection k.node k.destination k.sshOpts)]} | k <- c.keys]}
    failure (ConfigurationFailed c msg) = ConfigurationFailed (check c) msg
    failure (PermissionRequired c scope msg) = PermissionRequired (check c) scope msg
    failure (RetryConfiguration c msg) = RetryConfiguration (check c) msg
    failure other = other

loadQueue :: AppConfig -> IO Queue
loadQueue cfg = withDb cfg $ \conn -> do
  let repo = cfg.appRepository
  -- Source failures wait indefinitely. A scope (including the empty scope
  -- for a joint review) identifies a permission request. Other source
  -- failures need a corrected pin. A retry clears the hold.
  branch <- query conn
    "SELECT status, COALESCE(attempted_commit, deployed_commit, seen_commit), details, \
    \(waiting_for_cleanup OR COALESCE(retry_at > now(), false)), \
    \CASE WHEN retry_at='infinity' THEN access_scope END, \
    \COALESCE(retry_at='infinity' AND access_scope IS NULL, false), \
    \CASE WHEN isfinite(retry_at) THEN to_char(retry_at AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI:SS UTC') END, deployed_commit \
    \FROM provider_branch_deployment WHERE (provider_url, provider_branch) = (?, ?)"
    (repo.url, repo.branch)
  -- The worker can clear a temporary error while retaining the last deployment.
  let fleet = [deployment job | job :. _ <- branch, not (T.null (deployment job).status)]
      deployed = case branch of
        [_ :. Only revision] -> revision
        _ -> Nothing
  -- A later push can share the active event ID. Show it as queued until
  -- the worker starts its generation. A failure already describes its job.
  projects <- query_ conn
    "SELECT status, '', details, retry, scope, bad_pin, scheduled FROM (\
    \ SELECT e.id, COALESCE(e.failure, 'Project ' || p.org || '/' || p.project || \
    \   CASE WHEN e.waiting_for_host_key THEN ' is waiting for SSH access.' ELSE ' is queued.' END) AS status, \
    \ COALESCE(e.failure_details, '') AS details, e.failure IS NOT NULL AND (e.waiting_for_cleanup OR (e.available_at > now() AND NOT e.waiting_for_host_key)) AS retry, \
    \ CASE WHEN e.waiting_for_access THEN COALESCE(e.access_scope, '') END AS scope, \
    \ e.failure IS NOT NULL AND e.available_at='infinity' AND NOT (e.waiting_for_access OR e.waiting_for_host_key OR e.waiting_for_cleanup) AS bad_pin, \
    \ CASE WHEN e.failure IS NOT NULL AND isfinite(e.available_at) AND NOT (e.waiting_for_host_key OR e.waiting_for_cleanup OR e.waiting_for_access) \
    \ THEN to_char(e.available_at AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI:SS UTC') END AS scheduled \
    \ FROM webhook_events e JOIN projects p ON p.id = e.project_id \
    \ WHERE e.failure IS NOT NULL OR (e.move_review_generation IS DISTINCT FROM e.generation AND NOT EXISTS \
    \ (SELECT FROM provider_project_deployment d WHERE d.event_id=e.id AND (d.generation IS NULL OR d.generation=e.generation))) \
    \ UNION ALL SELECT NULL, status, details, false, NULL, false, NULL FROM provider_project_deployment AS deployment \
    \ WHERE NOT EXISTS (SELECT FROM webhook_events WHERE id = deployment.event_id AND failure IS NOT NULL)\
    \) AS jobs ORDER BY id NULLS LAST"
  notices <- query_ conn "SELECT event_id, generation, details FROM provider_project_manual_notice ORDER BY event_id DESC, generation DESC"
  moves <- query_ conn
    "SELECT e.id, e.generation, p.org || '/' || p.project, e.cancelled_destination FROM webhook_events e \
    \JOIN projects p ON p.id = e.project_id WHERE e.generation = e.move_review_generation AND e.cancelled_destination IS NOT NULL"
  pure (Queue fleet deployed (map (separateOutput . deployment) projects) notices moves)
  where
    deployment (a,b,c,d,e,f,g) = Deployment a b c d e f g
    -- A scheduled retry can include the original command output after
    -- its summary. Keep that output in the deployment details.
    separateOutput :: Deployment -> Deployment
    separateOutput d = case T.breakOn "\n" d.status of
      (_, "") -> d
      (message, rest) -> d{status=message, output=T.strip (rest <> "\n" <> d.output)}

approvalImpact :: Connection -> IO Impact
approvalImpact db = do
  allowed <- repositoryChangesAllowed db
  rows <- query_ db
    "WITH jobs AS (SELECT waiting_for_access AS access, waiting_for_host_key AS ssh, waiting_for_cleanup AS paused FROM webhook_events \
    \UNION ALL SELECT retry_at='infinity' AND access_scope IS NOT NULL, pending_ssh IS NOT NULL, waiting_for_cleanup FROM provider_branch_deployment \
    \UNION ALL SELECT false, false, true FROM provider_request WHERE pause IS NOT NULL) \
    \SELECT EXISTS(SELECT FROM provider_queue_state WHERE state='open'), EXISTS(SELECT FROM jobs WHERE paused), \
    \count(*) FILTER (WHERE access AND NOT ssh), count(*) FILTER (WHERE ssh) FROM jobs"
  pure $ case rows of
    [(open,paused,waiting,ssh)] -> Impact allowed (not open || paused) waiting ssh
    _ -> Impact False True 0 0

overview :: AppConfig -> SessionInfo -> K.Monitor -> Bool -> ReviewedChange -> IO Overview
overview cfg sess monitor cached job = do
  access <- (if cached then K.cachedAccess else K.projectAccess) cfg monitor
  open <- either (const (queueIsOpen cfg)) (pure . (.queueOpen)) access
  handoff <- sourceHandoffStatus cfg
  receiving <- if open then pure False else withDb cfg repositoryChangesAllowed
  updates <- pendingWebhookUpdates cfg
  (_, repository) <- K.deploymentIdentity cfg >>= reviewedKeyState cfg job
  queue <- loadQueue cfg
  publication <- publicationStatus cfg
  progress <- recentProgress cfg
  requests <- Requests.summary cfg
  holds <- withDb cfg $ \conn -> query_ conn "SELECT id,pause FROM provider_request WHERE pause IS NOT NULL"
  projects <- withDb cfg loadProjects
  inventory <- fmap permissions <$> runExceptT (Access.summary cfg sess (appWorkDir cfg))
  let summarise (Server conn addr (ReviewKey _ old _) lastSuccess) =
        Server conn addr (NeedsReview (not (null old))) lastSuccess
      summarise server = server
      summary result = let view = serverAccess (const "") result
                       in view{servers = map summarise view.servers}
  pure (Overview (summary <$> access) open handoff receiving updates
          (configuration repository) queue publication progress requests holds (projectsFor projects) inventory)
