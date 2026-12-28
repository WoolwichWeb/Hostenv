module Hostenv.Provider.DB.Moves
  ( MoveRef(..), MovePlan(..), Trigger(..), beginReviewed, cancelExpired, reserve, seal
  , readyCopy, staged, publishMove, Receipt, issueReceipt, receiptFields, rememberReceipt
  , credentials, importCredentials, GrantCopies, selectMove, closeEndpoint, requireDrained
  , finishForwarding, retireMove ) where

import Control.Monad (forM_,unless,void,when)
import Control.Monad.Trans.Except (throwE)
import Crypto.Hash (Digest,SHA256,hash)
import Data.Aeson qualified as A
import Data.ByteArray (constEq)
import Data.ByteString (ByteString)
import Data.Int (Int64)
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Data.Time (UTCTime)
import Database.PostgreSQL.Simple (Only(..),execute,execute_)
import Database.PostgreSQL.Simple.Types (Binary(..))
import Hostenv.Provider.DB.Internal.Claims (closeAttempt,requireClaim,message,append,eligible,startAttempt)
import Hostenv.Provider.DB.Internal.Inputs (resolveRevision)
import Hostenv.Provider.DB.HandoffManifest qualified as Manifest
import Hostenv.Provider.GenerationTransfer qualified as Transfer
import Data.UUID.Types qualified as UUID
import Hostenv.Provider.DB.Internal.Delivery (Push(..),receive,enqueue,schedule)
import Hostenv.Provider.DB.Internal.Progress (recordSelection,plan)
import Hostenv.Provider.DB.Internal.Connection
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types
import Hostenv.Provider.DB.Schema (lockSchema,install)
import Hostenv.Provider.Progress qualified as E

data MoveRef = MoveRef Text Text
data Receipt = Receipt Provider Move Int64 Text

matches :: Text -> Text -> Bool
matches digest value = constEq (encodeUtf8 digest)
  (encodeUtf8 (T.pack (show (hash (encodeUtf8 value) :: Digest SHA256))))

reserve :: Database -> MoveRef -> Text -> Text -> IO (Either Problem ())
reserve db (MoveRef ref revision) tokenHash ownershipHash = runWrite db "Reserve move destination" $ do
  install
  void $ onConnection $ \c -> execute_ c "INSERT INTO local.provider_queue_state(state) VALUES ('closed') ON CONFLICT DO NOTHING"
  Only state <- one "SELECT state FROM local.provider_queue_state FOR UPDATE" ()
  -- The reserved web process can bind its checkout before the snapshot
  -- arrives. Require an empty checkout only on the first reservation.
  (empty,unbound) <- one "SELECT NOT EXISTS(SELECT FROM repository.providers),NOT EXISTS(SELECT FROM local.webhook_queue_checkout)" ()
  when (empty && unbound && state == ("closed" :: Text)) $ void $ onConnection $ \c -> execute c
    "INSERT INTO local.provider_handoff_destination(handoff_id,reviewed_commit,token_hash,ownership_hash) VALUES (?,?,?,?) \
    \ON CONFLICT DO NOTHING" (ref,revision,tokenHash,ownershipHash)
  current <- rows "SELECT restored,owned,token_hash,renewal_generation FROM local.provider_handoff_destination \
    \WHERE handoff_id=? AND reviewed_commit=? AND ownership_hash=? FOR UPDATE" (ref,revision,ownershipHash)
  case current of
    [(restored,owned,token,number)] | (empty || restored) && (number > (0::Int64) || token == Just tokenHash) &&
          (state == "closed" || (owned && state `elem` ["receiving","open","buffering"])) -> pure ()
    _ -> throwE Conflict

seal :: Database -> MoveRef -> IO (Either Problem ())
seal db (MoveRef ref revision) = runWrite db "Seal provider records" $ do
  lockSchema
  gate "buffering"
  Only pending <- one "SELECT EXISTS(SELECT FROM identity.credentials WHERE renewal_pending)" ()
  when pending (throwE Incomplete)
  (p,m) <- one "SELECT a.provider_id,m.id FROM local.authority a JOIN handoff.moves m \
    \ON (a.provider_id,a.move_id,a.installation_id)=(m.provider_id,m.id,m.source_installation_id) \
    \JOIN local.provider_handoff_source s USING(handoff_id) JOIN repository.revisions r ON r.id=m.reviewed_revision_id \
    \WHERE mode='buffering' AND s.phase='preparing' AND s.handoff_id=? AND s.reviewed_commit=? AND r.commit_hash=s.reviewed_commit \
    \AND m.closed_at IS NULL AND s.deadline>clock_timestamp() \
    \AND NOT EXISTS(SELECT FROM local.worker_runs WHERE provider_id=a.provider_id AND stopped_at IS NULL) \
    \FOR UPDATE OF a,m,s" (ref,revision)
  void $ onConnection $ \c -> execute c "DELETE FROM handoff.copy_rows WHERE provider_id=?" (Only (p :: Provider))
  n <- onConnection $ \c -> execute c "INSERT INTO handoff.copy_rows SELECT ?,?,* FROM handoff.inventory()" (p,m :: Move)
  when (n == 0) (throwE Incomplete)

