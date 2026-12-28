module Hostenv.Provider.DB.Reviews
  ( Connection(..), Offer(..), Decision(..), Hold, Review
  , pending, scope, compareOffers, recordConnections, resumeConnected
  , pauseForApproval, decideKey ) where

import Control.Monad (forM,forM_,unless,void,when)
import Control.Monad.Trans.Except (throwE)
import Data.List.NonEmpty (NonEmpty)
import Data.List (nub)
import Data.List.NonEmpty qualified as NE
import Data.Int (Int64)
import Data.Time (UTCTime)
import Data.Text (Text)
import Data.UUID.Types qualified as UUID
import Database.PostgreSQL.Simple (Only(..),execute)
import Database.PostgreSQL.Simple.Types (PGArray(..))
import Hostenv.Provider.DB.Internal.Claims
import Hostenv.Provider.DB.Internal.Delivery (lockScheduledClaim,releaseObsoleteKeys)
import Hostenv.Provider.DB.Internal.Connection
import Hostenv.Provider.DB.Internal.Inputs (providerLock)
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types

data Connection = Connection Text Text [Text] deriving (Eq,Show)
data Offer = Offer { host :: Text, port :: Int, algorithm :: Text, fingerprint :: Text, encoded :: Text, comparison :: Text }
data Decision = Approve | Reject | Cancel deriving Eq

pauseForApproval :: Database -> Claim -> NonEmpty Connection -> Text -> IO (Either Problem Hold)
pauseForApproval db c@(Claim p op _ _ _) connections body = runWrite db "Pause for SSH approval" $ do
  lockScheduledClaim c
  h <- waitFor p op connections
  ev <- closeAttempt c "paused"
  message p ev body
  void $ onConnection $ \conn -> execute conn
    "UPDATE deployment.webhook_events q SET waiting_for_host_key=true,ssh_hold_id=?,failure=NULL,failure_details=NULL FROM deployment.scheduled_checks s \
    \WHERE (s.provider_id,s.queue_number)=(q.provider_id,q.id) AND s.provider_id=? AND s.operation_id=?" (h,p,op)
  void $ onConnection $ \conn -> execute conn
    "UPDATE deployment.provider_branch_deployment f SET ssh_hold_id=?,status=?,details='',retry_at=NULL FROM deployment.scheduled_checks s \
    \WHERE s.provider_id=f.provider_id AND s.provider_id=? AND s.operation_id=? AND s.queue_number IS NULL" (h,body,p,op)
  releaseObsoleteKeys p
  pure h

waitFor :: Provider -> Operation -> NonEmpty Connection -> Tx Hold
waitFor p op connections = do
  let nodes = [node | Connection node _ _ <- NE.toList connections]
  unless (length nodes == length (nub nodes)) (throwE Incomplete)
  Only h <- one "INSERT INTO deployment.holds(provider_id,operation_id,reason) VALUES (?,?,'ssh') RETURNING id" (p,op)
  forM_ (zip [1::Int ..] (NE.toList connections)) $ \(position,Connection server destination args) -> do
    change "INSERT INTO deployment.waiting_connections(provider_id,hold_id,position,server_name,destination) VALUES (?,?,?,?,?)"
      (p,h,position,server,destination)
    count <- onConnection $ \conn -> execute conn
      "INSERT INTO deployment.connection_arguments(provider_id,hold_id,connection_number,position,argument) \
      \SELECT ?,?,?,n,arg FROM unnest(?::text[]) WITH ORDINALITY a(arg,n)" (p,h,position,PGArray args)
    unless (count == fromIntegral (length args)) (throwE UnexpectedRows)
  pure h

lockHold :: Provider -> Hold -> Tx Operation
lockHold p hold = do
  found <- rows "SELECT o.id FROM deployment.operations o JOIN deployment.holds h ON (h.provider_id,h.operation_id)=(o.provider_id,o.id) \
    \WHERE h.provider_id=? AND h.id=? AND h.reason='ssh' AND h.released_at IS NULL AND o.outcome IS NULL FOR NO KEY UPDATE OF o,h" (p,hold)
  case found of
    [Only op] -> pure op
    _ -> throwE Stale

