{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Main where

import Control.Concurrent (myThreadId, threadDelay, throwTo)
import Control.Exception (AsyncException(ThreadKilled), SomeAsyncException, catches, throwIO)
import qualified Control.Exception as E
import Control.Monad (forM_, void, when)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT)
import Data.Text (Text)
import qualified Data.Aeson as A
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy.Char8 as BL
import Data.Maybe (isJust)
import qualified Data.Text as T
import qualified Hostenv.Provider.API as API
import qualified Hostenv.Provider.Operation as Core
import Hostenv.Provider.Migration (ReviewedChange, newReviewedChange)
import Hostenv.Provider.Config (AppConfig(..), deploymentSigningKey, handoffSigningKey)
import qualified Hostenv.Provider.Config as Config
import qualified Data.Text.IO as TIO
import Hostenv.Provider.Storage (bindWebhookQueue)
import Hostenv.Provider.Handoff (allowDroppedWebhookHosts, beginHandoff, checkHandoffDestination, checkHandoffOwner, confirmHandoffDestination, drainHandoff, finishHandoffDelivery, importHandoffCheckout, publishHandoff, receiveHandoffDelivery, renewPublishedHandoff, resumeRestoredSource, stageHandoffData, transferHandoff)
import Hostenv.Provider.HandoffCredentials (installHandoffCredentials)
import Hostenv.Provider.HandoffReservation (checkDestinationReservation, destinationWaitingForOwnership, installRenewedTicket, prepareQueue, reserveFromTicket, restorePrivateTicket, takeOverFromTicket)
import Hostenv.Provider.HandoffSnapshot (restoreHandoffSnapshot, writeHandoffSnapshot)
import Hostenv.Provider.Publication (checkHandoffCutover)
import Hostenv.Provider.Repo (checkGitCredentialsPath, checkProviderCheckout, checkProviderPlan, checkTackCheckout, providerContext, checkoutIdentity, connectRepository, ensureGitConfig, hasTackCheckout, withCheckoutLock)
import Hostenv.Provider.Server (runServer, runSetupServer)
import Hostenv.Provider.Util (serviceFailure)
import Hostenv.Provider.Webhook (runWebhookWorkerWhile)
import System.Environment (getArgs, setEnv, unsetEnv)
import System.Directory (doesDirectoryExist, doesFileExist)
import System.Exit (ExitCode, exitFailure)
import System.IO (hPutStrLn, stderr)
import System.IO.Error (catchIOError, isDoesNotExistError)
import System.Posix.Signals (Handler(Catch), installHandler, sigTERM)
import Text.Read (readMaybe)

main :: IO ()
main = (getArgs >>= \args -> if args == ["--local"] then API.local else runService) `catches`
  [ E.Handler (throwIO :: ExitCode -> IO ())
  , E.Handler (throwIO :: SomeAsyncException -> IO ())
  , E.Handler (startupError . serviceFailure)
  ]

loadConfig :: FilePath -> IO AppConfig
loadConfig path = Config.loadConfig path >>= either startupError pure