-- The proof never appears in the database error or a Show instance.
-- Replaying a committed transfer requires the same consumed credential.
issueReceipt :: Database -> MoveRef -> Text -> IO (Either Problem Receipt)
issueReceipt db (MoveRef ref revision) token = runWrite db "Transfer ownership" $ do
  state <- rows "SELECT state FROM local.provider_queue_state FOR UPDATE" ()
  (p,owner,epoch,mode,m) <- one "SELECT provider_id,installation_id,ownership_epoch,mode,move_id FROM local.authority \
    \JOIN repository.configuration USING(provider_id) FOR UPDATE OF authority" ()
  (phase,digest,proof,next) <- one "SELECT s.phase,s.token_hash,s.ownership_proof,m.next_epoch FROM local.provider_handoff_source s \
    \JOIN handoff.moves m USING(handoff_id) JOIN repository.revisions r ON r.id=m.reviewed_revision_id \
    \WHERE s.handoff_id=? AND s.reviewed_commit=? AND s.reviewed_commit=r.commit_hash AND m.provider_id=? AND m.id=? \
    \AND m.source_installation_id=? AND m.closed_at IS NULL FOR UPDATE OF s,m" (ref,revision,p,m,owner :: Installation)
  unless (matches digest token && next == epoch+1) (throwE Denied)
  let receipt = Receipt p m next proof
  if phase == ("transferred" :: Text) && mode == ("retired" :: Text) && state `elem` [[Only ("buffering" :: Text)],[Only "closed"]] then do
    Only exists <- one "SELECT EXISTS(SELECT FROM handoff.receipts WHERE provider_id=? AND move_id=? AND ownership_epoch=?)" (p,m,next)
    unless exists (throwE Incomplete)
    pure receipt
  else do
    unless (phase == "published" && mode == "buffering" && state == [Only "buffering"]) (throwE Stale)
    Only pending <- one "SELECT EXISTS(SELECT FROM identity.credentials WHERE renewal_pending)" ()
    when pending (throwE Incomplete)
    checkCopy ref
    current <- rows "UPDATE local.transfer_credentials SET consumed_at=clock_timestamp() WHERE provider_id=? AND move_id=? \
      \AND credential_hash=decode(?,'hex') AND consumed_at IS NULL AND revoked_at IS NULL AND expires_at>clock_timestamp() \
      \AND EXISTS(SELECT FROM local.provider_handoff_source WHERE handoff_id=? AND deadline>clock_timestamp()) \
      \RETURNING credential_version" (p,m,digest,ref)
    case current :: [Only Int64] of
      [_] -> pure ()
      _ -> throwE Denied
    change "UPDATE local.authority SET mode='retired' WHERE provider_id=? AND move_id=?" (p,m)
    change "UPDATE local.provider_handoff_source SET phase='transferred',operator_detail='' WHERE handoff_id=?" (Only ref)
    change "INSERT INTO handoff.receipts(provider_id,move_id,ownership_epoch) VALUES (?,?,?)" (p,m,next)
    forM_ ["database","copy","publish","transfer"] (step p m owner)
    pure receipt

-- Never decrypt the tokens in a transfer. An authenticated source sends
-- ciphertext together with its connection identity and renewal version.
type GrantCopy = (UUID.UUID,Int64,Text,Maybe Text,Maybe UTCTime,Text,Maybe Text,UTCTime,[(UTCTime,Maybe UTCTime)])

newtype GrantCopies = GrantCopies [GrantCopy]

instance A.FromJSON GrantCopies where
  parseJSON v = GrantCopies <$> A.parseJSON v

instance A.ToJSON GrantCopies where
  toJSON (GrantCopies copies) = A.toJSON copies

credentials :: Database -> IO (Either Problem GrantCopies)
credentials db = readSnapshot db "Read protected GitLab connections" $ do
  grants <- rows "SELECT connection_id,renewal_version,encode(access_token,'hex'),encode(refresh_token,'hex'),expires_at,scopes,oauth_redirect_uri,updated_at \
    \FROM identity.credentials ORDER BY connection_id" ()
  copies <- mapM (\(conn,n,a,r,e,s,u,t) -> do
    periods <- rows "SELECT authorised_at,revoked_at FROM identity.connection_periods WHERE connection_id=? ORDER BY authorised_at" (Only conn)
    pure ((conn,n,a,r,e,s,u,t,periods) :: GrantCopy)) grants
  pure (GrantCopies copies)

importCredentials :: Database -> MoveRef -> GrantCopies -> IO (Either Problem ())
importCredentials db (MoveRef ref revision) payload = runWrite db "Renew copied GitLab connections" $ do
  lockSchema
  gate "closed"
  (p,m,received) <- one "SELECT m.provider_id,m.id,d.receipt_received FROM local.provider_handoff_destination d JOIN handoff.moves m USING(handoff_id) \
    \JOIN local.authority a ON (a.provider_id,a.move_id,a.installation_id)=(m.provider_id,m.id,m.destination_installation_id) \
    \WHERE d.handoff_id=? AND d.reviewed_commit=? AND d.restored AND NOT d.owned FOR UPDATE OF a,d,m" (ref,revision)
  unless received (refreshCopy ref p m payload)

refreshCopy :: Text -> Provider -> Move -> GrantCopies -> Tx ()
refreshCopy ref p m (GrantCopies grants) = do
    void $ onConnection $ \c -> execute_ c "LOCK TABLE identity.connection_periods,identity.credentials,handoff.copy_rows IN SHARE ROW EXCLUSIVE MODE"
    checkCopy ref
    ids <- rows "SELECT connection_id FROM identity.credentials ORDER BY connection_id FOR UPDATE" ()
    unless (map fromOnly ids == [k | (k,_,_,_,_,_,_,_,_) <- grants]) (throwE Conflict)
    forM_ grants $ \(conn,n,a,r,e,s,u,t,periods) -> do
      Only current <- one "SELECT renewal_version FROM identity.credentials WHERE connection_id=? AND NOT renewal_pending" (Only conn)
      when (n>current) $ do
        -- Both administrators may sign in while the queue is paused.
        -- Keep a local authorisation on a tie and never reopen an old
        -- period just because the source rotated its token again.
        active <- case [start | (start,Nothing) <- periods] of
          [] -> pure Nothing
          [start] -> pure (Just start)
          _ -> throwE Conflict
        Only revoked <- one "SELECT EXISTS(SELECT FROM identity.connection_periods WHERE connection_id=? AND authorised_at=? AND revoked_at IS NOT NULL)"
          (conn,active)
        unless revoked $ do
          change "UPDATE identity.credentials SET renewal_version=?,access_token=decode(?,'hex'),refresh_token=decode(?,'hex'),expires_at=?, \
            \scopes=?,oauth_redirect_uri=?,updated_at=? WHERE connection_id=? AND renewal_version=?" (n,a,r,e,s,u,t,conn,current)
          -- Preserve revocations recorded here. Close the old period at
          -- the supplied time when both databases still share its start.
          forM_ periods $ \(start,end) -> forM_ end $ \closed ->
            void $ onConnection $ \c -> execute c
              "INSERT INTO identity.connection_periods AS t(connection_id,authorised_at,revoked_at) VALUES (?,?,?) \
              \ON CONFLICT (connection_id,authorised_at) DO UPDATE SET revoked_at=excluded.revoked_at WHERE t.revoked_at IS NULL"
              (conn,start,closed)
          void $ onConnection $ \c -> execute c
            "UPDATE identity.connection_periods SET revoked_at=greatest(clock_timestamp(),authorised_at) \
            \WHERE connection_id=? AND revoked_at IS NULL AND authorised_at IS DISTINCT FROM ?" (conn,active)
          forM_ active $ \start -> void $ onConnection $ \c -> execute c
            "INSERT INTO identity.connection_periods(connection_id,authorised_at) VALUES (?,?) ON CONFLICT (connection_id,authorised_at) DO NOTHING"
            (conn,start)
    void $ onConnection $ \c -> execute c "INSERT INTO handoff.copy_rows SELECT ?,?,* FROM handoff.inventory() \
      \WHERE relation_name IN ('identity.credentials','identity.connection_periods') \
      \ON CONFLICT (provider_id,move_id,relation_name,key_digest) DO UPDATE SET row_digest=excluded.row_digest" (p :: Provider,m :: Move)
    checkCopy ref

