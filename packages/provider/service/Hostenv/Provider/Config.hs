{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.Config
  ( AppConfig(..)
  , ProviderRepository(..)
  , InitialAdmin(..)
  , loadConfig
  , loadHandoffConfig
  , appWorkDir
  , handoffSigningKey
  , deploymentSigningKey
  , uiPath
  , normalizeBasePath
  ) where

import Control.Monad (when)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT, throwE)
import qualified Data.Aeson as A
import Data.Aeson.Types (Parser)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BSC
import Data.Char (isAsciiLower, isAsciiUpper, isControl, isDigit, isSpace)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import Network.HTTP.Client (Manager, newManager)
import Network.HTTP.Client.TLS (tlsManagerSettings)
import Network.URI (URI(..), URIAuth(..), parseURI, unEscapeString)
import System.Directory (doesFileExist, makeAbsolute)
import System.Environment (lookupEnv)
import System.IO.Error (ioeGetErrorString, tryIOError)
import System.FilePath (isAbsolute, splitDirectories, takeDirectory, (</>))

import qualified Hostenv.Provider.HandoffFiles as HandoffFiles
import qualified Hostenv.Provider.DB as DB
import Hostenv.Provider.Service (GitlabSecrets(..), WebhookConfig(..), readGitlabSecrets)

-- Configuration

data AppConfig = AppConfig
  { appDataDir :: FilePath
  , appFlakeRoot :: FilePath
  , appListenSocket :: FilePath
  , appWebhookConfig :: WebhookConfig
  , appUiBasePath :: Text
  , appUiBaseUrl :: Text
  , appWebhookHost :: Text
  , appDatabase :: DB.Database
  , appGitlabSecrets :: Maybe GitlabSecrets
  , appGitlabOAuthSecretsFile :: Maybe FilePath
  , appGitlabHosts :: [Text]
  , appGitConfigPath :: FilePath
  , appGitCredentialsPath :: FilePath
  , appHttpManager :: Maybe Manager
  , appRequestRenewal :: Maybe (Int -> IO (Either (Bool,Text) ()))
  , appWorkerGenerationFile :: Maybe FilePath
  , appHandoffReservationFile :: Maybe FilePath
  , appHandoffTicketFile :: Maybe FilePath
  , appServiceProfile :: Maybe Text
  , appRepository :: ProviderRepository
  , appInitialAdmin :: InitialAdmin
  }

data ProviderRepository = ProviderRepository
  { url :: Text
  , branch :: Text
  , identityHost :: Text
  , projectPath :: Text
  } deriving (Eq, Show)

instance A.FromJSON ProviderRepository where
  parseJSON = A.withObject "provider repository" $ \obj -> do
    remote <- obj A..: "url"
    target <- obj A..: "branch"
    identity <- obj A..: "identity"
    host <- identity A..: "host"
    case parseURI ("https://" <> T.unpack host) of
      Just URI { uriAuthority = Just auth, uriPath = "", uriQuery = "", uriFragment = "" }
        | null (uriUserInfo auth), not (null (uriRegName auth)) -> pure ()
      _ -> fail "Set repository.identity.host to the Git service hostname, with its port if needed."
    case parseURI (T.unpack remote) of
      Just URI { uriScheme = "https:", uriAuthority = Just auth, uriPath = path, uriQuery = "", uriFragment = "" }
        | not (T.any (\c -> isControl c || isSpace c) remote)
        , not (null (uriRegName auth))
        , length path > 1
        , null (uriUserInfo auth)
        , T.pack (uriRegName auth <> uriPort auth) == host ->
            let clonePath = T.pack (unEscapeString (drop 1 path))
             in pure (ProviderRepository remote target host (fromMaybe clonePath (T.stripSuffix ".git" clonePath)))
      _ -> fail "Set repository.url to the HTTPS clone URL on repository.identity.host, without credentials, query parameters or a fragment."

data InitialAdmin = InitialAdmin Text Text

parseInitialAdmin :: Text -> A.Value -> Parser InitialAdmin
parseInitialAdmin defaultIssuer = A.withObject "initial administrator" $ \obj -> do
  issuerUrl <- fromMaybe defaultIssuer <$> obj A..:? "issuer"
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
  , handoffReservationFile :: Maybe FilePath
  , handoffTicketFile :: Maybe FilePath
  , serviceProfile :: Maybe Text
  , repository :: ProviderRepository
  , initialAdmin :: InitialAdmin
  }

