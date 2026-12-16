{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.RepositoryCheck
  ( CheckMode(..), CheckedBranch(..), checkForUpdates, repositoryStatus, reserveComparison, invalidateComparison
  , RepositoryStatus(..), Result(..), Comparison(..), Inputs(..), Problem(..)
  , Relationship(..), KeyState(..), ServerKey(..), keyConnection, currentKeys
  ) where

import Control.Exception (tryJust, fromException, SomeAsyncException)
import Control.Monad (unless, void, when)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT, throwE, withExceptT)
import qualified Data.Aeson as A
import qualified Data.ByteString.Lazy as BL
import Data.Int (Int64)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Data.Time (UTCTime, getCurrentTime)
import Database.PostgreSQL.Simple (Only(..), execute, query, query_)
import GHC.Generics (Generic)
import System.Directory (canonicalizePath)
import System.Exit (ExitCode(..))
import System.FilePath ((</>), isAbsolute, makeRelative)
import System.IO.Temp (withSystemTempDirectory)
import Text.Read (readMaybe)

import Hostenv.Provider.Command (commandErrorText, initialiseSubmodules, runProviderGit, runCommandSpec)
import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..))
import Hostenv.Provider.DB (withDb)
import Hostenv.Provider.HostKeys (Connection(..), DeploymentIdentity(..), deploymentIdentity)
import Hostenv.Provider.Migration.Checkout (evaluateKeys)
import Hostenv.Provider.Migration.DeploymentKey (deploymentKeyOptions, hasDeploymentKey)
import Hostenv.Provider.Service (CommandError(..), CommandSpec(..), CommandOutput(..))
import Hostenv.Provider.Util (serviceFailure)

data Inputs = Inputs
  { url :: Text, branch :: Text, root :: FilePath, working :: Text, publicKey :: Maybe Text }
  deriving (Eq, Generic, A.ToJSON, A.FromJSON)

data KeyState = Missing | Configured | RestrictedKey [Text] | UnrestrictedDuplicate [Text]
  deriving (Eq, Generic, A.ToJSON, A.FromJSON)

data ServerKey = ServerKey
  { node :: Text, destination :: Text, sshOpts :: [Text], state :: KeyState }
  deriving (Generic, A.ToJSON, A.FromJSON)

data Relationship = Current | NewerRemote Int | NewerLocal Int | Diverged Int Int
  deriving (Generic, A.ToJSON, A.FromJSON)

data Comparison = Comparison
  { inputs :: Inputs, checked :: UTCTime, remote :: Text, summary :: Text
  , relationship :: Relationship, keys :: [ServerKey] }
  deriving (Generic, A.ToJSON, A.FromJSON)

data Problem = MissingBranch | LookupFailed Text | FetchFailed Text Text
  | EvaluationFailed Text Text | LocalFailure Text | InputsChanged
  deriving (Generic, A.ToJSON, A.FromJSON)

data Result = Unchecked | Historical Comparison | Latest Comparison

data RepositoryStatus = RepositoryStatus
  { checkout :: Maybe Text, automatic :: Bool, result :: Result, problem :: Maybe Problem }

keyConnection :: ServerKey -> Connection
keyConnection key = Connection key.node key.destination key.sshOpts

currentKeys :: RepositoryStatus -> [(Connection, KeyState)]
currentKeys status = case status.result of
  Latest comparison -> [(keyConnection key, key.state) | key <- comparison.keys]
  _ -> []

type Git = ExceptT Text IO

git :: AppConfig -> FilePath -> [Text] -> Git Text
git cfg directory args = ExceptT $ fmap (either (Left . commandErrorText) (Right . T.strip . (.outStdout)))
  (runProviderGit cfg directory args)

readInputs :: AppConfig -> Either Text DeploymentIdentity -> IO (Either Text Inputs)
readInputs cfg identity = runExceptT $ do
  let repo = cfg.appRepository
  branch <- git cfg cfg.appDataDir ["symbolic-ref", "HEAD"]
  origin <- git cfg cfg.appDataDir ["remote", "get-url", "origin"]
  unless (branch == "refs/heads/" <> repo.branch && origin == repo.url) $
    throwE "The checkout uses a different repository or branch. Check origin and the current branch against the service settings."
  working <- git cfg cfg.appDataDir ["rev-parse", "--verify", "HEAD^{commit}"]
  key <- case identity of
    Right (ManagedIdentity value) -> pure (Just value)
    Right _ -> pure Nothing
    Left reason -> throwE reason
  pure (Inputs repo.url repo.branch cfg.appFlakeRoot working key)

