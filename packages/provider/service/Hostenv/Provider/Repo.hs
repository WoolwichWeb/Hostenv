{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.Repo
  ( checkProviderCheckout
  , checkProviderPlan
  , checkTackCheckout
  , checkGitlabPinAccess
  , hasTackCheckout
  , checkGitCredentialsPath
  , ensureGitConfig
  , writePrivateFile
  , openUnixSocket
  , withCheckoutLock
  , withQueueChanges
  , tryWithCheckoutLock
  , providerContext
  , checkoutIdentity
  , webhookErrorText
  , withProviderWorktree
  , connectRepository
  ) where

import Control.Exception (bracketOnError, finally)
import Control.Monad (forM_, unless, void, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT, throwE, withExceptT)
import qualified Data.Set as Set
import qualified Data.Text as T
import qualified Data.Text.IO as TIO
import System.Directory (XdgDirectory (XdgState), canonicalizePath, createDirectoryIfMissing, doesFileExist, doesPathExist, getXdgDirectory, removeFile, renameDirectory, renameFile)
import System.Environment (setEnv)
import System.Exit (exitFailure)
import System.FileLock (SharedExclusive (Exclusive), withFileLock, withTryFileLock)
import System.FilePath ((</>), isAbsolute, makeRelative, normalise, takeDirectory)
import System.IO (hClose, openTempFile, stderr)
import System.IO.Error (isDoesNotExistError, tryIOError)
import System.IO.Temp (withSystemTempDirectory, withTempDirectory)
import System.Posix.Files (setFileMode)
import Network.Socket (Family (AF_UNIX), Socket, SocketType (Stream), SockAddr (SockAddrUnix), bind, defaultProtocol, listen, socket)

import qualified Hostenv.Provider.Decision as D
import qualified Hostenv.Provider.Operation as Core
import Hostenv.Provider.Command (commandErrorText, initialiseSubmodules, runCommand, runProviderGit)
import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), appWorkDir)
import Hostenv.Provider.Storage (queueIsOpen, queuePausedMessage)
import qualified Hostenv.Provider.RepositoryAccess as Access
import Hostenv.Provider.Service (CommandOutput(..), CommandSpec(..), WebhookConfig(..), WebhookError(..))
import Hostenv.Provider.Util (randomToken)

withRepositorySetup :: AppConfig -> ExceptT T.Text IO a -> IO (Either T.Text a)
withRepositorySetup cfg action = do
  let state = takeDirectory cfg.appGitConfigPath
  result <- tryIOError $ do
    createDirectoryIfMissing True state
    withFileLock (state </> "repository-setup.lock") Exclusive (const (runExceptT action))
  pure (either (Left . T.pack . show) id result)

connectRepository :: AppConfig -> ProviderRepository -> IO (Either T.Text ())
connectRepository cfg repository = withRepositorySetup cfg $ do
  let parent = takeDirectory cfg.appDataDir
      ref = "refs/heads/" <> repository.branch
      git directory args =
        ExceptT (fmap (either (Left . commandErrorText) (Right . T.strip . (.outStdout))) $
          runProviderGit cfg directory args)
      check directory = do
        root <- git directory ["rev-parse", "--show-toplevel"]
        expectedRoot <- lift (canonicalizePath directory)
        unless (root == T.pack expectedRoot) $
          throwE "The checkout directory must be the root of the provider repository."
        remote <- git directory ["remote", "get-url", "--all", "origin"]
        pushRemote <- git directory ["remote", "get-url", "--push", "--all", "origin"]
        current <- git directory ["symbolic-ref", "HEAD"]
        unless (remote == repository.url && pushRemote == repository.url && current == ref) $
          throwE "The existing checkout uses a different repository or branch. Review its origin and current branch before connecting it."
        -- This can be a new clone, a restored handoff or an existing checkout.
        -- Do not reset a locally changed submodule when reconnecting.
        changes <- git directory ["status", "--porcelain=v1", "--untracked-files=no"]
        when (T.null changes) $
          ExceptT (fmap (either (Left . commandErrorText) Right) (initialiseSubmodules cfg directory))
        flakeDirectory <- lift (canonicalizePath (directory </> cfg.appFlakeRoot))
        let relative = makeRelative expectedRoot flakeDirectory
        when (isAbsolute relative) $
          throwE "flakeRoot must point inside the provider checkout."
        forM_ ["flake.nix", "generated/plan.json", "state.json"] $ \path -> do
          exists <- lift (doesFileExist (flakeDirectory </> path))
          unless exists $
            throwE ("The provider checkout is missing " <> T.pack path <> ". Restore the files from the last deployment before connecting it.")
  lift (createDirectoryIfMissing True parent)
  _ <- git parent ["check-ref-format", ref]
  exists <- lift (doesPathExist cfg.appDataDir)
  if exists then check cfg.appDataDir
    else ExceptT $ withTempDirectory parent "provider-checkout-" $ \temporary -> runExceptT $ do
      let candidate = temporary </> "repository"
      _ <- git temporary ["clone", "--single-branch", "--branch", repository.branch, "--", repository.url, T.pack candidate]
      check candidate
      lift (renameDirectory candidate cfg.appDataDir)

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
            writePrivateFile identityFile (identity <> "\n")
            pure identity
        | otherwise -> ioError err
  pure (installation, T.pack checkout)