connectionsFor :: Provider -> Hold -> Tx [Connection]
connectionsFor p hold = do
  connections <- rows "SELECT w.server_name,w.destination,ARRAY(SELECT a.argument FROM deployment.connection_arguments a \
    \WHERE (a.provider_id,a.hold_id,a.connection_number)=(w.provider_id,w.hold_id,w.position) ORDER BY a.position) \
    \FROM deployment.waiting_connections w WHERE w.provider_id=? AND w.hold_id=? ORDER BY w.position" (p,hold)
  pure [Connection node destination args | (node,destination,PGArray args) <- connections]

compareOffer :: Provider -> Hold -> Connection -> [Text] -> Offer -> Tx Review
compareOffer p hold connection@(Connection node _ _) comparisons offer = do
  op <- lockHold p hold
  connections <- connectionsFor p hold
  unless (connection `elem` connections) (throwE Stale)
  void $ onConnection $ \c -> execute c
    "INSERT INTO deployment.ssh_endpoints(provider_id,server_name,hostname,port) VALUES (?,?,?,?) ON CONFLICT DO NOTHING"
    (p,node,offer.host,offer.port)
  Only endpoint <- one "SELECT id FROM deployment.ssh_endpoints WHERE provider_id=? AND server_name=? AND hostname=? AND port=? FOR UPDATE"
    (p,node,offer.host,offer.port)
  void $ onConnection $ \c -> execute c
    "INSERT INTO deployment.ssh_host_keys(provider_id,endpoint_id,algorithm,fingerprint,public_key) VALUES (?,?,?,?,?) ON CONFLICT DO NOTHING"
    (p,endpoint :: Endpoint,offer.algorithm,offer.fingerprint,offer.encoded)
  Only key <- one "SELECT id FROM deployment.ssh_host_keys WHERE provider_id=? AND endpoint_id=? AND algorithm=? AND fingerprint=? AND public_key=?"
    (p,endpoint,offer.algorithm,offer.fingerprint,offer.encoded)
  previous <- rows "SELECT r.id,r.subject_digest=decode(?,'hex') AND sk.id=?,encode(r.subject_digest,'hex')=ANY(?::text[]) FROM deployment.reviews r \
    \JOIN deployment.ssh_reviews sr ON (sr.provider_id,sr.review_id)=(r.provider_id,r.id) \
    \JOIN deployment.ssh_host_keys sk ON (sk.provider_id,sk.id)=(sr.provider_id,sr.host_key_id) \
    \JOIN deployment.ssh_endpoints e ON (e.provider_id,e.id)=(sk.provider_id,sk.endpoint_id) \
    \WHERE r.provider_id=? AND r.hold_id=? AND e.server_name=? AND sr.superseded_at IS NULL FOR UPDATE OF sr"
    (offer.comparison,key :: HostKeyId,PGArray comparisons,p,hold,node)
  forM_ [r | (r,_,False) <- previous] $ \review -> do
        change "UPDATE deployment.ssh_reviews SET superseded_at=clock_timestamp() WHERE provider_id=? AND review_id=? AND superseded_at IS NULL" (p,review)
        void $ onConnection $ \c -> execute c "UPDATE deployment.ssh_approvals SET withdrawn_at=clock_timestamp() WHERE provider_id=? AND review_id=? AND withdrawn_at IS NULL" (p,review)
  case [r | (r,True,_) <- previous] of
    [review] -> pure review
    [] -> do
      Only review <- one "INSERT INTO deployment.reviews(provider_id,hold_id,subject_digest) VALUES (?,?,decode(?,'hex')) RETURNING id" (p,hold,offer.comparison)
      change "INSERT INTO deployment.ssh_reviews(provider_id,review_id,host_key_id) VALUES (?,?,?)" (p,review,key)
      void (event p op Nothing "observed")
      pure review
    _ -> throwE UnexpectedRows

decideKey :: Database -> Text -> Hold -> Review -> Text -> Decision -> IO (Either Problem ())
decideKey db session hold review digest decision = runWrite db "Decide SSH approval" $ do
  p <- providerLock
  decide p session hold review digest decision

