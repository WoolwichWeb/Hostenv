{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PackageImports #-}
{-# LANGUAGE TypeApplications #-}

module Hostenv.Provider.Migration.Checkout
  ( Change(..)
  , changeDescription
  , Preview(..)
  , KeyAdvice(..)
  , prepareCheckout
  , publishCheckout
  ) where

import Control.Monad (forM_, unless, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT(..), catchE, runExceptT, throwE)
import Control.Monad.Trans.Writer.Strict (WriterT(..), tell)
import "cryptonite" Crypto.Hash (Digest, SHA256, hash)
import qualified Data.Aeson as A
import qualified Data.Aeson.Key as K
import qualified Data.Aeson.KeyMap as KM
import qualified Data.Set as Set
import qualified Data.ByteString.Lazy as BL
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Data.Text.IO as TIO
import Data.Time (UTCTime, getCurrentTime)
import Database.PostgreSQL.Simple (execute_)
import GHC.Generics (Generic)
import System.Directory (XdgDirectory(XdgState), canonicalizePath, createDirectoryIfMissing, doesDirectoryExist, getXdgDirectory, pathIsSymbolicLink, removeFile)
import System.FilePath ((</>), isAbsolute, makeRelative, normalise)
import System.IO.Error (isDoesNotExistError, tryIOError)
import System.Posix.Files (setFileMode)

import Hostenv.Provider.Command (commandErrorText, exactRemoteRef, initialiseSubmodules, runCommandSpec, runProviderGit)
import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), appWorkDir)
import Hostenv.Provider.RepositoryCheck (KeyState(..), ServerKey(..), KeySource(..), checkDeploymentKeys)
import Hostenv.Provider.DB (recordProviderPush, withDb)
import Hostenv.Provider.Repo (providerContext)
import Hostenv.Provider.RepositoryAccess (migrateSources, prepareSources)
import Hostenv.Provider.ProjectUpdates (UpdatePins)
import Hostenv.Provider.Util (serviceFailure, trySynchronous)
import qualified Hostenv.Provider.Operation as Core
import qualified Hostenv.Provider.Decision as D
import qualified Hostenv.Provider.Migration.Import as Migration
import Hostenv.Provider.Migration.DeploymentKey (addDeploymentKey)
import Hostenv.Provider.Service (CommandError, CommandOutput(..), CommandSpec(..))

data Change = TackMigration | DeploymentKey Text

changeDescription :: Change -> Text
changeDescription TackMigration = "the Tack migration"
changeDescription (DeploymentKey _) = "the deployment key change"

changeDirectory :: Change -> FilePath
changeDirectory TackMigration = "checkout"
changeDirectory (DeploymentKey key) =
  "deployment-key-" <> show (hash (TE.encodeUtf8 key) :: Digest SHA256)

deploymentKey :: Change -> Maybe Text
deploymentKey TackMigration = Nothing
deploymentKey (DeploymentKey key) = Just key

commitMessage :: Change -> Text
commitMessage TackMigration = "Migrate the Hostenv provider to Tack."
commitMessage (DeploymentKey _) = "Authorise the Hostenv provider service deployment key."

data Preview = Preview
  { tree :: Text
  , diff :: Text
  , target :: Text
  , warnings :: [Text]
  , prepared :: UTCTime
  }

data Upstream = Upstream
  { branch :: Text
  , remote :: Text
  , ref :: Text
  , pushDestinationHash :: Text
  } deriving (Eq, Generic)

instance A.FromJSON Upstream
instance A.ToJSON Upstream

data Snapshot = Snapshot
  { base :: Text
  , checkoutHead :: Text
  , upstream :: Upstream
  , reviewedTree :: Text
  } deriving (Generic)

instance A.FromJSON Snapshot
instance A.ToJSON Snapshot

type Work = ExceptT Text (WriterT [Text] IO)

runWork :: Work a -> IO (Either Text a, Text)
runWork work = do
  outcome <- tryIOError (runWriterT (runExceptT work))
  pure $ case outcome of
    Left err -> (Left (T.pack (show err)), "")
    Right (result, entries) -> (result, T.intercalate "\n" entries)

logStep :: Text -> Work ()
logStep message = lift (tell [message])

