{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.RepositoryCheck
  ( CheckMode(..), CheckedBranch(..), checkForUpdates, repositoryStatus, reserveComparison
  , reviewBranch, retryChecks, KeySource(..), checkDeploymentKeys
  , RepositoryStatus(..), Result(..), Comparison(..), Inputs(..), Problem(..)
  , Relationship(..), KeyState(..), ServerKey(..), keyConnection, currentKeys, correctsKeys
  ) where

import Control.Concurrent (threadDelay)
import Control.Exception (bracket, mask, onException)
import Control.Monad (forM, unless, void, when)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT, throwE, withExceptT)
import qualified Data.Aeson as A
import qualified Data.ByteString.Char8 as BS
import qualified Data.ByteString.Lazy as BL
import qualified Data.ByteString.Lazy.Char8 as BLC
import Data.Int (Int64)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Data.Text.IO as TIO
import Data.Time (UTCTime, getCurrentTime)
import Database.PostgreSQL.Simple (Only(..), execute, query, query_, withTransaction)
import GHC.Generics (Generic)
import GHC.Clock (getMonotonicTimeNSec)
import Network.HTTP.Client (newManager)
import Network.HTTP.Client.TLS (tlsManagerSettings)
import System.Directory (canonicalizePath, createDirectory)
import System.Environment (setEnv)
import System.Exit (ExitCode(..))
import System.FilePath ((</>), isAbsolute, makeRelative)
import System.IO (hClose, hReady, hFlush, stderr)
import System.Process (createPipe)
import System.IO.Temp (withSystemTempDirectory)
import System.IO.Error (isDoesNotExistError, tryIOError)
import System.Posix.Process (ProcessStatus(..), createSession, exitImmediately, forkProcess, getProcessStatus)
import System.Posix.Signals (sigKILL, signalProcess, signalProcessGroup)
import Text.Read (readMaybe)

import Hostenv.Provider.Command (commandErrorText, exactRemoteRef, initialiseSubmodules, runProviderGit, runCommandSpec)
import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..))
import Hostenv.Provider.DB (withDb)
import Hostenv.Provider.Gitlab (accessGitlabConnection)
import Hostenv.Provider.HostKeys (Connection(..), DeploymentIdentity(..), deploymentIdentity, planConnections)
import Hostenv.Provider.ProjectUpdates (nix, withCandidate)
import Data.Aeson.Types (parseEither)
import qualified Data.Aeson.Key as K
import qualified Hostenv.Provider.Events as E
import Hostenv.Provider.Migration.DeploymentKey (KeyState(..), keyState)
import Hostenv.Provider.RepositoryAccess (fetchKeys,claimRetry,retryDue)
import Hostenv.Provider.Service (CommandError(..), CommandSpec(..), CommandOutput(..))
import Hostenv.Provider.Util (serviceFailure, trySynchronous)

data Inputs = Inputs
  { url :: Text, branch :: Text, root :: FilePath, working :: Text, publicKey :: Maybe Text }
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

data Problem = ConfigurationFailed Comparison Text | PermissionRequired Comparison Text Text | RetryConfiguration Comparison Text | MissingBranch | LookupFailed Text | FetchFailed Text Text
  | EvaluationFailed Text Text | CheckTimedOut (Maybe Text) | LocalFailure Text | InputsChanged
  deriving (Generic, A.ToJSON, A.FromJSON)

data Result = Unchecked | Historical Comparison | Latest Comparison

data RepositoryStatus = RepositoryStatus
  { checkout :: Maybe Inputs, automatic :: Bool, result :: Result, problem :: Maybe Problem
  , lastCheckForInputs :: Maybe UTCTime, retryAt :: Maybe Text }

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
    \ON CONFLICT (singleton) DO UPDATE SET request = provider_repository_check.request + 1, historical = true, retry_at = NULL RETURNING request"
  pure request

