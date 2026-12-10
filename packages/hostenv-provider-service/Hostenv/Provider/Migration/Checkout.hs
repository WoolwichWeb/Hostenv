{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PackageImports #-}
{-# LANGUAGE TypeApplications #-}

module Hostenv.Provider.Migration.Checkout
  ( Preview(..)
  , prepareCheckout
  , publishCheckout
  ) where

import Control.Monad (unless, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT(..), catchE, runExceptT, throwE)
import Control.Monad.Trans.Writer.Strict (WriterT(..), tell)
import "cryptonite" Crypto.Hash (Digest, SHA256, hash)
import qualified Data.Aeson as A
import qualified Data.ByteString.Lazy as BL
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import GHC.Generics (Generic)
import System.Directory (XdgDirectory(XdgState), canonicalizePath, createDirectoryIfMissing, doesDirectoryExist, doesPathExist, getXdgDirectory, removeFile)
import System.FilePath ((</>), makeRelative, normalise)
import System.IO.Error (isDoesNotExistError, tryIOError)
import System.Posix.Files (setFileMode)

import Hostenv.Provider.Command (commandErrorText, runCommandSpec, runProviderGit)
import Hostenv.Provider.Config (AppConfig(..), appWorkDir)
import Hostenv.Provider.Service (CommandError, CommandOutput(..), CommandSpec(..))

data Preview = Preview
  { tree :: Text
  , diff :: Text
  , target :: Text
  , warnings :: [Text]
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
remoteGit cfg directory args = case cfg.appRepository of
  Just _ -> commandOutput (runProviderGit cfg directory args)
  Nothing -> git directory args

readUpstream :: AppConfig -> FilePath -> Work (Upstream, Text)
readUpstream cfg root = do
  branch <- currentBranch root
  target <- git root ["for-each-ref", "--format=%(upstream:remotename)%00%(upstream:remoteref)", "refs/heads/" <> branch]
  let (remote, separatorAndRef) = T.breakOn "\0" target
      ref = T.strip (T.drop 1 separatorAndRef)
  unless (not (T.null remote) && remote /= "." && "refs/heads/" `T.isPrefixOf` ref) $
    throwE "Set an upstream remote branch on the provider checkout before migrating."
  destinations <- T.lines <$> remoteGit cfg root ["remote", "get-url", "--push", "--all", "--", remote]
  case destinations of
    [destination] -> do
      let digest = T.pack (show (hash (TE.encodeUtf8 destination) :: Digest SHA256))
      pure (Upstream branch remote ref digest, destination)
    _ -> throwE "Configure a single push destination for the provider's upstream remote before migrating."

currentBranch :: FilePath -> Work Text
currentBranch root = T.strip <$> git root ["symbolic-ref", "--short", "HEAD"]

migrationPaths :: FilePath -> Work (FilePath, FilePath, FilePath)
migrationPaths directory = do
  root <- T.unpack . T.strip <$> git directory ["rev-parse", "--show-toplevel"]
  stateHome <- io (getXdgDirectory XdgState "hostenv-provider-service")
  let checkoutHash = show (hash (TE.encodeUtf8 (T.pack root)) :: Digest SHA256)
  pure (root, stateHome </> checkoutHash, makeRelative root directory)

requireClean :: FilePath -> FilePath -> Work ()
requireClean root relative = do
  status <- git root ["status", "--porcelain", "-z", "--untracked-files=all"]
  let lock = "?? " <> T.pack (normalise (relative </> ".hostenv-provider-service.lock"))
  unless (all (\entry -> T.null entry || entry == lock) (T.splitOn "\0" status)) $
    throwE "The provider checkout has local changes. Commit or set them aside before migrating."

ignoreMissing :: IO () -> IO ()
ignoreMissing action = do
  result <- tryIOError action
  either (\err -> unless (isDoesNotExistError err) (ioError err)) pure result

prepareCheckout :: AppConfig -> IO (Either Text Preview, Text)
prepareCheckout cfg = runWork $ do
  directory <- io (canonicalizePath (appWorkDir cfg))
  (root, state, relative) <- migrationPaths directory
  let worktree = state </> "checkout"
      candidate = normalise (worktree </> relative)
      snapshotPath = state </> "preview.json"
  requireClean root relative
  (upstream, _) <- readUpstream cfg root
  base <- revision root "HEAD"
  io (createDirectoryIfMissing True state >> setFileMode state 0o700)
  io (ignoreMissing (removeFile snapshotPath))
  exists <- io (doesDirectoryExist worktree)
  when exists (gitLogged root ["worktree", "remove", "--force", T.pack worktree])
  logStep "Preparing a separate checkout of the provider."
  gitLogged root ["worktree", "add", "--detach", T.pack worktree, base]
  imported <- command candidate "hostenv-provider" ["migrate-tack", "--json"]
  warnings <- decodeJson @[Text] "the Tack migration warnings" (BL.fromStrict (TE.encodeUtf8 imported))
  mapM_ (logStep . ("Warning. " <>)) warnings
  logStep "Locking the Tack pins."
  logged candidate "tack" ["update"]
  gitLogged candidate ["rm", "--ignore-unmatch", "--", "flake.lock"]
  gitLogged candidate ["add", "-A", "--", "flake.nix", ".tack"]
  logStep "Generating the deployment plan from Tack."
  logged candidate "nix" ["run", ".#hostenv-provider", "--", "plan"]
  gitLogged candidate ["add", "-A", "--", "generated"]
  tree <- T.strip <$> git candidate ["write-tree"]
  diff <- git candidate ["diff", "--cached", "--no-ext-diff", "--no-textconv", "--no-color"]
  io (BL.writeFile snapshotPath (A.encode (Snapshot base upstream tree)))
  pure (Preview tree diff (upstream.remote <> " " <> upstream.ref) warnings)

publishCheckout :: AppConfig -> Text -> IO (Either Text (), Text)
publishCheckout cfg reviewedTree = runWork $ do
  directory <- io (canonicalizePath (appWorkDir cfg))
  (root, state, relative) <- migrationPaths directory
  let worktree = state </> "checkout"
      candidate = normalise (worktree </> relative)
      snapshotPath = state </> "preview.json"
  snapshot <- io (BL.readFile snapshotPath) >>= decodeJson @Snapshot "the saved migration preview"
  (upstream, pushDestination) <- readUpstream cfg root
  base <- revision root "HEAD"
  unless (reviewedTree == snapshot.reviewedTree && upstream == snapshot.upstream && base == snapshot.base) $
    throwE "The provider branch, upstream or reviewed migration has changed. Prepare a new migration."
  requireClean root relative
  preparedTree <- T.strip <$> git candidate ["write-tree"]
  unless (preparedTree == reviewedTree) $
    throwE "The prepared migration has changed. Prepare a new migration."
  previous <- revision candidate "HEAD"
  when (previous == base) $ do
    logStep "Committing the reviewed changes."
    gitLogged candidate ["-c", "user.name=Hostenv", "-c", "user.email=hostenv@localhost", "commit", "-m", "Migrate the Hostenv provider to Tack."]
  headCommit <- revision candidate "HEAD"
  parent <- revision candidate "HEAD^"
  committedTree <- revision candidate "HEAD^{tree}"
  unless (parent == base && committedTree == reviewedTree) $
    throwE "The migration commit differs from the reviewed changes. Prepare a new migration."
  let atPushDestination args = remoteGit cfg root args `catchE` (throwE . T.replace pushDestination upstream.remote)
  lookupDestination <- atPushDestination ["ls-remote", "--get-url", "--", pushDestination]
  unless (T.strip lookupDestination == pushDestination) $
    throwE "Git rewrites the push destination when reading it. Review the remote URL configuration before migrating."
  remoteHead <- atPushDestination ["ls-remote", "--refs", "--", pushDestination, upstream.ref]
  verifiedTip <- case T.words remoteHead of
    [commit, ref] | ref == upstream.ref && (commit == base || commit == headCommit) -> pure commit
    [] -> throwE "The branch is missing from the push destination. Restore or configure the upstream branch before publishing."
    _ -> throwE "The upstream branch has moved. Review it and update the checkout before preparing a new migration."
  (currentUpstream, _) <- readUpstream cfg root
  unless (currentUpstream == upstream) $
    throwE "The provider's push destination changed. Prepare a new migration."
  logStep "Pushing the migration commit to the configured upstream."
  pushed <- remoteGit cfg root ["push", "--no-follow-tags", "--force-with-lease=" <> upstream.ref <> ":" <> verifiedTip,
                                "--", upstream.remote, headCommit <> ":" <> upstream.ref]
  unless (T.null pushed) (logStep pushed)
  logStep "Updating the service checkout to the published commit."
  branch <- currentBranch root
  headBeforeMerge <- revision root "HEAD"
  unless (branch == upstream.branch && headBeforeMerge == base) $
    throwE "The migration was pushed but the service checkout changed. Review its branch and fast-forward it to the published commit."
  requireClean root relative
  gitLogged root ["merge", "--ff-only", headCommit]
  logStep ("Published " <> headCommit <> ".")
  (gitLogged root ["worktree", "remove", T.pack worktree] >> io (removeFile snapshotPath))
    `catchE` \err -> logStep ("Could not remove the migration worktree. The provider checkout is already updated. " <> err)
