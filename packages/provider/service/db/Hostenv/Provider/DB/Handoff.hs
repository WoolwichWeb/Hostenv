module Hostenv.Provider.DB.Handoff
  ( approve, approved, preparationFailed, history, queued, saved, status, detail
  , renew, renewed, installRenewal, ticket, awaiting, bound, recovery, due
  , expiry, authenticate, destination, beginPublication, rejected
  , cutover, forwarding, finish, retirement, retirementFailed
  ) where

import Control.Monad (forM_,unless,when)
import Control.Monad.Trans.Except (throwE)
import Data.ByteString (ByteString)
import Data.Int (Int64)
import Data.Text (Text)
import Data.Time (UTCTime)
import Database.PostgreSQL.Simple (Only(..))
import Hostenv.Provider.DB.HandoffManifest qualified as Manifest
import Hostenv.Provider.DB.Internal.Connection
import Hostenv.Provider.DB.Internal.Delivery (retryNow)
import Hostenv.Provider.DB.Internal.Inputs (providerLock)
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types
import Hostenv.Provider.DB.Moves (MoveRef(..))
import Hostenv.Provider.DB.Schema (lockSchema)
import Hostenv.Provider.GenerationTransfer qualified as Transfer
import Hostenv.Provider.Progress qualified as E

type Result a = IO (Either Problem a)

approve :: Database -> Text -> Result Bool
approve db revision = runWrite db "Approve webhook hostname changes" $ do
  p <- providerLock
  queues <- rows
    "WITH approved AS (UPDATE deployment.provider_publication SET allow_dropped_webhook_hosts=true \
    \WHERE provider_id=? AND proposed_commit=? AND deploy_commit IS NULL RETURNING provider_id,event_id) \
    \UPDATE deployment.webhook_events w SET available_at=now() FROM approved a WHERE (w.provider_id,w.id)=(a.provider_id,a.event_id) RETURNING w.id"
    (p,revision)
  forM_ queues (retryNow p . Just . fromOnly)
  when (length queues == 1) wake
  pure (length queues == 1)

approved :: Database -> Int64 -> Text -> Result Bool
approved db ident revision = readSnapshot db "Check webhook hostname changes" $
  fromOnly <$> one "SELECT EXISTS(SELECT FROM deployment.provider_publication JOIN repository.configuration \
    \USING(provider_id,provider_url,provider_branch) WHERE event_id=? AND proposed_commit=? AND allow_dropped_webhook_hosts)" (ident,revision)

preparationFailed, detail :: Database -> Text -> Text -> Result ()
preparationFailed db ref problem = runWrite db "Record move preparation failure" $
  change "UPDATE local.provider_handoff_source SET preparation_error=? WHERE handoff_id=? AND phase='preparing'" (problem,ref)
detail db ref problem = runWrite db "Record move progress" $
  change "UPDATE local.provider_handoff_source SET operator_detail=? WHERE handoff_id=?" (problem,ref)

history :: Database -> Result (ByteString,[E.ProgressEvent],[FilePath])
history db = readSnapshot db "Read move history" (provider >>= Manifest.history)

queued :: Database -> Result [Text]
queued db = readSnapshot db "Read queued provider commits" (provider >>= Manifest.queued)

provider :: Tx Provider
provider = fromOnly <$> one "SELECT provider_id FROM repository.configuration" ()

saved :: Database -> MoveRef -> Result (Transfer.Manifest,ByteString)
saved db (MoveRef ref revision) = readSnapshot db "Read the reviewed move" $ do
  (p,m,digest,verify) <- one "SELECT m.provider_id,m.id,m.evidence,EXISTS(SELECT FROM local.provider_handoff_destination d \
    \WHERE d.handoff_id=m.handoff_id AND d.restored AND NOT d.owned) FROM handoff.moves m \
    \JOIN repository.configuration USING(provider_id) JOIN repository.revisions r ON r.id=m.reviewed_revision_id \
    \WHERE m.handoff_id=? AND r.commit_hash=?" (ref,revision)
  when verify (checkCopy ref)
  manifest <- Manifest.load p m
  pure (manifest,digest)

