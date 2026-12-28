{-# LANGUAGE OverloadedRecordDot #-}
module Hostenv.Provider.HandoffSnapshot
  ( writeHandoffSnapshot, writeHandoffSnapshotTo, restoreHandoffSnapshot ) where

import Control.Monad.Trans.Except (ExceptT(..), runExceptT)
import Data.Text (Text)
import System.IO (Handle,stdin,stdout)
import Hostenv.Provider.Config (AppConfig(..))
import Hostenv.Provider.DB.Moves (MoveRef(..), seal)
import Hostenv.Provider.DB.Snapshot (writeSnapshot, restoreSnapshot)
import Hostenv.Provider.Storage (databaseResult)

writeHandoffSnapshot :: AppConfig -> Text -> Text -> IO (Either Text ())
writeHandoffSnapshot cfg ref revision = writeHandoffSnapshotTo cfg ref revision stdout

writeHandoffSnapshotTo :: AppConfig -> Text -> Text -> Handle -> IO (Either Text ())
writeHandoffSnapshotTo cfg ref revision output = runExceptT $ do
  ExceptT (databaseResult (seal cfg.appDatabase (MoveRef ref revision)))
  ExceptT (databaseResult (writeSnapshot cfg.appDatabase ref revision output))

restoreHandoffSnapshot :: AppConfig -> Text -> Text -> IO (Either Text ())
restoreHandoffSnapshot cfg ref revision = databaseResult (restoreSnapshot cfg.appDatabase ref revision stdin)