runService :: IO ()
runService = do
    mapM_ unsetEnv ["GITLAB_TOKEN","GITLAB_ACCESS_TOKEN","NIX_CONFIG","GIT_CONFIG_COUNT","GIT_CONFIG_PARAMETERS"]
    setEnv "NIX_USER_CONF_FILES" "/dev/null"
    -- Override credentials inherited from the system nix.conf as well.
    setEnv "NIX_CONFIG" "access-tokens =\nnetrc-file = /dev/null"
    setEnv "TACK_NIX_CONF_TOKENS" "0"
    setEnv "GIT_CONFIG_NOSYSTEM" "1"
    setEnv "GIT_CONFIG_GLOBAL" "/dev/null"
    args <- getArgs
    case args of
      ["--config", path] -> serveProvider path
      ["--worker", "--config", path] -> serveWorker path
      ["--take-over-handoff", ticket, "--config", path] -> do
        cfg <- loadConfig path
        takeOverFromTicket cfg ticket >>= either startupError pure
      ["--install-handoff-credentials", handoff, revision, "--config", path]
        | validHandoff handoff, validRevision revision -> do
            cfg <- Config.loadHandoffConfig path >>= either startupError pure
            checkDestinationReservation cfg (T.pack handoff) (T.pack revision) >>= either startupError pure
            body <- BL.getContents
            case A.eitherDecode body of
              Right payload -> do
                installHandoffCredentials cfg payload >>= either startupError pure
                prepareQueue cfg >>= either startupError pure
              Left _ -> startupError "Could not read the credentials sent by the old server. Check the deployment log on that server."
      "--begin-handoff" : base : revision : options
        | validRevision base, validRevision revision ->
            startHandoff base revision 3600 False options
      ["--allow-dropped-webhook-hosts", revision, "--config", path]
        | validRevision revision -> do
            cfg <- loadConfig path
            allowDroppedWebhookHosts cfg (T.pack revision) >>= either startupError pure
      ["--reserve-handoff-destination", handoff, revision, "--config", path]
        | validHandoff handoff, validRevision revision -> do
            cfg <- loadConfig path
            credentials <- BL.getContents
            reserveFromTicket cfg (T.pack handoff) (T.pack revision) credentials >>= either startupError pure
      ["--install-renewed-handoff-ticket", handoff, revision, serial, "--config", path]
        | validHandoff handoff, validRevision revision
        , Just generation <- readMaybe serial, generation > 0 -> do
            cfg <- loadConfig path
            ticket <- BL.getContents
            installRenewedTicket cfg (T.pack handoff) (T.pack revision) generation ticket >>= either startupError pure
      ["--restore-private-handoff-ticket", handoff, revision, "--config", path]
        | validHandoff handoff, validRevision revision -> do
            cfg <- loadConfig path
            ticket <- BL.getContents
            restorePrivateTicket cfg (T.pack handoff) (T.pack revision) ticket >>= either startupError pure
      ["--check-handoff-owner", handoff, revision, "--config", path]
        | validHandoff handoff, validRevision revision -> do
            cfg <- loadConfig path
            token <- privateSecret
            checkHandoffOwner cfg (T.pack handoff) (T.pack revision) token >>= either startupError (mapM_ TIO.putStrLn)
      ["--confirm-handoff-destination", handoff, revision, "--config", path]
        | validHandoff handoff, validRevision revision -> do
            cfg <- loadConfig path
            receipt <- BL.getContents
            case A.eitherDecode receipt of
              Right value -> confirmHandoffDestination cfg (T.pack handoff) (T.pack revision) value >>= either startupError pure
              Left _ -> startupError "Send the ownership receipt from the old server on standard input."
      [operation, "--config", path]
        | Just receive <- lookup operation [("--receive-handoff-delivery", receiveHandoffDelivery), ("--finish-handoff-delivery", finishHandoffDelivery)] -> do
            cfg <- loadConfig path
            body <- BL.getContents
            case A.eitherDecode body of
              Right payload -> receive cfg payload >>= either startupError (const (putStrLn "stored"))
              Left _ -> startupError "Could not read the GitLab notification forwarded by the old server. Check its deployment log."
      [operation, handoff, revision, destination, "--config", path]
        | operation == "--stage-handoff-data"
        , validHandoff handoff, validRevision revision -> do
            cfg <- loadConfig path
            token <- privateSecret
            stageHandoffData cfg (T.pack handoff) (T.pack revision) (T.pack destination) token >>= either startupError pure
      [operation, handoff, revision, destination, "--config", path]
        | operation `elem` ["--drain-handoff", "--close-and-drain-handoff"]
        , validHandoff handoff, validRevision revision -> do
            cfg <- loadConfig path
            token <- privateSecret
            drainHandoff cfg (T.pack handoff) (T.pack revision) (T.pack destination) token
              (if operation == "--close-and-drain-handoff"
                then Just (\file -> checkHandoffCutover cfg (T.pack revision) file True)
                else Nothing) >>= either startupError pure
      [operation, handoff, revision, destination, "--config", path]
        | operation `elem` ["--publish-handoff", "--prepare-transfer", "--transfer-handoff", "--recover-handoff-receipt"]
        , validHandoff handoff, validRevision revision -> do
            cfg <- loadConfig path
            token <- privateSecret
            let publish = publishHandoff cfg (T.pack handoff) (T.pack revision) (T.pack destination) token
            case operation of
              "--publish-handoff" -> publish Nothing >>= either startupError (const (pure ()))
              "--prepare-transfer" -> do
                generation <- TIO.getLine
                publish (Just (T.unpack generation)) >>= either startupError (BL.putStrLn . A.encode)
              _ -> transferHandoff cfg (T.pack handoff) (T.pack revision) (T.pack destination) token (operation == "--recover-handoff-receipt") >>= either startupError (BL.putStrLn . A.encode)
      [operation, handoff, revision, "--config", path]
        | Just action <- lookup operation handoffCommands
        , validHandoff handoff, validRevision revision -> do
            cfg <- loadConfig path
            action cfg (T.pack handoff) (T.pack revision) >>= either startupError pure
      _ -> dieWithUsage
  where
    startHandoff base revision deadline allowDropped ["--config", path] = do
      cfg <- loadConfig path
      beginHandoff cfg (T.pack base) (T.pack revision) deadline allowDropped >>= either startupError (BL.putStrLn . A.encode)
    startHandoff base revision _ allowDropped ("--deadline-seconds" : seconds : options)
      | Just deadline <- readMaybe seconds, deadline > 0, deadline <= 3600 =
          startHandoff base revision deadline allowDropped options
    startHandoff base revision deadline False ("--allow-dropped-webhook-hosts" : options) =
      startHandoff base revision deadline True options
    startHandoff _ _ _ _ _ = dieWithUsage
    hex = all (`elem` ("0123456789abcdef" :: String))
    validSecret value = T.length value == 64 && hex (T.unpack value)
    privateSecret = do
      secret <- TIO.getLine
      if validSecret secret
        then pure secret
        else startupError "Send the 64-character handoff credential on standard input."
    validHandoff value = length value == 48 && hex value
    validRevision value = length value `elem` [40, 64] && hex value
    handoffCommands =
      [ ("--write-handoff-snapshot", writeHandoffSnapshot)
      , ("--restore-handoff-snapshot", restoreHandoffSnapshot)
      , ("--check-handoff-destination", checkHandoffDestination)
      , ("--renew-published-handoff", renewPublishedHandoff)
      , ("--resume-restored-handoff-source", resumeRestoredSource)
      , ("--import-handoff-checkout", importHandoffCheckout)
      ]

