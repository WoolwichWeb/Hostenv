module Hostenv.UI.State where

import Data.Int (Int64)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Hostenv.Provider.Protocol.V1.Admin hiding (Comparison, Action(..), Observation(..), ServerResult(..))

data Comparison = Comparison {manual,matched :: Bool, feedback :: Text} deriving (Eq,Show)
data Controls = Controls
  { enabled :: Bool, target :: Text, filterText :: Text, comparisons :: Map.Map Text Comparison
  , alert :: Text, selection :: Maybe [Text], paused :: Bool } deriving (Eq,Show)

defaults :: Controls
defaults = Controls True "" "" Map.empty "" Nothing False

data Route = ProjectsHome | DeploymentList | DeploymentAction | Servers | Permissions
    | Register | Add | Setup | Migration | Workstations | SignIn
  deriving (Eq, Show)

type Query = [(Text,Maybe Text)]
type Fields = [(Text,Text)]

data Context = Context
  { appUiBasePath :: Text, appRepository :: ProviderRepository, appGitlabHosts :: [Text]
  , appFlakeRoot :: FilePath, appDataDir :: FilePath, signedIn :: Text, loginEnabled :: Bool, controls :: Controls }
  deriving (Eq, Show)

data Page
  = Dashboard Destination (Maybe Text) Overview
  | ServerAccess (Maybe AccessNotice) (Either Text Access) (Either Text DeploymentIdentity) ChangeState RepositoryStatus
  | RepositoryAccess [Text] Bool Text Text Text Bool (Maybe Text) (Maybe Int64) [(ProjectRow,Bool)] Impact (Either Text Review)
  | SavedPermission Text (Maybe Text) Text
  | ConnectRepository ProviderRepository (Maybe Text)
  | Migrate ChangeState
  | RegisterProject Text (Text, Text) (Maybe (Int64,Int64))
  | AddProject Text [GitlabProject]
  | ProjectAdded Text
  | ProjectFailed Text
  | Failed Text
  | Login (Maybe Text)
  | WorkstationAccess (Maybe Text) [(Text,Text)]
  | WorkstationResult Text
  | Denied
  deriving (Eq, Show)

data AccessNotice = Message Text | KeySaved Text Bool
  deriving (Eq, Show)
data Destination = Projects | Deployments | ReviewDeployment DeploymentDecision | ConfigurationResult
  deriving (Eq, Show)
data DeploymentDecision = AutomaticDeployments | RetryDeployment | RetryMove Int64 | DismissNotice Int64 Int64
  deriving (Eq, Show)

routes :: [(Text,Route)]
routes =
  [("",ProjectsHome),("/",ProjectsHome),("/deployments",DeploymentList),
   ("/deployment",DeploymentAction),("/host-keys",Servers),("/repository-access",Permissions),
   ("/register-project",Register),("/add-project",Add),("/setup",Setup),("/migration",Migration),
   ("/workstations",Workstations),("/login",SignIn)]
