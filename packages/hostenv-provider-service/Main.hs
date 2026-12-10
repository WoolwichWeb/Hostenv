{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Main where

import Control.Concurrent (threadDelay)
import Control.Monad (when)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT)
import Data.Text (Text)
import qualified Data.ByteString as BS
import Data.Maybe (isJust)
import Hostenv.Provider.Migration (ReviewedChange, newReviewedChange)
import Hostenv.Provider.Config (AppConfig(..), loadConfig)
import qualified Data.Text.IO as TIO
import Hostenv.Provider.DB (bindWebhookQueue, ensureSchema)
import Hostenv.Provider.Repo (checkGitCredentialsPath, checkProviderCheckout, checkProviderPlan, checkTackCheckout, checkoutIdentity, connectRepository, ensureGitConfig, hasTackCheckout, withCheckoutLock, writeGitCredentials)
import Hostenv.Provider.Server (runServer, runSetupServer)
import Hostenv.Provider.Webhook (runWebhookWorkerWhile)
import System.Environment (getArgs, setEnv)
import System.Directory (doesDirectoryExist)
import System.Exit (exitFailure)
import System.IO (hPutStrLn, stderr)
import System.IO.Error (catchIOError, isDoesNotExistError)

main :: IO ()
main = do
    args <- getArgs
    case args of
      ["--config", path] -> serveProvider path
      ["--worker", "--config", path] -> serveWorker path
      _ -> dieWithUsage

serveProvider :: FilePath -> IO ()
serveProvider configPath = do
    cfg <- loadConfig configPath
    checkGitCredentialsPath cfg
    ensureSchema cfg
    case cfg.appRepository of
      Nothing -> do
        checkProviderCheckout cfg
        prepared <- prepareProvider cfg
        either startupError (runServer cfg) prepared
      Just repository -> do
        exists <- doesDirectoryExist cfg.appDataDir
        let connect = runExceptT $ do
              ExceptT (connectRepository cfg repository)
              ExceptT (prepareProvider cfg)
        prepared <- if exists then connect else pure (Left "The provider needs a checkout.")
        case prepared of
          Right migration -> runServer cfg migration
          Left reason -> do
            TIO.hPutStrLn stderr reason
            runSetupServer cfg repository $ runExceptT $ do
              ExceptT (connectRepository cfg repository)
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
        setEnv "GIT_CONFIG_GLOBAL" cfg.appGitConfigPath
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
                    case cfg.appRepository of
                      Nothing -> pure ()
                      Just repository -> do
                        connected <- connectRepository cfg repository
                        either startupError pure connected
                    checkGitCredentialsPath cfg
                    ensureSchema cfg
                    prepareGit cfg
                    initialiseProvider cfg >>= either startupError pure
                    runWebhookWorkerWhile cfg current
                  else threadDelay 1000000 >> waitForTack
        waitForTack
  where
    readGeneration path = (Just <$> BS.readFile path) `catchIOError` \err ->
      if isDoesNotExistError err then pure Nothing else ioError err

prepareGit :: AppConfig -> IO ()
prepareGit cfg = withCheckoutLock cfg $ do
    ensureGitConfig cfg
    writeGitCredentials cfg

initialiseProvider :: AppConfig -> IO (Either Text ())
initialiseProvider cfg = runExceptT $ do
    ExceptT (checkTackCheckout cfg)
    ExceptT (checkProviderPlan cfg)
    ExceptT (checkQueueOwnership cfg)

checkQueueOwnership :: AppConfig -> IO (Either Text ())
checkQueueOwnership cfg = do
    (installation, checkout) <- checkoutIdentity cfg
    bindWebhookQueue cfg installation checkout

startupError :: Text -> IO a
startupError reason = TIO.hPutStrLn stderr ("hostenv-provider-service: " <> reason) >> exitFailure

dieWithUsage :: IO a
dieWithUsage = do
  hPutStrLn stderr "Usage: hostenv-provider-service [--worker] --config PATH"
  exitFailure