serveProvider :: FilePath -> IO ()
serveProvider configPath = do
    cfg <- loadConfig configPath
    checkGitCredentialsPath cfg
    prepareQueue cfg >>= either startupError pure
    exists <- doesDirectoryExist cfg.appDataDir
    if exists
      then do
        connectRepository cfg cfg.appRepository >>= either startupError pure
        prepareProvider cfg >>= either startupError (runServer cfg)
      else runSetupServer cfg cfg.appRepository $ runExceptT $ do
        ExceptT (connectRepository cfg cfg.appRepository)
        liftIO (prepareGit cfg)
        ExceptT (prepareProvider cfg)

prepareProvider :: AppConfig -> IO (Either Text (Maybe (ReviewedChange, IO ())))
prepareProvider cfg = do
    usesTack <- hasTackCheckout cfg
    let externalWorker = isJust cfg.appWorkerGenerationFile
    -- A restarted HTTP service must be able to open its socket while a
    -- separate worker still holds the checkout lock for deploy-rs.
    if externalWorker && usesTack
      then do
        setEnv "GIT_CONFIG_GLOBAL" "/dev/null"
        setEnv "GIT_TERMINAL_PROMPT" "0"
      else prepareGit cfg
    let activate = if externalWorker then initialiseProvider cfg else withCheckoutLock cfg (initialiseProvider cfg)
    if usesTack
      then fmap (fmap (const Nothing)) activate
      else runExceptT $ do
        ExceptT (withCheckoutLock cfg (checkQueueOwnership cfg))
        let reason = "This provider uses native flake inputs. Provider-service requires Tack. Sign in as an administrator to review the migration."
        migration <- liftIO (newReviewedChange reason)
        pure (Just (migration, activate >>= either startupError pure))