repositoryStatus :: AppConfig -> Either Text DeploymentIdentity -> IO RepositoryStatus
repositoryStatus cfg identity = do
  now <- readInputs cfg identity
  withDb cfg $ \db -> do
    let repo = cfg.appRepository
    hooks <- query db "SELECT webhook_id IS NOT NULL FROM webhooks WHERE (provider_host, provider_url) = (?, ?)"
      (repo.identityHost, repo.url)
    rows <- query_ db "SELECT success::text, failure::text, historical, to_char(retry_at AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI:SS UTC') FROM provider_repository_check"
    let automatic = hooks == [Only True]
        decode value = A.eitherDecodeStrict' (TE.encodeUtf8 value)
        showStatus :: Maybe Comparison -> Maybe (Inputs,Problem) -> Bool -> Maybe Text -> RepositoryStatus
        showStatus saved failure old retry =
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
          in RepositoryStatus (either (const Nothing) Just now) automatic result problem lastCheck retry
    pure $ case rows of
      [(success, failure, old, retry)] -> case (traverse decode success, traverse decode failure) of
        (Right saved, Right problem) -> showStatus saved problem old retry
        _ -> RepositoryStatus Nothing automatic Unchecked (Just (LocalFailure "Could not read the saved comparison. Check the configuration again.")) Nothing Nothing
      _ -> showStatus Nothing Nothing False Nothing

data CheckMode = Manual | Worker

-- After a successful fast-forward the worker knows both revisions are
-- identical. Keep that confirmation tied to the request that fetched it.
data CheckedBranch = CheckedBranch Text (IO ())

correctsKeys :: [ServerKey] -> Bool
correctsKeys = any ((/= Missing) . (.state))

saveComparison :: AppConfig -> Int64 -> Comparison -> IO ()
saveComparison cfg request comparison = withDb cfg $ \db -> withTransaction db $ do
  saved <- execute db
    "UPDATE provider_repository_check SET success = ?::jsonb, failure = NULL, historical = false, retry_at = NULL WHERE request = ?"
    (TE.decodeUtf8 (BL.toStrict (A.encode comparison)), request)
  when (saved == 1 && correctsKeys comparison.keys) $ do
    let inputs = comparison.inputs
    void $ execute db
      "DELETE FROM provider_key_advice WHERE provider_url = ? AND branch = ? AND public_key = ?"
      (inputs.url, inputs.branch, inputs.publicKey)

saveFailure :: AppConfig -> Int64 -> Inputs -> Problem -> IO ()
saveFailure cfg request inputs problem = withDb cfg $ \db -> void $ execute db
  "UPDATE provider_repository_check SET failure = ?::jsonb, retry_at=CASE WHEN ? THEN clock_timestamp()+interval '1 minute' END WHERE request = ?"
  (TE.decodeUtf8 (BL.toStrict (A.encode (inputs,problem))), temporary, request)
  where temporary = case problem of RetryConfiguration {} -> True; _ -> False

-- The deployment can succeed even when its advisory check failed. Only
-- the working revision changes, and a newer request still takes priority.
confirmAdvance :: AppConfig -> Int64 -> Inputs -> Text -> Either Problem Comparison -> IO ()
confirmAdvance cfg request original tip result = do
  actual <- deploymentIdentity cfg >>= readInputs cfg
  let advanced = original { working = tip }
  when (actual == Right advanced) $ case result of
    Left (RetryConfiguration comparison reason) ->
      saveFailure cfg request advanced (RetryConfiguration comparison{inputs=advanced, relationship=Current} reason)
    Left (PermissionRequired comparison target reason) ->
      saveFailure cfg request advanced (PermissionRequired comparison{inputs=advanced, relationship=Current} target reason)
    Left (ConfigurationFailed comparison reason) ->
      saveFailure cfg request advanced (ConfigurationFailed comparison{inputs=advanced, relationship=Current} reason)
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
          <> " Select Check configuration to refresh the comparison."
      pure fallback