receiptFields :: Receipt -> (Text,Text,Int64,Text)
receiptFields (Receipt (Provider p) (Move m) epoch proof) = (UUID.toText p,UUID.toText m,epoch,proof)

-- Keep intake closed until the numbered profile has actually switched.
-- An interrupted selection can be retried using the same signed-in peer.
rememberReceipt :: Database -> MoveRef -> (Text,Text,Int64,Text) -> GrantCopies -> IO (Either Problem ())
rememberReceipt db (MoveRef ref revision) (provider,move,epoch,proof) grants = runWrite db "Save ownership receipt" $ do
  p <- maybe (throwE Denied) (pure . Provider) (UUID.fromText provider)
  m <- maybe (throwE Denied) (pure . Move) (UUID.fromText move)
  lockSchema
  gate "closed"
  (mode,current) <- one "SELECT mode,ownership_epoch FROM local.authority WHERE provider_id=? AND move_id=? FOR UPDATE" (p,m)
  (digest,received) <- one "SELECT d.ownership_hash,d.receipt_received FROM local.provider_handoff_destination d \
    \JOIN handoff.moves m USING(handoff_id) JOIN local.authority a ON (a.provider_id,a.installation_id)=(m.provider_id,m.destination_installation_id) \
    \JOIN repository.revisions r ON r.id=m.reviewed_revision_id WHERE d.handoff_id=? AND d.reviewed_commit=? AND d.restored \
    \AND d.reviewed_commit=r.commit_hash AND m.provider_id=? AND m.id=? AND m.next_epoch=? AND m.closed_at IS NULL FOR UPDATE OF d,m"
    (ref,revision,p,m,epoch)
  unless (matches digest proof) (throwE Denied)
  if received then do
    Only acknowledged <- one "SELECT EXISTS(SELECT FROM handoff.receipts WHERE provider_id=? AND move_id=? \
      \AND ownership_epoch=? AND acknowledged_at IS NOT NULL)" (p,m,epoch)
    unless (acknowledged && mode == ("receiving" :: Text) && current == epoch) (throwE Stale)
  else do
    unless (mode == "paused" && current+1 == epoch) (throwE Stale)
    void $ onConnection $ \c -> execute_ c "LOCK TABLE handoff.receipts,handoff.steps,handoff.copy_rows IN SHARE ROW EXCLUSIVE MODE"
    refreshCopy ref p m grants
    change "INSERT INTO handoff.receipts(provider_id,move_id,ownership_epoch,acknowledged_at) VALUES (?,?,?,clock_timestamp())" (p,m,epoch)
    change "UPDATE local.authority SET mode='receiving',ownership_epoch=? WHERE provider_id=? AND move_id=?" (epoch,p,m)
    void $ onConnection $ \conn -> execute_ conn "INSERT INTO local.provider_worker(singleton,check_requested) VALUES(true,true) ON CONFLICT DO NOTHING"
    change "UPDATE local.provider_handoff_destination SET receipt_received=true WHERE handoff_id=?" (Only ref)
    (source,owner) <- one "SELECT source_installation_id,destination_installation_id FROM handoff.moves WHERE provider_id=? AND id=?" (p,m)
    forM_ ["database","copy","publish","transfer"] (step p m source)
    forM_ ["database","verify"] (step p m owner)
    -- Only these rows may be added before the profile switch. A retry
    -- must still check the rest of the restored records against the copy.
    void $ onConnection $ \c -> execute c "INSERT INTO handoff.copy_rows SELECT ?,?,* FROM handoff.inventory() \
      \WHERE relation_name IN ('handoff.receipts','handoff.steps') ON CONFLICT DO NOTHING" (p,m)
    checkCopy ref

data MovePlan = MovePlan
  { reference :: MoveRef, destination :: Text, deadline :: UTCTime
  , ticketHash :: Text, ownershipProof :: Text, evidence :: ByteString }

data Trigger = ManualMove | ProjectDelivery Claim Int64 Int64 | BranchDeployment Claim | OperatorRequest Claim Text (Maybe Text)

