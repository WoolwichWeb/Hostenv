{-# LANGUAGE DeriveAnyClass #-}
-- Only data needed to display a review crosses this boundary. The service
-- keeps the signing secret, database session and GitLab credentials.
module Hostenv.Provider.Protocol.V1.Admin where

import Data.Aeson (FromJSON,ToJSON)
import Data.Int (Int64)
import Data.Text (Text)
import Data.List.NonEmpty (NonEmpty)
import Data.Time (UTCTime)
import GHC.Generics (Generic)
import Hostenv.Provider.Progress qualified as E

-- A command describes a provider operation. Identifiers for a reviewed
-- change travel with the decision so that the service can recheck it.
data Action
  = GetOverview ObservationMode
  | GetServers ObservationMode (Maybe Receipt)
  | GetPermissions Source
  | GetRegistration Text
  | ListProjects
  | GetConnection
  | GetMigration
  | ConnectRepository
  | PrepareMigration
  | PublishMigration Text
  | ChangePermissions Source (Maybe Text) Text PermissionChange
  | RegisterProject Text Text Text (Maybe (Int64,Int64))
  | AddProject Int64 (Maybe Text) (Maybe Text) (Maybe Text) (Maybe Text)
  | CheckServers
  | CheckRepository
  | EnableWebhook
  | ResumeRequest Text
  | RetryProvider
  | RetryProjects
  | RetryMove Int64 Int64
  | DismissNotice Int64 Int64
  | PrepareDeploymentKey
  | PublishDeploymentKey Text
  | GenerateDeploymentKey
  | RetryConnections
  | TrustHostKey Text Text Text Verification
  | ListWorkstations
  | GrantWorkstation Text
  | RevokeWorkstation Text
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data ObservationMode = Refresh | Cached
  deriving (Eq, Show, Generic, FromJSON, ToJSON)
data Source = Checkout | Branch | MigrationInputs | InitialInputs
  deriving (Eq, Show, Generic, FromJSON, ToJSON)
data PermissionChange = Allow [Text] | Recheck Text | Remove Text
  deriving (Eq, Show, Generic, FromJSON, ToJSON)
data Verification = Console Text | ComparedManually
  deriving (Eq, Show, Generic, FromJSON, ToJSON)
data Receipt = Receipt Text Bool Text
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data ProviderRepository = ProviderRepository {url :: Text, branch :: Text, projectPath :: Text}
  deriving (Eq, Show, Generic, FromJSON, ToJSON)
data ProviderInfo = ProviderInfo
  { repository :: ProviderRepository, gitlabHosts :: [Text], flakeRoot :: FilePath, dataDir :: FilePath }
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data SetupState = Disconnected ProviderRepository | MigrationRequired | Operational
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data Observation
  = Status Overview
  | ConnectionState SetupState
  | ConnectionFailed ProviderRepository Text
  | ConnectedRepository SetupState Bool
  | MigrationState ChangeState
  | MigrationStarted
  | MigrationChanged ChangeState
  | ServerState (Maybe ServerResult) (Either Text Access) (Either Text DeploymentIdentity) ChangeState RepositoryStatus
  | KeyPublicationStarted
  | Trusted Receipt
  | Permissions [(ProjectRow,Bool)] Impact (Either Text Review) [Text]
  | PermissionsChanged [Text] (Maybe Text)
  | DiscoveryFailed Text
  | Registration Text (Text,Text) (Maybe (Int64,Int64))
  | Repositories Text [GitlabProject]
  | ProjectRegistered Text
  | ProjectRejected Text
  | RepositoryChecked Bool
  | QueueUpdated
  | Workstations [(Text,Text)]
  | WorkstationGranted Text
  | WorkstationRevoked Text
  | Rejected Text
  | Unavailable Text
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data ServerResult = AccessChecked | IdentityGenerated | Retried [Text] | KeySaved Text Bool | AccessFailed Text
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data GitlabProject = GitlabProject {glProjectId :: Int64, glProjectPath :: Text}
  deriving (Eq, Show, Generic, FromJSON, ToJSON)
data MoveStatus = Moving Text | Stalled Text | Finished Text
  deriving (Eq, Show, Generic, FromJSON, ToJSON)
data Deployment = Deployment
  { status :: Text, revision :: Text, output :: Text
  , retry :: Bool, permission :: Maybe Text, badPin :: Bool, scheduled :: Maybe Text }
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data Queue = Queue
  { fleet :: [Deployment], lastDeployed :: Maybe Text, projects :: [Deployment]
  , notices :: [(Int64, Int64, Text)], moves :: [(Int64, Int64, Text, Text)] }
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data Overview = Overview
  { access :: Either Text Access, open :: Bool, handoff :: Maybe MoveStatus, receiving :: Bool
  , updates :: [(Text,Text,Maybe Text,Maybe Text)], repository :: RepositoryStatus, queue :: Queue
  , publication :: Maybe Text, progress :: [Text], requests :: [Text], holds :: [(Text,Text)]
  , projects :: [(ProjectRow,Bool)], inventory :: Either Text Review }
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data Repository = Repository Text Text
  deriving (Ord, Eq, Show, Generic, FromJSON, ToJSON)
data Use = Provider | Project Text
  deriving (Ord, Eq, Show, Generic, FromJSON, ToJSON)
data Pin = Pin {name :: Text, project :: Bool, revision :: Maybe Text}
  deriving (Eq, Show, Generic, FromJSON, ToJSON)
data ProjectRow = ProjectRow
  { projectRepoId :: Int64, projectRepoPath :: Text, projectGitHost :: Text, projectFlakeInput :: Text }
  deriving (Eq, Show, Generic, FromJSON, ToJSON)
data Grant = Grant
  { ownerAddress :: Text, connection :: Int, username :: Text
  , checked :: Maybe Text, failure :: Maybe Text, retry :: Maybe Text }
  deriving (Eq, Show, Generic, FromJSON, ToJSON)
data Entry = Entry
  { repo :: Repository, use :: Use, pins :: [Pin], account :: Maybe Int
  , grant :: Maybe Grant, anonymous :: Bool, problem :: Maybe Text
  , owner :: Maybe Repository, sourceId :: Maybe Int64, pending :: Maybe Text
  , retryDiscovery :: Bool, scope :: Text, identifier :: Text }
  deriving (Eq, Show, Generic, FromJSON, ToJSON)
data Review = Review { version :: Text, entries :: [Entry], obsolete :: [Entry], revision :: Text }
  deriving (Eq, Show, Generic, FromJSON, ToJSON)
data Impact = Impact { canChange :: Bool, paused :: Bool, waiting :: Int, ssh :: Int }
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data Connection = Connection { node :: Text, destination :: Text, identity :: Text }
  deriving (Eq, Show, Generic, FromJSON, ToJSON)
data HostKey = HostKey
  { algorithm :: Text, fingerprint :: Text, review :: Text, proof :: Text }
  deriving (Eq, Show, Generic, FromJSON, ToJSON)
data NodeTrust = Connected | NeedsReview Bool | ReviewKey Text [HostKey] (NonEmpty HostKey)
  | Refused Text | ConnectionProblem Text
  deriving (Eq, Show, Generic, FromJSON, ToJSON)
data Server = Server
  { connection :: Connection, address :: Text, trust :: NodeTrust, lastSuccess :: Maybe UTCTime }
  deriving (Eq, Show, Generic, FromJSON, ToJSON)
data Waiting = Waiting { event :: Maybe Int64, description :: Text, required :: [Connection] }
  deriving (Eq, Show, Generic, FromJSON, ToJSON)
data Access = Access { servers :: [Server], waiting :: [Waiting], queueOpen :: Bool }
  deriving (Eq, Show, Generic, FromJSON, ToJSON)
data DeploymentIdentity = GenerateIdentity | ExistingIdentity | ManagedIdentity Text
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data KeyState = Missing | Configured | RestrictedKey [Text] | UnrestrictedDuplicate [Text]
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data Inputs = Inputs
  { url :: Text, branch :: Text, root :: FilePath, working :: Text, publicKey :: Maybe Text }
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data ServerKey = ServerKey
  { node :: Text, destination :: Text, sshOpts :: [Text], state :: KeyState }
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data Relationship = Current | NewerRemote Int | NewerLocal Int | Diverged Int Int
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data Comparison = Comparison
  { inputs :: Inputs, checked :: UTCTime, remote :: Text, summary :: Text
  , relationship :: Relationship, keys :: [ServerKey] }
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data Problem = ConfigurationFailed Comparison Text | PermissionRequired Comparison Text Text | RetryConfiguration Comparison Text | MissingBranch | LookupFailed Text | FetchFailed Text Text
  | EvaluationFailed Text Text | CheckTimedOut (Maybe Text) | LocalFailure Text | InputsChanged
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data Result = Unchecked | Historical Comparison | Latest Comparison
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data RepositoryStatus = RepositoryStatus
  { checkout :: Maybe Inputs, automatic :: Bool, result :: Result, problem :: Maybe Problem
  , lastCheckForInputs :: Maybe UTCTime, retryAt :: Maybe Text }
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data KeySource = ProviderSettings | ProposedPlan
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data Preview = Preview
  { tree :: Text
  , diff :: Text
  , target :: Text
  , warnings :: [Text]
  , prepared :: UTCTime
  }
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data KeyAdvice
  = AlreadyConfigured Text
  | Restricted Text
  | DuplicateKey Text
  | ManualSetup Text (Maybe FilePath)
  | Overridden Text
  | KeyProblem KeySource E.Problem
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data ChangeState
  = AwaitingPreview Text
  | KeySetup KeyAdvice Text
  | Preparing
  | ReadyToPublish Preview Text (Maybe Text)
  | SupersededPublication Text Text
  | Publishing
  | Published [Text] Text UTCTime
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

cleanupStatus :: Text
cleanupStatus = "Deployment incomplete after a cancelled move"

externalRunnerStatus :: Text
externalRunnerStatus = "Deploy this change from another machine"

recoveryStatus :: Text
recoveryStatus = "Provider generation needs recovery"