instance A.FromJSON ProviderConfigFile where
  parseJSON = A.withObject "provider service configuration" $ \obj -> do
    configuredRepository <- obj A..:? "repository"
    repo <- maybe (fail "Set repository to the provider Git URL, branch and GitLab host.") pure configuredRepository
    configuredHosts <- obj A..: "gitlabHosts"
    let hosts = if null configuredHosts then ["gitlab.com"] else configuredHosts
    configuredAdmin <- obj A..:? "initialAdmin"
    admin@(InitialAdmin issuer _) <- maybe
      (fail "Set initialAdmin to the GitLab account that will connect the provider repository.")
      (parseInitialAdmin ("https://" <> repo.identityHost)) configuredAdmin
    when (issuer /= "https://" <> repo.identityHost) $
      fail "Set initialAdmin.issuer to the HTTPS origin of repository.identity.host."
    when (issuer `notElem` map ("https://" <>) hosts) $
      fail "Set initialAdmin.issuer to the HTTPS origin of one of the hosts in gitlabHosts."
    secrets <- obj A..:? "gitlabOAuthSecretsFile"
    case secrets of
      Just path | not (null path) -> pure ()
      _ -> fail "Set gitlabOAuthSecretsFile to the GitLab OAuth secrets file before connecting the provider repository."
    directories <- obj A..:? "handoffDirectories"
    (reservation, ticket) <- case directories of
      Just (HandoffFiles.Paths record private) -> pure (Just record, Just private)
      -- A running installation can still refer to a configuration generated
      -- before the service and installer shared the directory settings.
      Nothing -> (,) <$> obj A..:? "handoffReservationFile" <*> obj A..:? "handoffTicketFile"
    ProviderConfigFile
      <$> obj A..: "dataDir"
      <*> obj A..: "flakeRoot"
      <*> obj A..: "listenSocket"
      <*> obj A..: "webhookHost"
      <*> obj A..: "uiBasePath"
      <*> obj A..: "uiBaseUrl"
      <*> obj A..: "dbUri"
      <*> pure secrets
      <*> pure hosts
      <*> obj A..: "gitConfigFile"
      <*> obj A..: "gitCredentialsFile"
      <*> obj A..:? "workerGenerationFile"
      <*> pure reservation
      <*> pure ticket
      <*> obj A..:? "serviceProfile"
      <*> pure repo
      <*> pure admin

appWorkDir :: AppConfig -> FilePath
appWorkDir cfg = cfg.appDataDir </> cfg.appFlakeRoot

handoffSigningKey :: AppConfig -> FilePath
handoffSigningKey cfg = takeDirectory cfg.appGitConfigPath </> "nix-signing" </> "secret.key"

deploymentSigningKey :: AppConfig -> IO FilePath
deploymentSigningKey cfg = do
  configured <- lookupEnv "HOSTENV_SIGNING_KEY_FILE"
  let absolute path = makeAbsolute (if isAbsolute path then path else appWorkDir cfg </> path)
      transferred = handoffSigningKey cfg
  preferred <- traverse absolute configured
  case preferred of
    Just path -> do
      exists <- doesFileExist path
      copied <- doesFileExist transferred
      if copied && not exists then absolute transferred else pure path
    Nothing -> do
      copied <- doesFileExist transferred
      absolute (if copied then transferred else "secrets/signing/secret.key")

uiPath :: AppConfig -> Text -> Text
uiPath cfg path =
  let base = normalizeBasePath cfg.appUiBasePath
   in case (base, path) of
        ("/", "/") -> "/"
        ("/", _) -> path
        (_, "/") -> base
        _ | Just query <- T.stripPrefix "/?" path -> base <> "?" <> query
        _ -> base <> path

normalizeBasePath :: Text -> Text
normalizeBasePath t =
  let withSlash = if T.isPrefixOf "/" t then t else "/" <> t
      trimmed = T.dropWhileEnd (== '/') withSlash
   in if trimmed == "" then "/" else trimmed

loadConfig :: FilePath -> IO (Either Text AppConfig)
loadConfig = loadServiceConfig True

loadHandoffConfig :: FilePath -> IO (Either Text AppConfig)
loadHandoffConfig = loadServiceConfig False

loadServiceConfig :: Bool -> FilePath -> IO (Either Text AppConfig)
loadServiceConfig loadSecrets configPath = runExceptT $ do
  providerCfg <- readProviderConfig configPath
  when (isAbsolute providerCfg.flakeRoot || ".." `elem` splitDirectories providerCfg.flakeRoot) $
    throwE "flakeRoot must be a relative path inside the configured provider repository."
  secrets <- if loadSecrets then traverse (ExceptT . readGitlabSecrets) providerCfg.gitlabOAuthSecretsFile else pure Nothing

  manager <- liftIO $ Just <$> newManager tlsManagerSettings
  gitConfigPath <- liftIO $ makeAbsolute providerCfg.gitConfigFile
  gitCredentialsPath <- liftIO $ makeAbsolute providerCfg.gitCredentialsFile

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
      , appDatabase = DB.database (BSC.pack providerCfg.dbUri) ((.gitlabClientSecret) <$> secrets)
      , appGitlabSecrets = secrets
      , appGitlabOAuthSecretsFile = providerCfg.gitlabOAuthSecretsFile
      , appGitlabHosts = providerCfg.gitlabHosts
      , appGitConfigPath = gitConfigPath
      , appGitCredentialsPath = gitCredentialsPath
      , appHttpManager = manager
      , appRequestRenewal = Nothing
      , appWorkerGenerationFile = providerCfg.workerGenerationFile
      , appHandoffReservationFile = providerCfg.handoffReservationFile
      , appHandoffTicketFile = providerCfg.handoffTicketFile
      , appServiceProfile = providerCfg.serviceProfile
      , appRepository = providerCfg.repository
      , appInitialAdmin = providerCfg.initialAdmin
      }

readProviderConfig :: FilePath -> ExceptT Text IO ProviderConfigFile
readProviderConfig path = do
  result <- liftIO (tryIOError (BS.readFile path))
  case result of
    Left err -> throwE ("Could not read the provider configuration at " <> T.pack path <>
      " (" <> T.pack (ioeGetErrorString err) <> "). Check the path supplied to --config and the service account's read permissions.")
    Right bytes -> case A.eitherDecodeStrict' bytes of
      Left err -> throwE ("Check the provider configuration in " <> T.pack path <> ". " <> T.pack err)
      Right cfg -> pure cfg
