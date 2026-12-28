module Hostenv.Provider.DB.Internal.Inputs where

import Control.Monad (unless, void, when)
import Control.Monad.Trans.Except (throwE)
import Crypto.Hash (Digest, SHA256, hash)
import Data.Aeson qualified as A
import Data.ByteArray (convert)
import Data.ByteString (ByteString)
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Database.PostgreSQL.Simple hiding (commit)
import Database.PostgreSQL.Simple.ToField (ToField(..))
import Database.PostgreSQL.Simple.ToRow (ToRow(..))
import Database.PostgreSQL.Simple.Types (PGArray(..))
import Hostenv.Provider.Protocol.V1 qualified as V
import Hostenv.Provider.Reservations (validProfileName)
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types
import Hostenv.Provider.DB.Internal.Preparations

data Inputs = Inputs { url :: Text, branch :: Text, revision :: Text, task :: V.Task }

-- The wire protocol permits different spellings of the same JSON object.
-- Keep the original task, including the spelling of a review name, in order.
digestFor :: Inputs -> ByteString
digestFor (Inputs url branch revision task) =
  convert (hash (BL.toStrict (A.encode (map A.String [url,branch,revision] <> fields))) :: Digest SHA256)
  where
    fields = case task of
      V.Prepare -> ["Prepare"]
      V.Preview t -> "Preview" : target t
      V.PrepareReview t -> "PrepareReview" : target t
      V.Deploy name t -> "Deploy" : A.toJSON name : target t
      V.Update preview names -> ["Update",A.Bool preview,A.toJSON names]
    target V.Fleet = ["Fleet"]
    target (V.Server n) = ["Server",A.String n]
    target (V.Environment name server) = ["Environment",A.String name,A.toJSON server]

valid :: RequestId -> Inputs -> Bool
valid (RequestId key) input =
  validProfileName key && T.length key <= 128 &&
  T.length input.revision `elem` [40,64] && T.all (\c -> T.any (== c) "0123456789abcdef") input.revision &&
  case input.task of
    V.Prepare -> True
    V.PrepareReview t -> target t
    V.Preview t -> target t
    V.Deploy name t -> maybe True V.validGeneration name && target t
    V.Update _ names -> all validProfileName names
  where
    target t = V.targetFor (V.scope t) == Right t

data RequestRow = RequestRow
  { provider :: Provider, operation :: Operation, request :: RequestId, person :: Person
  , input :: Revision, digest :: ByteString, account :: Account, source :: Source, name :: Maybe Text }

instance ToRow RequestRow where
  toRow r = [toField r.provider,toField r.operation,toField r.request,toField r.person,
             toField r.input,toField (Binary r.digest),toField r.account,toField r.source,toField r.name]

administrator :: Provider -> Login -> Tx (Person,Account)
administrator p login = do
  admin <- rows "SELECT a.user_id,a.id FROM identity.accounts a JOIN identity.users u ON u.id=a.user_id \
                \JOIN identity.provider_memberships m ON m.user_id=u.id WHERE a.login_number=? \
                \AND m.provider_id=? AND m.role='admin' AND u.disabled_at IS NULL FOR SHARE OF a,u,m" (login,p)
  case admin of
    [ids] -> pure ids
    _ -> throwE Denied

providerLock :: Tx Provider
providerLock = do
  intake
  fromOnly <$> one "SELECT p.id FROM repository.providers p JOIN repository.configuration c \
                   \ON c.provider_id=p.id FOR NO KEY UPDATE OF p" ()

resolveRevision :: Repository -> Text -> Tx Revision
resolveRevision repo hashText = do
  void $ onConnection $ \c -> execute c
    "INSERT INTO repository.revisions(repository_id,commit_hash) VALUES (?,?) \
    \ON CONFLICT (repository_id,commit_hash) DO NOTHING" (repo,hashText)
  fromOnly <$> one "SELECT id FROM repository.revisions WHERE repository_id=? AND commit_hash=?" (repo,hashText)

