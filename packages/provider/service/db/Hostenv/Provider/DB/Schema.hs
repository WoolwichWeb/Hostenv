{-# LANGUAGE TemplateHaskell #-}
module Hostenv.Provider.DB.Schema (install, lockSchema) where

import Control.Monad (forM, unless, void)
import Control.Monad.Trans.Except (throwE)
import Data.Int (Int64)
import Data.List (sort)
import Data.String (fromString)
import Database.PostgreSQL.Simple (Only(..), Query, execute_)
import Language.Haskell.TH.Syntax (addDependentFile, lift, runIO, location, loc_filename)
import System.Directory (listDirectory)
import System.FilePath ((</>),takeExtension,takeDirectory)
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types

baseline :: [Query]
baseline = map fromString $(do
  parent <- takeDirectory . loc_filename <$> location
  let dir = parent </> "Schema"
  files <- runIO (sort <$> listDirectory dir)
  sql <- forM [dir </> name | name <- files, takeExtension name == ".sql", take 4 name == "002-"] $ \path -> do
    addDependentFile path
    runIO (readFile path)
  lift sql)

lockSchema :: Tx ()
lockSchema = void (one @(Only Int64) @(Only Bool)
  "SELECT TRUE FROM pg_advisory_xact_lock(?)" (Only 0x686f7374656e76))

install :: Tx ()
install = do
  lockSchema
  Only installed <- one "SELECT to_regclass('local.schema_version') IS NOT NULL" ()
  unless installed $ do
    Only empty <- one "SELECT NOT EXISTS (SELECT FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace \
                      \WHERE n.nspname NOT LIKE 'pg_%' AND n.nspname<>'information_schema')" ()
    unless empty (throwE (IncompatibleSchema []))
    onConnection $ \conn -> mapM_ (execute_ conn) baseline
    change "INSERT INTO local.schema_version(version) VALUES (2)" ()
  versions <- map fromOnly <$> rows "SELECT version FROM local.schema_version ORDER BY version" ()
  unless (versions == [2]) (throwE (IncompatibleSchema versions))
  void (one @() @(Only Bool) "SELECT TRUE FROM handoff.require_catalogue()" ())