io :: IO a -> Work a
io action = ExceptT $ lift $ either (Left . T.pack . show) Right <$> tryIOError action

command :: FilePath -> Text -> [Text] -> Work Text
command directory tool args = commandOutput (runCommandSpec (CommandSpec tool args directory))

commandOutput :: IO (Either CommandError CommandOutput) -> Work Text
commandOutput action = do
  result <- io action
  case result of
    Left err -> throwE (commandErrorText err)
    Right output -> do
      unless (T.null output.outStderr) (logStep output.outStderr)
      pure output.outStdout

logged :: FilePath -> Text -> [Text] -> Work ()
logged directory tool args = do
  output <- command directory tool args
  unless (T.null output) (logStep output)

git :: FilePath -> [Text] -> Work Text
git directory = command directory "git"

gitLogged :: FilePath -> [Text] -> Work ()
gitLogged directory = logged directory "git"

revision :: FilePath -> Text -> Work Text
revision directory ref = T.strip <$> git directory ["rev-parse", ref]

decodeJson :: A.FromJSON a => Text -> BL.ByteString -> Work a
decodeJson description = either (throwE . (("Could not read " <> description <> ". ") <>) . T.pack) pure . A.eitherDecode

remoteGit :: AppConfig -> FilePath -> [Text] -> Work Text
remoteGit cfg directory args = commandOutput (runProviderGit cfg directory args)

readUpstream :: AppConfig -> FilePath -> Work (Upstream, Text)
readUpstream cfg root = do
  branch <- currentBranch root
  target <- git root ["for-each-ref", "--format=%(upstream:remotename)%00%(upstream:remoteref)", "refs/heads/" <> branch]
  let (remote, separatorAndRef) = T.breakOn "\0" target
      ref = T.strip (T.drop 1 separatorAndRef)
  unless (not (T.null remote) && remote /= "." && "refs/heads/" `T.isPrefixOf` ref) $
    throwE "Set an upstream remote branch on the provider checkout before preparing the change."
  destinations <- T.lines <$> remoteGit cfg root ["remote", "get-url", "--push", "--all", "--", remote]
  case destinations of
    [destination] -> do
      let repository = cfg.appRepository
      fetchUrls <- T.lines <$> remoteGit cfg root ["remote", "get-url", "--all", "--", remote]
      unless (branch == repository.branch && ref == "refs/heads/" <> repository.branch
              && remote == "origin" && fetchUrls == [repository.url] && destination == repository.url) $
        throwE "The service's copy of the provider repository tracks a different repository or branch. Check its Git remote and branch against services.hostenv-provider.repository before retrying."
      let digest = T.pack (show (hash (TE.encodeUtf8 destination) :: Digest SHA256))
      pure (Upstream branch remote ref digest, destination)
    _ -> throwE "Configure a single push destination for the provider's upstream remote before preparing the change."

currentBranch :: FilePath -> Work Text
currentBranch root = T.strip <$> git root ["symbolic-ref", "--short", "HEAD"]

migrationPaths :: FilePath -> Work (FilePath, FilePath, FilePath)
migrationPaths directory = do
  root <- T.unpack . T.strip <$> git directory ["rev-parse", "--show-toplevel"]
  stateHome <- io (getXdgDirectory XdgState "hostenv-provider-service")
  let checkoutHash = show (hash (TE.encodeUtf8 (T.pack root)) :: Digest SHA256)
  let relative = makeRelative root directory
  when (isAbsolute relative) $
    throwE "flakeRoot points outside the provider checkout. Check the service configuration before preparing a change."
  pure (root, stateHome </> checkoutHash, relative)

requireClean :: FilePath -> FilePath -> Work ()
requireClean root relative = do
  status <- git root ["status", "--porcelain", "-z", "--untracked-files=all"]
  let lock = "?? " <> T.pack (normalise (relative </> ".hostenv-provider-service.lock"))
  unless (all (\entry -> T.null entry || entry == lock) (T.splitOn "\0" status)) $
    throwE "The provider checkout has local changes. Commit or set them aside before preparing the change."

ignoreMissing :: IO () -> IO ()
ignoreMissing action = do
  result <- tryIOError action
  either (\err -> unless (isDoesNotExistError err) (ioError err)) pure result

