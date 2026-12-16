{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.RepositoryCheck
  ( CheckMode(..), CheckedBranch(..), checkForUpdates, repositoryStatus, reserveComparison
  , runKeyEvaluation
  , RepositoryStatus(..), Result(..), Comparison(..), Inputs(..), Problem(..)
  , Relationship(..), KeyState(..), ServerKey(..), keyConnection, currentKeys, correctsKeys
  ) where

import Control.Concurrent (threadDelay)
import Control.Exception (mask, onException)
import Control.Monad (unless, void, when)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT, throwE, withExceptT)
import qualified Data.Aeson as A
import qualified Data.ByteString.Lazy as BL
import Data.Int (Int64)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Data.Text.Encoding.Error (lenientDecode)
import qualified Data.Text.IO as TIO
import Data.Time (UTCTime, getCurrentTime)
import Database.PostgreSQL.Simple (Only(..), execute, query, query_, withTransaction)
import GHC.Generics (Generic)
import System.Directory (canonicalizePath, createDirectory)
import System.Environment (getExecutablePath, setEnv)
import System.Exit (ExitCode(..))
import System.FilePath ((</>), isAbsolute, makeRelative)
import System.IO (stderr)
import System.IO.Temp (withSystemTempDirectory)
import System.IO.Error (isDoesNotExistError, tryIOError)
import System.Posix.Process (ProcessStatus(..), createSession, exitImmediately, forkProcess, getProcessStatus)
import System.Posix.Signals (sigKILL, signalProcess, signalProcessGroup)
import qualified System.Process.Typed as Proc
import System.Timeout (timeout)
import Text.Read (readMaybe)

import Hostenv.Provider.Command (commandErrorText, exactRemoteRef, initialiseSubmodules, runProviderGit, runCommandSpec)
import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..))
import Hostenv.Provider.DB (withDb)
import qualified Hostenv.Provider.Decision as D
import Hostenv.Provider.HostKeys (Connection(..), DeploymentIdentity(..), deploymentIdentity)
import Hostenv.Provider.Migration.Checkout (evaluateKeys)
import Hostenv.Provider.Migration.DeploymentKey (deploymentKeyOptions, hasDeploymentKey)
import qualified Hostenv.Provider.Operation as Core
import Hostenv.Provider.Repo (checkoutIdentity, providerContext, writeGitConfig, writeGitCredentials)
import Hostenv.Provider.Service (CommandError(..), CommandSpec(..), CommandOutput(..))
import Hostenv.Provider.Util (serviceFailure, trySynchronous)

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
  | EvaluationFailed Text Text | CheckTimedOut Text | LocalFailure Text | InputsChanged
  deriving (Generic, A.ToJSON, A.FromJSON)

data Result = Unchecked | Historical Comparison | Latest Comparison

data RepositoryStatus = RepositoryStatus
  { checkout :: Maybe Text, automatic :: Bool, result :: Result, problem :: Maybe Problem
  , lastCheckForInputs :: Maybe UTCTime }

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
-- Retire the old result in the same write, even if we cannot save the outcome.
reserveComparison :: AppConfig -> IO Int64
reserveComparison cfg = do
  [Only request] <- withDb cfg $ \db -> query_ db
    "INSERT INTO provider_repository_check (request, historical) VALUES (1, true) \
    \ON CONFLICT (singleton) DO UPDATE SET request = provider_repository_check.request + 1, historical = true RETURNING request"
  pure request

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
              -- A failed refresh must not bring back advice contradicted
              -- by the last successful check of these same inputs.
              lastCheck = case saved of
                Just success | Right success.inputs == now -> Just success.checked
                _ -> Nothing
          in RepositoryStatus (either (const Nothing) (Just . (.working)) now) automatic result problem lastCheck
    pure $ case rows of
      [(success, failure, old)] -> case (traverse decode success, traverse decode failure) of
        (Right saved, Right problem) -> showStatus saved problem old
        _ -> RepositoryStatus Nothing automatic Unchecked (Just (LocalFailure "Could not read the saved comparison. Check for updates again.")) Nothing
      _ -> showStatus Nothing Nothing False

