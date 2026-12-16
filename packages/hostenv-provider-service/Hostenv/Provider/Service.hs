{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PackageImports #-}

module Hostenv.Provider.Service
  ( verifyGitHubSignature
  , verifyGitLabToken
  , projectIdentityForPin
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
  , deploymentScope
  , serviceNodeInPlan
  , serviceHostInPlan
  , serviceServingHostsInPlan
  , externalRunnerStatus
  , cleanupStatus
  , recoveryStatus
  ) where

import Data.Foldable (toList)
import Hostenv.Provider.Registration (renderProjectPin)
import qualified Hostenv.Provider.Decision as D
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
  { webhookTargets :: D.Targets
  , webhookNodes :: [Text]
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
  | WebhookProjectUnavailable Text
  | WebhookExternalRunnerRequired Text
  | WebhookMoveConfirmation Text
  | WebhookHandoffStarted Text
  | WebhookWaitingForHostKeys Text
  | WebhookPaused Text Text
  deriving (Eq, Show)


type CommandRunner = CommandSpec -> IO (Either CommandError CommandOutput)

deploymentScope :: D.Targets -> Text
deploymentScope D.WholeFleet = "Deploying all servers to apply changes that affect more than one server or remove an environment."
deploymentScope D.PublishOnly = "Adding the project to the provider repository. The next project push can trigger a deployment."
deploymentScope (D.OneProfile profile node) =
  "Deploying " <> profile <> " on " <> node <> " because its system configuration and required secrets are unchanged."
deploymentScope (D.Servers nodes) =
  "Deploying " <> T.intercalate ", " (toList nodes) <> " to update the project and any affected server settings."

cleanupStatus :: Text
cleanupStatus = "Deployment incomplete after a cancelled move"

recoveryStatus :: Text
recoveryStatus = "Provider generation needs recovery"

externalRunnerStatus :: Text
externalRunnerStatus = "Deploy this change from another machine"
