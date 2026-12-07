{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PackageImports #-}

module Hostenv.Provider.Service
  ( verifyGitHubSignature
  , verifyGitLabToken
  , projectEnvironmentPlacements
  , renderProjectInputs
  , renderFlakeTemplate
  , renderGitCredentials
  , GitlabSecrets(..)
  , readGitlabSecrets
  , WebhookConfig(..)
  , ProjectRef(..)
  , CommandSpec(..)
  , CommandOutput(..)
  , CommandError(..)
  , DeployResult(..)
  , WebhookResult(..)
  , WebhookError(..)
  , CommandRunner
  , runWebhookWith
  ) where

import Control.Exception (bracket, catchJust)
import Control.Monad (unless)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT, throwE)
import Data.Aeson (Value (..))
import qualified Data.Aeson as A
import qualified Data.Aeson.Key as K
import qualified Data.Aeson.KeyMap as KM
import Data.Aeson.Types (parseEither)
import qualified Data.ByteArray as BA
import qualified Data.ByteArray.Encoding as BAE
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BSC
import qualified Data.ByteString.Lazy as BL
import Data.Char (toLower)
import Data.List (nub, sort, sortOn)
import Data.Maybe (catMaybes, listToMaybe, mapMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import System.Directory (makeAbsolute, removeFile, renameFile)
import System.Exit (ExitCode (..), die)
import System.FilePath ((</>))
import System.IO (hClose, openBinaryTempFileWithDefaultPermissions)
import System.IO.Error (isDoesNotExistError)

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

decodeEnvironments :: BL.ByteString -> Either Text (KM.KeyMap Value)
decodeEnvironments raw = do
  root <- decodePlanRoot raw
  decodeEnvironmentsFromRoot root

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

renderProjectInputs :: [(Text, Text)] -> Text
renderProjectInputs inputs =
  if null inputs
    then "    # (no client projects)"
    else T.intercalate "\n" (map renderInput inputs)
  where
    renderInput (name, url) =
      T.concat ["    ", name, ".url = \"", url, "\";"]

renderFlakeTemplate :: Text -> Text -> Either Text Text
renderFlakeTemplate template inputBlock =
  let marker = "{{HOSTENV_PROJECT_INPUTS}}"
   in if T.isInfixOf marker template
        then Right (T.replace marker inputBlock template)
        else Left "Flake template is missing the {{HOSTENV_PROJECT_INPUTS}} marker."

renderGitCredentials :: [(Text, Text)] -> Text
renderGitCredentials entries =
  let lines' = map (uncurry injectToken) entries
   in T.intercalate "\n" lines' <> "\n"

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

readGitlabSecrets :: FilePath -> IO GitlabSecrets
readGitlabSecrets path = do
  raw <- T.pack <$> readFile path
  let pairs = map parseLine (T.lines raw)
  let kvs = catMaybes pairs
  let lookupKey keys = listToMaybe [ v | (k, v) <- kvs, k `elem` keys ]
  case (lookupKey ["client_id", "GITLAB_CLIENT_ID"], lookupKey ["client_secret", "GITLAB_CLIENT_SECRET"]) of
    (Just cid, Just secret) -> pure (GitlabSecrets cid secret)
    _ -> die "GitLab sign-in secrets file must contain client_id and client_secret."
  where
    parseLine line =
      let trimmed = T.strip line
       in if trimmed == "" || T.isPrefixOf "#" trimmed
            then Nothing
            else case T.breakOn "=" trimmed of
              (k, v) | v /= "" -> Just (T.strip k, T.strip (T.drop 1 v))
              _ -> Nothing


data WebhookConfig = WebhookConfig
  { whWorkDir :: FilePath
  , whPlanPath :: FilePath
  } deriving (Eq, Show)

data ProjectRef = ProjectRef
  { prOrg :: Text
  , prProject :: Text
  , prInput :: Text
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
  deriving (Eq, Show)


type CommandRunner = CommandSpec -> IO (Either CommandError CommandOutput)

runWebhookWith :: CommandRunner -> (DeployResult -> IO ()) -> (FilePath -> IO BL.ByteString) -> WebhookConfig -> ProjectRef -> IO (Either WebhookError WebhookResult)
runWebhookWith runner reportDeploy readPlan cfg ref = withCandidateLock cfg.whWorkDir $ \candidateLock -> runExceptT $ do
  previous <- lift (readPlan cfg.whPlanPath)
  previousEnvironments <- parseEnvironments previous
  let inputName = ref.prInput
  _ <- run ["flake", "update", "--output-lock-file", T.pack candidateLock, "--", inputName]
  candidateInputs <- ExceptT (mapPlanError . lockInputs <$> BL.readFile candidateLock)
  unless (KM.member (K.fromText inputName) candidateInputs) $
    throwE (WebhookProjectUnavailable ("Provider input " <> inputName
      <> " is missing from flake.nix. Restore the input before sending another webhook."))
  -- Check the candidate before the CLI publishes it. A retry after a crash
  -- still needs the published plan to show which environments were removed.
  system <- run (nixFlags <> ["eval", "--impure", "--raw", "--expr", "builtins.currentSystem"])
  let planOutput = ".#lib.provider.planPaths." <> T.strip system.outStdout <> ".plan"
  candidate <- run (nixFlags <> ["build", "--no-link", "--print-out-paths", "--no-update-lock-file", "--no-write-lock-file", "--reference-lock-file", T.pack candidateLock, planOutput])
  candidatePath <- case T.lines (T.strip candidate.outStdout) of
    [path] | "/" `T.isPrefixOf` path -> pure (T.unpack path)
    _ -> throwE (WebhookPlanError "Nix did not return a single provider plan path.")
  candidatePlan <- lift (readPlan candidatePath)
  candidateEnvironments <- parseEnvironments candidatePlan
  checkRemovals previousEnvironments candidateEnvironments
  _ <- deploymentNodes candidatePlan

  lift (renameFile candidateLock (cfg.whWorkDir </> "flake.lock"))
  _ <- runCommandSpec "git" ["add", "--", "flake.lock"]
  _ <- run ["run", ".#hostenv-provider", "--", "plan"]
  current <- lift (readPlan cfg.whPlanPath)
  currentEnvironments <- parseEnvironments current
  checkRemovals previousEnvironments currentEnvironments
  nodes <- deploymentNodes current
  deploys <- traverse deployNode nodes
  pure (WebhookResult nodes deploys (all (\result -> result.deploySuccess) deploys))
  where
    nixFlags = ["--extra-experimental-features", "nix-command flakes"]
    spec = CommandSpec "nix"
    run = runCommandSpec "nix"
    runCommandSpec name args = ExceptT $ do
      outcome <- runner (CommandSpec name args cfg.whWorkDir)
      pure (either (Left . WebhookCommandError) Right outcome)

    mapPlanError = either (Left . WebhookPlanError) Right
    parseEnvironments raw = ExceptT (pure (mapPlanError (decodeEnvironments raw)))

    deploymentNodes plan = do
      placements <- ExceptT (pure (mapPlanError (projectEnvironmentPlacements ref.prOrg ref.prProject plan)))
      case sort . nub $ map snd placements of
        [] -> throwE (WebhookProjectUnavailable ("Provider input " <> ref.prInput
          <> " has no enabled environments to deploy. Check the project configuration before sending another webhook."))
        nodes -> pure nodes

    checkRemovals previous current = do
      let removed = filter (\key -> not (KM.member key current)) (KM.keys previous)
      unless (null removed) $
        throwE (WebhookFleetDeployRequired (
          "The updated plan removes environments " <> T.intercalate ", " (map K.toText (sort removed))
            <> ". Follow 'Handle an environment removal from a webhook' in docs/provider-reference.md. Use `nix run .#hostenv-provider -- deploy` to reconcile the fleet."))

    deployNode node = do
      outcome <- lift (runner (spec ["run", ".#hostenv-provider", "--", "deploy", "--node", node] cfg.whWorkDir))
      result <- case outcome of
        Right out -> pure (DeployResult node True out.outStdout out.outStderr)
        Left err | err.errExit == ExitFailure 3 ->
          throwE (WebhookFleetDeployRequired ("Deployment on " <> node <> " requires an unfiltered deploy.\n"
            <> T.strip (err.errStderr <> "\n" <> err.errStdout)))
        Left err -> pure (DeployResult node False err.errStdout err.errStderr)
      lift (reportDeploy result)
      pure result

lockInputs :: BL.ByteString -> Either Text A.Object
lockInputs raw =
  either (Left . ("Could not read the candidate provider lock. " <>) . T.pack) Right $
    A.eitherDecode' raw >>= parseEither parseInputs
  where
    parseInputs = A.withObject "flake.lock" $ \lock -> do
      root <- lock A..: "root"
      nodes <- lock A..: "nodes"
      rootNode <- nodes A..: root
      rootNode A..:? "inputs" A..!= KM.empty

withCandidateLock :: FilePath -> (FilePath -> IO a) -> IO a
withCandidateLock workDir action =
  bracket (openBinaryTempFileWithDefaultPermissions workDir ".hostenv-webhook.lock") cleanup $ \(path, handle) -> do
    hClose handle
    makeAbsolute path >>= action
  where
    cleanup (path, handle) = do
      hClose handle
      catchJust (\err -> if isDoesNotExistError err then Just () else Nothing)
        (removeFile path)
        (const (pure ()))