-- All service operations that write the checkout share this file. The lock
-- stays held if the database connection closes during a deployment.
checkoutLockPath :: AppConfig -> FilePath
checkoutLockPath cfg = appWorkDir cfg </> ".hostenv-provider-service.lock"

withCheckoutLock :: AppConfig -> IO a -> IO a
withCheckoutLock cfg action =
  withFileLock (checkoutLockPath cfg) Exclusive (const action)

withQueueChanges :: AppConfig -> IO (Either T.Text a) -> IO (Either T.Text a)
withQueueChanges cfg action = withCheckoutLock cfg $ do
  open <- queueIsOpen cfg
  if open
    then action
    else pure (Left queuePausedMessage)

tryWithCheckoutLock :: AppConfig -> IO a -> IO (Maybe a)
tryWithCheckoutLock cfg action =
  withTryFileLock (checkoutLockPath cfg) Exclusive (const action)

checkProviderCheckout :: AppConfig -> IO ()
checkProviderCheckout cfg = do
  let workDir = appWorkDir cfg
  result <- runCommand cfg (CommandSpec "git" ["rev-parse", "--show-toplevel"] workDir)
  case result of
    Left err -> failCheckout (commandErrorText err)
    Right out -> do
      root <- canonicalizePath cfg.appDataDir
      unless (T.pack root == T.dropWhileEnd (== '\n') out.outStdout) $
        failCheckout ("Git found a checkout rooted at " <> T.strip out.outStdout <> ".")
  hasFlake <- doesFileExist (workDir </> "flake.nix")
  unless hasFlake $
    failCheckout ("There is no flake.nix in " <> T.pack workDir <> ". Check flakeRoot in the service configuration.")
  where
    failCheckout message = do
      TIO.hPutStrLn stderr ("The provider service needs a Git clone in " <> T.pack cfg.appDataDir
        <> ". Clone the provider repository there as the provider account before starting the service. " <> message)
      exitFailure

checkProviderPlan :: AppConfig -> IO (Either T.Text ())
checkProviderPlan cfg = runExceptT $ do
  let generated = appWorkDir cfg </> "generated"
      planPath = generated </> "plan.json"
      statePath = appWorkDir cfg </> "state.json"
  hasPlan <- lift (doesFileExist planPath)
  unless hasPlan $
    throwE ("The provider plan is missing at " <> T.pack planPath
      <> ". Restore it with the matching reservations and locks from the last deployed provider commit before starting the service.")
  hasState <- lift (doesFileExist statePath)
  unless hasState $
    throwE ("The provider state is missing at " <> T.pack statePath
      <> ". Restore the state that belongs to the saved plan before starting the service.")

hasTackCheckout :: AppConfig -> IO Bool
hasTackCheckout cfg = do
  let directory = appWorkDir cfg
  present <- doesPathExist (directory </> ".tack")
  if present then pure True else do
    result <- runCommand cfg (CommandSpec "git" ["ls-files", "--", ".tack"] directory)
    either (startError . commandErrorText) (pure . not . T.null . outStdout) result

checkTackCheckout :: AppConfig -> IO (Either T.Text ())
checkTackCheckout cfg = runExceptT $ do
  let dir = appWorkDir cfg
  let check tool args = ExceptT $
        fmap (either (Left . commandErrorText) (const (Right ()))) $
          runCommand cfg (CommandSpec tool args dir)
  check "tack" ["--version"]


checkGitlabPinAccess :: AppConfig -> Set.Set T.Text -> IO (Either T.Text ())
checkGitlabPinAccess cfg revisions = runExceptT $ do
  forM_ (Set.toAscList revisions) $ \revision -> ExceptT $
    withSystemTempDirectory "hostenv-handoff-sources" $ \tmp -> runExceptT $ do
      forM_ [".tack/pins.toml",".tack/pins.lock.json","generated/plan.json"] $ \file -> do
        let path = T.pack (normalise (cfg.appFlakeRoot </> file))
        out <- ExceptT (fmap (either (Left . commandErrorText) Right) (runProviderGit cfg cfg.appDataDir ["show",revision <> ":" <> path]))
        lift $ do
          createDirectoryIfMissing True (takeDirectory (tmp </> file))
          TIO.writeFile (tmp </> file) out.outStdout
      Access.fetchSources cfg tmp

