{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.Config
  ( AppConfig(..)
  , ProviderRepository(..)
  , RepositoryIdentity(..)
  , InitialAdmin(..)
  , loadConfig
  , appWorkDir
  , uiPath
  , normalizeBasePath
  ) where

import qualified Data.Aeson as A
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BSC
import qualified Data.ByteString.Lazy as BL
import Data.Char (isAsciiLower, isAsciiUpper, isControl, isDigit, isSpace)
import Data.Text (Text)
import qualified Data.Text as T
import GHC.Generics (Generic)
import Network.HTTP.Client (Manager, newManager)
import Network.HTTP.Client.TLS (tlsManagerSettings)
import Network.URI (URI(..), URIAuth(..), parseURI)
import System.Directory (doesFileExist, makeAbsolute)
import System.Environment (lookupEnv)
import System.Exit (exitFailure)
import System.IO (hPutStrLn, stderr)
import System.FilePath (isAbsolute, splitDirectories, (</>))

import Hostenv.Provider.Service (GitlabSecrets, WebhookConfig(..), readGitlabSecrets)

-- Configuration

data AppConfig = AppConfig
  { appDataDir :: FilePath
  , appFlakeRoot :: FilePath
  , appListenSocket :: FilePath
  , appWebhookConfig :: WebhookConfig
  , appUiBasePath :: Text
  , appUiBaseUrl :: Text
  , appWebhookHost :: Text
  , appDbConnString :: Maybe BS.ByteString
  , appGitlabSecrets :: Maybe GitlabSecrets
  , appGitlabHosts :: [Text]
  , appGitConfigPath :: FilePath
  , appProviderGitConfig :: Maybe FilePath
  , appGitCredentialsPath :: FilePath
  , appHttpManager :: Maybe Manager
  , appWorkerGenerationFile :: Maybe FilePath
  , appServiceProfile :: Maybe Text
  , appRepository :: Maybe ProviderRepository
  , appInitialAdmin :: Maybe InitialAdmin
  }

data ProviderRepository = ProviderRepository
  { url :: Text
  , branch :: Text
  , identity :: RepositoryIdentity
  } deriving (Eq, Show, Generic)

instance A.FromJSON ProviderRepository where
  parseJSON = A.withObject "provider repository" $ \obj -> do
    remote <- obj A..: "url"
    target <- obj A..: "branch"
    repoIdentity <- obj A..: "identity"
    case parseURI (T.unpack remote) of
      Just URI { uriScheme = scheme, uriAuthority = Just auth, uriPath = path, uriQuery = "", uriFragment = "" }
        | not (T.any (\c -> isControl c || isSpace c) remote)
        , not (null (uriRegName auth))
        , length path > 1
        , scheme == "https:" && null (uriUserInfo auth)
           || scheme == "ssh:" && uriUserInfo auth `elem` ["", "git@"] ->
            pure (ProviderRepository remote target repoIdentity)
      _ -> fail "repository.url must be an HTTPS or SSH Git URL without credentials, query parameters or a fragment"

data RepositoryIdentity = RepositoryIdentity
  { identityHost :: Text
  , identityId :: Text
  } deriving (Eq, Show)

instance A.FromJSON RepositoryIdentity where
  parseJSON = A.withObject "provider repository identity" $ \obj -> do
    host <- obj A..: "host"
    repoId <- obj A..: "id"
    case parseURI ("https://" <> T.unpack host) of
      Just URI { uriAuthority = Just auth, uriPath = "", uriQuery = "", uriFragment = "" }
        | null (uriUserInfo auth), not (null (uriRegName auth)) ->
          if not (T.null repoId) && not (T.any (\c -> isControl c || isSpace c) repoId)
            then pure (RepositoryIdentity host repoId)
            else fail "Set repository.identity.id to the repository ID assigned by the Git host."
      _ -> fail "Set repository.identity.host to the Git service hostname, with its port if needed."

data InitialAdmin = InitialAdmin Text Text

instance A.FromJSON InitialAdmin where
  parseJSON = A.withObject "initial administrator" $ \obj -> do
    issuerUrl <- obj A..: "issuer"
    username <- obj A..: "username"
    case T.uncons username of
      Just (first, rest)
        | isUsernameLetterOrDigit first
        , T.all (\c -> isUsernameLetterOrDigit c || c `elem` ("_.-" :: String)) rest ->
            pure (InitialAdmin issuerUrl username)
      _ -> fail "Set initialAdmin.username to the GitLab username without the @ prefix."
    where
      isUsernameLetterOrDigit c = isAsciiLower c || isAsciiUpper c || isDigit c

data ProviderConfigFile = ProviderConfigFile
  { dataDir :: FilePath
  , flakeRoot :: FilePath
  , listenSocket :: FilePath
  , webhookHost :: Text
  , uiBasePath :: Text
  , uiBaseUrl :: Text
  , dbUri :: String
  , gitlabOAuthSecretsFile :: Maybe FilePath
  , gitlabHosts :: [Text]
  , gitConfigFile :: FilePath
  , gitCredentialsFile :: FilePath
  , workerGenerationFile :: Maybe FilePath
  , serviceProfile :: Maybe Text
  , repository :: Maybe ProviderRepository
  , initialAdmin :: Maybe InitialAdmin
  } deriving (Generic)

instance A.FromJSON ProviderConfigFile where
  parseJSON value = do
    cfg <- A.genericParseJSON A.defaultOptions value
    let hosts = if null cfg.gitlabHosts then ["gitlab.com"] else cfg.gitlabHosts
    case cfg.repository of
      Nothing -> pure ()
      Just _ -> do
        case cfg.initialAdmin of
          Nothing -> fail "Set initialAdmin to the GitLab account that will connect the provider repository."
          Just (InitialAdmin issuer _)
            | issuer `elem` map ("https://" <>) hosts -> pure ()
            | otherwise -> fail "Set initialAdmin.issuer to the HTTPS origin of one of the hosts in gitlabHosts."
        case cfg.gitlabOAuthSecretsFile of
          Just path | not (null path) -> pure ()
          _ -> fail "Set gitlabOAuthSecretsFile to the GitLab OAuth secrets file before connecting the provider repository."
    pure cfg { gitlabHosts = hosts }

appWorkDir :: AppConfig -> FilePath
appWorkDir cfg = cfg.appDataDir </> cfg.appFlakeRoot

uiPath :: AppConfig -> Text -> Text
uiPath cfg path =
  let base = normalizeBasePath cfg.appUiBasePath
   in case (base, path) of
        ("/", "/") -> "/"
        ("/", _) -> path
        (_, "/") -> base
        _ -> base <> path

normalizeBasePath :: Text -> Text
normalizeBasePath t =
  let withSlash = if T.isPrefixOf "/" t then t else "/" <> t
      trimmed = T.dropWhileEnd (== '/') withSlash
   in if trimmed == "" then "/" else trimmed

loadConfig :: FilePath -> IO AppConfig
loadConfig configPath = do
  providerCfg <- readProviderConfig configPath
  case providerCfg.repository of
    Just _ | isAbsolute providerCfg.flakeRoot || ".." `elem` splitDirectories providerCfg.flakeRoot ->
      dieWith "flakeRoot must be a relative path inside the configured provider repository."
    _ -> pure ()
  secrets <- case providerCfg.gitlabOAuthSecretsFile of
    Nothing -> pure Nothing
    Just path -> Just <$> readGitlabSecrets path

  manager <- Just <$> newManager tlsManagerSettings
  gitConfigPath <- makeAbsolute providerCfg.gitConfigFile
  providerGitConfig <- lookupEnv "GIT_CONFIG_GLOBAL"
  gitCredentialsPath <- makeAbsolute providerCfg.gitCredentialsFile

  let workDir = providerCfg.dataDir </> providerCfg.flakeRoot
  let planPath = workDir </> "generated" </> "plan.json"
  let webhookCfg = WebhookConfig workDir planPath

  pure
    AppConfig
      { appDataDir = providerCfg.dataDir
      , appFlakeRoot = providerCfg.flakeRoot
      , appListenSocket = providerCfg.listenSocket
      , appWebhookConfig = webhookCfg
      , appUiBasePath = normalizeBasePath providerCfg.uiBasePath
      , appUiBaseUrl = T.dropWhileEnd (== '/') providerCfg.uiBaseUrl
      , appWebhookHost = providerCfg.webhookHost
      , appDbConnString = Just (BSC.pack providerCfg.dbUri)
      , appGitlabSecrets = secrets
      , appGitlabHosts = providerCfg.gitlabHosts
      , appGitConfigPath = gitConfigPath
      , appProviderGitConfig = providerGitConfig
      , appGitCredentialsPath = gitCredentialsPath
      , appHttpManager = manager
      , appWorkerGenerationFile = providerCfg.workerGenerationFile
      , appServiceProfile = providerCfg.serviceProfile
      , appRepository = providerCfg.repository
      , appInitialAdmin = providerCfg.initialAdmin
      }

readProviderConfig :: FilePath -> IO ProviderConfigFile
readProviderConfig path = do
  exists <- doesFileExist path
  if not exists
    then dieWith ("Configuration file not found: " <> path)
    else do
      bytes <- BL.readFile path
      case A.eitherDecode' bytes of
        Left err -> dieWith ("Could not read provider configuration file " <> path <> ": " <> err)
        Right cfg -> pure cfg


dieWith :: String -> IO a
dieWith msg = do
  hPutStrLn stderr ("hostenv-provider-service: " <> msg)
  exitFailure