-- Order previews and branch checks by when they start, including across processes.
reserveComparison :: AppConfig -> IO Int64
reserveComparison cfg = do
  [Only request] <- withDb cfg $ \db -> query_ db
    "INSERT INTO provider_repository_check (request) VALUES (1) ON CONFLICT (singleton) DO UPDATE SET request = provider_repository_check.request + 1 RETURNING request"
  pure request

invalidateComparison :: AppConfig -> Int64 -> IO ()
invalidateComparison cfg request = withDb cfg $ \db -> void $ execute db
  "UPDATE provider_repository_check SET historical = true, failure = NULL WHERE request = ?" (Only request)

repositoryStatus :: AppConfig -> Either Text DeploymentIdentity -> IO RepositoryStatus
repositoryStatus cfg identity = do
  now <- readInputs cfg identity
  withDb cfg $ \db -> do
    let repo = cfg.appRepository
    hooks <- query db "SELECT webhook_id IS NOT NULL FROM webhooks WHERE (provider_host, provider_url) = (?, ?)"
      (repo.identityHost, repo.url)
    rows <- query_ db "SELECT success::text, failure::text, historical FROM provider_repository_check"
    let automatic = hooks == [Only True]
        decode value = A.eitherDecodeStrict' (TE.encodeUtf8 value)
        showStatus :: Maybe Comparison -> Maybe (Inputs,Problem) -> Bool -> RepositoryStatus
        showStatus saved failure old =
          let result = case saved of
                Nothing -> Unchecked
                Just success | not old, Nothing <- failure, Right actual <- now, actual == success.inputs -> Latest success
                             | otherwise -> Historical success
              problem = case now of
                Left why -> Just (LocalFailure why)
                Right actual -> case failure of
                  Just (original,reason) | actual == original -> Just reason
                  Just _ -> Just InputsChanged
                  _ -> Nothing
          in RepositoryStatus (either (const Nothing) (Just . (.working)) now) automatic result problem
    pure $ case rows of
      [(success, failure, old)] -> case (traverse decode success, traverse decode failure) of
        (Right saved, Right problem) -> showStatus saved problem old
        _ -> RepositoryStatus Nothing automatic Unchecked (Just (LocalFailure "Could not read the saved comparison. Check for updates again."))
      _ -> showStatus Nothing Nothing False

data CheckMode = Manual | Worker

-- After a successful fast-forward the worker knows both revisions are
-- identical. Keep that confirmation tied to the request that fetched it.
data CheckedBranch = CheckedBranch Text (IO ())

saveComparison :: AppConfig -> Int64 -> Comparison -> IO ()
saveComparison cfg request comparison = withDb cfg $ \db -> void $ execute db
  "UPDATE provider_repository_check SET success = ?::jsonb, failure = NULL, historical = false WHERE request = ?"
  (TE.decodeUtf8 (BL.toStrict (A.encode comparison)), request)

confirmAdvance :: AppConfig -> Int64 -> Comparison -> IO ()
confirmAdvance cfg request comparison = do
  actual <- deploymentIdentity cfg >>= readInputs cfg
  let original = comparison.inputs
      advanced = original { working = comparison.remote }
  when (actual == Right advanced) $
    saveComparison cfg request comparison { inputs = advanced, relationship = Current }

-- Only the deployment worker may fetch into the managed checkout. Both
-- paths compare the same two histories and evaluate a disposable copy.
checkForUpdates :: AppConfig -> CheckMode -> IO (Either Text CheckedBranch)
checkForUpdates cfg mode = do
  request <- reserveComparison cfg
  start <- deploymentIdentity cfg >>= readInputs cfg
  withSystemTempDirectory "hostenv-repository" $ \tmp -> do
    let (directory, source) = case mode of
          Manual -> (tmp, cfg.appRepository.url)
          Worker -> (cfg.appDataDir, "origin")
    fetched <- runExceptT $ do
      case (mode, start) of
        (Manual, Left reason) -> throwE (LocalFailure reason)
        _ -> pure ()
      void $ withExceptT LocalFailure (git cfg tmp ["init", "--quiet"])
      fetchBranch cfg directory source
    -- A verified fetch is sufficient for the worker. Identity inspection and
    -- the disposable preview supply advice only, even if the key changes.
    confirm <- case start of
      Left _ -> do
        withDb cfg $ \db -> void $ execute db
          "UPDATE provider_repository_check SET historical = true WHERE request = ?" (Only request)
        pure (pure ())
      Right original -> do
        attempt <- tryJust synchronous $ runExceptT $ do
          tip <- either throwE pure fetched
          compareBranch cfg mode original tmp tip
        end <- deploymentIdentity cfg >>= readInputs cfg
        let result | end /= Right original = Left InputsChanged
                   | otherwise = either (Left . LocalFailure . serviceFailure) id attempt
        case result of
          Right success -> do
            saveComparison cfg request success
            pure (confirmAdvance cfg request success)
          Left problem -> do
            withDb cfg $ \db -> void $ execute db
              "UPDATE provider_repository_check SET failure = ?::jsonb, historical = true WHERE request = ?"
              (TE.decodeUtf8 (BL.toStrict (A.encode (original,problem))), request)
            pure (pure ())
    pure $ case fetched of
      Right tip -> Right (CheckedBranch tip confirm)
      Left MissingBranch -> Left ("GitLab has no branch named " <> cfg.appRepository.branch <> ". Check the configured branch.")
      Left (LookupFailed why) -> Left why
      Left (FetchFailed _ why) -> Left why
      Left (LocalFailure why) -> Left why
      Left (EvaluationFailed _ why) -> Left why
      Left InputsChanged -> Left "The working copy changed. Check the branch again."
  where
    synchronous err = case fromException err :: Maybe SomeAsyncException of
      Just _ -> Nothing
      Nothing -> Just err

