module Hostenv.Provider.DB.HandoffManifest (save,load,history,queued) where

import Control.Monad (forM_,unless,void)
import Control.Monad.Trans.Except (throwE)
import Crypto.Hash (Digest,SHA256,hashlazy)
import Data.Aeson qualified as A
import Data.ByteArray (convert)
import Data.ByteString (ByteString)
import Data.Int (Int64)
import Data.Text (Text)
import Data.Text qualified as T
import Database.PostgreSQL.Simple (Only(..),execute)
import Hostenv.Provider.DB.Internal.History (readProgress)
import Hostenv.Provider.DB.Internal.Inputs (decodeWork)
import Hostenv.Provider.DB.Internal.Preparations (generation)
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types
import Hostenv.Provider.GenerationTransfer qualified as Transfer
import Hostenv.Provider.Progress qualified as E

save :: Provider -> Move -> Transfer.Manifest -> Tx ()
save p m manifest = do
  let d = Transfer.describe manifest
      store = generation p . T.pack
      index = zip [1::Int ..]
  forM_ d.links $ \(number,path) -> do
    gen <- store path
    change "INSERT INTO handoff.profile_links(provider_id,move_id,generation_number,generation_id) VALUES (?,?,?,?)" (p,m,number,gen)
  forM_ d.current $ \number ->
    change "INSERT INTO handoff.selections(provider_id,move_id,generation_number) VALUES (?,?,?)" (p,m,number)
  forM_ (index d.reviews) $ \(n,(path,prior,inputs)) -> do
    gen <- store path
    selected <- traverse store prior
    change "INSERT INTO handoff.prepared_inputs(provider_id,move_id,generation_id,selected_id,inputs_path,position) VALUES (?,?,?,?,?,?)"
      (p,m,gen,selected,inputs,n)
  forM_ (index d.files) $ \(n,(path,original)) ->
    change "INSERT INTO handoff.starting_files(provider_id,move_id,path,original_hash,position) VALUES (?,?,?,?,?)" (p,m,path,original,n)
  forM_ (index d.waiting) $ \(n,path) -> do
    gen <- store path
    change "INSERT INTO handoff.generations(provider_id,move_id,generation_id,purpose,position) VALUES (?,?,?,'requested',?)" (p,m,gen,n)
  void $ onConnection $ \c -> execute c
    "INSERT INTO handoff.generations(provider_id,move_id,generation_id,purpose) \
    \SELECT provider_id,move_id,generation_id,'prepared' FROM handoff.prepared_inputs WHERE provider_id=? AND move_id=? \
    \UNION SELECT provider_id,move_id,generation_id,'retained' FROM handoff.profile_links WHERE provider_id=? AND move_id=? \
    \UNION SELECT provider_id,move_id,generation_id,'selected' FROM handoff.profile_links JOIN handoff.selections \
    \USING(provider_id,move_id,generation_number) WHERE provider_id=? AND move_id=?" (p,m,p,m,p,m)
  restored <- load p m
  unless (restored == manifest) (throwE Conflict)

load :: Provider -> Move -> Tx Transfer.Manifest
load p m = do
  Only proposed <- one "SELECT g.store_path FROM handoff.moves m JOIN deployment.generations g \
    \ON (g.provider_id,g.id)=(m.provider_id,m.generation_id) WHERE m.provider_id=? AND m.id=?" (p,m)
  links <- rows "SELECT l.generation_number,g.store_path FROM handoff.profile_links l JOIN deployment.generations g \
    \ON (g.provider_id,g.id)=(l.provider_id,l.generation_id) WHERE l.provider_id=? AND l.move_id=? ORDER BY l.generation_number DESC" (p,m)
  selected <- one "SELECT (SELECT generation_number FROM handoff.selections WHERE provider_id=? AND move_id=?)" (p,m)
  prepared <- rows "SELECT g.store_path,s.store_path,i.inputs_path FROM handoff.prepared_inputs i JOIN deployment.generations g \
    \ON (g.provider_id,g.id)=(i.provider_id,i.generation_id) LEFT JOIN deployment.generations s \
    \ON (s.provider_id,s.id)=(i.provider_id,i.selected_id) WHERE i.provider_id=? AND i.move_id=? ORDER BY i.position" (p,m)
  required <- rows "SELECT g.store_path FROM handoff.generations l JOIN deployment.generations g \
    \ON (g.provider_id,g.id)=(l.provider_id,l.generation_id) WHERE l.provider_id=? AND l.move_id=? AND l.purpose='requested' ORDER BY l.position" (p,m)
  files <- rows "SELECT path,original_hash FROM handoff.starting_files WHERE provider_id=? AND move_id=? ORDER BY position" (p,m)
  let description = Transfer.Description [(fromIntegral n,path) | (n :: Int64,path) <- links]
        (fromIntegral <$> (fromOnly selected :: Maybe Int64)) prepared (map fromOnly required) proposed files
  maybe (throwE Incomplete) pure (Transfer.reviewedManifest description)

history :: Provider -> Tx (ByteString,[E.ProgressEvent],[FilePath])
history p = do
  events <- reverse <$> readProgress p (flip (:)) []
  -- A repeated preparation of the same store has its own public name.
  -- Resolve each name against the request's accepted or published review
  -- just as the worker does. The move retains the actual pinned path.
  waiting <- rows "SELECT c.operation_id FROM deployment.client_requests c JOIN deployment.operations o \
    \ON (c.provider_id,c.operation_id)=(o.provider_id,o.id) WHERE o.provider_id=? AND o.outcome IS NULL AND requested_generation_name IS NOT NULL" (Only p)
  forM_ waiting $ \(Only op) -> void (decodeWork p op)
  requested <- rows "SELECT requested_generation FROM deployment.provider_publication WHERE provider_id=? AND requested_generation IS NOT NULL \
    \UNION SELECT g.store_path FROM deployment.operations o JOIN deployment.pinned_generations b ON (b.provider_id,b.deployment_id)=(o.provider_id,o.id) \
    \JOIN deployment.generations g ON (g.provider_id,g.id)=(b.provider_id,b.generation_id) WHERE o.provider_id=? AND o.outcome IS NULL \
    \AND NOT EXISTS(SELECT FROM handoff.moves m WHERE (m.provider_id,m.deployment_id)=(o.provider_id,o.id) AND m.closed_at IS NULL)" (p,p)
  pure (convert (hashlazy (A.encode events) :: Digest SHA256),events,map fromOnly requested)

queued :: Provider -> Tx [Text]
queued p = map fromOnly <$> rows
  "WITH pub AS (SELECT * FROM deployment.provider_publication WHERE provider_id=?), \
  \fleet AS (SELECT * FROM deployment.provider_branch_deployment WHERE provider_id=?) \
  \SELECT base_commit FROM pub UNION SELECT proposed_commit FROM pub UNION SELECT deploy_commit FROM pub WHERE deploy_commit IS NOT NULL \
  \UNION SELECT r.commit_hash FROM deployment.client_requests c JOIN deployment.operations o ON (c.provider_id,c.operation_id)=(o.provider_id,o.id) \
  \JOIN repository.revisions r ON r.id=c.submitted_revision_id WHERE o.provider_id=? AND o.outcome IS NULL \
  \UNION SELECT attempted_commit FROM fleet WHERE attempted_commit IS NOT NULL UNION SELECT seen_commit FROM fleet WHERE seen_commit<>''" (p,p,p)
