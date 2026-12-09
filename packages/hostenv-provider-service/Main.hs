{-# LANGUAGE OverloadedStrings #-}

module Main where

import Hostenv.Provider.Config (AppConfig, loadConfig)
import qualified Data.Text.IO as TIO
import Hostenv.Provider.DB (bindWebhookQueue, ensureSchema)
import Hostenv.Provider.Migration (newMigration)
import Hostenv.Provider.Project (writeGitCredentials)
import Hostenv.Provider.Repo (checkGitCredentialsPath, checkProviderCheckout, checkProviderPlan, checkTackCheckout, checkoutIdentity, ensureGitConfig, hasTackCheckout, withCheckoutLock)
import Hostenv.Provider.Server (runServer)
import System.Environment (getArgs)
import System.Exit (exitFailure)
import System.IO (hPutStrLn, stderr)

main :: IO ()
main = do
    args <- getArgs
    case args of
      ["--config", path] -> serveProvider path
      _ -> dieWithUsage

serveProvider :: FilePath -> IO ()
serveProvider configPath = do
    cfg <- loadConfig configPath
    checkProviderCheckout cfg
    checkGitCredentialsPath cfg
    ensureSchema cfg
    withCheckoutLock cfg $ do
      ensureGitConfig cfg
      writeGitCredentials cfg
    usesTack <- hasTackCheckout cfg
    let activate = do
          result <- checkTackCheckout cfg
          case result of
            Left err -> TIO.hPutStrLn stderr err >> exitFailure
            Right () -> initialiseProvider cfg
    if usesTack
      then activate >> runServer cfg Nothing
      else do
        withCheckoutLock cfg (checkQueueOwnership cfg)
        let reason = "This provider uses native flake inputs. Provider-service requires Tack. Sign in as an administrator to review the migration."
        TIO.hPutStrLn stderr reason
        migration <- newMigration reason
        runServer cfg (Just (migration, activate))

initialiseProvider :: AppConfig -> IO ()
initialiseProvider cfg =
    withCheckoutLock cfg $ do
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
  hPutStrLn stderr "Usage: hostenv-provider-service --config PATH"
  exitFailure
