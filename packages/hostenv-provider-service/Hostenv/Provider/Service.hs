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
  , CommandSpec(..)
  , CommandOutput(..)
  , CommandError(..)
  , DeployResult(..)
  , WebhookResult(..)
  , WebhookError(..)
  , CommandRunner
  , runWebhookWith
  , runWebhookWithProfile
  ) where

import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT, throwE)
import Data.Aeson (Value (..))
import qualified Data.Aeson as A
import qualified Data.Aeson.Key as K
import qualified Data.Aeson.KeyMap as KM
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
import System.Exit (ExitCode (..), die)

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

runWebhookWith :: CommandRunner -> (DeployResult -> IO ()) -> WebhookConfig -> Text -> IO (Either WebhookError WebhookResult)
runWebhookWith runner reportDeploy cfg = runWebhookWithProfile runner reportDeploy cfg Nothing

runWebhookWithProfile :: CommandRunner -> (DeployResult -> IO ()) -> WebhookConfig -> Maybe Text -> Text -> IO (Either WebhookError WebhookResult)
runWebhookWithProfile runner reportDeploy cfg profile inputName = runExceptT $ do
  selfTarget <- case profile of
    Nothing -> pure Nothing
    Just name -> do
      envs <- environments
      case lookupObj (K.fromText name) envs of
        Just env | lookupText "providerInput" env == Just inputName -> do
          node <- maybe (throwE (WebhookPlanError "The provider-service profile has no node in the saved plan.")) pure (lookupText "node" env)
          pure (Just (node, name))
        _ -> pure Nothing
  planned <- lift (runner (spec ["run", ".#hostenv-provider", "--", "plan", "--update-projects", inputName, "--webhook-project", inputName]))
  nodes <- case planned of
    Left err | err.errExit == ExitFailure 2 -> throwE (WebhookProjectUnavailable (commandDetails err))
    Left err | err.errExit == ExitFailure 3 -> throwE (WebhookFleetDeployRequired (commandDetails err))
    Left err -> throwE (WebhookCommandError err)
    Right out -> either (throwE . WebhookPlanError) pure (planTargets out.outStdout)
  deploys <- case selfTarget of
    Nothing -> traverse (deployNode Nothing) nodes
    Just (node, name)
      | nodes == [node] -> do
          envs <- environments
          let profiles = [key | (key, Object env) <- KM.toList envs, lookupText "providerInput" env == Just inputName]
          if profiles == [K.fromText name]
            then (:[]) <$> deployNode (Just name) node
            else throwE (WebhookFleetDeployRequired "The provider-service project defines another profile. Review the saved plan and deploy it manually.")
      | otherwise -> throwE (WebhookFleetDeployRequired "The provider-service project changed deployment nodes. Review the saved plan and deploy it manually.")
  pure (WebhookResult nodes deploys (all (\result -> result.deploySuccess) deploys))
  where
    environments = do
      raw <- lift (BL.readFile cfg.whPlanPath)
      either (throwE . WebhookPlanError) pure (decodeEnvironments raw)
    spec args = CommandSpec "nix" args cfg.whWorkDir

    commandDetails :: CommandError -> Text
    commandDetails err = T.strip (err.errStderr <> "\n" <> err.errStdout)

    deployNode requestedProfile node = do
      let args = case requestedProfile of
            Nothing -> ["deploy", "--node", node]
            Just name -> ["deploy-profile", "--node", node, "--environment", name]
      outcome <- lift (runner (spec (["run", ".#hostenv-provider", "--"] <> args)))
      result <- case outcome of
        Right out -> pure (DeployResult node True out.outStdout out.outStderr)
        Left err | err.errExit == ExitFailure 3 ->
          throwE (WebhookFleetDeployRequired ("Deployment on " <> node <> " requires an unfiltered deploy.\n"
            <> commandDetails err))
        Left err -> pure (DeployResult node False err.errStdout err.errStderr)
      lift (reportDeploy result)
      pure result

-- The CLI writes its node list as the last line after a successful webhook plan.
planTargets :: Text -> Either Text [Text]
planTargets output =
  case listToMaybe (reverse (T.lines (T.stripEnd output))) of
    Nothing -> Left "The provider CLI did not return deployment nodes."
    Just line -> case A.eitherDecodeStrict' (TE.encodeUtf8 line) of
      Left err -> Left ("Could not read deployment nodes from the provider CLI. " <> T.pack err)
      Right [] -> Left "The provider CLI returned an empty deployment node list."
      Right nodes -> Right nodes
