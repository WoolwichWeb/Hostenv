{-# LANGUAGE OverloadedStrings #-}

module Main where

import Hostenv.Provider.Config (loadConfig)
import Hostenv.Provider.DB (ensureSchema, lockDeployment, withDb)
import Hostenv.Provider.Project (syncFlakeFromDb)
import Hostenv.Provider.Repo (ensureGitConfig, ensureProviderRepo)
import Hostenv.Provider.Server (runServer)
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
    withDb cfg $ \conn -> do
      lockDeployment conn
      ensureProviderRepo cfg
      ensureGitConfig cfg
      syncFlakeFromDb cfg
    runServer cfg

dieWithUsage :: IO a
dieWithUsage = do
  hPutStrLn stderr "Usage: hostenv-provider-service --config PATH"
  exitFailure