data CheckMode = Manual | Worker

-- After a successful fast-forward the worker knows both revisions are
-- identical. Keep that confirmation tied to the request that fetched it.
data CheckedBranch = CheckedBranch Text (IO ())

correctsKeys :: [ServerKey] -> Bool
correctsKeys = any ((/= Missing) . (.state))

saveComparison :: AppConfig -> Int64 -> Comparison -> IO ()
saveComparison cfg request comparison = withDb cfg $ \db -> withTransaction db $ do
  saved <- execute db
    "UPDATE provider_repository_check SET success = ?::jsonb, failure = NULL, historical = false WHERE request = ?"
    (TE.decodeUtf8 (BL.toStrict (A.encode comparison)), request)
  when (saved == 1 && correctsKeys comparison.keys) $ do
    let inputs = comparison.inputs
    void $ execute db
      "DELETE FROM provider_key_advice WHERE provider_url = ? AND branch = ? AND public_key = ?"
      (inputs.url, inputs.branch, inputs.publicKey)

saveFailure :: AppConfig -> Int64 -> Inputs -> Problem -> IO ()
saveFailure cfg request inputs problem = withDb cfg $ \db -> void $ execute db
  "UPDATE provider_repository_check SET failure = ?::jsonb WHERE request = ?"
  (TE.decodeUtf8 (BL.toStrict (A.encode (inputs,problem))), request)

-- The deployment can succeed even when its advisory check failed. Only
-- the working revision changes, and a newer request still takes priority.
confirmAdvance :: AppConfig -> Int64 -> Inputs -> Text -> Either Problem Comparison -> IO ()
confirmAdvance cfg request original tip result = do
  actual <- deploymentIdentity cfg >>= readInputs cfg
  let advanced = original { working = tip }
  when (actual == Right advanced) $ case result of
    Left problem -> saveFailure cfg request advanced problem
    Right success -> saveComparison cfg request success { inputs = advanced, relationship = Current }

-- The worker needs a verified fetch. A failure to update the advisory
-- comparison must not change the outcome of that fetch or deployment.
advisory :: Text -> a -> IO a -> IO a
advisory stage fallback action = do
  result <- trySynchronous action
  case result of
    Right value -> pure value
    Left err -> do
      void $ tryIOError $ TIO.hPutStrLn stderr $
        "Could not " <> stage <> " the automatic repository check. " <> serviceFailure err
          <> " Select Check for updates to refresh the comparison."
      pure fallback

checkForUpdates :: AppConfig -> CheckMode -> IO (Either Text CheckedBranch)
checkForUpdates cfg mode = case mode of
  Manual -> withSystemTempDirectory "hostenv-repository" $ \tmp -> do
    pending@(_, start) <- begin
    fetched <- runExceptT $ do
      _ <- either (throwE . LocalFailure) pure start
      initialiseComparison cfg tmp
      fetchBranch cfg tmp cfg.appRepository.url
    _ <- observe pending fetched tmp
    pure (checkedBranch fetched (pure ()))
  Worker -> do
    pending <- advisory "start" Nothing (Just <$> begin)
    fetched <- runExceptT (fetchBranch cfg cfg.appDataDir "origin")
    confirm <- case pending of
      Nothing -> pure (pure ())
      Just request -> advisory "save" (pure ()) $
        withSystemTempDirectory "hostenv-repository" (observe request fetched)
    pure (checkedBranch fetched (advisory "confirm" () confirm))
  where
    begin = (,) <$> reserveComparison cfg <*> (deploymentIdentity cfg >>= readInputs cfg)
    observe (request, start) fetched tmp = case start of
      Left _ -> pure (pure ())
      Right original -> do
        attempt <- trySynchronous $ runExceptT $ do
          branch <- either throwE pure fetched
          case mode of
            Manual -> compareBranch cfg Manual original tmp branch
            Worker -> workerComparison cfg original tmp branch
        end <- deploymentIdentity cfg >>= readInputs cfg
        let result | end /= Right original = Left InputsChanged
                   | otherwise = either (Left . LocalFailure . serviceFailure) id attempt
        either (saveFailure cfg request original) (saveComparison cfg request) result
        pure $ case fetched of
          Right (tip, _) -> confirmAdvance cfg request original tip result
          Left _ -> pure ()

    checkedBranch fetched confirm = case fetched of
      Right (tip, _) -> Right (CheckedBranch tip confirm)
      Left MissingBranch -> Left ("GitLab has no branch named " <> cfg.appRepository.branch <> ". Check the configured branch.")
      Left (LookupFailed why) -> Left why
      Left (FetchFailed _ why) -> Left why
      Left (LocalFailure why) -> Left why
      Left (EvaluationFailed _ why) -> Left why
      Left (CheckTimedOut _) -> Left "The repository check timed out. Check for updates again."
      Left InputsChanged -> Left "The working copy changed. Check the branch again."

