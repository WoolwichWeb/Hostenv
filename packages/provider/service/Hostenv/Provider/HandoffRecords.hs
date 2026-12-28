{-# LANGUAGE OverloadedRecordDot, OverloadedStrings, ImportQualifiedPost #-}
module Hostenv.Provider.HandoffRecords
  ( capture, manifestFor, readMove, checkoutRoot, queuedRevisions ) where

import Control.Monad (forM, forM_, unless)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except
import Data.ByteString (ByteString)
import Data.List (foldl', nub)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes)
import Data.Text (Text)
import Data.Text qualified as T
import Hostenv.Provider.DB.Handoff qualified as H
import Hostenv.Provider.DB.Moves (MoveRef(..))
import Hostenv.Provider.Storage (databaseResult)
import Hostenv.Provider.Config (AppConfig(..), appWorkDir)
import Hostenv.Provider.Generation qualified as G
import Hostenv.Provider.GenerationTransfer qualified as Transfer
import Hostenv.Provider.Operation qualified as Core
import Hostenv.Provider.Events qualified as E
import Hostenv.Provider.ProjectUpdates (Planning)
import Hostenv.Provider.Repo (providerContext, webhookErrorText, withProviderWorktree)
import Hostenv.Provider.Service (WebhookError(..))
import System.FilePath ((</>))

checkoutRoot :: AppConfig -> FilePath
checkoutRoot cfg = appWorkDir cfg </> G.localRoot

-- The database archive preserves the events themselves. Keep an independent
-- fingerprint with the review to detect incomplete or changed history.
evidence :: AppConfig -> Planning (ByteString,E.History,[(E.Target,Text)],[FilePath])
evidence cfg = do
  (hash,history,requested) <- ExceptT (databaseResult (H.history cfg.appDatabase))
  migrations <- either throwE pure (E.migrationEvidence history)
  let state = foldl' E.advance E.emptyHistory history
      generations = [path | Just (path,_,_) <- [state.planned]] <> requested <>
        concat [r.generation : catMaybes [r.confirmed] | r <- Map.elems state.latest]
  pure (hash,state,migrations,nub generations)

capture :: AppConfig -> Text -> Maybe String -> Planning (Transfer.Manifest,ByteString)
capture cfg reviewed saved = do
  (hash,history,migrations,required) <- evidence cfg
  initial <- lift (providerContext cfg)
  let provider = Core.observe history E.quiet initial
  m <- withExceptT webhookErrorText $ withProviderWorktree cfg reviewed $ \candidate ->
    withExceptT WebhookPlanError (ExceptT (Core.captureMove provider (appWorkDir candidate) saved required))
  Core.checkMoveMigrations (Transfer.proposal m) migrations
  pure (m,hash)

manifestFor :: AppConfig -> Text -> Text -> Planning Transfer.Manifest
manifestFor cfg handoff reviewed = fst <$> savedMove cfg handoff reviewed

savedMove :: AppConfig -> Text -> Text -> Planning (Transfer.Manifest,ByteString)
savedMove cfg handoff reviewed =
  ExceptT (databaseResult (H.saved cfg.appDatabase (MoveRef handoff reviewed)))

readMove :: AppConfig -> Text -> Text -> Planning Transfer.Manifest
readMove cfg handoff reviewed = do
  (m,expected) <- savedMove cfg handoff reviewed
  (hash,_,migrations,required) <- evidence cfg
  unless (hash == expected) $
    throwE "The deployment history or migration evidence in the database differs from the reviewed copy. Restore the complete database before retrying."
  forM_ required $ \store -> unless (store `elem` Transfer.paths m) $
    throwE ("A pending deployment needs " <> T.pack store <> ". Compare the queued deployments with the reviewed generations.")
  Core.checkMoveMigrations (Transfer.proposal m) migrations
  pure m

queuedRevisions :: AppConfig -> Transfer.Manifest -> Planning [Text]
queuedRevisions cfg m = do
  revisions <- ExceptT (databaseResult (H.queued cfg.appDatabase))
  saved <- Transfer.revisions m
  forM (nub (saved <> revisions)) $ \rev -> do
    unless (T.length rev `elem` [40,64] && T.all (`elem` ("0123456789abcdef" :: String)) rev) $
      throwE ("Check the provider commit recorded for a waiting deployment. Found " <> rev <> ".")
    pure rev
