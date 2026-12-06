{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.Repo
  ( ensureProviderRepo
  , ensureGitConfig
  , openUnixSocket
  , withCheckoutLock
  , tryWithCheckoutLock
  , checkoutIdentity
  ) where

import Control.Exception (bracketOnError, finally)
import Control.Monad (void)
import qualified Data.ByteString.Lazy as BL
import qualified Data.Text as T
import qualified Data.Text.IO as TIO
import System.Directory (XdgDirectory (XdgState), canonicalizePath, createDirectoryIfMissing, doesDirectoryExist, doesFileExist, getXdgDirectory, removeFile, renameFile)
import System.Environment (setEnv)
import System.Exit (exitFailure)
import System.FileLock (SharedExclusive (Exclusive), withFileLock, withTryFileLock)
import System.FilePath ((</>), takeDirectory)
import System.IO (hClose, hPutStrLn, openTempFile, stderr)
import System.IO.Error (isDoesNotExistError, tryIOError)
import System.Posix.Files (setFileMode)
import Network.Socket (Family (AF_UNIX), Socket, SocketType (Stream), SockAddr (SockAddrUnix), bind, defaultProtocol, listen, socket)

import Hostenv.Provider.Command (runCommandOrDie)
import Hostenv.Provider.Config (AppConfig(..), appWorkDir)
import Hostenv.Provider.Service (CommandSpec(..))
import Hostenv.Provider.Util (randomToken)

-- Keep the installation identifier outside the checkout. A copy of the
-- repository can be at the same absolute path on a different machine.
checkoutIdentity :: AppConfig -> IO (T.Text, T.Text)
checkoutIdentity cfg = do
  checkout <- canonicalizePath (appWorkDir cfg)
  stateDir <- getXdgDirectory XdgState "hostenv-provider-service"
  createDirectoryIfMissing True stateDir
  let identityFile = stateDir </> "installation-id"
  installation <- withFileLock (stateDir </> "installation.lock") Exclusive $ \_ -> do
    existing <- tryIOError (TIO.readFile identityFile)
    case existing of
      Right identity
        | not (T.null (T.strip identity)) -> pure (T.strip identity)
        | otherwise -> ioError (userError ("Provider service installation ID is empty. Restore " <> identityFile <> " before restarting."))
      Left err
        | isDoesNotExistError err -> do
            identity <- randomToken 24
            bracketOnError (openTempFile stateDir ".installation-id") cleanup $ \(path, handle) -> do
              TIO.hPutStrLn handle identity
              hClose handle
              renameFile path identityFile
            pure identity
        | otherwise -> ioError err
  pure (installation, T.pack checkout)
  where
    cleanup (path, handle) =
      void (tryIOError (hClose handle)) `finally` void (tryIOError (removeFile path))

-- All service operations that write the checkout share this file. The lock
-- stays held if the database connection closes during a deployment.
checkoutLockPath :: AppConfig -> FilePath
checkoutLockPath cfg = appWorkDir cfg </> ".hostenv-provider-service.lock"

withCheckoutLock :: AppConfig -> IO a -> IO a
withCheckoutLock cfg action =
  withFileLock (checkoutLockPath cfg) Exclusive (const action)

tryWithCheckoutLock :: AppConfig -> IO a -> IO (Maybe a)
tryWithCheckoutLock cfg action =
  withTryFileLock (checkoutLockPath cfg) Exclusive (const action)

ensureProviderRepo :: AppConfig -> IO ()
ensureProviderRepo cfg = do
  let AppConfig { appDataDir = dataDir, appRepoSource = repoSource } = cfg
  createDirectoryIfMissing True dataDir
  createDirectoryIfMissing True (appWorkDir cfg </> "generated")
  let flakePath = appWorkDir cfg </> "flake.nix"
  let statePath = appWorkDir cfg </> "generated" </> "state.json"
  hasFlake <- doesFileExist flakePath
  if hasFlake
    then pure ()
    else do
      srcExists <- doesDirectoryExist repoSource
      if srcExists
        then do
          let srcContents = repoSource </> "."
          runCommandOrDie cfg (CommandSpec "cp" ["-a", "-n", T.pack srcContents, T.pack dataDir] dataDir)
        else do
          hPutStrLn stderr ("hostenv-provider-service: provider repository source not found: " <> repoSource)
          exitFailure
  hasState <- doesFileExist statePath
  if hasState
    then pure ()
    else BL.writeFile statePath "{}\n"

ensureGitConfig :: AppConfig -> IO ()
ensureGitConfig cfg = do
  let AppConfig { appGitConfigPath = gitConfigPath, appGitCredentialsPath = credsPath } = cfg
  createDirectoryIfMissing True (takeDirectory gitConfigPath)
  let content = unlines
        [ "[credential]"
        , "\thelper = store --file " <> credsPath
        ]
  writeFile gitConfigPath content
  setEnv "GIT_CONFIG_GLOBAL" gitConfigPath
  setEnv "GIT_TERMINAL_PROMPT" "0"

openUnixSocket :: FilePath -> IO Socket
openUnixSocket path = do
  createDirectoryIfMissing True (takeDirectory path)
  exists <- doesFileExist path
  if exists
    then removeFile path
    else pure ()
  sock <- socket AF_UNIX Stream defaultProtocol
  bind sock (SockAddrUnix path)
  listen sock 1024
  setFileMode path 0o660
  pure sock
