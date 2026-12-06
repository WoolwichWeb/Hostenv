{-# LANGUAGE OverloadedStrings #-}

module Main where

import Hostenv.Provider.Config (appWorkDir, loadConfig)
import qualified Data.Text.IO as TIO
import Hostenv.Provider.DB (bindWebhookQueue, ensureSchema)
import Hostenv.Provider.Project (syncFlakeFromDb)
import Hostenv.Provider.Repo (checkoutIdentity, ensureGitConfig, ensureProviderRepo, withCheckoutLock)
import Hostenv.Provider.Server (runServer)
import System.Directory (createDirectoryIfMissing)
import System.Environment (getArgs)
import System.Exit (exitFailure)
import System.IO (hPutStrLn, stderr)

main :: IO ()
main = do
    args <- getArgs
    configPath <- case args of
      ["--config", path] -> pure path
      _ -> dieWithUsage
    cfg <- loadConfig configPath
    ensureSchema cfg
    createDirectoryIfMissing True (appWorkDir cfg)
    (installation, checkout) <- checkoutIdentity cfg
    binding <- bindWebhookQueue cfg installation checkout
    case binding of
      Left reason -> do
        TIO.hPutStrLn stderr ("hostenv-provider-service: " <> reason)
        exitFailure
      Right () -> pure ()
    withCheckoutLock cfg $ do
      ensureProviderRepo cfg
      ensureGitConfig cfg
      syncFlakeFromDb cfg
    runServer cfg

dieWithUsage :: IO a
dieWithUsage = do
  hPutStrLn stderr "Usage: hostenv-provider-service --config PATH"
  exitFailure
