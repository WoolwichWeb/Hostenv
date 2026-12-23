module Hostenv.Provider.Publisher (module Hostenv.Provider.Publisher, scope) where

import Control.Monad (forM)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as K
import Data.Aeson.KeyMap qualified as KM
import Data.List (sort)
import Data.Maybe (catMaybes, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Hostenv.Provider.Decision qualified as D
import Hostenv.Provider.Events qualified as E
import Hostenv.Provider.Generation qualified as G
import Hostenv.Provider.Operation qualified as O
import Hostenv.Provider.ProjectUpdates
import Hostenv.Provider.Protocol.V1 (scope)
import Hostenv.Provider.Protocol.V1 qualified as V
import Hostenv.Provider.Request qualified as R
import System.Directory qualified as Dir
import System.FilePath ((</>), takeFileName)

data Publisher = Local | Hosted deriving (Eq,Show)
data Destination = Destination {host :: Text, repository :: Text, branch :: Text}
    deriving (Eq,Show)

-- Evaluate the working flake independently of the generation being requested.
publisherAt :: FilePath -> Planning Publisher
publisherAt directory = do
    raw <- withExceptT ("Check provider.deployment.publisher in the provider flake. " <>) $
        withExceptT E.problemText $ withCandidate directory [] $ \candidate ->
            withExceptT (E.Failure E.Validation) $ nix candidate
                ["eval","--raw","--no-write-lock-file",".#lib.provider",
                 "--apply","p: p.deployment.publisher or \"local\""]
    case T.strip raw of
        "local" -> pure Local
        "service" -> pure Hosted
        _ -> throwE "Set provider.deployment.publisher to \"local\" or \"service\"."

destination :: Planning Destination
destination = do
    plan <- readBytes G.plan >>= either throwE pure . D.readPlan
    let service env = do
            A.Object repo <- KM.lookup "providerServiceRepository" env
            Destination <$> D.field "canonicalHost" env <*> D.field "url" repo <*> D.field "branch" repo
    case mapMaybe service (KM.elems plan.environments) of
        [dest] | V.validNodeName dest.host -> pure dest
        _ -> throwE "Check generated/plan.json for one enabled provider service with a canonical host, repository and branch. Deploy the service locally before switching publishers."

-- Only operations representable by the client protocol can leave the
-- workstation. The worker supplies its own credentials and policies.
hostedTask :: R.Operation -> Either Text V.Task
hostedTask R.PrepareGeneration = Right V.Prepare
hostedTask (R.Plan (R.PlanRequest intent (R.UpdateProjects names))) = Right (V.Update (intent == R.Preview) names)
hostedTask (R.Deploy source access request) =
    V.Deploy (case source of R.WorkingTree -> Nothing; R.SavedGeneration name -> Just (T.pack name)) <$> publicTarget access request
hostedTask (R.PreviewDeployment access request) = V.Preview <$> publicTarget access request
hostedTask _ = Left "Use deploy, deploy --prepare-only or update with the service publisher."

publicTarget :: R.DeploymentAccess -> R.DeploymentRequest -> Either Text V.Target
publicTarget (R.DeploymentAccess Nothing Nothing Nothing) request
    | request == R.deployment request.scope = V.targetFor request.scope
publicTarget _ _ = Left "The service supplies deployment access and checks. Remove local credentials and build, verification or migration overrides."

localRequest :: V.Task -> R.Operation
localRequest V.Prepare = R.PrepareGeneration
localRequest (V.PrepareReview target) = R.PrepareReview (R.deployment (scope target))
localRequest (V.Preview target) = R.PreviewDeployment R.defaultAccess (R.deployment (scope target))
localRequest (V.Deploy saved target) = R.Deploy (maybe R.WorkingTree (R.SavedGeneration . T.unpack) saved)
    R.defaultAccess (R.deployment (scope target))
localRequest (V.Update preview inputs) = R.Plan (R.PlanRequest (if preview then R.Preview else R.Execute) (R.UpdateProjects inputs))

reviewedGeneration :: O.Progress -> Either Text Text
reviewedGeneration details = case [name | E.GenerationPrepared name <- details.events] of
    [name] | V.validGeneration name -> Right name
    _ -> Left "Could not identify the prepared generation. Check the saved generations and preview the changes again."

snapshot :: FilePath -> Text -> Text -> Bool -> Planning V.Snapshot
snapshot = readSnapshot O.profileStatus

browserSnapshot :: FilePath -> Text -> Text -> Bool -> Planning V.Snapshot
browserSnapshot = readSnapshot O.profileSummary

readSnapshot :: (FilePath -> A.Object -> IO (Either Text [Text])) -> FilePath -> Text -> Text -> Bool -> Planning V.Snapshot
readSnapshot observe directory publisher revision inspect = do
    let root = directory </> G.localRoot
    G.checkRecords directory
    selected <- G.current root
    names <- G.preparationNames root
    saved <- map snd . catMaybes <$> traverse (G.readPreparation root) names
    let inventory :: D.Plan -> V.Inventory
        inventory plan = V.Inventory (sort (map K.toText (KM.keys plan.machines)))
            (sort [(K.toText key,node) | (key,node) <- KM.toList plan.assignments])
    inventories <- forM saved $ \review -> do
        plan <- G.storedPlan review.store
        pure (T.pack (takeFileName review.store),inventory plan)
    let source = case (selected,saved) of
            (Just store,_) -> store
            (_, [review]) -> review.store
            _ -> directory
        path = source </> G.plan
    available <- lift (Dir.doesFileExist path)
    (nodes,profiles,projects,servers) <- if not available then pure ([],[],[],[]) else do
        value <- G.parse path
        plan <- either throwE pure (D.readPlan (A.encode (value :: A.Object)))
        let projects = [maybe "" (<> "  ") (D.field "providerInput" env) <> K.toText key <> " on " <> node
                       | (key,env) <- KM.toList plan.environments, Just node <- [D.field "node" env]]
        servers <- case selected of
            Just store | inspect -> ExceptT (observe store value)
            _ -> pure (map K.toText (KM.keys plan.machines))
        let V.Inventory names profiles = inventory plan
        pure (names,profiles,sort projects,sort servers)
    pure (V.Snapshot publisher revision (T.pack . takeFileName <$> selected) (map fst inventories)
        Nothing inventories nodes profiles Nothing projects servers [])
