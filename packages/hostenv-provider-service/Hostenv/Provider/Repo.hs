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
  , writeGitConfig
  , projectGitCredentials
  , writeCredentials
  , writeGitCredentials
  , writePrivateFile
  , openUnixSocket
  , withCheckoutLock
  , withQueueChanges
  , tryWithCheckoutLock
  , providerContext
  , checkoutIdentity
  , connectRepository
  ) where

import Control.Exception (bracketOnError, finally)
import Control.Monad (forM, forM_, unless, void, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT, throwE)
import qualified Data.Aeson as A
import qualified Data.Aeson.KeyMap as KM
import Data.Aeson.Types (parseEither)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Data.Text.IO as TIO
import Database.PostgreSQL.Simple (Connection, query_)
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
import Network.HTTP.Types.URI (urlEncode)

import qualified Hostenv.Provider.Decision as D
import qualified Hostenv.Provider.Operation as Core
import Hostenv.Provider.Command (commandErrorText, initialiseSubmodules, runCommand, runProviderGit)
import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), appWorkDir)
import Hostenv.Provider.DB (queueIsOpen, queuePausedMessage, withDb)
import Hostenv.Provider.Gitlab (accessGitlabConnection)
import Hostenv.Provider.Service (CommandOutput(..), CommandSpec(..), renderGitAuthConfig, renderGitCredentials)
import Hostenv.Provider.Util (randomToken)

projectGitCredentials :: AppConfig -> Connection -> IO [(T.Text, T.Text)]
projectGitCredentials cfg conn = do
  -- Projects assigned to the same account on the same host use one grant.
  projects <- query_ conn
    "SELECT project.repo_url, renewal.id, assigned.token \
    \FROM projects AS project JOIN gitlab_tokens AS assigned ON assigned.project_id = project.id \
    \LEFT JOIN LATERAL (SELECT personal.id FROM gitlab_tokens AS personal \
    \WHERE personal.project_id IS NULL AND personal.user_id = assigned.user_id \
    \AND personal.git_host = assigned.git_host AND personal.git_host = project.git_host \
    \AND string_to_array(personal.scopes, ' ') @> ARRAY['api', 'read_repository'] \
    \ORDER BY personal.id DESC LIMIT 1) AS renewal ON TRUE ORDER BY project.repo_url"
  let connections = Set.fromList [ident | (_, Just ident, _) <- projects]
  credentials <- fmap Map.fromList $ forM (Set.toList connections) $ \ident -> do
    token <- accessGitlabConnection cfg conn ident
    pure (ident, token)
  -- Keep other repositories usable when one account needs to reconnect.
  pure [(url, token) | (url, ident, saved) <- projects, Just (Right token) <- [maybe (Just (Right saved)) (`Map.lookup` credentials) ident]]

writeGitCredentials :: AppConfig -> IO ()
writeGitCredentials cfg =
  case cfg.appDbConnString of
    Nothing -> pure ()
    Just _ -> withDb cfg (projectGitCredentials cfg) >>= writeCredentials cfg

writeCredentials :: AppConfig -> [(T.Text, T.Text)] -> IO ()
writeCredentials cfg entries = do
  checkGitCredentialsPath cfg
  writePrivateFile cfg.appGitCredentialsPath (renderGitCredentials entries)
  writePrivateFile (cfg.appGitCredentialsPath <> ".config") (renderGitAuthConfig entries)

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
  check "git" ["ls-files", "--error-unmatch", "--", ".tack/default.nix", ".tack/pins.toml", ".tack/pins.lock.json"]
  check "nix" ["eval", "--json", "--no-update-lock-file", ".#lib.provider.tackProjects"]

checkGitlabPinAccess :: AppConfig -> Set.Set T.Text -> IO (Either T.Text ())
checkGitlabPinAccess cfg revisions = runExceptT $ do
  repos <- concat <$> traverse gitlabPins (Set.toAscList revisions)
  unless (null repos) $
    ExceptT $ withSystemTempDirectory "hostenv-gitlab-pin-access-" $ \cache -> runExceptT $
      forM_ (Set.fromList repos) (checkAccess cache)
  where
    gitlabPins revision = do
      let path = T.pack (normalise (cfg.appFlakeRoot </> ".tack/pins.lock.json"))
          unreadable detail = "Could not read " <> path <> " at " <> revision <>
            " on the new server. Check the Tack lock file on the provider branch. " <> detail
      result <- lift (runProviderGit cfg cfg.appDataDir ["show", revision <> ":" <> path])
      output <- either (throwE . unreadable . commandErrorText) pure result
      pins <- either (throwE . unreadable . T.pack) pure (A.eitherDecodeStrict' (TE.encodeUtf8 output.outStdout))
      either (throwE . unreadable . T.pack) pure $ traverse (parseEither repoSource)
        [pin | A.Object pin <- KM.elems pins, KM.lookup "type" pin == Just (A.String "gitlab")]
    repoSource pin = (,,)
      <$> (pin A..:? "host" A..!= "gitlab.com")
      <*> pin A..: "owner"
      <*> pin A..: "repo"
    urlPart = TE.decodeUtf8 . urlEncode False . TE.encodeUtf8

    -- Resolve the default branch without a locked revision. Nix can fall
    -- back to a stale cache even with --refresh, so give the probe its own.
    checkAccess cache (host, owner, repo) = do
      let ref = "gitlab:" <> urlPart owner <> "/" <> urlPart repo <> "?host=" <> urlPart host
          recovery =
            "Nix could not read " <> host <> "/" <> owner <> "/" <> repo <> " as the provider service account on the new server. " <>
            "Check its network access and Nix access-tokens in ~/.config/nix/nix.conf. " <>
            "See docs/provider-service-reference.md#private-gitlab-repositories. Hostenv will retry before removing the old account. "
          args =
            [ "XDG_CACHE_HOME=" <> T.pack cache, "nix", "--option", "flake-registry", ""
            , "flake", "prefetch", "--refresh", "--", ref
            ]
      result <- lift (runCommand cfg (CommandSpec "env" args (appWorkDir cfg)))
      either (throwE . (recovery <>) . commandErrorText) (const (pure ())) result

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
  runExceptT (writeGitConfig cfg) >>= either startError pure
  setEnv "GIT_CONFIG_GLOBAL" cfg.appGitConfigPath
  setEnv "GIT_TERMINAL_PROMPT" "0"

writeGitConfig :: AppConfig -> ExceptT T.Text IO ()
writeGitConfig cfg = do
  let AppConfig { appGitConfigPath = gitConfigPath, appGitCredentialsPath = credsPath } = cfg
  lift $ createDirectoryIfMissing True (takeDirectory gitConfigPath)
  let helper = "store --file '" <> T.replace "'" "'\"'\"'" (T.pack credsPath) <> "'"
  let configure args = do
        result <- lift $ runCommand cfg (CommandSpec "git" (["config", "--file", T.pack gitConfigPath] <> args) (appWorkDir cfg))
        case result of
          Left err -> throwE (commandErrorText err)
          Right _ -> pure ()
  configure ["--replace-all", "credential.helper", helper]
  configure ["--replace-all", "credential.useHttpPath", "true"]
  -- Keep scoped authentication in an owner-only file instead of passing
  -- credentials in Git arguments or embedding them in the pin URLs.
  let includePath = T.pack (credsPath <> ".config")
  configure ["--fixed-value", "--replace-all", "include.path", includePath, includePath]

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
  pure (Core.hosted identity service)
