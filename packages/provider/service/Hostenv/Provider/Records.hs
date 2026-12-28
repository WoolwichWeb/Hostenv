{-# LANGUAGE DuplicateRecordFields, OverloadedStrings, OverloadedRecordDot, NoFieldSelectors, ScopedTypeVariables #-}
-- Select only fields that the operator can use in this session. A connection
-- identifier lets the browser compare SSH settings without receiving options.
module Hostenv.Provider.Records where

import Control.Monad.Trans.Except (runExceptT)
import Data.Text (Text)
import qualified Data.Text as T
import Hostenv.Provider.Config (AppConfig(..), appWorkDir)
import qualified Hostenv.Provider.Config as Config
import qualified Hostenv.Provider.Storage as DB
import qualified Hostenv.Provider.DB.Status as Status
import Hostenv.Provider.Storage (SessionInfo(..), loadProjects, queueIsOpen, repositoryChangesAllowed, requireDB)
import Hostenv.Provider.Handoff (sourceHandoffStatus)
import qualified Hostenv.Provider.HostKeys as K
import Hostenv.Provider.Migration (ReviewedChange, reviewedKeyState)
import qualified Hostenv.Provider.Queue as Requests
import Hostenv.Provider.Publication (publicationStatus)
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
loadQueue cfg = requireDB (Status.loadQueue cfg.appDatabase)

approvalImpact :: AppConfig -> IO Impact
approvalImpact cfg = requireDB (Status.approvalImpact cfg.appDatabase)

overview :: AppConfig -> SessionInfo -> K.Monitor -> Bool -> ReviewedChange -> IO Overview
overview cfg sess monitor cached job = do
  access <- (if cached then K.cachedAccess else K.projectAccess) cfg monitor
  open <- either (const (queueIsOpen cfg)) (pure . (.queueOpen)) access
  handoff <- sourceHandoffStatus cfg
  receiving <- if open then pure False else repositoryChangesAllowed cfg
  updates <- pendingWebhookUpdates cfg
  (_, repository) <- K.deploymentIdentity cfg >>= reviewedKeyState cfg job
  queue <- loadQueue cfg
  publication <- publicationStatus cfg
  Requests.Report _ _ requests progress holds <- Requests.report cfg
  projects <- loadProjects cfg
  inventory <- fmap permissions <$> runExceptT (Access.summary cfg sess (appWorkDir cfg))
  let summarise (Server conn addr (ReviewKey _ old _) lastSuccess) =
        Server conn addr (NeedsReview (not (null old))) lastSuccess
      summarise server = server
      summary result = let view = serverAccess (const "") result
                       in view{servers = map summarise view.servers}
  pure (Overview (summary <$> access) open handoff receiving updates
          (configuration repository) queue publication progress requests holds (projectsFor projects) inventory)