data KeyAdvice
  = AlreadyConfigured Text
  | Restricted Text
  | DuplicateKey Text
  | ManualSetup Text (Maybe FilePath)
  | Overridden Text
  | KeyProblem Core.Problem

generatePlan :: Core.Provider -> FilePath -> Work (Either Core.Problem D.Plan)
generatePlan provider candidate = do
  logStep "Generating the deployment plan."
  Core.Report outcome progress <- io (Core.proposal provider candidate Core.Configuration)
  case outcome of
    Core.Proposed plan -> pure (Right plan)
    Core.Held problem -> do
      mapM_ logStep progress.diagnostics
      pure (Left problem)
    _ -> throwE "The provider returned no proposed plan. Check the service log and retry the preview."

-- Only an edit needs a full plan. Recheck the effective settings against the
-- new inventory before offering the diff, including any per-server overrides.
prepareKey :: AppConfig -> Core.Provider -> FilePath -> Text -> ExceptT KeyAdvice Work ()
prepareKey cfg provider candidate key = do
  let flake = candidate </> "flake.nix"
      evaluate :: ExceptT Core.Problem IO [ServerKey] -> ExceptT KeyAdvice Work [ServerKey]
      evaluate action = do
        lift (logStep "Checking the deployment key on each server in the configuration.")
        entries <- lift (io (runExceptT action)) >>= either (throwE . KeyProblem) pure
        let duplicates = [entry.node | entry <- entries, UnrestrictedDuplicate _ <- [entry.state]]
            restricted = [entry.node | entry <- entries, RestrictedKey _ <- [entry.state]]
        unless (null duplicates) (throwE (DuplicateKey (names duplicates)))
        unless (null restricted) (throwE (Restricted (names restricted)))
        pure entries
      names = T.intercalate ", "
      missing :: [ServerKey] -> [Text]
      missing entries = [entry.node | entry <- entries, entry.state == Missing]
  before <- evaluate (checkDeploymentKeys (ProviderSettings cfg) candidate key)
  when (null (missing before)) (throwE (AlreadyConfigured (names (map (.node) before))))
  symbolic <- lift (io (pathIsSymbolicLink flake))
  when symbolic (throwE (ManualSetup "flake.nix is a symbolic link." Nothing))
  original <- lift (io (TIO.readFile flake))
  case addDeploymentKey key original of
    Left (reason, file) -> throwE (ManualSetup reason file)
    Right Nothing -> throwE (Overridden (names (missing before)))
    Right (Just source) -> do
      lift $ do
        io (TIO.writeFile flake source)
        gitLogged candidate ["add", "--", "flake.nix"]
      plan <- lift (generatePlan provider candidate) >>= either (throwE . KeyProblem) pure
      after <- evaluate (checkDeploymentKeys ProposedPlan candidate key)
      let expected = Set.fromList (map (.node) before <> map K.toText (KM.keys plan.machines) <> map (.node) after)
          configured = Set.fromList [entry.node | entry <- after, entry.state == Configured]
          omitted = Set.toAscList (Set.difference expected configured)
      unless (null omitted) (throwE (Overridden (names omitted)))

