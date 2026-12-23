{-# LANGUAGE OverloadedStrings, TemplateHaskell #-}
module Hostenv.Provider.Schema (install) where

import Control.Monad (forM, unless, void)
import Data.List (sort)
import Data.String (fromString)
import Database.PostgreSQL.Simple (Connection, Only(..), Query, execute_, query_)
import Language.Haskell.TH.Syntax (addDependentFile, lift, runIO, location, loc_filename)
import System.Directory (listDirectory)
import System.FilePath ((</>),takeExtension,takeDirectory)

-- Keep the SQL used in direct PostgreSQL tests and the installed binary
-- identical. Startup runs under the same transaction lock as pg_dump.
baseline :: [Query]
baseline = map fromString $(do
  parent <- takeDirectory . loc_filename <$> location
  let dir = parent </> "Database"
  files <- runIO (sort <$> listDirectory dir)
  sql <- forM [dir </> name | name <- files, takeExtension name == ".sql", take 4 name == "001-"] $ \path -> do
    addDependentFile path
    runIO (readFile path)
  lift sql)

install :: Connection -> IO ()
install conn = do
  [Only installed] <- query_ conn "SELECT to_regclass('local.schema_version') IS NOT NULL"
  unless installed $ do
    [Only empty] <- query_ conn "SELECT NOT EXISTS (SELECT FROM pg_tables WHERE schemaname='public')"
    unless empty $ fail "This database predates the hosted operation history. Preserve it and follow the fresh installation procedure in docs/provider-service-quickstart.md."
    mapM_ (execute_ conn) baseline
    void $ execute_ conn "INSERT INTO local.schema_version(version) VALUES (1)"
  versions <- query_ conn "SELECT version FROM local.schema_version ORDER BY version"
  unless (versions == [Only (1 :: Int)]) $
    fail "This provider database uses another schema version. Start the matching Hostenv release before enabling deployments."