-- The caller holds the checkout lock and has checked the live branch.
-- A manual move needs its own deployment, while a queued move must keep
-- the original attempt and any generation pinned at acceptance.
beginReviewed :: Database -> Trigger -> Text -> Text -> Text -> MovePlan -> Transfer.Manifest -> IO (Either Problem ())
beginReviewed db trigger source base live review manifest = runWrite db "Save reviewed provider move" $ do
  -- Block new renewals before checking for a reserved refresh token.
  lockSchema
  gate "open"
  (p,owner,repo,src) <- one "SELECT a.provider_id,a.installation_id,s.repository_id,s.id FROM local.authority a JOIN repository.configuration c \
    \USING(provider_id) JOIN repository.sources s ON (c.provider_id,c.consumer_id)=(s.provider_id,s.consumer_id) \
    \WHERE a.mode='active' AND a.move_id IS NULL AND s.valid_until IS NULL FOR UPDATE OF a" ()
  lockProvider p
  let MoveRef ref revision = review.reference
      path = Transfer.proposal manifest
      queue = case trigger of
        ProjectDelivery _ ident n -> Just (ident,n)
        _ -> Nothing
  unless (live == base || live == revision) (throwE Conflict)
  reviewed <- resolveRevision repo revision
  c@(Claim provider op current _ n) <- case trigger of
    ManualMove -> do
      -- Save the observed publisher with the pause. A concurrent delivery
      -- must finish or enter the buffer before this operation can start.
      tip <- resolveRevision repo live
      change "INSERT INTO deployment.repository_observations(provider_id,source_id,outcome,branch_revision_id,publisher) \
        \VALUES (?,?,'present',?,'service')" (p,src :: Source,tip)
      change "INSERT INTO deployment.change_counters AS c(provider_id,last_number) VALUES (?,1) ON CONFLICT (provider_id) \
        \DO UPDATE SET last_number=c.last_number+1" (Only p)
      change "UPDATE local.provider_worker SET revision=?,publisher='service',checked_at=clock_timestamp(),check_requested=false WHERE singleton" (Only live)
      op <- allocate p "deploy" 20
      change "INSERT INTO deployment.deployments(provider_id,operation_id,generation_policy,scope) VALUES (?,?,'exact','fleet')" (p,op)
      void (event p op Nothing "accepted")
      allowed <- eligible p op
      unless allowed (throwE Denied)
      claim@(Claim _ _ _ a number) <- startAttempt p op owner
      change "INSERT INTO deployment.attempt_inputs(provider_id,attempt_id,revision_id) VALUES (?,?,?)" (p,a,reviewed)
      void (event p op (Just number) "claimed")
      pure claim
    ProjectDelivery claim _ _ -> pure claim
    BranchDeployment claim -> pure claim
    OperatorRequest claim _ _ -> pure claim
  unless (provider == p && current == owner) (throwE Stale)
  requireClaim c
  case trigger of
    OperatorRequest _ key _ -> do
      Only same <- one "SELECT EXISTS(SELECT FROM deployment.client_requests c JOIN deployment.deployments d USING(provider_id,operation_id) \
        \WHERE c.provider_id=? AND c.operation_id=? AND c.public_request_id=? AND d.scope='fleet')" (p,op,key)
      unless same (throwE Denied)
      append c ("Moving the provider service from " <> source <> " to " <> review.destination <> ". Handoff " <> ref <>
        ". Follow this request at the same address after the move.")
    ManualMove -> pure ()
    _ -> do
      Only same <- one "SELECT EXISTS(SELECT FROM deployment.scheduled_checks WHERE provider_id=? AND operation_id=? \
        \AND queue_number IS NOT DISTINCT FROM ? AND (? IS NULL OR delivery_number=?))"
        (p,op,fst <$> queue,snd <$> queue,snd <$> queue)
      unless same (throwE Stale)
  Only planned <- one "SELECT EXISTS(SELECT FROM deployment.attempt_plans WHERE provider_id=? AND operation_id=? AND attempt_number=?)" (p,op,n)
  unless planned $ do
    pin <- one "SELECT (SELECT g.store_path FROM deployment.pinned_generations b JOIN deployment.generations g \
      \ON (b.provider_id,b.generation_id)=(g.provider_id,g.id) WHERE b.provider_id=? AND b.deployment_id=?)" (p,op)
    plan c reviewed (fromOnly pin) (const True) path (Just base) [] []
  change "UPDATE handoff.installations SET server_name=? WHERE provider_id=? AND id=? AND retired_at IS NULL" (source,p,owner)
  pause c review
  let manual = case trigger of
        ManualMove -> True
        _ -> False
  Only m <- one "UPDATE handoff.moves m SET manual=? FROM repository.revisions base WHERE m.provider_id=? AND m.handoff_id=? \
    \AND base.id=m.base_revision_id AND base.commit_hash=? RETURNING m.id" (manual,p,ref,base)
  change "UPDATE local.provider_handoff_source SET branch_tip=?,trigger_event=?,trigger_generation=? WHERE handoff_id=?"
    (live,fst <$> queue,snd <$> queue,ref)
  Manifest.save p m manifest
  (digest,_,paths) <- Manifest.history p
  unless (digest == review.evidence && all (`elem` Transfer.paths manifest) paths) (throwE Conflict)