checkGitCredentialsPath :: AppConfig -> IO ()
checkGitCredentialsPath cfg = do
  checkout <- canonicalizePath cfg.appDataDir
  let check file = do
        destination <- canonicalizePath file
        parent <- canonicalizePath (takeDirectory file)
        unless (all (isAbsolute . makeRelative checkout) [destination, parent]) $
          startError "The Git credentials and Git configuration must be outside the provider checkout. Check gitCredentialsFile and gitConfigFile before starting the service."
  check cfg.appGitCredentialsPath
  check cfg.appGitConfigPath
  check (cfg.appGitCredentialsPath <> ".config")

writePrivateFile :: FilePath -> T.Text -> IO ()
writePrivateFile destination contents = do
  let directory = takeDirectory destination
  createDirectoryIfMissing True directory
  bracketOnError (openTempFile directory ".hostenv-private") cleanup $ \(path, handle) -> do
    TIO.hPutStr handle contents
    hClose handle
    renameFile path destination
  where
    cleanup (path, handle) =
      void (tryIOError (hClose handle)) `finally` void (tryIOError (removeFile path))

startError :: T.Text -> IO a
startError message = do
  TIO.hPutStrLn stderr ("hostenv-provider-service: " <> message)
  exitFailure

ensureGitConfig :: AppConfig -> IO ()
ensureGitConfig cfg = do
  checkGitCredentialsPath cfg
  -- Retire the service-owned credential files on upgrade.
  writePrivateFile cfg.appGitCredentialsPath ""
  writePrivateFile (cfg.appGitCredentialsPath <> ".config") ""
  -- Keep the service's settings private to its processes. The configured
  -- Git file may also contain settings belonging to the administrator.
  setEnv "GIT_CONFIG_GLOBAL" "/dev/null"
  setEnv "GIT_CONFIG_NOSYSTEM" "1"
  setEnv "GIT_CONFIG_COUNT" "1"
  setEnv "GIT_CONFIG_KEY_0" "http.followRedirects"
  setEnv "GIT_CONFIG_VALUE_0" "false"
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

providerContext :: AppConfig -> IO Core.Provider
providerContext cfg = do
  identity <- checkoutIdentity cfg
  let service = (\name -> D.Service name cfg.appRepository.url cfg.appRepository.branch) <$> cfg.appServiceProfile
  pure (Core.withSources (Access.prepareSources cfg) (Access.updateSources cfg) (Core.hosted identity service))

withProviderWorktree :: AppConfig -> T.Text -> (AppConfig -> ExceptT WebhookError IO a) -> ExceptT WebhookError IO a
withProviderWorktree cfg revision action = ExceptT $
  withSystemTempDirectory "hostenv-provider-publication" $ \temporary -> do
    let checkout = temporary </> "checkout"
        directory = checkout </> cfg.appFlakeRoot
        plan = WebhookConfig directory (directory </> "generated/plan.json")
        command args = runProviderGit cfg cfg.appDataDir args
    runExceptT $ do
      void (withExceptT WebhookCommandError (ExceptT (command ["worktree", "add", "--detach", T.pack checkout, revision])))
      ExceptT $ flip finally (void (command ["worktree", "remove", "--force", T.pack checkout])) $ runExceptT $ do
        root <- lift (canonicalizePath checkout)
        work <- lift (canonicalizePath directory)
        when (isAbsolute (makeRelative root work)) $
          throwE $ WebhookPlanError "flakeRoot points outside the temporary provider checkout. Check the provider repository and flakeRoot before retrying."
        withExceptT WebhookCommandError (ExceptT (initialiseSubmodules cfg checkout))
        action cfg { appDataDir = checkout, appWebhookConfig = plan }

webhookErrorText :: WebhookError -> T.Text
webhookErrorText (WebhookCommandError failure) = commandErrorText failure
webhookErrorText (WebhookPlanError message) = message
webhookErrorText (WebhookNeedsAccess _ message) = message
webhookErrorText (WebhookPinError message) = message
webhookErrorText (WebhookProjectUnavailable message) = message
webhookErrorText (WebhookExternalRunnerRequired message) = message
webhookErrorText (WebhookPaused _ message) = message
webhookErrorText (WebhookMoveConfirmation node) = "Confirm the move to " <> node <> " on Deployments."
webhookErrorText (WebhookHandoffStarted message) = message
webhookErrorText (WebhookWaitingForHostKeys _) = "Review the pending SSH host keys before retrying."