fetchBranch :: AppConfig -> FilePath -> Text -> ExceptT Problem IO Text
fetchBranch cfg directory source = do
  let repo = cfg.appRepository
      ref = "refs/heads/" <> repo.branch
  lookupResult <- liftIO $ runProviderGit cfg directory ["ls-remote","--exit-code","--refs","--",repo.url,ref]
  tip <- case lookupResult of
    Left err | err.errExit == ExitFailure 2 -> throwE MissingBranch
             | otherwise -> throwE (LookupFailed (commandErrorText err))
    Right out -> case T.words out.outStdout of
      [sha,name] | name == ref -> pure sha
      _ -> throwE (LookupFailed "GitLab did not return the requested branch and commit. Check the branch name.")
  withExceptT (FetchFailed tip) $ do
    void $ git cfg directory ["fetch","--no-tags","--",source,ref]
    actual <- git cfg directory ["rev-parse","--verify","FETCH_HEAD^{commit}"]
    unless (actual == tip) $ throwE "The branch moved during the check. Check for updates again."
  pure tip

compareBranch :: AppConfig -> CheckMode -> Inputs -> FilePath -> Text -> ExceptT Problem IO Comparison
compareBranch cfg mode original tmp tip = do
  let local = git cfg tmp
  (relationship,subject) <- withExceptT (FetchFailed tip) $ do
    let commits = case mode of
          Manual -> [original.working]
          Worker -> [original.working,tip]
    -- Read local objects without supplying any GitLab credentials.
    void $ ExceptT $ fmap (either (Left . commandErrorText) Right) $ runCommandSpec $
      CommandSpec "git" (["fetch","--no-tags","--no-write-fetch-head","--",T.pack cfg.appDataDir] <> commits) tmp
    counts <- local ["rev-list","--left-right","--count",original.working <> "..." <> tip]
    relationship <- case traverse (readMaybe . T.unpack) (T.words counts) of
      Just [0,0] -> pure Current
      Just [0,n] -> pure (NewerRemote n)
      Just [n,0] -> pure (NewerLocal n)
      Just [a,b] -> pure (Diverged a b)
      _ -> throwE "Git could not count the commits on each branch. Check the repository history."
    subject <- local ["log","-1","--format=%s",tip]
    pure (relationship,subject)
  keys <- withExceptT (EvaluationFailed tip) $ case original.publicKey of
    Nothing -> pure []
    Just key -> do
      void $ local ["checkout","--quiet","--detach",tip]
      -- Resolve relative submodule URLs against the same origin as a deployment.
      void $ local ["remote","add","origin",original.url]
      withExceptT commandErrorText (ExceptT (initialiseSubmodules cfg tmp))
      root <- liftIO (canonicalizePath tmp)
      candidate <- liftIO (canonicalizePath (root </> original.root))
      let relative = makeRelative root candidate
      when (isAbsolute relative) $ throwE "Check flakeRoot. It points outside the fetched repository."
      nodes <- ExceptT (evaluateKeys cfg candidate)
      pure [ServerKey conn.node conn.destination conn.sshOpts (keyState key entries) | (conn,entries) <- nodes]
  now <- liftIO getCurrentTime
  pure (Comparison original now tip subject relationship keys)

keyState :: Text -> [Text] -> KeyState
keyState key entries =
  let options = [value | entry <- entries, Just value <- [deploymentKeyOptions key entry]]
  in case (options, any (hasDeploymentKey key) entries) of
    ([], False) -> Missing
    ([], True) -> Configured
    (_, False) -> RestrictedKey options
    (_, True) -> UnrestrictedDuplicate options
