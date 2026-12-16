-- | Inputs shared by interactive and queued operations. Access is supplied
-- for each attempt so a saved request never needs to contain credentials.
module Hostenv.Provider.Request where

import Data.List.NonEmpty (NonEmpty(..))
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Text (Text)
import Hostenv.Provider.Decision qualified as D
import Hostenv.Provider.Generation (Scope(..))

data BuildMode = ConfiguredBuild | ForceRemoteBuild deriving (Eq, Show)
data VerificationPolicy = RunChecks | SkipChecks deriving (Eq, Show)
data MigrationChoice = FromServer Text | SkipMigration deriving (Eq, Show)
data MigrationFailurePolicy = StopOnFailure | ContinueOnFailure deriving (Eq, Show)
data CancelledMove = CancelledMove {account :: Text, destination :: Text} deriving (Eq, Show)

data DeploymentAccess = DeploymentAccess
    { token :: Maybe Text
    , zone :: Maybe Text
    , signingKey :: Maybe Text
    }

defaultAccess :: DeploymentAccess
defaultAccess = DeploymentAccess Nothing Nothing Nothing

data DeploymentRequest = DeploymentRequest
    { scope :: Scope
    , buildMode :: BuildMode
    , verification :: VerificationPolicy
    , migrationChoices :: Map Text MigrationChoice
    , onMigrationFailure :: MigrationFailurePolicy
    , cancelledMoves :: [CancelledMove]
    } deriving (Eq, Show)

deployment :: Scope -> DeploymentRequest
deployment scope = DeploymentRequest
    { scope = scope
    , buildMode = ConfiguredBuild
    , verification = RunChecks
    , migrationChoices = M.empty
    , onMigrationFailure = StopOnFailure
    , cancelledMoves = []
    }

-- A target authorised by the service always includes the expected server.
data Publication = PublishPlan | PublishAndDeploy DeploymentRequest

authorised :: D.Targets -> [CancelledMove] -> Publication
authorised targets copies = case targets of
    D.PublishOnly -> PublishPlan
    D.WholeFleet -> request Fleet
    D.Servers names -> request (Nodes names)
    D.OneProfile name server -> request (Profile name (Just server))
  where
    request scope = PublishAndDeploy (deployment scope){cancelledMoves = copies}

data Intent = Preview | Execute deriving Eq
data Source = WorkingTree | SavedGeneration String
data PlanChange = CurrentInputs | UpdateProjects [Text] | ProjectDelivery Text
data PlanRequest = PlanRequest {intent :: Intent, change :: PlanChange}

data Operation
    = Plan PlanRequest
    | Initialise
    | Adopt
    | Recover {archive :: Maybe FilePath, confirm :: Bool, unmanaged :: [Text]}
    | CompareOrRestore {generationNumber :: String, approve :: IO Bool}
    | Repair {removeGeneration :: Maybe Integer, confirm :: Bool}
    | PrepareGeneration
    | PreviewDeployment DeploymentAccess DeploymentRequest
    | Deploy Source DeploymentAccess DeploymentRequest
    | ImportTack {importOnly :: Bool, intent :: Intent}
    | PrepareMove {ticket :: Text, server :: Maybe Text, access :: DeploymentAccess, moveBuild :: BuildMode, intent :: Intent}
    | Cutover {ticket :: Text, access :: DeploymentAccess, verifyOnly :: Bool}
    | RetireSource {revision :: Text, profile :: Text, source :: Text, destination :: Text, retirementBuild :: BuildMode, hosts :: [Text]}

serverDeployment :: Text -> DeploymentRequest
serverDeployment server = deployment (Nodes (server :| []))