decide :: Provider -> Text -> Hold -> Review -> Text -> Decision -> Tx ()
decide p session hold review digest decision = do
  sessions <- rows "SELECT s.user_id FROM identity.sessions s JOIN identity.provider_memberships m USING(user_id) \
    \JOIN identity.users u ON u.id=s.user_id WHERE m.provider_id=? AND m.role='admin' AND s.session_key=? \
    \AND s.revoked_at IS NULL AND s.expires_at>clock_timestamp() AND u.disabled_at IS NULL FOR SHARE OF s,m,u" (p,session)
  actor <- case sessions of
    [Only person] -> pure person
    _ -> throwE Denied
  op <- lockHold p hold
  current <- rows "SELECT r.id FROM deployment.reviews r JOIN deployment.ssh_reviews sr ON (sr.provider_id,sr.review_id)=(r.provider_id,r.id) \
    \WHERE r.provider_id=? AND r.hold_id=? AND r.id=? AND r.subject_digest=decode(?,'hex') AND sr.superseded_at IS NULL \
    \AND NOT EXISTS (SELECT FROM deployment.review_decisions d WHERE (d.provider_id,d.review_id)=(r.provider_id,r.id)) FOR UPDATE OF sr"
    (p,hold,review,digest)
  unless (current == [Only review]) (throwE Stale)
  let (value,label) = case decision of
        Approve -> ("approve","approved")
        Reject -> ("reject","rejected")
        Cancel -> ("cancel","cancelled")
  change "INSERT INTO deployment.review_decisions(provider_id,review_id,user_id,decision) VALUES (?,?,?,?)" (p,review,actor,value :: Text)
  when (decision == Approve) $
    change "INSERT INTO deployment.ssh_approvals(provider_id,review_id) VALUES (?,?)" (p,review)
  void (actorEvent p op Nothing label (Just actor))

release :: Provider -> Operation -> Hold -> Tx ()
release p op hold = do
  (_,seqNo) <- event p op Nothing "released"
  change "UPDATE deployment.holds SET released_at=clock_timestamp(),resolution_sequence=? WHERE provider_id=? AND id=? AND released_at IS NULL" (seqNo,p,hold)
  wake
  void $ onConnection $ \c -> execute c "UPDATE deployment.provider_branch_deployment SET retry_at=now(),ssh_hold_id=NULL,status='Fleet deployment queued',details='' WHERE provider_id=? AND ssh_hold_id=?" (p,hold)
  void $ onConnection $ \c -> execute c "UPDATE deployment.webhook_events SET available_at=now(),waiting_for_host_key=false,ssh_hold_id=NULL WHERE provider_id=? AND ssh_hold_id=?" (p,hold)

pending :: Database -> IO (Either Problem [(Hold,Maybe Int64,Text,[Connection])])
pending db = readSnapshot db "Read outstanding SSH checks" $ do
  jobs <- rows "SELECT h.provider_id,h.id,e.id,coalesce('Request ' || r.public_request_id,'Project ' || k.org || '/' || k.project,'Fleet deployment from ' || c.provider_branch) \
    \FROM deployment.holds h JOIN repository.configuration c USING(provider_id) \
    \LEFT JOIN deployment.client_requests r ON (r.provider_id,r.operation_id)=(h.provider_id,h.operation_id) \
    \LEFT JOIN deployment.webhook_events e ON (e.provider_id,e.ssh_hold_id)=(h.provider_id,h.id) \
    \LEFT JOIN public.projects k ON (k.provider_id,k.id)=(e.provider_id,e.project_id) \
    \WHERE h.reason='ssh' AND h.released_at IS NULL ORDER BY h.id" ()
  forM jobs $ \(p,h,key,name) -> (h,key,name,) <$> connectionsFor p h

scope :: Database -> Connection -> IO (Either Problem [Text])
scope db conn = readSnapshot db "Read SSH review scope" $ do
  Only p <- one "SELECT provider_id FROM repository.configuration" ()
  map holdName <$> affected p conn

holdName :: Hold -> Text
holdName (Hold ident) = UUID.toText ident