-- Cancelling a Haskell thread can still wait for Git or Nix to exit.
-- Give the optional check its own process group so the worker can stop
-- the whole command tree before releasing the disposable directory.
workerComparison :: AppConfig -> Inputs -> FilePath -> (Text, UTCTime) -> ExceptT Problem IO Comparison
workerComparison cfg original tmp branch@(tip, _) = ExceptT $ mask $ \restore -> do
  let directory = tmp </> "checkout"
      result = tmp </> "result.json"
  createDirectory directory
  child <- forkProcess $ do
    _ <- createSession
    -- The parent must also remove nested plan copies and validation roots
    -- if the child is killed before their cleanup handlers can run.
    setEnv "TMPDIR" tmp
    answer <- restore $ runExceptT $ do
      initialiseComparison cfg directory
      compareBranch cfg Worker original directory branch
    BL.writeFile result (A.encode answer)
    exitImmediately ExitSuccess
  let wait = do
        status <- getProcessStatus False False child
        maybe (threadDelay 50000 >> wait) pure status
      stop = do
        -- Cancellation can arrive before the child creates its group.
        signalProcess sigKILL child
        sent <- tryIOError (signalProcessGroup sigKILL child)
        void $ getProcessStatus True False child
        case sent of
          Left err | not (isDoesNotExistError err) -> ioError err
          _ -> pure ()
  status <- timeout (10 * 1000000) wait `onException` stop
  case status of
    Nothing -> stop >> pure (Left (CheckTimedOut tip))
    Just (Exited ExitSuccess) -> do
      decoded <- A.eitherDecodeFileStrict' result
      pure $ either (Left . LocalFailure . T.pack) id decoded
    _ -> pure (Left (EvaluationFailed tip "The automatic check stopped. Check the service log and try again."))

initialiseComparison :: AppConfig -> FilePath -> ExceptT Problem IO ()
initialiseComparison cfg tmp = withExceptT LocalFailure $ do
  format <- git cfg cfg.appDataDir ["rev-parse","--show-object-format"]
  void $ git cfg tmp ["init","--quiet","--object-format=" <> format]

fetchBranch :: AppConfig -> FilePath -> Text -> ExceptT Problem IO (Text, UTCTime)
fetchBranch cfg directory source = do
  let repo = cfg.appRepository
      ref = "refs/heads/" <> repo.branch
  -- A check that started before publication can finish afterwards. Date
  -- the observation at the lookup, before fetching or evaluating the plan.
  observed <- liftIO getCurrentTime
  lookupResult <- liftIO $ runProviderGit cfg directory ["ls-remote","--exit-code","--refs","--",repo.url,ref]
  tip <- case lookupResult of
    Left err | err.errExit == ExitFailure 2 -> throwE MissingBranch
             | otherwise -> throwE (LookupFailed (commandErrorText err))
    Right out -> case exactRemoteRef ref out.outStdout of
      Left reason -> throwE (LookupFailed reason)
      Right Nothing -> throwE MissingBranch
      Right (Just sha) -> pure sha
  withExceptT (FetchFailed tip) $ do
    void $ git cfg directory ["fetch","--no-tags","--",source,ref]
    actual <- git cfg directory ["rev-parse","--verify","FETCH_HEAD^{commit}"]
    unless (actual == tip) $ throwE "The branch moved during the check. Check for updates again."
  pure (tip, observed)