prepareCheckout :: AppConfig -> Change -> IO (Either Text (Either KeyAdvice Preview), Text)
prepareCheckout cfg change = runWork $ do
  directory <- io (canonicalizePath (appWorkDir cfg))
  (root, state, relative) <- migrationPaths directory
  let worktree = state </> changeDirectory change
      candidate = normalise (worktree </> relative)
      snapshotPath = worktree <> ".json"
  requireClean root relative
  (upstream, _) <- readUpstream cfg root
  checkoutHead <- revision root "HEAD"
  base <- case change of
    TackMigration -> pure checkoutHead
    DeploymentKey _ -> do
      logStep "Fetching the provider branch for the preview."
      _ <- remoteGit cfg root ["fetch", "--no-tags", "--", upstream.remote, upstream.ref]
      remoteTip <- revision root "FETCH_HEAD"
      common <- T.strip <$> git root ["merge-base", checkoutHead, remoteTip]
      unless (common == checkoutHead) $
        throwE "The service's copy of the provider repository has commits missing from the remote branch. Compare both histories before preparing a deployment key change."
      pure remoteTip
  io (createDirectoryIfMissing True state >> setFileMode state 0o700)
  io (ignoreMissing (removeFile snapshotPath))
  exists <- io (doesDirectoryExist worktree)
  when exists (gitLogged root ["worktree", "remove", "--force", T.pack worktree])
  logStep "Preparing a separate checkout of the provider."
  gitLogged root ["worktree", "add", "--detach", T.pack worktree, base]
  io (initialiseSubmodules cfg worktree) >>= either (throwE . commandErrorText) pure
  provider <- io (providerContext cfg)
  result <- case change of
    TackMigration -> do
      (warnings,update) <- migrateToTack cfg candidate
      _ <- generatePlan (Core.withSources (prepareSources cfg) update provider) candidate >>= either (throwE . Core.problemText) pure
      pure (Right warnings)
    DeploymentKey key -> do
      worktreeRoot <- io (canonicalizePath worktree)
      directoryInWorktree <- io (canonicalizePath candidate)
      when (isAbsolute (makeRelative worktreeRoot directoryInWorktree)) $
        throwE "flakeRoot points outside the preview checkout after refreshing the provider branch. Check the service configuration and prepare the change again."
      fmap (const []) <$> runExceptT (prepareKey cfg provider candidate key)
  case result of
    Left advice -> pure (Left advice)
    Right warnings -> do
      gitLogged candidate ["add", "-A", "--", "generated"]
      tree <- T.strip <$> git candidate ["write-tree"]
      diff <- git candidate ["diff", "--cached", "--no-ext-diff", "--no-textconv", "--no-color"]
      io (BL.writeFile snapshotPath (A.encode (Snapshot base checkoutHead upstream tree)))
      prepared <- io getCurrentTime
      pure (Right (Preview tree diff (upstream.remote <> " " <> upstream.ref) warnings prepared))

migrateToTack :: AppConfig -> FilePath -> Work ([Text], UpdatePins)
migrateToTack cfg candidate = do
  (result, messages) <- io (Migration.migrate False False candidate)
  mapM_ logStep messages
  imported <- either throwE pure result
  let warnings = imported.migrationWarnings
  mapM_ (logStep . ("Warning. " <>)) warnings
  logStep "Locking the Tack pins."
  update <- io (runExceptT (migrateSources cfg candidate)) >>= either throwE pure
  gitLogged candidate ["rm", "--ignore-unmatch", "--", "flake.lock"]
  gitLogged candidate ["add", "-A", "--", "flake.nix", ".tack"]
  pure (warnings,update)