pause :: Claim -> MovePlan -> Tx ()
pause c@(Claim p op owner attempt n) review = do
  let MoveRef ref revision = review.reference
  Only ready <- one "SELECT ?::timestamptz>clock_timestamp() AND NOT EXISTS(SELECT FROM identity.credentials WHERE renewal_pending) \
    \AND NOT EXISTS(SELECT FROM local.worker_runs WHERE provider_id=? AND attempt_id<>? AND stopped_at IS NULL)" (review.deadline,p,attempt)
  unless ready (throwE Incomplete)
  found <- rows "SELECT i.server_name,a.ownership_epoch,b.generation_id,b.base_revision_id,b.proposed_revision_id,base.commit_hash \
    \FROM local.authority a JOIN handoff.installations i ON (i.provider_id,i.id)=(a.provider_id,a.installation_id) \
    \JOIN deployment.attempt_plans ap ON ap.provider_id=a.provider_id JOIN deployment.publications b \
    \ON (b.provider_id,b.operation_id,b.plan_id)=(ap.provider_id,ap.operation_id,ap.plan_id) \
    \JOIN deployment.pinned_generations pin ON (pin.provider_id,pin.deployment_id,pin.generation_id)=(b.provider_id,b.operation_id,b.generation_id) \
    \JOIN repository.revisions base ON base.id=b.base_revision_id JOIN repository.revisions rev ON rev.id=b.proposed_revision_id \
    \WHERE a.provider_id=? AND a.installation_id=? AND a.move_id IS NULL AND ap.operation_id=? AND ap.attempt_number=? \
    \AND rev.commit_hash=? AND b.confirmed_at IS NULL AND i.server_name<>? FOR UPDATE OF a,b" (p,owner,op,n,revision,review.destination)
  (node,epoch,gen,base,reviewed,original) <- case found of
    [values] -> pure values
    _ -> throwE Stale
  void $ onConnection $ \conn -> execute_ conn "DELETE FROM local.provider_handoff_source WHERE phase='cancelled'"
  Only dest <- one "INSERT INTO handoff.installations(provider_id,server_name) VALUES (?,?) RETURNING id" (p,review.destination)
  Only m <- one "INSERT INTO handoff.moves(provider_id,deployment_id,source_installation_id,destination_installation_id,generation_id,\
    \base_revision_id,reviewed_revision_id,deadline,handoff_id,evidence,next_epoch,attempt_number) VALUES (?,?,?,?,?,?,?,?,?,?,?,?) RETURNING id"
    (p,op,owner,dest :: Installation,gen :: Generation,base :: Revision,reviewed :: Revision,review.deadline,ref,Binary review.evidence,(epoch :: Int64)+1,n)
  change "INSERT INTO handoff.generations(provider_id,move_id,generation_id,purpose) VALUES (?,?,?,'proposed')" (p,m :: Move,gen)
  change "INSERT INTO local.transfer_credentials(provider_id,move_id,credential_version,credential_hash,expires_at) VALUES (?,?,1,decode(?,'hex'),?)"
    (p,m,review.ticketHash,review.deadline)
  change "INSERT INTO local.provider_handoff_source(handoff_id,provider_url,provider_branch,source_node,destination_node,base_commit,\
    \reviewed_commit,deadline,phase,token_hash,ownership_proof) SELECT ?,provider_url,provider_branch,?,?,?,?,?,'preparing',?,? \
    \FROM repository.configuration WHERE provider_id=?"
    (ref,node :: Text,review.destination,original :: Text,revision,review.deadline,review.ticketHash,review.ownershipProof,p)
  ev <- closeAttempt c "paused"
  message p ev "Waiting for the move to the new provider server."
  Only h <- one "INSERT INTO deployment.holds(provider_id,operation_id,reason) VALUES (?,?,'move') RETURNING id" (p,op)
  change "INSERT INTO deployment.move_holds(provider_id,hold_id,move_id) VALUES (?,?,?)" (p,h :: Hold,m)
  change "UPDATE local.authority SET mode='buffering',move_id=? WHERE provider_id=? AND mode='active'" (m,p)
  change "UPDATE local.provider_queue_state SET state='buffering' WHERE state='open'" ()
  step p m owner "prepare"
  step p m owner "pause"

step :: Provider -> Move -> Installation -> Text -> Tx ()
step p m owner kind = change "INSERT INTO handoff.steps(provider_id,move_id,installation_id,step_type,attempt_number,completed_at,outcome) \
  \VALUES (?,?,?,?,1,clock_timestamp(),'succeeded')" (p,m,owner,kind)

release :: Provider -> Move -> Operation -> Tx ()
release p m op = do
  (_,seqNo) <- event p op Nothing "released"
  change "UPDATE deployment.holds h SET released_at=clock_timestamp(),resolution_sequence=? FROM deployment.move_holds x \
    \WHERE (h.provider_id,h.id)=(x.provider_id,x.hold_id) AND x.provider_id=? AND x.move_id=? AND h.operation_id=? AND h.released_at IS NULL"
    (seqNo,p,m,op)
  change "UPDATE handoff.moves SET closed_at=clock_timestamp() WHERE provider_id=? AND id=? AND closed_at IS NULL" (p,m)

cancelExpired :: Database -> MoveRef -> Text -> Text -> Maybe Text -> IO (Either Problem ())
cancelExpired db (MoveRef ref revision) observed expected restored = runWrite db "Resume the original provider" $ do
  lockSchema
  Only state <- one "SELECT state FROM local.provider_queue_state FOR UPDATE" ()
  moves <- rows "SELECT m.provider_id,m.id,m.deployment_id,a.installation_id,s.phase,a.mode FROM handoff.moves m \
    \JOIN local.provider_handoff_source s USING(handoff_id) JOIN local.authority a \
    \ON (a.provider_id,a.installation_id)=(m.provider_id,m.source_installation_id) JOIN deployment.operations o \
    \ON (o.provider_id,o.id)=(m.provider_id,m.deployment_id) WHERE m.handoff_id=? AND s.reviewed_commit=? AND s.base_commit=? \
    \AND (a.move_id=m.id OR (m.closed_at IS NOT NULL AND o.outcome='cancelled')) FOR UPDATE OF o,m,a,s" (ref,revision,observed)
  case moves :: [(Provider,Move,Operation,Installation,Text,Text)] of
    [(_,_,_,_,"cancelled","active")] | state == ("open" :: Text) -> pure ()
    [(p,m,op,owner,phase,"buffering")] | state == "buffering" && phase == expected &&
        (phase == "preparing" || (isJust restored && phase `elem` ["publishing","published"])) -> do
      Only valid <- one "SELECT NOT EXISTS(SELECT FROM handoff.receipts WHERE provider_id=? AND move_id=?) AND \
        \EXISTS(SELECT FROM local.provider_handoff_source WHERE handoff_id=? AND deadline<=clock_timestamp())" (p,m,ref)
      unless valid (throwE Stale)
      change "UPDATE local.transfer_credentials SET revoked_at=clock_timestamp() WHERE provider_id=? AND move_id=? AND revoked_at IS NULL AND consumed_at IS NULL" (p,m)
      change "UPDATE local.provider_handoff_source SET phase='cancelled',token_hash=NULL,ownership_proof=NULL,operator_detail=? WHERE handoff_id=?"
        (if isJust restored then "Hostenv will deploy the new plan with the service on the old server." else "" :: Text,ref)
      void $ onConnection $ \conn -> execute conn
        "INSERT INTO handoff.provider_cancelled_destination(provider_id,node) SELECT ?,destination_node FROM local.provider_handoff_source WHERE handoff_id=? ON CONFLICT DO NOTHING" (p,ref)
      retireCancelled p op
      release p m op
      step p m owner "cancel"
      (ev,_) <- event p op Nothing "selection"
      change "INSERT INTO deployment.progress(provider_id,event_id,tag) VALUES (?,?,'SelectionNotMade')" (p,ev)
      message p ev (E.describeEvent E.SelectionNotMade)
      change "UPDATE local.provider_worker SET publisher=NULL,check_requested=true WHERE singleton" ()
      change "UPDATE deployment.operations SET outcome='cancelled',completed_at=clock_timestamp() WHERE provider_id=? AND id=? AND outcome IS NULL" (p,op)
      (_,seqNo) <- event p op Nothing "result"
      void $ onConnection $ \conn -> execute conn "INSERT INTO deployment.request_results(provider_id,operation_id,message,result_sequence) \
        \SELECT provider_id,operation_id,'The move was cancelled.',? FROM deployment.client_requests WHERE provider_id=? AND operation_id=?" (seqNo,p,op)
      pending <- rows "SELECT q.delivery_id,q.webhook_id,q.external_delivery_id,f.ref,f.before_commit,f.after_commit \
        \FROM local.forwarding_queue q JOIN local.forwarded_pushes f USING(provider_id,delivery_id) \
        \WHERE q.provider_id=? AND q.move_id=? AND q.acknowledged_at IS NULL ORDER BY q.arrival FOR UPDATE OF q" (p,m)
      forM_ pending $ \(d,h,key,branch,old,new) -> do
        void (receive p (Just d) h (Push key branch old new))
        change "UPDATE local.forwarding_queue SET acknowledged_at=clock_timestamp() WHERE provider_id=? AND delivery_id=?" (p,d)
      void $ onConnection $ \conn -> execute conn "UPDATE deployment.webhook_events SET cancelled_destination=destination_node \
        \FROM local.provider_handoff_source WHERE provider_id=? AND handoff_id=?" (p,ref)
      forM_ restored (recheck p)
      change "UPDATE local.authority SET mode='active',move_id=NULL WHERE provider_id=? AND move_id=?" (p,m)
      change "UPDATE local.provider_queue_state SET state='open' WHERE state='buffering'" ()
      wake
    _ -> throwE Stale

