{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.HandoffCredentials (readHandoffCredentials, installHandoffCredentials) where

import Control.Monad (forM_, unless, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT, throwE)
import qualified Data.Aeson as A
import Data.Aeson.Types (Parser, parseEither)
import Data.Bits ((.&.))
import qualified Data.Text as T
import qualified Data.Text.IO as TIO
import System.Directory (createDirectoryIfMissing, getHomeDirectory, getSymbolicLinkTarget)
import System.FilePath (takeDirectory, (</>))
import System.IO.Error (isDoesNotExistError, tryIOError)
import System.Posix.Files (FileStatus, createLink, createSymbolicLink, fileMode, fileOwner, getSymbolicLinkStatus, isRegularFile, isSymbolicLink)
import System.Posix.User (getEffectiveUserID)
import System.IO.Temp (withTempDirectory)

import Hostenv.Provider.Config (AppConfig(..), deploymentSigningKey, handoffSigningKey)
import Hostenv.Provider.HostKeys (defaultIdentityPath, managedIdentityDir)
import Hostenv.Provider.Repo (writePrivateFile)

readHandoffCredentials :: AppConfig -> IO (Either T.Text A.Value)
readHandoffCredentials cfg = credentialsIO $ do
  home <- lift getHomeDirectory
  oauth <- oauthPath cfg >>= lift . TIO.readFile
  hosts <- lift (readIfPresent (home </> ".ssh/known_hosts"))
  let entry = defaultIdentityPath home
      key = managedIdentityDir cfg </> "id_ed25519"
  current <- lift (fileStatus entry)
  managed <- case current of
    Just status | isSymbolicLink status -> (== key) <$> lift (getSymbolicLinkTarget entry)
    _ -> pure False
  secret <- if managed
    then Just <$> ((,) <$> lift (TIO.readFile key) <*> lift (TIO.readFile (key <> ".pub")))
    else pure Nothing
  signing <- lift (deploymentSigningKey cfg >>= readIfPresent)
  pure (A.object ["oauth" A..= oauth, "knownHosts" A..= hosts, "managedIdentity" A..= secret, "signingKey" A..= signing])

installHandoffCredentials :: AppConfig -> A.Value -> IO (Either T.Text ())
installHandoffCredentials cfg payload = credentialsIO $ do
  let fields :: A.Value -> Parser (T.Text, Maybe T.Text, Maybe (T.Text, T.Text), Maybe T.Text)
      fields = A.withObject "handoff credentials" $ \o ->
        (,,,) <$> o A..: "oauth" <*> o A..: "knownHosts" <*> o A..: "managedIdentity" <*> o A..:? "signingKey"
  (oauth, hosts, secret, signing) <- either (const (throwE "Hostenv could not read the credentials sent to the new server. Check the deployment log on the old server before trying again.")) pure (parseEither fields payload)
  home <- lift getHomeDirectory
  let entry = defaultIdentityPath home
      key = managedIdentityDir cfg </> "id_ed25519"
  forM_ secret $ \(priv, pub) -> do
    installed <- lift (fileStatus entry)
    forM_ installed $ \info -> do
      target <- if isSymbolicLink info then lift (getSymbolicLinkTarget entry) else pure ""
      unless (target == key) (throwE "The service account on the new server already has a different default SSH key. Check its SSH configuration before trying again.")
    installFile True key priv
    installFile False (key <> ".pub") pub
    case installed of
      Nothing -> lift $ do
        createDirectoryIfMissing True (takeDirectory entry)
        createSymbolicLink key entry
      Just _ -> pure ()
  forM_ hosts (installFile False (home </> ".ssh/known_hosts"))
  forM_ signing (installFile True (handoffSigningKey cfg))
  path <- oauthPath cfg
  installFile True path oauth

oauthPath :: AppConfig -> ExceptT T.Text IO FilePath
oauthPath cfg = maybe (throwE "Set services.hostenv-provider.gitlabOAuthSecretsFile to the file containing the GitLab application's ID and secret.") pure cfg.appGitlabOAuthSecretsFile

-- Install each file exclusively. An interrupted copy can be repeated without
-- overwriting an administrator's credentials or making them less private.
installFile :: Bool -> FilePath -> T.Text -> ExceptT T.Text IO ()
installFile private path contents = do
  old <- lift (fileStatus path)
  case old of
    Nothing -> lift $ do
      let parent = takeDirectory path
      createDirectoryIfMissing True parent
      withTempDirectory parent ".handoff-credential-" $ \dir -> do
        let staged = dir </> "credential"
        writePrivateFile staged contents
        createLink staged path
    Just info -> do
      uid <- lift getEffectiveUserID
      unless (isRegularFile info && fileOwner info == uid && (not private || fileMode info .&. 0o077 == 0)) $
        throwE ("Hostenv cannot use the credential file at " <> T.pack path <> ". Check its owner and permissions before retrying the move.")
      actual <- lift (TIO.readFile path)
      when (actual /= contents) $
        throwE ("The new server already has a different credential in " <> T.pack path <> ". Check which credential the service needs there before retrying.")

readIfPresent :: FilePath -> IO (Maybe T.Text)
readIfPresent path = do
  exists <- fileStatus path
  traverse (const (TIO.readFile path)) exists

fileStatus :: FilePath -> IO (Maybe FileStatus)
fileStatus path = do
  result <- tryIOError (getSymbolicLinkStatus path)
  case result of
    Right info -> pure (Just info)
    Left err | isDoesNotExistError err -> pure Nothing
    Left err -> ioError err

credentialsIO :: ExceptT T.Text IO a -> IO (Either T.Text a)
credentialsIO operation =
  either (Left . ("Could not install credentials for the service on the new server. " <>) . T.pack . show) id <$> tryIOError (runExceptT operation)