submit :: Login -> RequestId -> Inputs -> Selection -> Tx Submission
submit login key inputs selected = do
  unless (valid key inputs) (throwE Incomplete)
  p <- providerLock
  (user,accountId) <- administrator p login
  let submissionDigest = digestFor inputs
  previous <- rows "SELECT operation_id,user_id=? AND request_digest=? FROM deployment.client_requests \
                   \WHERE provider_id=? AND public_request_id=?" (user,Binary submissionDigest,p,key)
  case previous of
    [(op,True)] -> pure (Replayed op)
    [] -> do
      (sourceId,repo) <- one "SELECT s.id,s.repository_id FROM repository.configuration c \
        \JOIN repository.sources s USING(provider_id,consumer_id) JOIN repository.consumers k \
        \ON (k.provider_id,k.id)=(s.provider_id,s.consumer_id) WHERE k.kind='provider' \
        \AND c.provider_id=? AND s.valid_until IS NULL AND c.provider_url=s.clone_url AND c.provider_branch=s.branch \
        \AND s.clone_url=? AND s.branch=? FOR SHARE OF s" (p,inputs.url,inputs.branch)
      rev <- resolveRevision repo inputs.revision
      let (kind,name) = case inputs.task of
            V.Deploy saved _ -> ("deploy",saved)
            V.Prepare -> ("prepare",Nothing)
            V.PrepareReview _ -> ("prepare",Nothing)
            V.Preview _ -> ("preview",Nothing)
            V.Update{} -> ("update",Nothing)
      pin <- traverse (resolvePin p rev inputs.branch selected) name
      op <- allocate p kind 10
      change "INSERT INTO deployment.client_requests(provider_id,operation_id,public_request_id,user_id,\
             \submitted_revision_id,request_digest,account_id,source_id,requested_generation_name) VALUES (?,?,?,?,?,?,?,?,?)"
             RequestRow{provider=p,operation=op,request=key,person=user,input=rev,
                        digest=submissionDigest,account=accountId,source=sourceId,name=name}
      saveTask p op rev inputs.task pin
      void (actorEvent p op Nothing "accepted" (Just user))
      wake
      pure (Created op)
    _ -> throwE Conflict

saveTask :: Provider -> Operation -> Revision -> V.Task -> Maybe Pin -> Tx ()
saveTask p op rev task pin = case task of
  V.Prepare -> pure ()
  V.PrepareReview t -> preview t
  V.Preview t -> preview t
  V.Update flag names -> do
    change "INSERT INTO deployment.update_requests(provider_id,operation_id,preview) VALUES (?,?,?)" (p,op,flag)
    count <- onConnection $ \c -> execute c
      "INSERT INTO deployment.update_inputs(provider_id,operation_id,position,input_name) \
      \SELECT ?,?,n,name FROM unnest(?::text[]) WITH ORDINALITY i(name,n)" (p,op,PGArray names)
    unless (count == fromIntegral (length names)) (throwE UnexpectedRows)
    void $ onConnection $ \c -> execute c
      "INSERT INTO deployment.project_updates(provider_id,operation_id,project_id) \
      \SELECT provider_id,?,id FROM repository.projects WHERE provider_id=? AND retired_at IS NULL \
      \AND (? OR flake_input=ANY(?::text[]))" (op,p,null names,PGArray names)
  V.Deploy _ target -> do
    let scope = case target of
          V.Fleet -> "fleet"
          V.Server _ -> "servers"
          V.Environment{} -> "profile"
    change "INSERT INTO deployment.deployments(provider_id,operation_id,generation_policy,scope,reviewed_revision_id) \
           \VALUES (?,?,CASE WHEN ? THEN 'at_revision' ELSE 'exact' END,?,?)"
           (p,op,isNothing pin,scope :: Text,if isNothing pin then Just rev else Nothing)
    mapM_ (acceptPin p op rev) pin
    case target of
      V.Fleet -> pure ()
      V.Server server -> change "INSERT INTO deployment.requested_servers(provider_id,deployment_id,server_name) VALUES (?,?,?)" (p,op,server)
      V.Environment profile node ->
        change "INSERT INTO deployment.requested_profiles(provider_id,deployment_id,profile_name,expected_server_name) \
               \VALUES (?,?,?,?)" (p,op,profile,node)
  where
    preview t = do
      let (node,profile) = case t of
            V.Fleet -> (Nothing,Nothing)
            V.Server n -> (Just n,Nothing)
            V.Environment name n -> (n,Just name)
      change "INSERT INTO deployment.previews(provider_id,operation_id,server_name,profile_name) VALUES (?,?,?,?)"
             (p,op,node,profile)