retireCancelled :: Provider -> Operation -> Tx ()
retireCancelled p op = do
  checks <- rows "SELECT queue_number,delivery_number FROM deployment.scheduled_checks WHERE provider_id=? AND operation_id=?" (p,op)
  forM_ checks $ \(key,number) -> case key :: Maybe QueueId of
    Nothing -> void $ onConnection $ \c -> execute c "UPDATE deployment.provider_branch_deployment SET retry_at=NULL \
      \WHERE provider_id=? AND delivery_generation=?" (p,number :: DeliveryNumber)
    Just k -> do
      void $ onConnection $ \c -> execute c "DELETE FROM deployment.provider_publication WHERE provider_id=? AND event_id=? AND generation<=?" (p,k,number)
      void $ onConnection $ \c -> execute c "DELETE FROM deployment.webhook_event_push WHERE provider_id=? AND event_id=? AND generation<=?" (p,k,number)
      void $ onConnection $ \c -> execute c "DELETE FROM deployment.webhook_events WHERE provider_id=? AND id=? AND generation=?" (p,k,number)

recheck :: Provider -> Text -> Tx ()
recheck p revision = do
  Only repo <- one "SELECT repository_id FROM repository.configuration JOIN repository.sources USING(provider_id,consumer_id) WHERE provider_id=? AND valid_until IS NULL" (Only p)
  void (resolveRevision repo revision)
  (key,number) <- enqueue p Nothing
  op <- allocate p "deploy" 0
  change "INSERT INTO deployment.deployments(provider_id,operation_id,generation_policy,scope,initiating_consumer_id,reviewed_revision_id) \
    \SELECT c.provider_id,?,'at_revision','fleet',c.consumer_id,r.id FROM repository.configuration c JOIN repository.sources s \
    \USING(provider_id,consumer_id) JOIN repository.revisions r ON r.repository_id=s.repository_id \
    \WHERE c.provider_id=? AND s.valid_until IS NULL AND r.commit_hash=?" (op,p,revision)
  schedule p op key number

-- Recheck the restored contents before authorising the source to push.
readyCopy :: Database -> MoveRef -> FilePath -> IO (Either Problem ())
readyCopy db (MoveRef ref revision) path = runWrite db "Verify move destination" $ do
  lockSchema
  gate "closed"
  checkCopy ref
  verified <- rows "SELECT true FROM local.authority a JOIN handoff.moves m \
    \ON (a.provider_id,a.move_id,a.installation_id)=(m.provider_id,m.id,m.destination_installation_id) \
    \JOIN local.provider_handoff_destination d USING(handoff_id) JOIN deployment.generations g ON (g.provider_id,g.id)=(m.provider_id,m.generation_id) \
    \WHERE d.restored AND d.token_hash IS NOT NULL AND d.ownership_hash IS NOT NULL AND a.mode='paused' AND d.handoff_id=? AND d.reviewed_commit=? AND g.store_path=? FOR UPDATE OF a,d" (ref,revision,path)
  unless (verified == [Only True]) (throwE Stale)

publishMove :: Database -> MoveRef -> Text -> IO (Either Problem ())
publishMove db (MoveRef ref revision) observed = runWrite db "Confirm move publication" $ do
  gate "buffering"
  unless (observed == revision) (throwE Conflict)
  change "UPDATE local.provider_handoff_source SET phase='published',operator_detail='',preparation_error='',branch_tip=? WHERE handoff_id=? AND reviewed_commit=? \
    \AND staged AND phase IN ('publishing','published')" (observed,ref,revision)

-- The caller checks DNS and the public endpoint first. The retired owner
-- can buffer notifications during the switch but cannot start work.
closeEndpoint :: Database -> MoveRef -> Receipt -> IO (Either Problem ())
closeEndpoint db (MoveRef ref revision) (Receipt p m epoch proof) = runWrite db "Close source webhooks" $ do
  Only state <- one "SELECT state FROM local.provider_queue_state FOR UPDATE" ()
  Only retired <- one "SELECT EXISTS(SELECT FROM local.authority a JOIN handoff.receipts r USING(provider_id,move_id) \
    \JOIN handoff.moves m ON (m.provider_id,m.id)=(a.provider_id,a.move_id) JOIN local.provider_handoff_source s USING(handoff_id) \
    \WHERE a.provider_id=? AND a.move_id=? AND a.mode='retired' AND s.handoff_id=? AND s.reviewed_commit=? \
    \AND s.ownership_proof=? AND r.ownership_epoch=? AND s.phase='transferred')" (p,m,ref,revision,proof,epoch)
  unless (retired && elem (state :: Text) ["buffering","closed"]) (throwE Denied)
  change "UPDATE local.provider_queue_state SET state='closed' WHERE singleton" ()