checkForUpdates :: AppConfig -> CheckMode -> IO (Either Text CheckedBranch)
checkForUpdates cfg mode = case mode of
  Manual -> withSystemTempDirectory "hostenv-repository" $ \tmp -> do
    pending@(_, start) <- begin
    fetched <- runExceptT $ do
      _ <- either (throwE . LocalFailure) pure start
      initialiseComparison cfg tmp
      fetchBranch cfg tmp cfg.appRepository.url
    _ <- observe pending fetched (\original -> compareBranch cfg Manual original tmp)
    pure (checkedBranch fetched (pure ()))
  Worker -> do
    pending <- advisory "start" Nothing (Just <$> begin)
    fetched <- runExceptT (fetchBranch cfg cfg.appDataDir "origin")
    confirm <- case pending of
      Nothing -> pure (pure ())
      Just request -> advisory "save" (pure ()) $
        observe request fetched (workerComparison cfg)
    pure (checkedBranch fetched (advisory "confirm" () confirm))
  where
    begin = (,) <$> reserveComparison cfg <*> (deploymentIdentity cfg >>= readInputs cfg)
    observe (request, start) fetched inspect = case start of
      Left _ -> pure (pure ())
      Right original -> do
        attempt <- trySynchronous $ runExceptT $ do
          branch <- either throwE pure fetched
          inspect original branch
        end <- deploymentIdentity cfg >>= readInputs cfg
        let result | end /= Right original = Left InputsChanged
                   | otherwise = either (Left . LocalFailure . serviceFailure) id attempt
        either (saveFailure cfg request original) (saveComparison cfg request) result
        pure $ case fetched of
          Right (tip, _) -> confirmAdvance cfg request original tip result
          Left _ -> pure ()

    checkedBranch fetched confirm = case fetched of
      Right (tip, _) -> Right (CheckedBranch tip confirm)
      Left problem -> Left (branchFailure cfg problem)

branchFailure :: AppConfig -> Problem -> Text
branchFailure cfg problem = case problem of
  MissingBranch -> "GitLab has no branch named " <> cfg.appRepository.branch <> ". Check the configured branch."
  LookupFailed why -> "Could not look up " <> cfg.appRepository.branch <> " on GitLab. Check the connection and repository access.\n" <> why
  FetchFailed tip why -> "Could not fetch GitLab commit " <> tip <> ". Check the Git error and try again.\n" <> why
  LocalFailure why -> "Could not prepare the repository check. Check the service configuration.\n" <> why
  EvaluationFailed _ why -> why
  ConfigurationFailed _ why -> why
  PermissionRequired _ _ why -> why
  RetryConfiguration _ why -> why
  CheckTimedOut _ -> "The repository check timed out. Check the configuration again."
  InputsChanged -> "The working copy changed. Check the branch again."

-- A retry has no deployment fetch to reuse. Bound the lookup and fetch
-- as well as the evaluation, and keep the managed Git refs untouched.
retryChecks :: AppConfig -> IO ()
retryChecks cfg = advisory "retry" () $ do
  [Only scheduled] <- withDb cfg $ \db -> query_ db "SELECT EXISTS (SELECT FROM provider_repository_check WHERE retry_at<=now())"
  retry <- claimRetry cfg False
  restored <- case retry of
    Nothing -> pure False
    Just permission -> do
      outcome <- runExceptT $ isolatedCheck cfg Nothing $ \isolated _ ->
        liftIO (retryDue isolated (Just (reviewBranch isolated)) permission)
      case outcome of
        Right ok -> pure ok
        Left problem -> do
          TIO.hPutStrLn stderr (branchFailure cfg problem)
          pure False
  when (restored || scheduled) $ do
    request <- reserveComparison cfg
    start <- deploymentIdentity cfg >>= readInputs cfg
    case start of
      Left _ -> pure ()
      Right original -> do
        result <- runExceptT $ isolatedCheck cfg Nothing $ \isolated directory -> do
          initialiseComparison isolated directory
          branch <- fetchBranch isolated directory isolated.appRepository.url
          compareBranch isolated Manual original directory branch
        end <- deploymentIdentity cfg >>= readInputs cfg
        either (saveFailure cfg request original) (saveComparison cfg request)
          (if end == start then result else Left InputsChanged)