-- Reconstruct from the historical source. A current checkout or a same-hash
-- revision in some other repository cannot stand in for the submitted input.
decodeWork :: Provider -> Operation -> Tx (RequestId,Revision,Text,V.Task,Maybe Text)
decodeWork p op = do
  work <- rows "SELECT c.public_request_id,s.clone_url,s.branch,r.id,r.commit_hash,o.kind,c.request_digest,c.requested_generation_name \
    \FROM deployment.client_requests c JOIN deployment.operations o ON (o.provider_id,o.id)=(c.provider_id,c.operation_id) \
    \JOIN repository.configuration cfg ON cfg.provider_id=c.provider_id JOIN repository.sources s \
    \ON (s.provider_id,s.id,s.consumer_id)=(c.provider_id,c.source_id,cfg.consumer_id) \
    \JOIN repository.consumers k ON (k.provider_id,k.id)=(s.provider_id,s.consumer_id) AND k.kind='provider' \
    \JOIN repository.revisions r ON (r.id,r.repository_id)=(c.submitted_revision_id,s.repository_id) \
    \WHERE c.provider_id=? AND c.operation_id=? AND s.clone_url IS NOT NULL" (p,op)
  (key,url,branch,rev,commit,kind,Binary stored,name) <- case work of
    [row] -> pure row
    _ -> broken "Check the request source and the submitted revision in its original repository."
  previews <- rows "SELECT server_name,profile_name FROM deployment.previews WHERE provider_id=? AND operation_id=?" (p,op)
  updates <- rows "SELECT preview,ARRAY(SELECT input_name::text FROM deployment.update_inputs i WHERE \
    \(i.provider_id,i.operation_id)=(u.provider_id,u.operation_id) ORDER BY position) FROM deployment.update_requests u \
    \WHERE provider_id=? AND operation_id=?" (p,op)
  deploys <- rows "SELECT d.initiating_consumer_id IS NULL,d.scope,d.generation_policy,d.reviewed_revision_id,g.store_path,t.profile_name,t.expected_server_name,\
    \ARRAY(SELECT server_name::text FROM deployment.requested_servers s WHERE (s.provider_id,s.deployment_id)=(d.provider_id,d.operation_id)) \
    \FROM deployment.deployments d LEFT JOIN deployment.requested_profiles t \
    \ON (t.provider_id,t.deployment_id)=(d.provider_id,d.operation_id) LEFT JOIN deployment.pinned_generations b \
    \ON (b.provider_id,b.deployment_id)=(d.provider_id,d.operation_id) LEFT JOIN deployment.generations g \
    \ON (g.provider_id,g.id)=(b.provider_id,b.generation_id) WHERE d.provider_id=? AND d.operation_id=?" (p,op)
  (task,pin) <- case (kind :: Text,name,previews,updates,deploys) of
    ("prepare",Nothing,[],[],[]) -> pure (V.Prepare,Nothing)
    ("prepare",Nothing,[t],[],[]) -> pure (V.PrepareReview (target t),Nothing)
    ("preview",Nothing,[t],[],[]) -> pure (V.Preview (target t),Nothing)
    ("update",Nothing,[],[(flag,PGArray names)],[]) -> pure (V.Update flag names,Nothing)
    ("deploy",_,[],[],[(True,scope,policy,reviewed,path,profile,node,PGArray servers)]) -> do
      t <- case (scope :: Text,profile,node,servers) of
        ("profile",Just value,_,[]) -> pure (V.Environment value node)
        ("servers",Nothing,Nothing,[server]) -> pure (V.Server server)
        ("fleet",Nothing,Nothing,[]) -> pure V.Fleet
        _ -> broken "Compare requested_profiles and requested_servers with the authorised scope."
      case (name,policy :: Text,reviewed,path) of
        (Nothing,"at_revision",Just r,_) | rev == r -> pure ()
        (Just label,"exact",Nothing,Just store) -> checkPin p op rev label store
        _ -> broken "Compare the generation policy, pin and submitted revision."
      pure (V.Deploy name t,path)
    _ -> broken "Check the operation kind and its request details."
  let input = Inputs url branch commit task
  when (not (valid key input) || stored /= digestFor input) $
    broken "The saved inputs differ from the authorised request."
  pure (key,rev,commit,task,pin)
  where
    broken message = throwE (Broken p op (message <> " Compare the original review or backup before resuming."))
    target (Nothing,Nothing) = V.Fleet
    target (Just n,Nothing) = V.Server n
    target (n,Just value) = V.Environment value n