finishForwarding :: Database -> MoveRef -> IO (Either Problem ())
finishForwarding db (MoveRef ref revision) = runWrite db "Check forwarded deliveries" $ do
  gate "closed"
  found <- rows "UPDATE local.provider_handoff_source s SET drain_completed=true FROM local.authority a \
    \JOIN handoff.receipts r USING(provider_id,move_id) JOIN handoff.moves m ON (m.provider_id,m.id)=(a.provider_id,a.move_id) \
    \WHERE a.mode='retired' AND s.phase='transferred' AND s.handoff_id=m.handoff_id AND s.handoff_id=? AND s.reviewed_commit=? \
    \AND NOT EXISTS(SELECT FROM local.forwarding_queue q WHERE q.provider_id=a.provider_id AND q.move_id=a.move_id AND q.acknowledged_at IS NULL) \
    \RETURNING true" (ref,revision)
  unless (found == [Only True]) (throwE Incomplete)

-- The source only marks a stage complete after the destination has
-- verified the copied profile and checkout over authenticated SSH.
staged :: Database -> MoveRef -> Text -> IO (Either Problem ())
staged db (MoveRef ref revision) token = runWrite db "Confirm staged provider records" $ do
  gate "buffering"
  checkCopy ref
  Only digest <- one "SELECT token_hash FROM local.provider_handoff_source WHERE handoff_id=? AND reviewed_commit=? \
    \AND phase='preparing' AND deadline>clock_timestamp() FOR UPDATE" (ref,revision)
  unless (matches digest token) (throwE Denied)
  change "UPDATE local.provider_handoff_source SET staged=true,preparation_error='' WHERE handoff_id=?" (Only ref)

-- A successful local profile switch and the saved next ownership number
-- are both required before accepting notifications on the destination.
selectMove :: Database -> MoveRef -> FilePath -> Int64 -> IO (Either Problem ())
selectMove db (MoveRef ref revision) path number = runWrite db "Record the transferred generation" $ do
  lockSchema
  gate "closed"
  checkCopy ref
  (p,m,owner,op,pub,gen) <- one "SELECT m.provider_id,m.id,m.destination_installation_id,m.deployment_id,b.id,m.generation_id \
    \FROM handoff.moves m JOIN local.authority a ON (a.provider_id,a.installation_id,a.move_id,a.ownership_epoch)=\
    \(m.provider_id,m.destination_installation_id,m.id,m.next_epoch) JOIN handoff.receipts r ON (r.provider_id,r.move_id,r.ownership_epoch)=\
    \(m.provider_id,m.id,m.next_epoch) JOIN local.provider_handoff_destination d USING(handoff_id) JOIN deployment.generations g \
    \ON (g.provider_id,g.id)=(m.provider_id,m.generation_id) JOIN deployment.publications b \
    \ON (b.provider_id,b.operation_id,b.generation_id,b.proposed_revision_id)=(m.provider_id,m.deployment_id,m.generation_id,m.reviewed_revision_id) \
    \JOIN deployment.attempt_plans ap ON (ap.provider_id,ap.operation_id,ap.attempt_number,ap.plan_id)=(m.provider_id,m.deployment_id,m.attempt_number,b.plan_id) \
    \WHERE d.handoff_id=? AND d.reviewed_commit=? AND d.restored AND d.receipt_received AND NOT d.owned AND a.mode='receiving' \
    \AND r.acknowledged_at IS NOT NULL AND m.closed_at IS NULL AND g.store_path=? FOR UPDATE OF a,m,b,d" (ref,revision,path)
  Only next <- one "SELECT coalesce(max(generation_number),0)+1 FROM handoff.profile_links WHERE provider_id=? AND move_id=?" (p,m)
  unless (number == next) (throwE Conflict)
  selected p m owner op pub gen number
  change "UPDATE local.provider_handoff_destination SET owned=true WHERE handoff_id=? AND NOT owned" (Only ref)
  void $ onConnection $ \c -> execute c "DELETE FROM handoff.provider_cancelled_destination c USING handoff.installations i \
    \WHERE c.provider_id=? AND (i.provider_id,i.id)=(c.provider_id,?) AND c.node=i.server_name" (p,owner)
  void $ onConnection $ \c -> execute c "UPDATE deployment.provider_publication SET deploy_commit=proposed_commit WHERE provider_id=? \
    \AND proposed_commit=? AND deploy_commit IS NULL" (p,revision)
  void $ onConnection $ \c -> execute c "INSERT INTO deployment.provider_published_push(provider_id,repository_host,repository_id,ref,before_commit,after_commit) \
    \SELECT c.provider_id,c.git_host,h.provider_repo_id,'refs/heads/'||c.provider_branch,b.commit_hash,? FROM repository.configuration c \
    \JOIN repository.hook_registrations h USING(provider_id,provider_url) JOIN handoff.moves m USING(provider_id) \
    \JOIN repository.revisions b ON b.id=m.base_revision_id WHERE c.provider_id=? AND m.id=? AND h.provider_host=c.git_host ON CONFLICT DO NOTHING"
    (revision,p,m)
  change "UPDATE local.provider_queue_state SET state='receiving' WHERE state='closed'" ()

selected :: Provider -> Move -> Installation -> Operation -> Publication -> Generation -> Int64 -> Tx ()
selected p m owner op pub gen number = do
  change "UPDATE deployment.publications SET confirmed_at=clock_timestamp(),confirmed_revision_id=proposed_revision_id WHERE provider_id=? AND id=? AND confirmed_at IS NULL" (p,pub)
  change "INSERT INTO handoff.profile_links(provider_id,move_id,generation_number,generation_id) VALUES (?,?,?,?)" (p,m,number,gen)
  change "INSERT INTO handoff.selections(provider_id,move_id,generation_number) VALUES (?,?,?) \
    \ON CONFLICT (provider_id,move_id) DO UPDATE SET generation_number=excluded.generation_number" (p,m,number)
  recordSelection p op Nothing pub number
  step p m owner "select"