-- Cancelling a Haskell thread can still wait for Git or Nix to exit.
-- Give the optional check its own process group so the worker can stop
-- the whole command tree before releasing the disposable directory.
workerComparison :: AppConfig -> Inputs -> (Text, UTCTime) -> ExceptT Problem IO Comparison
workerComparison cfg original branch@(tip, _) = isolatedCheck cfg (Just tip) $ \isolated directory -> do
  initialiseComparison isolated directory
  compareBranch isolated Worker original directory branch

-- Finish removing the checkout and its snapshots before callers publish
-- the result, including when the child could not run its cleanup handlers.
isolatedCheck :: (A.ToJSON a, A.FromJSON a) => AppConfig -> Maybe Text
  -> (AppConfig -> FilePath -> ExceptT Problem IO a) -> ExceptT Problem IO a
isolatedCheck cfg tip action = ExceptT $ withSystemTempDirectory "hostenv-repository" $ \tmp ->
  withPipe $ \(requests,sendRequest) ->
  withPipe $ \(answers,sendAnswer) -> mask $ \restore -> do
  let directory = tmp </> "checkout"
      result = tmp </> "result.json"
  createDirectory directory
  child <- forkProcess $ do
    _ <- createSession
    -- The parent must also remove nested plan copies and validation roots
    -- if the child is killed before their cleanup handlers can run.
    setEnv "TMPDIR" tmp
    -- A fork inherits the parent's TLS sockets but cannot share their
    -- connection state. Keep the worker's pool for the deployment.
    manager <- newManager tlsManagerSettings
    let renew ident = do
          send sendRequest ident
          receive answers
        isolated = cfg{appHttpManager=Just manager,appRequestRenewal=Just renew}
    answer <- restore $ runExceptT (action isolated directory)
    BL.writeFile result (A.encode answer)
    exitImmediately ExitSuccess
  -- Only the connection ID and outcome cross the pipes. Exclude the
  -- worker's OAuth transaction from the ten seconds allowed for Git,
  -- Nix and the other checks, even if the child goes away mid-request.
  let wait deadline = do
        status <- getProcessStatus False False child
        now <- getMonotonicTimeNSec
        case status of
          Just _ -> pure status
          Nothing | now >= deadline -> pure Nothing
          Nothing -> do
            pending <- hReady requests
            if pending then do
              ident <- receive requests
              result <- withDb cfg $ \db -> accessGitlabConnection cfg db ident
              send sendAnswer (void result)
              end <- getMonotonicTimeNSec
              wait (deadline + (end - now))
            else threadDelay 50000 >> wait deadline
      stop = do
        -- Cancellation can arrive before the child creates its group.
        signalProcess sigKILL child
        sent <- tryIOError (signalProcessGroup sigKILL child)
        void $ getProcessStatus True False child
        case sent of
          Left err | not (isDoesNotExistError err) -> ioError err
          _ -> pure ()
  start <- getMonotonicTimeNSec
  status <- restore (wait (start + 10 * 1000000000)) `onException` stop
  case status of
    Nothing -> stop >> pure (Left (CheckTimedOut tip))
    Just (Exited ExitSuccess) -> do
      decoded <- A.eitherDecodeFileStrict' result
      pure $ either (Left . LocalFailure . T.pack) id decoded
    _ -> pure (Left (maybe LocalFailure EvaluationFailed tip "The automatic check stopped. Check the service log and try again."))
  where
    withPipe = bracket createPipe (\(r,w) -> hClose r >> hClose w)
    send handle value = BLC.hPutStrLn handle (A.encode value) >> hFlush handle
    receive handle = BS.hGetLine handle >>= either (ioError . userError) pure . A.eitherDecodeStrict'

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
    unless (actual == tip) $ throwE "The branch moved during the check. Check the configuration again."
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
  let branch = Comparison original observed tip subject relationship []
  keys <- case original.publicKey of
    Nothing -> pure []
    Just key -> do
      let failed = ConfigurationFailed branch
          sourceIssue (E.AccessRequired target why) = PermissionRequired branch target why
          sourceIssue (E.Failure E.RepositoryAccess why) = RetryConfiguration branch why
          sourceIssue (E.Failure _ why) = failed why
          sourceIssue problem = failed (E.problemText problem)
      candidate <- withExceptT failed $ do
        void $ local ["checkout","--quiet","--detach",tip]
        -- Resolve relative submodule URLs against the same origin as a deployment.
        void $ local ["remote","add","origin",original.url]
        withExceptT commandErrorText (ExceptT (initialiseSubmodules cfg tmp))
        root <- liftIO (canonicalizePath tmp)
        candidate <- liftIO (canonicalizePath (root </> original.root))
        let relative = makeRelative root candidate
        when (isAbsolute relative) $ throwE "Check flakeRoot. It points outside the fetched repository."
        pure candidate
      withExceptT sourceIssue (checkDeploymentKeys cfg ProviderSettings candidate key)
  pure branch{keys=keys}