publishCheckout :: AppConfig -> Change -> Text -> IO (Either Text [Text], Text)
publishCheckout cfg change reviewedTree = runWork $ do
  provider <- io (providerContext cfg)
  io (Core.checkAuthority provider) >>= either throwE pure
  directory <- io (canonicalizePath (appWorkDir cfg))
  (root, state, relative) <- migrationPaths directory
  let worktree = state </> changeDirectory change
      candidate = normalise (worktree </> relative)
      snapshotPath = worktree <> ".json"
  snapshot <- io (BL.readFile snapshotPath) >>= decodeJson @Snapshot "the saved preview"
  (upstream, pushDestination) <- readUpstream cfg root
  checkoutHead <- revision root "HEAD"
  let base = snapshot.base
  unless (reviewedTree == snapshot.reviewedTree && upstream == snapshot.upstream && checkoutHead == snapshot.checkoutHead) $
    throwE "The provider branch, upstream or reviewed change has changed. Prepare a new preview."
  requireClean root relative
  preparedTree <- T.strip <$> git candidate ["write-tree"]
  unless (preparedTree == reviewedTree) $
    throwE "The prepared change has changed. Prepare a new preview."
  previous <- revision candidate "HEAD"
  when (previous == base) $ do
    logStep "Committing the reviewed changes."
    gitLogged candidate ["-c", "user.name=Hostenv", "-c", "user.email=hostenv@localhost", "commit", "-m", commitMessage change]
  headCommit <- revision candidate "HEAD"
  parent <- revision candidate "HEAD^"
  committedTree <- revision candidate "HEAD^{tree}"
  unless (parent == base && committedTree == reviewedTree) $
    throwE "The commit differs from the reviewed changes. Prepare a new preview."
  let atPushDestination args = remoteGit cfg root args `catchE` (throwE . T.replace pushDestination upstream.remote)
  lookupDestination <- atPushDestination ["ls-remote", "--get-url", "--", pushDestination]
  unless (T.strip lookupDestination == pushDestination) $
    throwE "Git rewrites the push destination when reading it. Review the remote URL configuration before preparing the change."
  let readTip = do
        remoteHead <- atPushDestination ["ls-remote", "--refs", "--", pushDestination, upstream.ref]
        revisionAtRef <- either throwE pure (exactRemoteRef upstream.ref remoteHead)
        maybe (throwE "The branch is missing from the push destination. Restore or configure the upstream branch before publishing.") pure revisionAtRef
  verifiedTip <- readTip
  decision <- either throwE pure $
    D.reviewedPublication base headCommit verifiedTip
  (currentUpstream, _) <- readUpstream cfg root
  unless (currentUpstream == upstream) $
    throwE "The provider's push destination changed. Prepare a new preview."
  logStep "Pushing the commit to the configured upstream."
  let pushAndRecord = do
        when (decision == D.Push) $ do
          pushed <- remoteGit cfg root ["push", "--no-follow-tags", "--force-with-lease=" <> upstream.ref <> ":" <> verifiedTip,
                                        "--", upstream.remote, headCommit <> ":" <> upstream.ref]
            `catchE` \err -> do
              logStep err
              throwE ("Git did not confirm the push of " <> headCommit <> " to " <> upstream.ref
                <> ". Check the branch and publication log before retrying. The service checkout has not been updated.")
          unless (T.null pushed) (logStep pushed)
          confirmed <- readTip `catchE` \err -> throwE ("GitLab may have accepted " <> headCommit
            <> ". Check the branch before retrying. " <> err)
          either throwE pure (D.confirmPush headCommit (confirmed == headCommit))
        forM_ (deploymentKey change) $ \_ -> do
          saved <- io $ trySynchronous $ withDb cfg $ \conn ->
            recordProviderPush conn cfg.appRepository upstream.ref base headCommit
          case saved of
            Left err -> throwE ("Git accepted the change. Hostenv could not save a record of the push. Retry publishing the same preview so Hostenv can recognise its own push for commit "
              <> headCommit <> ". " <> serviceFailure err)
            Right () -> pure ()
  -- The worker needs the push record even if the advisory update fails.
  -- An unconfirmed push may also have changed the remote branch.
  publication <- (Right <$> pushAndRecord) `catchE` (pure . Left)
  warnings <- case deploymentKey change of
    Nothing -> pure []
    Just _ -> do
      invalidated <- io $ trySynchronous $ withDb cfg $ \conn ->
        execute_ conn "UPDATE provider_repository_check SET request = request + 1, historical = true, failure = NULL"
      case invalidated of
        Right _ -> pure []
        Left err -> do
          let warning = "The repository comparison may be out of date. Select Check for updates before changing any keys. " <> serviceFailure err
          logStep warning
          pure [warning]
  either throwE pure publication
  -- If the preview includes upstream commits beyond the checkout, the
  -- deployment worker still needs the checkout as its placement baseline.
  if checkoutHead == base
    then do
      logStep "Updating the service checkout to the published commit."
      branch <- currentBranch root
      headBeforeMerge <- revision root "HEAD"
      unless (branch == upstream.branch && headBeforeMerge == checkoutHead) $
        throwE "The change was pushed but the service checkout changed. Check the local branch and any pending deployments before retrying."
      (do
        requireClean root relative
        io (Core.captureBaseline provider) >>= either throwE pure
        gitLogged root ["merge", "--ff-only", headCommit]
        io (initialiseSubmodules cfg root) >>= either (throwE . commandErrorText) pure)
        `catchE` \err -> throwE ("The change was pushed but the service checkout could not be updated. Check the local branch and any pending deployments before retrying. " <> err)
    else logStep "Hostenv will compare the provider branch with its current copy when it next plans a deployment."
  logStep ("Published " <> headCommit <> ".")
  (do
    requireClean worktree relative
    gitLogged root ["worktree", "remove", "--force", T.pack worktree]
    io (removeFile snapshotPath))
    `catchE` \err -> logStep ("Could not remove the preview worktree. The change has been published. " <> err)
  pure warnings