affected :: Provider -> Connection -> Tx [Hold]
affected p (Connection node destination args) = map fromOnly <$> rows
  "SELECT h.id FROM deployment.holds h JOIN deployment.waiting_connections w ON (w.provider_id,w.hold_id)=(h.provider_id,h.id) \
  \WHERE h.provider_id=? AND h.reason='ssh' AND h.released_at IS NULL AND w.server_name=? AND w.destination=? \
  \AND ARRAY(SELECT a.argument::text FROM deployment.connection_arguments a WHERE (a.provider_id,a.hold_id,a.connection_number)=\
  \(w.provider_id,w.hold_id,w.position) ORDER BY a.position)=?::text[] ORDER BY h.id"
  (p,node,destination,PGArray args)

-- Recheck the entire signed set under the provider lock. An administrator
-- can also compare a server before its first deployment.
compareOffers :: Database -> Connection -> [Text] -> NonEmpty Offer -> Maybe (Text,Text) -> IO (Either Problem ())
compareOffers db conn expected offered decision = runWrite db "Review SSH host keys" $ do
  p <- providerLock
  holds <- affected p conn
  unless (map holdName holds == expected) (throwE Stale)
  let offers = NE.toList offered
      comparisons = map (.comparison) offers
      check h = do
        reviews <- forM offers $ \offer -> (offer.comparison,) <$> compareOffer p h conn comparisons offer
        forM_ decision $ \(session,digest) -> case lookup digest reviews of
          Just r -> decide p session h r digest Approve
          Nothing -> throwE Stale
  case (holds,decision) of
    ([],Just _) -> do
      op <- allocate p "check" 0
      void (event p op Nothing "accepted")
      h <- waitFor p op (pure conn)
      check h
      release p op h
      succeedOperation p op Nothing
    _ -> mapM_ check holds

-- Some connections were already trusted when the worker stopped.
-- Require a fresh successful sign-in for every original connection.
resumeConnected :: Database -> Hold -> [Connection] -> IO (Either Problem ())
resumeConnected db h observed = runWrite db "Resume SSH deployment" $ do
  p <- providerLock
  op <- lockHold p h
  original <- connectionsFor p h
  unless (not (null original) && observed == original) (throwE Stale)
  Only denied <- one "SELECT EXISTS(SELECT FROM deployment.reviews r JOIN deployment.ssh_reviews s ON (s.provider_id,s.review_id)=(r.provider_id,r.id) \
    \WHERE r.provider_id=? AND r.hold_id=? AND s.superseded_at IS NULL AND NOT EXISTS (SELECT FROM deployment.ssh_approvals a \
    \JOIN deployment.review_decisions d USING(provider_id,review_id) JOIN deployment.ssh_reviews accepted USING(provider_id,review_id) \
    \JOIN deployment.ssh_host_keys k ON (k.provider_id,k.id)=(accepted.provider_id,accepted.host_key_id) \
    \JOIN deployment.ssh_host_keys offered ON (offered.provider_id,offered.endpoint_id)=(k.provider_id,k.endpoint_id) \
    \JOIN deployment.reviews subject ON (subject.provider_id,subject.id)=(a.provider_id,a.review_id) WHERE subject.hold_id=r.hold_id \
    \AND subject.provider_id=r.provider_id AND offered.id=s.host_key_id AND d.decision='approve' AND a.withdrawn_at IS NULL AND accepted.superseded_at IS NULL))" (p,h)
  when denied (throwE Denied)
  release p op h

recordConnections :: Database -> [Text] -> [Text] -> IO (Either Problem [(Text,UTCTime)])
recordConnections db addresses connected = runWrite db "Record SSH connections" $ do
  void $ onConnection $ \c -> execute c
    "INSERT INTO local.provider_ssh_success SELECT addr,clock_timestamp() FROM unnest(?::text[]) addr \
    \ON CONFLICT (connection) DO UPDATE SET checked_at=excluded.checked_at" (Only (PGArray (nub connected)))
  rows "SELECT connection,checked_at FROM local.provider_ssh_success WHERE connection=ANY(?::text[])" (Only (PGArray addresses))