type SourceStatus = (Text,Text,Text,Text,Text,Text,Text,Bool)
type DestinationStatus = (Text,Text,Text,Text,Bool,Bool,Maybe Text,Bool,Text)
status :: Database -> Result ([SourceStatus],[DestinationStatus])
status db = readSnapshot db "Read move notices" $ do
  source <- rows "SELECT handoff_id,source_node,destination_node,reviewed_commit,phase,operator_detail,preparation_error,deadline<=clock_timestamp() \
    \FROM local.provider_handoff_source" ()
  target <- rows "SELECT d.handoff_id,s.server_name,t.server_name,d.reviewed_commit,d.owned,d.receipt_received,d.retirement_source,d.retired,d.retirement_error \
    \FROM local.provider_handoff_destination d JOIN handoff.moves m USING(handoff_id) JOIN repository.configuration USING(provider_id) \
    \JOIN handoff.installations s ON (s.provider_id,s.id)=(m.provider_id,m.source_installation_id) \
    \JOIN handoff.installations t ON (t.provider_id,t.id)=(m.provider_id,m.destination_installation_id)" ()
  pure (source,target)

renew :: Database -> MoveRef -> Result [(Text,Text,Text,Text,Text,Int64)]
renew db (MoveRef ref revision) = runWrite db "Prepare a renewed move ticket" $ do
  gate "buffering"
  rows "UPDATE local.provider_handoff_source s SET renewal_generation=renewal_generation+1 FROM handoff.moves m JOIN local.authority a \
    \ON (a.provider_id,a.move_id,a.installation_id)=(m.provider_id,m.id,m.source_installation_id) WHERE m.handoff_id=s.handoff_id \
    \AND a.mode='buffering' AND s.handoff_id=? AND s.reviewed_commit=? AND (s.phase IN ('publishing','published') \
    \OR (s.phase='preparing' AND s.branch_tip=s.reviewed_commit)) AND s.deadline<=clock_timestamp() \
    \RETURNING s.base_commit,s.source_node,s.destination_node,s.phase,s.ownership_proof,s.renewal_generation" (ref,revision)

renewed :: Database -> MoveRef -> Int64 -> Text -> Result ()
renewed db (MoveRef ref revision) version digest = runWrite db "Activate a renewed move ticket" $ do
  gate "buffering"
  (p,m,deadline) <- one "UPDATE local.provider_handoff_source s SET token_hash=?,deadline=clock_timestamp()+interval '60 minutes', \
    \operator_detail='',next_check_at=NULL,phase=CASE WHEN staged THEN 'published' ELSE phase END \
    \FROM handoff.moves m JOIN local.authority a ON (a.provider_id,a.move_id,a.installation_id)=(m.provider_id,m.id,m.source_installation_id) \
    \WHERE m.handoff_id=s.handoff_id AND a.mode='buffering' AND s.handoff_id=? AND s.reviewed_commit=? AND renewal_generation=? \
    \AND s.deadline<=clock_timestamp() AND (s.phase IN ('published','publishing') OR (s.phase='preparing' AND s.branch_tip=s.reviewed_commit)) \
    \RETURNING m.provider_id,m.id,s.deadline" (digest,ref,revision,version)
  change "UPDATE local.transfer_credentials SET revoked_at=clock_timestamp() WHERE provider_id=? AND move_id=? AND consumed_at IS NULL AND revoked_at IS NULL"
    (p :: Provider,m :: Move)
  change "INSERT INTO local.transfer_credentials(provider_id,move_id,credential_version,credential_hash,expires_at) VALUES (?,?,?,decode(?,'hex'),?)"
    (p,m,version+1,digest,deadline :: UTCTime)

installRenewal :: Database -> MoveRef -> Int64 -> Text -> Text -> Result ()
installRenewal db (MoveRef ref revision) generation digest ownership = runWrite db "Install a renewed move ticket" $ do
  gate "closed"
  change "UPDATE local.provider_handoff_destination SET token_hash=?,renewal_generation=? WHERE handoff_id=? AND reviewed_commit=? \
    \AND ownership_hash=? AND NOT owned AND NOT receipt_received AND (renewal_generation<? OR (renewal_generation=? AND token_hash=?))"
    (digest,generation,ref,revision,ownership,generation,generation,digest)