-- Review the same fetched revision. Repeat the lookup on submission so a
-- branch change requires a new decision. Keep the managed refs untouched.
reviewBranch :: AppConfig -> (FilePath -> Git a) -> Git a
reviewBranch cfg action = ExceptT $ withSystemTempDirectory "hostenv-review" $ \tmp -> runExceptT $ do
  let repo = cfg.appRepository
  (tip,_) <- withExceptT (branchFailure cfg) $ do
    initialiseComparison cfg tmp
    fetchBranch cfg tmp repo.url
  void $ git cfg tmp ["checkout","--quiet","--detach",tip]
  root <- liftIO (canonicalizePath tmp)
  candidate <- liftIO (canonicalizePath (root </> cfg.appFlakeRoot))
  when (isAbsolute (makeRelative root candidate)) $ throwE "Check flakeRoot. It points outside the fetched repository."
  action candidate

-- Only the initial check needs to prepare provider inputs. The generated
-- flake already has its sources and uses the proposed plan's keys unchanged.
data KeySource = ProviderSettings | ProposedPlan
  deriving (Eq)

checkDeploymentKeys :: AppConfig -> KeySource -> FilePath -> Text -> ExceptT E.Problem IO [ServerKey]
checkDeploymentKeys cfg source candidate key = do
  flake <- case source of
    ProviderSettings -> fetchKeys cfg candidate >> pure "."
    ProposedPlan -> pure "./generated"
  withCandidate candidate [] $ \directory -> withExceptT (E.Failure E.Validation) $ do
    let explain why
          | (_,missing) <- T.breakOn "Missing provider declaration for " why, not (T.null missing) =
              T.takeWhile (/= '\n') missing <> "\n" <> why
          | "does not provide attribute" `T.isInfixOf` why && "lib.provider.deploymentKeys" `T.isInfixOf` why =
              "The pinned Hostenv version lacks the deployment key check. Update the hostenv pin in the provider repository, review the plan and push the change.\n" <> why
          | otherwise = "Check the provider configuration at this revision. If an input is missing, declare it in .tack/pins.toml and review its use.\n" <> why
    output <- withExceptT explain $ nix directory ["eval","--json","--no-update-lock-file","--no-write-lock-file",flake <> "#lib.provider.deploymentKeys"]
    let parse value = do
          connections <- planConnections Nothing value
          when (null connections) $ fail "Configure at least one deployment node and check again."
          nodes <- A.withObject "server configuration" (A..: "nodes") value
          forM connections $ \conn -> do
            node <- nodes A..: K.fromText conn.node
            provider <- node A..: "provider"
            entries <- provider A..: "deployPublicKeys"
            pure (ServerKey conn.node conn.destination conn.sshOpts (keyState key entries))
    either (throwE . ("Could not read the servers’ deployment keys. " <>) . T.pack) pure
      (A.eitherDecodeStrict' (TE.encodeUtf8 output) >>= parseEither parse)