compareBranch :: AppConfig -> CheckMode -> Inputs -> FilePath -> (Text, UTCTime) -> ExceptT Problem IO Comparison
compareBranch cfg mode original tmp (tip, observed) = do
  let local = git cfg tmp
  (relationship,subject) <- withExceptT (FetchFailed tip) $ do
    let commits = case mode of
          Manual -> [original.working]
          Worker -> [original.working,tip]
    -- Git resolves a relative source against the disposable repository.
    checkout <- liftIO (canonicalizePath cfg.appDataDir)
    -- Read local objects without supplying any GitLab credentials.
    void $ ExceptT $ fmap (either (Left . commandErrorText) Right) $ runCommandSpec $
      CommandSpec "git" (["fetch","--no-tags","--no-write-fetch-head","--",T.pack checkout] <> commits) tmp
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
      case mode of
        Manual -> manualKeys cfg candidate key
        Worker -> liftIO (providerContext cfg) >>= \provider -> serverKeys provider candidate key
  pure (Comparison original observed tip subject relationship keys)

serverKeys :: Core.Provider -> FilePath -> Text -> Git [ServerKey]
serverKeys provider candidate key = do
  nodes <- ExceptT (evaluateKeys provider candidate)
  pure [ServerKey conn.node conn.destination conn.sshOpts (keyState key entries) | (conn,entries) <- nodes]

-- Nix and Tack inherit Git settings from the process evaluating the plan.
-- Start a fresh process without the HTTP service's sockets or checkout locks.
-- Keep the credentials outside the source tree and out of the arguments.
manualKeys :: AppConfig -> FilePath -> Text -> Git [ServerKey]
manualKeys cfg candidate key = ExceptT $ withSystemTempDirectory "hostenv-project-git" $ \tmp -> runExceptT $ do
  let private = cfg { appGitCredentialsPath = tmp </> "git-credentials", appGitConfigPath = tmp </> "gitconfig" }
  liftIO (writeGitCredentials private)
  writeGitConfig private
  identity <- liftIO (checkoutIdentity cfg)
  executable <- liftIO getExecutablePath
  let repo = cfg.appRepository
      input = A.encode (identity, cfg.appServiceProfile, repo.url, repo.branch, candidate, key)
      command = Proc.setCloseFds True $ Proc.setStdin (Proc.byteStringInput input) $
        Proc.proc executable ["--evaluate-deployment-keys", private.appGitConfigPath]
  (status, out, err) <- liftIO (Proc.readProcess command)
  unless (status == ExitSuccess) $
    throwE ("Could not evaluate the deployment keys. " <> TE.decodeUtf8With lenientDecode (BL.toStrict err))
  case A.eitherDecode out of
    Left why -> throwE ("Could not read the deployment key check. Check the service log and retry. " <> T.pack why)
    Right answer -> either throwE pure answer

runKeyEvaluation :: FilePath -> IO ()
runKeyEvaluation config = do
  setEnv "GIT_CONFIG_GLOBAL" config
  setEnv "GIT_TERMINAL_PROMPT" "0"
  input <- BL.getContents
  answer <- case A.eitherDecode input of
    Left why -> pure (Left ("Could not read the deployment key request. " <> T.pack why))
    Right (identity, profile, url, branch, candidate, key) -> do
      let provider = Core.hosted identity ((\name -> D.Service name url branch) <$> profile)
      runExceptT (serverKeys provider candidate key)
  BL.putStr (A.encode answer)

keyState :: Text -> [Text] -> KeyState
keyState key entries =
  let options = [value | entry <- entries, Just value <- [deploymentKeyOptions key entry]]
  in case (options, any (hasDeploymentKey key) entries) of
    ([], False) -> Missing
    ([], True) -> Configured
    (_, False) -> RestrictedKey options
    (_, True) -> UnrestrictedDuplicate options