ticket :: Database -> MoveRef -> Text -> Maybe Text -> Result (Maybe Bool)
ticket db (MoveRef ref revision) digest ownership = readSnapshot db "Check the installed move ticket" $
  fromOnly <$> one "SELECT (SELECT owned FROM local.provider_handoff_destination WHERE handoff_id=? AND reviewed_commit=? \
    \AND token_hash=? AND ownership_hash=coalesce(?,ownership_hash) AND restored)" (ref,revision,digest,ownership)

awaiting :: Database -> Result Bool
awaiting db = readSnapshot db "Check move ownership" $
  fromOnly <$> one "SELECT EXISTS(SELECT FROM local.provider_handoff_destination WHERE NOT owned)" ()

bound :: Database -> (Text,Text) -> Result Bool
bound db binding = readSnapshot db "Check move checkout" $
  fromOnly <$> one "SELECT EXISTS(SELECT FROM local.webhook_queue_checkout WHERE installation_id=? AND checkout_path=?)" binding

recovery :: Database -> Text -> Result [(Text,Text,Text,Text)]
recovery db ref = readSnapshot db "Check the expired move" $
  rows "SELECT source_node,base_commit,reviewed_commit,phase FROM local.provider_handoff_source \
    \WHERE handoff_id=? AND phase IN ('preparing','publishing','published') AND deadline<=clock_timestamp()" (Only ref)

due :: Database -> Result [(Text,Text,Text)]
due db = runWrite db "Schedule move cutover" $
  rows "UPDATE local.provider_handoff_source s SET next_check_at=clock_timestamp()+interval '15 seconds' FROM repository.configuration c \
    \WHERE phase='transferred' AND NOT drain_completed AND (s.provider_url,s.provider_branch)=(c.provider_url,c.provider_branch) \
    \AND (next_check_at IS NULL OR next_check_at<=clock_timestamp()) RETURNING handoff_id,reviewed_commit,destination_node" ()

expiry :: Database -> Result [(Text,Text,Text,Text)]
expiry db = runWrite db "Check expired provider moves" $
  rows "UPDATE local.provider_handoff_source s SET next_check_at=clock_timestamp()+interval '15 seconds' FROM repository.configuration c \
    \WHERE phase IN ('preparing','publishing') AND (s.provider_url,s.provider_branch)=(c.provider_url,c.provider_branch) AND deadline<=clock_timestamp() \
    \AND (next_check_at IS NULL OR next_check_at<=clock_timestamp()) RETURNING handoff_id,base_commit,reviewed_commit,phase" ()

authenticate :: Database -> MoveRef -> Text -> Text -> Text -> Result [(Text,Text,Bool,Maybe Text)]
authenticate db (MoveRef ref revision) target url branch = readSnapshot db "Match the source move" $
  rows "SELECT base_commit,phase,deadline>clock_timestamp(),token_hash FROM local.provider_handoff_source \
    \WHERE handoff_id=? AND reviewed_commit=? AND destination_node=? AND provider_url=? AND provider_branch=?" (ref,revision,target,url,branch)

destination :: Database -> MoveRef -> Result [(Bool,Text,Text,Bool)]
destination db (MoveRef ref revision) = readSnapshot db "Match the destination move" $
  rows "SELECT owned,state,ownership_hash,receipt_received FROM local.provider_handoff_destination JOIN local.provider_queue_state USING(singleton) \
    \WHERE handoff_id=? AND reviewed_commit=? AND restored" (ref,revision)