serveWorker :: FilePath -> IO ()
serveWorker configPath = do
    -- Treat shutdown as cancellation even when runghc supplies its own
    -- signal handler. The deployment retry loop must let it propagate.
    worker <- myThreadId
    void (installHandler sigTERM (Catch (throwTo worker ThreadKilled)) Nothing)
    cfg <- loadConfig configPath
    case cfg.appWorkerGenerationFile of
      Nothing -> dieWithUsage
      Just path -> do
        generation <- readGeneration path
        let current = (== generation) <$> readGeneration path
            waitForTack = do
              unchanged <- current
              when unchanged $ do
                exists <- doesDirectoryExist cfg.appDataDir
                usesTack <- if exists then hasTackCheckout cfg else pure False
                if usesTack
                  then do
                    checkProviderCheckout cfg
                    connectRepository cfg cfg.appRepository >>= either startupError pure
                    checkGitCredentialsPath cfg
                    prepareQueue cfg >>= either startupError pure
                    prepareGit cfg
                    initialiseProvider cfg >>= either startupError pure
                    keyTransferred <- doesFileExist (handoffSigningKey cfg)
                    when keyTransferred (deploymentSigningKey cfg >>= setEnv "HOSTENV_SIGNING_KEY_FILE")
                    forM_ cfg.appHandoffTicketFile $ \ticket ->
                      awaitTakeover cfg ticket current
                    runWebhookWorkerWhile cfg current
                  else threadDelay 1000000 >> waitForTack
        waitForTack
  where
    awaitTakeover cfg ticket current = do
      running <- current
      waiting <- destinationWaitingForOwnership cfg
      when (running && waiting) $ do
        present <- doesFileExist ticket
        result <- if present then takeOverFromTicket cfg ticket else pure (Left "Waiting for the old server to send the ticket for the move.")
        case result of
          Right () -> pure ()
          Left reason -> do
            TIO.hPutStrLn stderr ("Deployments on this server are paused while Hostenv moves the provider service. " <> reason)
            threadDelay 15000000
            awaitTakeover cfg ticket current
    readGeneration path = (Just <$> BS.readFile path) `catchIOError` \err ->
      if isDoesNotExistError err then pure Nothing else ioError err

prepareGit :: AppConfig -> IO ()
prepareGit cfg = withCheckoutLock cfg $ do
    ensureGitConfig cfg

initialiseProvider :: AppConfig -> IO (Either Text ())
initialiseProvider cfg = runExceptT $ do
    ExceptT (checkTackCheckout cfg)
    ExceptT (checkProviderPlan cfg)
    ExceptT (checkQueueOwnership cfg)

checkQueueOwnership :: AppConfig -> IO (Either Text ())
checkQueueOwnership cfg = runExceptT $ do
    (installation, checkout) <- liftIO (checkoutIdentity cfg)
    ExceptT (bindWebhookQueue cfg installation checkout)
    provider <- liftIO (providerContext cfg)
    ExceptT (Core.bindProvider provider)

startupError :: Text -> IO a
startupError reason = TIO.hPutStrLn stderr ("hostenv-provider-service: " <> reason) >> exitFailure

dieWithUsage :: IO a
dieWithUsage = do
  hPutStrLn stderr "Usage: hostenv-provider-service [--worker] --config PATH"
  hPutStrLn stderr "       hostenv-provider-service {--reserve-handoff-destination|--write-handoff-snapshot|--restore-handoff-snapshot|--confirm-handoff-destination} ID REVISION --config PATH"
  hPutStrLn stderr "       hostenv-provider-service --begin-handoff BASE REVISION [--deadline-seconds SECONDS] [--allow-dropped-webhook-hosts] --config PATH"
  hPutStrLn stderr "       hostenv-provider-service --allow-dropped-webhook-hosts REVISION --config PATH"
  hPutStrLn stderr "       hostenv-provider-service --renew-published-handoff ID REVISION --config PATH"
  hPutStrLn stderr "       hostenv-provider-service --resume-restored-handoff-source ID RESTORED_REVISION --config PATH"
  hPutStrLn stderr "       hostenv-provider-service {--publish-handoff|--transfer-handoff} ID REVISION DESTINATION --config PATH"
  hPutStrLn stderr "       hostenv-provider-service {--drain-handoff|--close-and-drain-handoff} ID REVISION DESTINATION --config PATH"
  exitFailure