-- The source keeps retrying the final acknowledgement until the owning
-- installation commits its retirement request.
requireDrained :: Database -> MoveRef -> IO (Either Problem Text)
requireDrained db (MoveRef ref revision) = readSnapshot db "Check forwarding is complete" $ do
  Only source <- one "SELECT s.source_node FROM local.provider_handoff_source s JOIN handoff.moves m USING(handoff_id) \
    \JOIN local.authority a ON (a.provider_id,a.move_id,a.installation_id)=(m.provider_id,m.id,m.source_installation_id) \
    \JOIN handoff.receipts r ON (r.provider_id,r.move_id,r.ownership_epoch)=(m.provider_id,m.id,m.next_epoch) \
    \WHERE s.handoff_id=? AND s.reviewed_commit=? AND s.phase='transferred' AND a.mode='retired' \
    \AND EXISTS(SELECT FROM local.provider_queue_state WHERE state='closed') AND NOT EXISTS(SELECT FROM local.forwarding_queue q \
    \WHERE q.provider_id=m.provider_id AND q.move_id=m.id AND q.acknowledged_at IS NULL)" (ref,revision)
  pure source

-- The worker checks the live successor of the reviewed branch as well as
-- the local selection. A newer commit gets its own fleet deployment.
retireMove :: Database -> MoveRef -> Text -> Int64 -> Text -> FilePath -> IO (Either Problem ())
retireMove db (MoveRef ref revision) live number binding root = runWrite db "Retire old provider" $ do
  lockSchema
  Only state <- one "SELECT state FROM local.provider_queue_state FOR UPDATE" ()
  unless (number > 0) (throwE Conflict)
  found <- rows "SELECT m.provider_id,m.id,a.installation_id,m.deployment_id,m.manual,a.mode FROM local.authority a \
    \JOIN handoff.receipts r USING(provider_id,ownership_epoch) JOIN handoff.moves m ON (m.provider_id,m.id,m.next_epoch)=(r.provider_id,r.move_id,r.ownership_epoch) \
    \JOIN local.provider_handoff_destination d USING(handoff_id) JOIN repository.revisions rev ON rev.id=m.reviewed_revision_id \
    \JOIN handoff.selections s ON (s.provider_id,s.move_id)=(m.provider_id,m.id) \
    \JOIN handoff.profile_links l ON (l.provider_id,l.move_id,l.generation_number)=(s.provider_id,s.move_id,s.generation_number) \
    \JOIN deployment.publications b ON (b.provider_id,b.operation_id,b.generation_id,b.proposed_revision_id)=\
    \(m.provider_id,m.deployment_id,m.generation_id,m.reviewed_revision_id) \
    \JOIN deployment.selections chosen ON (chosen.provider_id,chosen.publication_id,chosen.generation_number)=(b.provider_id,b.id,s.generation_number) \
    \JOIN deployment.attempt_plans ap ON (ap.provider_id,ap.operation_id,ap.attempt_number,ap.plan_id)=(m.provider_id,m.deployment_id,m.attempt_number,b.plan_id) \
    \JOIN deployment.operations o ON (o.provider_id,o.id)=(m.provider_id,m.deployment_id) \
    \WHERE a.installation_id=m.destination_installation_id AND s.generation_number=? AND l.generation_id=m.generation_id \
    \AND d.handoff_id=? AND d.reviewed_commit=? AND rev.commit_hash=d.reviewed_commit AND d.receipt_received AND d.owned \
    \AND d.retirement_source IS NOT NULL AND d.retirement_destination IS NOT NULL AND r.acknowledged_at IS NOT NULL \
    \AND ((a.move_id=m.id AND m.closed_at IS NULL AND NOT d.retired) OR (a.move_id IS NULL AND m.closed_at IS NOT NULL AND d.retired)) \
    \FOR UPDATE OF a,m,d,o,b,s,l,chosen" (number,ref,revision)
  let checkBinding = do
        bindings <- rows "SELECT installation_id,checkout_path FROM local.webhook_queue_checkout FOR SHARE" ()
        unless (bindings == [(binding,root)]) (throwE Conflict)
  case found of
    [(p,m,owner,op,manual,"receiving")] | state == ("receiving" :: Text) -> do
      void $ onConnection $ \c -> execute c "INSERT INTO local.webhook_queue_checkout(installation_id,checkout_path) VALUES (?,?) ON CONFLICT DO NOTHING" (binding,root)
      checkBinding
      release p m op
      forM_ ["dns","forward","retire"] (step p m owner)
      change "UPDATE handoff.installations i SET retired_at=clock_timestamp() FROM handoff.moves m \
        \WHERE m.provider_id=? AND m.id=? AND (i.provider_id,i.id)=(m.provider_id,m.source_installation_id) AND i.retired_at IS NULL" (p,m)
      when manual $ do
        attempt@(Claim _ _ _ a n) <- startAttempt p op owner
        change "INSERT INTO deployment.attempt_inputs(provider_id,attempt_id,revision_id) SELECT provider_id,?,reviewed_revision_id \
          \FROM handoff.moves WHERE provider_id=? AND id=?" (a,p,m)
        void (event p op (Just n) "claimed")
        void (closeAttempt attempt "succeeded")
        succeedOperation p op Nothing
      change "UPDATE local.provider_handoff_destination SET owned=true,retired=true,retirement_error='' WHERE handoff_id=?" (Only ref)
      change "UPDATE local.authority SET mode='active',move_id=NULL WHERE provider_id=? AND move_id=?" (p,m)
      change "UPDATE local.provider_queue_state SET state='open' WHERE state='receiving'" ()
      change "UPDATE local.provider_worker SET check_requested=true,publisher=NULL WHERE singleton" ()
      wake
      when (live /= revision) (recheck p live)
    [(_,_,_,_,_,mode)] | (mode :: Text) == "active" && state == "open" -> checkBinding
    _ -> throwE Stale