beginPublication :: Database -> MoveRef -> Text -> Text -> Result ()
beginPublication db (MoveRef ref revision) digest tip = runWrite db "Publish the reviewed move" $ do
  lockSchema
  gate "buffering"
  checkCopy ref
  change "UPDATE local.provider_handoff_source s SET phase='publishing',operator_detail='' FROM local.authority a JOIN handoff.moves m \
    \ON (a.provider_id,a.move_id,a.installation_id)=(m.provider_id,m.id,m.source_installation_id) \
    \WHERE m.handoff_id=s.handoff_id AND s.handoff_id=? AND s.reviewed_commit=? AND s.token_hash=? AND s.staged AND s.branch_tip=? \
    \AND a.mode='buffering' AND s.phase='preparing' AND s.deadline>clock_timestamp()" (ref,revision,digest,tip)

rejected :: Database -> Text -> Result ()
rejected db ref = runWrite db "Record a rejected move publication" $
  change "UPDATE local.provider_handoff_source SET phase='preparing' WHERE handoff_id=? AND phase='publishing'" (Only ref)

cutover :: Database -> Result Text
cutover db = readSnapshot db "Check the source endpoint" $
  fromOnly <$> one "SELECT state FROM local.provider_queue_state" ()

forwarding :: Database -> MoveRef -> Text -> Result Text
forwarding db (MoveRef ref revision) digest = readSnapshot db "Check the forwarding ticket" $
  fromOnly <$> one "SELECT m.id::text FROM local.provider_handoff_destination d JOIN handoff.moves m USING(handoff_id) \
    \JOIN local.authority a ON (a.provider_id,a.move_id,a.installation_id)=(m.provider_id,m.id,m.destination_installation_id) \
    \WHERE d.handoff_id=? AND d.reviewed_commit=? AND d.token_hash=? AND d.owned AND a.mode='receiving'" (ref,revision,digest)

finish :: Database -> MoveRef -> Text -> Text -> Text -> Result ()
finish db (MoveRef ref revision) digest source target = runWrite db "Confirm the last forwarded delivery" $ do
  Only state <- one "SELECT state FROM local.provider_queue_state FOR UPDATE" ()
  -- A committed acknowledgement can be lost before the old worker marks
  -- the drain complete. Confirm the same result after retirement too.
  if state == ("open" :: Text) then do
    Only retired <- one "SELECT EXISTS(SELECT FROM local.provider_handoff_destination WHERE handoff_id=? AND reviewed_commit=? \
      \AND token_hash=? AND owned AND retired AND retirement_source=? AND retirement_destination=?)" (ref,revision,digest,source,target)
    unless retired (throwE Stale)
  else do
    unless (state == "receiving") (throwE Stale)
    change "UPDATE local.provider_handoff_destination d SET retirement_source=?,retirement_destination=? FROM handoff.moves m \
    \JOIN handoff.installations s ON (s.provider_id,s.id)=(m.provider_id,m.source_installation_id) \
    \JOIN handoff.installations t ON (t.provider_id,t.id)=(m.provider_id,m.destination_installation_id) \
    \JOIN local.authority a ON (a.provider_id,a.move_id,a.installation_id)=(m.provider_id,m.id,m.destination_installation_id) \
    \WHERE a.mode='receiving' AND m.handoff_id=d.handoff_id AND s.server_name=? AND t.server_name=? \
    \AND d.handoff_id=? AND d.reviewed_commit=? AND d.token_hash=? AND d.owned" (source,target,source,target,ref,revision,digest)

retirement :: Database -> Result [(Text,Text,Text,Text)]
retirement db = runWrite db "Schedule source retirement" $
  rows "UPDATE local.provider_handoff_destination SET retirement_retry_at=clock_timestamp()+interval '15 seconds' \
    \WHERE owned AND NOT retired AND retirement_source IS NOT NULL AND retirement_destination IS NOT NULL \
    \AND (retirement_retry_at IS NULL OR retirement_retry_at<=clock_timestamp()) RETURNING handoff_id,reviewed_commit,retirement_source,retirement_destination" ()

retirementFailed :: Database -> Text -> Text -> Result ()
retirementFailed db ref problem = runWrite db "Record source retirement failure" $
  change "UPDATE local.provider_handoff_destination SET retirement_error=? WHERE handoff_id=? AND owned AND NOT retired" (problem,ref)
