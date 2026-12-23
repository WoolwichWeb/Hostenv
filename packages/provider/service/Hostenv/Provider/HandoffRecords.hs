{-# LANGUAGE OverloadedRecordDot, OverloadedStrings, ImportQualifiedPost #-}
module Hostenv.Provider.HandoffRecords
  ( capture, record, sealQueue, manifestFor, readMove, checkoutRoot, queuedRevisions ) where

import Control.Monad (forM, forM_, unless)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except
import Data.Aeson qualified as A
import Data.ByteString.Lazy qualified as BL
import Data.List (foldl', nub)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Database.PostgreSQL.Simple
import Hostenv.Provider.Client (digest)
import qualified Hostenv.Provider.Decision as D
import Hostenv.Provider.Config (AppConfig(..), appWorkDir)
import Hostenv.Provider.DB (withDb)
import Hostenv.Provider.Generation qualified as G
import Hostenv.Provider.GenerationTransfer qualified as Transfer
import Hostenv.Provider.Operation qualified as Core
import Hostenv.Provider.Events qualified as E
import Hostenv.Provider.ProjectUpdates (Planning)
import Hostenv.Provider.Protocol.V1 qualified as V
import Hostenv.Provider.Repo (providerContext, webhookErrorText, withProviderWorktree)
import Hostenv.Provider.Service (WebhookError(..))
import System.FilePath ((</>),takeFileName)

checkoutRoot :: AppConfig -> FilePath
checkoutRoot cfg = appWorkDir cfg </> G.localRoot

-- The database archive preserves the events themselves. Keep an independent
-- fingerprint with the review to detect incomplete or changed history.
evidence :: AppConfig -> Planning (Text,E.History,[(E.Target,Text)],[FilePath],[Text])
evidence cfg = do
  (events,requested,waiting) <- lift $ withDb cfg $ \conn -> do
    events <- query_ conn "SELECT event::text FROM provider_progress ORDER BY sequence"
    requested <- query_ conn "SELECT requested_generation FROM provider_publication WHERE requested_generation IS NOT NULL"
    waiting <- query_ conn "SELECT task::text FROM provider_request WHERE success IS NULL ORDER BY id"
    pure (events,requested,waiting)
  let decode table (Only raw) = either (throwE . (("Check " <> table <> " before moving the provider. ") <>) . T.pack) pure
        (A.eitherDecodeStrict' (TE.encodeUtf8 raw))
  history <- traverse (decode "provider_progress") events
  tasks <- traverse (decode "provider_request") waiting
  migrations <- either throwE pure (E.migrationEvidence history)
  let state = foldl' E.advance E.emptyHistory history
      generations = [path | Just (path,_,_) <- [state.planned]] <> [path | Only path <- requested] <>
        concat [r.generation : catMaybes [r.confirmed] | r <- Map.elems state.latest]
      names = [name | V.Deploy (Just name) _ <- tasks]
  pure (digest (BL.toStrict (A.encode history)),state,migrations,nub generations,names)

checkWaiting :: Transfer.Manifest -> [Text] -> Planning ()
checkWaiting m names = mapM_ check names
  where
    check name = unless (T.unpack name `elem` map takeFileName (Transfer.paths m)) $
      throwE ("A waiting request needs generation " <> name <> ". Restore its store path and preparation before retrying the move.")

capture :: AppConfig -> Text -> Maybe String -> Planning (Transfer.Manifest,Text)
capture cfg reviewed saved = do
  (hash,history,migrations,required,names) <- evidence cfg
  initial <- lift (providerContext cfg)
  let provider = Core.observe history E.quiet initial
  m <- withExceptT webhookErrorText $ withProviderWorktree cfg reviewed $ \candidate ->
    withExceptT WebhookPlanError (ExceptT (Core.captureMove provider (appWorkDir candidate) saved required))
  checkWaiting m names
  Core.checkMoveMigrations (Transfer.proposal m) migrations
  pure (m,hash)

record :: Connection -> Text -> Text -> Text -> Text -> Maybe Text -> (Transfer.Manifest,Text) -> IO ()
record conn handoff reviewed source destination request (m,hash) = do
  _ <- execute conn "INSERT INTO provider_move (handoff_id,reviewed_commit,source_node,destination_node,request_id,generations,evidence) VALUES (?,?,?,?,?,?::jsonb,?)"
    (handoff,reviewed,source,destination,request,TE.decodeUtf8 (BL.toStrict (A.encode m)),hash)
  pure ()

-- Take this inventory after pausing intake and before exporting the snapshot.
-- The delivery buffer and local ownership rows stay on the source. A received
-- delivery cannot change these fields until the destination owns the queue.
queueHash :: Connection -> Planning Text
queueHash conn = do
  rows <- lift $ query_ conn
    "SELECT jsonb_build_array(\
    \(SELECT jsonb_agg(jsonb_build_array(id,user_id,revision,task,success,result,prepared_generation,pending_ssh,covered) ORDER BY id) FROM provider_request),\
    \(SELECT jsonb_agg(jsonb_build_array(request,sequence,message) ORDER BY sequence) FROM provider_request_output),\
    \(SELECT jsonb_agg(jsonb_build_array(id,revision,event_id,delivery_generation,request_id,failure) ORDER BY id) FROM provider_attempt),\
    \(SELECT jsonb_agg(jsonb_build_array(id,project_id,generation,waiting_for_host_key,pending_ssh) ORDER BY id) FROM webhook_events),\
    \(SELECT jsonb_agg(jsonb_build_array(provider_url,provider_branch,delivery_generation,attempted_commit,pending_ssh)) FROM provider_branch_deployment),\
    \(SELECT jsonb_agg(jsonb_build_array(event_id,generation,base_commit,proposed_commit,deploy_commit,targets,requested_generation)) FROM provider_publication))::text"
  case rows of
    [Only payload] -> pure (digest (TE.encodeUtf8 payload))
    _ -> throwE "Could not inventory the provider requests and approvals. Check the provider database before copying it."

sealQueue :: AppConfig -> Text -> Text -> Planning ()
sealQueue cfg handoff revision = ExceptT $ withDb cfg $ \conn -> withTransaction conn $ runExceptT $ do
  records <- lift $ query_ conn "SELECT generation=0, targets::text FROM provider_publication"
  mapM_ (\(registration,raw) -> either throwE (const (pure ())) (D.decodeRequest registration (BL.fromStrict (TE.encodeUtf8 raw)))) records
  hash <- queueHash conn
  changed <- lift $ execute conn
    "UPDATE provider_move m SET queue_hash=? FROM provider_handoff_source s WHERE m.handoff_id=s.handoff_id AND m.handoff_id=? AND m.reviewed_commit=? AND s.phase='preparing'"
    (hash,handoff,revision)
  unless (changed == 1) (throwE "Check the handoff ID and the reviewed commit before copying the paused queue.")

verifyQueue :: AppConfig -> Text -> Planning ()
verifyQueue cfg handoff = ExceptT $ withDb cfg $ \conn -> runExceptT $ do
  saved <- lift $ query conn "SELECT queue_hash FROM provider_move JOIN provider_handoff_destination USING (handoff_id) WHERE handoff_id=? AND restored AND NOT owned" (Only handoff)
  case saved of
    [] -> pure ()
    [Only (Just expected)] -> do
      actual <- queueHash conn
      unless (actual == expected) $
        throwE "A copied request, result, delivery or SSH approval differs from the paused queue. Restore the complete snapshot on the destination before taking over."
    _ -> throwE "The move has no inventory of requests and SSH approvals. Copy the database again before transferring ownership."

manifestFor :: AppConfig -> Text -> Text -> Planning Transfer.Manifest
manifestFor cfg handoff reviewed = fst <$> savedMove cfg handoff reviewed

savedMove :: AppConfig -> Text -> Text -> Planning (Transfer.Manifest,Text)
savedMove cfg handoff reviewed = do
  rows <- lift $ withDb cfg $ \conn -> query conn
    "SELECT generations::text,evidence FROM provider_move WHERE handoff_id=? AND reviewed_commit=?" (handoff,reviewed)
  case rows of
    [(raw,hash)] -> either (throwE . ("Check the generation records for the move. " <>) . T.pack)
        (\m -> pure (m,hash)) (A.eitherDecodeStrict' (TE.encodeUtf8 raw))
    _ -> throwE ("Restore the reviewed provider_move record for handoff " <> handoff <> " before retrying.")

readMove :: AppConfig -> Text -> Text -> Planning Transfer.Manifest
readMove cfg handoff reviewed = do
  (m,expected) <- savedMove cfg handoff reviewed
  (hash,_,migrations,required,names) <- evidence cfg
  unless (hash == expected) $
    throwE "The deployment history or migration evidence in provider_progress differs from the reviewed copy. Restore the complete database before retrying."
  checkWaiting m names
  forM_ required $ \store -> unless (store `elem` Transfer.paths m) $
    throwE ("A pending deployment needs " <> T.pack store <> ". Compare provider_publication and provider_progress with the reviewed generations.")
  verifyQueue cfg handoff
  Core.checkMoveMigrations (Transfer.proposal m) migrations
  pure m

queuedRevisions :: AppConfig -> Transfer.Manifest -> Planning [Text]
queuedRevisions cfg m = do
  revisions <- lift $ withDb cfg $ \conn -> query_ conn
    "SELECT base_commit FROM provider_publication UNION SELECT proposed_commit FROM provider_publication \
    \UNION SELECT deploy_commit FROM provider_publication WHERE deploy_commit IS NOT NULL \
    \UNION SELECT revision FROM provider_request WHERE success IS NULL \
    \UNION SELECT attempted_commit FROM provider_branch_deployment WHERE attempted_commit IS NOT NULL \
    \UNION SELECT seen_commit FROM provider_branch_deployment WHERE seen_commit <> ''"
  saved <- Transfer.revisions m
  forM (nub (saved <> [rev | Only rev <- revisions])) $ \rev -> do
    unless (T.length rev `elem` [40,64] && T.all (`elem` ("0123456789abcdef" :: String)) rev) $
      throwE ("Check the provider commit recorded for a waiting deployment. Found " <> rev <> ".")
    pure rev
