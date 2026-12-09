{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Main where

import Control.Concurrent (threadDelay)
import Control.Monad (when)
import qualified Data.ByteString as BS
import Data.Maybe (isJust)
import Hostenv.Provider.Config (AppConfig(..), loadConfig)
import qualified Data.Text.IO as TIO
import Hostenv.Provider.DB (bindWebhookQueue, ensureSchema)
import Hostenv.Provider.Migration (newMigration)
import Hostenv.Provider.Project (writeGitCredentials)
import Hostenv.Provider.Repo (checkGitCredentialsPath, checkProviderCheckout, checkProviderPlan, checkTackCheckout, checkoutIdentity, ensureGitConfig, hasTackCheckout, withCheckoutLock)
import Hostenv.Provider.Server (runServer)
import Hostenv.Provider.Webhook (runWebhookWorkerWhile)
import System.Environment (getArgs, setEnv)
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
    checkProviderCheckout cfg
    checkGitCredentialsPath cfg
    ensureSchema cfg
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
      then activate >> runServer cfg Nothing
      else do
        withCheckoutLock cfg (checkQueueOwnership cfg)
        let reason = "This provider uses native flake inputs. Provider-service requires Tack. Sign in as an administrator to review the migration."
        TIO.hPutStrLn stderr reason
        migration <- newMigration reason
        runServer cfg (Just (migration, activate))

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
                usesTack <- hasTackCheckout cfg
                if usesTack
                  then do
                    checkProviderCheckout cfg
                    checkGitCredentialsPath cfg
                    ensureSchema cfg
                    prepareGit cfg
                    initialiseProvider cfg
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

initialiseProvider :: AppConfig -> IO ()
initialiseProvider cfg = do
    result <- checkTackCheckout cfg
    case result of
      Left err -> TIO.hPutStrLn stderr err >> exitFailure
      Right () -> do
        checkProviderPlan cfg
        checkQueueOwnership cfg

checkQueueOwnership :: AppConfig -> IO ()
checkQueueOwnership cfg = do
    (installation, checkout) <- checkoutIdentity cfg
    binding <- bindWebhookQueue cfg installation checkout
    case binding of
      Left reason -> do
        TIO.hPutStrLn stderr ("hostenv-provider-service: " <> reason)
        exitFailure
      Right () -> pure ()

dieWithUsage :: IO a
dieWithUsage = do
  hPutStrLn stderr "Usage: hostenv-provider-service [--worker] --config PATH"
  exitFailure
