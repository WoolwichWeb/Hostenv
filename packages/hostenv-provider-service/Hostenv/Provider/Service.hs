{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PackageImports #-}

module Hostenv.Provider.Service
  ( verifyGitHubSignature
  , verifyGitLabToken
  , projectIdentityForPin
  , projectEnvironmentPlacements
  , renderProjectPin
  , renderGitCredentials
  , renderGitAuthConfig
  , GitlabSecrets(..)
  , readGitlabSecrets
  , WebhookConfig(..)
  , ServiceCheckout(..)
  , CommandSpec(..)
  , CommandOutput(..)
  , CommandError(..)
  , DeployResult(..)
  , WebhookResult(..)
  , WebhookError(..)
  , CommandRunner
  , runWebhookWith
  , planWebhook
  , planWebhookForHandoff
  , deployWebhook
  , DeploymentTargets
  , deploymentScope
  , checkServicePlacement
  , serviceNodeInPlan
  , serviceRepositoryInPlan
  , serviceHostInPlan
  , serviceServingHostsInPlan
  , handoffNodes
  , externalRunnerStatus
  , cleanupRequired
  , cleanupStatus
  ) where

import Control.Monad (unless, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), catchE, runExceptT, throwE)
import Data.Aeson (Value (..))
import qualified Data.Aeson as A
import qualified Data.Aeson.Key as K
import qualified Data.Aeson.KeyMap as KM
import Data.Aeson.Types (parseEither)
import qualified "memory" Data.ByteArray as BA
import qualified "memory" Data.ByteArray.Encoding as BAE
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BSC
import qualified Data.ByteString.Lazy as BL
import Data.Char (toLower)
import Data.List (nub, sortOn)
import Data.Maybe (catMaybes, listToMaybe, mapMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import System.Exit (ExitCode (..))
import System.IO.Error (ioeGetErrorString, isDoesNotExistError, tryIOError)

import "cryptonite" Crypto.Hash (SHA256)
import "cryptonite" Crypto.MAC.HMAC (HMAC (..), hmac)


constantTimeEq :: BS.ByteString -> BS.ByteString -> Bool
constantTimeEq a b = BA.constEq a b

verifyGitHubSignature :: BS.ByteString -> BL.ByteString -> BS.ByteString -> Bool
verifyGitHubSignature secret rawBody header =
  let headerLower = BSC.map toLower header
      prefix = "sha256="
   in case BSC.stripPrefix prefix headerLower of
        Nothing -> False
        Just sigHex ->
          let digest = hmac secret (BL.toStrict rawBody) :: HMAC SHA256
              expected = BAE.convertToBase BAE.Base16 (BA.convert digest :: BS.ByteString)
           in constantTimeEq expected sigHex

verifyGitLabToken :: BS.ByteString -> BS.ByteString -> Bool
verifyGitLabToken secret token = constantTimeEq secret token

lookupText :: KM.Key -> KM.KeyMap Value -> Maybe Text
lookupText key obj = case KM.lookup key obj of
  Just (String t) -> Just t
  _ -> Nothing

lookupObj :: KM.Key -> KM.KeyMap Value -> Maybe (KM.KeyMap Value)
lookupObj key obj = case KM.lookup key obj of
  Just (Object o) -> Just o
  _ -> Nothing

projectEnvironmentPlacements :: Text -> Text -> BL.ByteString -> Either Text [(Text, Text)]
projectEnvironmentPlacements org project raw = do
  envs <- decodeEnvironments raw
  pure . sortOn fst . mapMaybe extractEnvironment $ KM.toList envs
  where
    extractEnvironment (kEnv, vEnv) = case vEnv of
      Object envObj -> do
        hostenvObj <- lookupObj (K.fromString "hostenv") envObj
        org' <- lookupText (K.fromString "organisation") hostenvObj
        project' <- lookupText (K.fromString "project") hostenvObj
        if org' == org && project' == project
          then do
            node <- lookupText (K.fromString "node") envObj
            pure (K.toText kEnv, node)
          else Nothing
      _ -> Nothing

projectIdentityForPin :: Text -> BL.ByteString -> Either Text (Text, Text)
projectIdentityForPin pin raw = do
  environments <- decodeEnvironments raw
  let identities = nub $ mapMaybe identity (KM.elems environments)
  case identities of
    [result] -> Right result
    [] -> Left "This pin has no enabled environments in generated/plan.json. Check the project and regenerate the plan before setting up automatic updates."
    _ -> Left "This pin has more than one project identity in generated/plan.json. Review the project before setting up automatic updates."
  where
    identity (Object env) = do
      owner <- lookupText "providerInput" env
      if owner == pin then do
        hostenv <- lookupObj "hostenv" env
        (,) <$> lookupText "organisation" hostenv <*> lookupText "project" hostenv
      else Nothing
    identity _ = Nothing

decodeEnvironments :: BL.ByteString -> Either Text (KM.KeyMap Value)
decodeEnvironments raw = do
  root <- decodePlanRoot raw
  decodeEnvironmentsFromRoot root

serviceNodeInPlan :: Text -> BL.ByteString -> Either Text Text
serviceNodeInPlan name raw = do
  envs <- decodeEnvironments raw
  maybe (Left ("The plan names no server for the provider service environment " <> name <> "."))
    Right (lookupObj (K.fromText name) envs >>= lookupText "node")

serviceRepositoryInPlan :: Text -> BL.ByteString -> Either Text (Text, Text)
serviceRepositoryInPlan name raw = do
  envs <- decodeEnvironments raw
  let repository = lookupObj (K.fromText name) envs >>= lookupObj "providerServiceRepository"
  case (repository >>= lookupText "url", repository >>= lookupText "branch") of
    (Just url, Just branch) -> Right (url, branch)
    _ -> Left ("The plan for " <> name <> " is missing providerServiceRepository.url or providerServiceRepository.branch. " <>
      "Update Hostenv in the provider checkout and regenerate generated/plan.json before moving the service.")

serviceHostInPlan :: Text -> BL.ByteString -> Either Text (Maybe Text)
serviceHostInPlan name raw = do
  envs <- decodeEnvironments raw
  case KM.lookup (K.fromText name) envs of
    Nothing -> Right Nothing
    Just (Object env) | Just host <- lookupText "canonicalHost" env -> Right (Just host)
    _ -> Left ("The plan names no canonical hostname for the provider service environment " <> name <>
      ". Check the environment's virtual hosts and regenerate generated/plan.json.")

-- A redirecting virtual host cannot accept webhook POST requests.
serviceServingHostsInPlan :: Text -> BL.ByteString -> Either Text [Text]
serviceServingHostsInPlan name raw = do
  envs <- decodeEnvironments raw
  case lookupObj (K.fromText name) envs >>= lookupObj "virtualHosts" of
    Just hosts -> Right
      [ K.toText key
      | (key, Object host) <- KM.toList hosts
      , maybe True (== Null) (KM.lookup "globalRedirect" host)
      ]
    Nothing -> Left ("The plan lists no virtual hosts for the provider service environment " <> name <>
      ". Check its virtualHosts and regenerate generated/plan.json.")

handoffNodes :: Text -> BL.ByteString -> BL.ByteString -> Either Text (Text, Text)
handoffNodes profile current proposed = do
  before <- placements current
  after <- placements proposed
  source <- serviceNode before
  destination <- serviceNode after
  when (source == destination) $
    Left ("The reviewed plan still places " <> profile <> " on " <> source <> ".")
  -- The destination preparation and source retirement can only handle
  -- account removals for the service being moved.
  let otherRetirements =
        [ K.toText name <> " on " <> node
        | (name, node) <- KM.toAscList before
        , name /= key
        , node == source || node == destination
        , KM.lookup name after /= Just node
        ]
  unless (null otherRetirements) $
    Left ("The plan also moves or removes " <> T.intercalate ", " otherRetirements <>
      ". Apply those changes separately, then retry the provider service move.")
  pure (source, destination)
  where
    key = K.fromText profile
    serviceNode envs = maybe (Left ("The plan names no server for the provider service environment " <> profile <> ".")) Right
      (KM.lookup key envs)
    placements raw = do
      envs <- decodeEnvironments raw
      either (Left . T.pack) Right $
        traverse (parseEither (A.withObject "environment" (A..: "node"))) envs

decodePlanRoot :: BL.ByteString -> Either Text (KM.KeyMap Value)
decodePlanRoot raw =
  case A.eitherDecode' raw of
    Left err -> Left (T.pack err)
    Right (Object root) -> Right root
    Right _ -> Left "generated/plan.json must contain a JSON object."

decodeEnvironmentsFromRoot :: KM.KeyMap Value -> Either Text (KM.KeyMap Value)
decodeEnvironmentsFromRoot root =
  case lookupObj (K.fromString "environments") root of
    Nothing -> Left "generated/plan.json is missing the environments object."
    Just envs -> Right envs

renderProjectPin :: Text -> Text -> Text
renderProjectPin name url = T.unlines
  [ ""
  , "[inputs." <> quote name <> "]"
  , "group = \"projects\""
  , "url = " <> quote url
  , "dir = \".hostenv\""
  , "follows = { hostenv = \"hostenv\", nixpkgs = \"nixpkgs\", flake-parts = \"flake-parts\", phps = \"phps\" }"
  ]
  where quote = TE.decodeUtf8 . BL.toStrict . A.encode

renderGitCredentials :: [(Text, Text)] -> Text
renderGitCredentials entries =
  let lines' = map (uncurry injectToken) entries
   in T.intercalate "\n" lines' <> "\n"

renderGitAuthConfig :: [(Text, Text)] -> Text
renderGitAuthConfig entries = T.unlines
  [ "[http \"" <> escape url <> "\"]\n\textraHeader = Authorization: Basic "
      <> TE.decodeUtf8 (BAE.convertToBase BAE.Base64 (TE.encodeUtf8 ("oauth2:" <> token)))
  | (url, token) <- entries
  , "https://" `T.isPrefixOf` url
  , not (T.any (\c -> c == '\n' || c == '\r') url)
  ]
  where
    escape = T.replace "\"" "\\\"" . T.replace "\\" "\\\\"

injectToken :: Text -> Text -> Text
injectToken url token =
  case T.stripPrefix "https://" url of
    Just rest -> "https://oauth2:" <> token <> "@" <> rest
    Nothing ->
      case T.stripPrefix "http://" url of
        Just rest -> "http://oauth2:" <> token <> "@" <> rest
        Nothing -> url


data GitlabSecrets = GitlabSecrets
  { gitlabClientId :: Text
  , gitlabClientSecret :: Text
  } deriving (Eq, Show)

readGitlabSecrets :: FilePath -> IO (Either Text GitlabSecrets)
readGitlabSecrets path = do
  result <- tryIOError (BS.readFile path)
  pure $ case result of
    Left err
      | isDoesNotExistError err -> Left ("GitLab sign-in file " <> file <> " is missing. Create it with client_id and client_secret, readable only by the service account." <> guide)
      | otherwise -> Left ("Could not read the GitLab sign-in file " <> file <> " (" <> T.pack (ioeGetErrorString err) <> "). Check the path and the service account's read permissions." <> guide)
    Right bytes -> case TE.decodeUtf8' bytes of
      Left _ -> Left ("Save the GitLab sign-in file " <> file <> " as UTF-8." <> guide)
      Right raw -> parseGitlabSecrets raw
  where
    file = T.pack path
    guide = " See docs/provider-service-quickstart.md#3-set-up-gitlab-sign-in."
    parseGitlabSecrets raw = do
      let pairs = map parseLine (T.lines raw)
      let kvs = catMaybes pairs
      let lookupKey keys = listToMaybe [ v | (k, v) <- kvs, k `elem` keys ]
      case (lookupKey ["client_id", "GITLAB_CLIENT_ID"], lookupKey ["client_secret", "GITLAB_CLIENT_SECRET"]) of
        (Just cid, Just secret) | not (T.null cid || T.null secret) -> pure (GitlabSecrets cid secret)
        _ -> Left ("Set client_id and client_secret in the GitLab sign-in file " <> file <> "." <> guide)
    parseLine line =
      let trimmed = T.strip line
       in if trimmed == "" || T.isPrefixOf "#" trimmed
            then Nothing
            else case T.breakOn "=" trimmed of
              (k, v) | v /= "" -> Just (T.strip k, T.strip (T.drop 1 v))
              _ -> Nothing


data ServiceCheckout = ServiceCheckout
  { serviceName :: Text
  , repositoryUrl :: Text
  , repositoryBranch :: Text
  }

data WebhookConfig = WebhookConfig
  { whWorkDir :: FilePath
  , whPlanPath :: FilePath
  } deriving (Eq, Show)

data CommandSpec = CommandSpec
  { cmdName :: Text
  , cmdArgs :: [Text]
  , cmdCwd :: FilePath
  } deriving (Eq, Show)


data CommandOutput = CommandOutput
  { outStdout :: Text
  , outStderr :: Text
  } deriving (Eq, Show)


data CommandError = CommandError
  { errSpec :: CommandSpec
  , errExit :: ExitCode
  , errStdout :: Text
  , errStderr :: Text
  } deriving (Eq, Show)


data DeployResult = DeployResult
  { deployNode :: Text
  , deploySuccess :: Bool
  , deployStdout :: Text
  , deployStderr :: Text
  } deriving (Eq, Show)

instance A.ToJSON DeployResult where
  toJSON d =
    A.object
      [ "node" A..= d.deployNode
      , "success" A..= d.deploySuccess
      , "stdout" A..= d.deployStdout
      , "stderr" A..= d.deployStderr
      ]


data WebhookResult = WebhookResult
  { webhookNodes :: [Text]
  , webhookDeploys :: [DeployResult]
  , webhookOk :: Bool
  } deriving (Eq, Show)

instance A.ToJSON WebhookResult where
  toJSON r =
    A.object
      [ "ok" A..= r.webhookOk
      , "nodes" A..= r.webhookNodes
      , "deployments" A..= r.webhookDeploys
      ]


data WebhookError
  = WebhookCommandError CommandError
  | WebhookPlanError Text
  | WebhookFleetDeployRequired Text
  | WebhookProjectUnavailable Text
  | WebhookExternalRunnerRequired Text
  | WebhookMoveConfirmation Text
  | WebhookHandoffStarted Text
  | WebhookWaitingForHostKeys Text
  | WebhookCleanupRequired Text
  deriving (Eq, Show)


type CommandRunner = CommandSpec -> IO (Either CommandError CommandOutput)

-- Nothing selects the fleet. A saved empty list represents registration only.
type DeploymentTargets = Maybe [(Text, Maybe Text)]

deploymentScope :: DeploymentTargets -> Text
deploymentScope Nothing = "Deploying all servers to apply changes that affect more than one server or remove an environment."
deploymentScope (Just []) = "Adding the project to the provider repository. The next project push can trigger a deployment."
deploymentScope (Just [(node, Just profile)]) =
  "Deploying " <> profile <> " on " <> node <> " because its system configuration and required secrets are unchanged."
deploymentScope (Just targets) =
  "Deploying " <> T.intercalate ", " (map fst targets) <> " to update the project and any affected server settings."

runWebhookWith :: CommandRunner -> (DeployResult -> IO ()) -> WebhookConfig -> Text -> IO (Either WebhookError WebhookResult)
runWebhookWith runner reportDeploy cfg inputName = runExceptT $ do
  targets <- ExceptT (planWebhook runner cfg Nothing inputName)
  ExceptT (deployWebhook runner reportDeploy (pure ()) cfg targets)

planWebhook :: CommandRunner -> WebhookConfig -> Maybe ServiceCheckout -> Text -> IO (Either WebhookError DeploymentTargets)
planWebhook = planWebhookWithPlacement False

planWebhookForHandoff :: CommandRunner -> WebhookConfig -> Maybe ServiceCheckout -> Text -> IO (Either WebhookError DeploymentTargets)
planWebhookForHandoff = planWebhookWithPlacement True

planWebhookWithPlacement :: Bool -> CommandRunner -> WebhookConfig -> Maybe ServiceCheckout -> Text -> IO (Either WebhookError DeploymentTargets)
planWebhookWithPlacement allowMove runner cfg profile inputName = runExceptT $ do
  service <- case profile of
    Nothing -> pure Nothing
    Just checkout -> do
      let name = checkout.serviceName
      plan <- readPlan
      envs <- parseEnvironments plan
      case lookupObj (K.fromText name) envs of
        Just env -> do
          node <- maybe (throwE (WebhookPlanError "The provider-service profile has no node in the saved plan.")) pure (lookupText "node" env)
          pure (Just (node, checkout, env, plan))
        _ -> pure Nothing
  let args = ["run", ".#hostenv-provider", "--", "plan", "--update-projects", inputName, "--webhook-project", inputName]
  planned <- lift (runner (CommandSpec "nix" args cfg.whWorkDir))
  nodes <- case planned of
    Left err | err.errExit == ExitFailure 2 -> throwE (WebhookProjectUnavailable (commandDetails err))
    Left err -> throwE (WebhookCommandError err)
    Right out -> either (throwE . WebhookPlanError) pure (planTargets out.outStdout)
  selfTarget <- case service of
    Just (node, checkout, env, previousPlan) -> do
      envs <- readPlan >>= parseEnvironments
      ensurePlacement allowMove checkout node envs
      if lookupText "providerInput" env == Just inputName
        then do
          oldNodes <- nodeConfigs previousPlan
          pure (Just (node, checkout.serviceName, env, oldNodes))
        else pure Nothing
    Nothing -> pure Nothing
  case (nodes, selfTarget) of
    ([], _) -> pure Nothing
    (_, Nothing) -> pure (Just [(node, Nothing) | node <- nodes])
    ([target], Just (node, name, previousEnv, previousNodes))
      | target == node -> do
          plan <- readPlan
          envs <- parseEnvironments plan
          newNodes <- nodeConfigs plan
          let key = K.fromText node
          let profiles = [profileKey | (profileKey, Object env) <- KM.toList envs, lookupText "providerInput" env == Just inputName]
              requiredSecrets = KM.lookup "requiredSecretFiles"
              sameSecrets = (lookupObj (K.fromText name) envs >>= requiredSecrets) == requiredSecrets previousEnv
              profileOnly = profiles == [K.fromText name] && previousNodes == newNodes && sameSecrets
          if KM.delete key previousNodes /= KM.delete key newNodes
            then pure Nothing
            else pure (Just [(node, if profileOnly then Just name else Nothing)])
    _ -> pure (Just [(node, Nothing) | node <- nodes])
  where
    readPlan = readPlanRoot cfg
    parseEnvironments = either (throwE . WebhookPlanError) pure . decodeEnvironmentsFromRoot
    nodeConfigs = maybe (throwE (WebhookPlanError "generated/plan.json is missing the nodes object. Regenerate the plan before deploying.")) pure . lookupObj "nodes"

cleanupStatus :: Text
cleanupStatus = "Deployment incomplete after a cancelled move"

-- Only the worker's guarded node and fleet deployments reserve exit 4.
cleanupRequired :: CommandError -> Bool
cleanupRequired err = err.errExit == ExitFailure 4 && "--cancelled-handoff" `elem` err.errSpec.cmdArgs

externalRunnerStatus :: Text
externalRunnerStatus = "Deploy this change from another machine"

readPlanRoot :: WebhookConfig -> ExceptT WebhookError IO (KM.KeyMap Value)
readPlanRoot cfg = do
  raw <- lift (BL.readFile cfg.whPlanPath)
  either (throwE . WebhookPlanError) pure (decodePlanRoot raw)

checkServicePlacement :: Maybe ServiceCheckout -> WebhookConfig -> WebhookConfig -> ExceptT WebhookError IO ()
checkServicePlacement Nothing _ _ = pure ()
checkServicePlacement (Just checkout) current candidate = do
  let name = checkout.serviceName
  let environments cfg = readPlanRoot cfg >>= either (throwE . WebhookPlanError) pure . decodeEnvironmentsFromRoot
  before <- environments current
  case lookupObj (K.fromText name) before of
    Just env | Just source <- lookupText "node" env ->
      environments candidate >>= ensurePlacement False checkout source
    _ -> pure ()

ensurePlacement :: Bool -> ServiceCheckout -> Text -> KM.KeyMap Value -> ExceptT WebhookError IO ()
ensurePlacement allowMove checkout source envs =
  let candidate = lookupObj (K.fromText name) envs
      repository = candidate >>= lookupObj "providerServiceRepository"
  in case candidate >>= lookupText "node" of
    Nothing -> block ("removes the environment " <> name <> " from " <> source)
    Just target
      | Nothing <- repository ->
          throwE (WebhookExternalRunnerRequired
            ("This change disables the provider service in " <> name <> " on " <> source <>
             ". Automatic deployments and webhook processing would stop. " <>
             "To disable the service, review the plan and run nix run .#hostenv-provider -- deploy from a separate provider checkout on another machine."))
      | (repository >>= lookupText "url") /= Just checkout.repositoryUrl -> changed "url"
      | (repository >>= lookupText "branch") /= Just checkout.repositoryBranch -> changed "branch"
      | allowMove || target == source -> pure ()
      | otherwise -> block ("moves the environment " <> name <> " from " <> source <> " to " <> target)
  where
    name = checkout.serviceName
    changed field = throwE (WebhookExternalRunnerRequired
      ("This change sets a different services.hostenv-provider.repository." <> field <> " for " <> name <>
       ". The worker cannot use its current checkout with that setting. Restore the previous value or prepare a matching checkout and deploy from another machine."))
    block change = throwE (WebhookExternalRunnerRequired
      ("This change " <> change <> ". The deployment worker runs on " <> source <> "."))

deployWebhook :: CommandRunner -> (DeployResult -> IO ()) -> IO () -> WebhookConfig -> DeploymentTargets -> IO (Either WebhookError WebhookResult)
deployWebhook runner reportDeploy saveFleetScope cfg targets = runExceptT $ do
  case targets of
    Nothing -> deployFleet
    Just scoped ->
      (result (map fst scoped) <$> traverse deployNode scoped) `catchE` \failure ->
        case failure of
          WebhookFleetDeployRequired _ -> lift saveFleetScope >> deployFleet
          _ -> throwE failure
  where
    result nodes deployments = WebhookResult nodes deployments (all (.deploySuccess) deployments)
    deployFleet = result [] . (:[]) <$> deploy "fleet" ["deploy"]
    deployNode (node, requestedProfile) =
      let args = case requestedProfile of
            Nothing -> ["deploy", "--node", node]
            Just name -> ["deploy", "--environment", name, "--expected-node", node]
      in deploy node args
    deploy node args = do
      outcome <- lift (runner (CommandSpec "nix" (["run", ".#hostenv-provider", "--"] <> args) cfg.whWorkDir))
      result <- case outcome of
        Right out -> pure (DeployResult node True out.outStdout out.outStderr)
        Left err | cleanupRequired err -> throwE (WebhookCleanupRequired (commandDetails err))
        Left err | err.errExit == ExitFailure 3 && args /= ["deploy"] -> do
          let details = "Deployment on " <> node <> " needs a deployment across all servers.\n" <> commandDetails err
          lift (reportDeploy (DeployResult node False "" details))
          throwE (WebhookFleetDeployRequired details)
        Left err -> pure (DeployResult node False err.errStdout err.errStderr)
      lift (reportDeploy result)
      pure result

commandDetails :: CommandError -> Text
commandDetails err = T.strip (err.errStderr <> "\n" <> err.errStdout)

-- The CLI writes its node list as the last line after a successful webhook plan.
planTargets :: Text -> Either Text [Text]
planTargets output =
  case listToMaybe (reverse (T.lines (T.stripEnd output))) of
    Nothing -> Left "The provider CLI did not return deployment nodes."
    Just line -> case A.eitherDecodeStrict' (TE.encodeUtf8 line) of
      Left err -> Left ("Could not read deployment nodes from the provider CLI. " <> T.pack err)
      Right nodes -> Right nodes
