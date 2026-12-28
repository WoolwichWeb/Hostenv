module Hostenv.Provider.DB.Internal.Preparations where

import Control.Monad (unless, void)
import Control.Monad.Trans.Except (throwE)
import Data.List (sortOn)
import Data.Text (Text)
import Data.Text qualified as T
import Database.PostgreSQL.Simple hiding (commit)
import Database.PostgreSQL.Simple.Types (PGArray(..))
import Hostenv.Provider.Generation qualified as G
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types
import System.FilePath (takeFileName)

data Selection = Selected FilePath | Reviewed G.Preparation | Absent | LookupFailed Text
data Pin = Pin Generation (Maybe PreparationId)

generation :: Provider -> Text -> Tx Generation
generation p path = do
  void $ onConnection $ \c -> execute c
    "INSERT INTO deployment.generations(provider_id,store_path,entry_point) VALUES (?,?,'deploy') \
    \ON CONFLICT (provider_id,store_path) DO NOTHING" (p,path)
  fromOnly <$> one "SELECT id FROM deployment.generations WHERE provider_id=? AND store_path=?" (p,path)

-- Compare both ordered lists. A file can occur in either or both and a
-- missing original file still has an input position.
matches :: Provider -> PreparationId -> G.Preparation -> Tx Bool
matches p review saved = do
  meta <- rows "SELECT g.store_path,prior.store_path,r.checkout_status FROM deployment.preparations r \
    \JOIN deployment.generations g ON (g.provider_id,g.id)=(r.provider_id,r.generation_id) \
    \LEFT JOIN deployment.generations prior ON (prior.provider_id,prior.id)=(r.provider_id,r.starting_generation_id) \
    \WHERE r.provider_id=? AND r.id=?" (p,review)
  files <- rows "SELECT path,encode(original_hash,'hex'),input_position,publication_position \
                \FROM deployment.preparation_files WHERE provider_id=? AND preparation_id=?" (p,review)
  let inputs = sortOn fst [(i,(path,h)) | (path,h,Just i,_) <- files]
      published = sortOn fst [(i,path) | (path,_,_,Just i) <- files]
  pure (meta == [(saved.store,saved.selected,saved.revision)] &&
        not (null inputs) && inputs == zip [1::Int ..] saved.hashes &&
        published == zip [1::Int ..] saved.files)

resolvePin :: Provider -> Revision -> Text -> Selection -> Text -> Tx Pin
resolvePin p rev branch selected label = do
  locked <- rows "SELECT id FROM deployment.preparations WHERE provider_id=? AND public_name=? FOR UPDATE" (p,label)
  case (locked,selected) of
    (_,LookupFailed problem) -> throwE (SelectionFailed problem)
    ([Only review],Reviewed saved) -> do
      open <- rows "SELECT generation_id FROM deployment.preparations \
        \WHERE provider_id=? AND id=? AND starting_revision_id=? AND branch=? AND consumed_at IS NULL \
        \AND withdrawn_at IS NULL AND (expires_at IS NULL OR clock_timestamp()<expires_at)" (p,review,rev,branch)
      same <- matches p review saved
      case open of
        [Only gen] | same -> pure (Pin gen (Just review))
        _ -> throwE ExpiredReview
    (_,Selected path) -> do
      let basename = label == T.pack (takeFileName path)
      Only published <- one "SELECT EXISTS (SELECT FROM deployment.published_preparations \
        \WHERE provider_id=? AND (public_name=? OR ?) AND store_path=? AND confirmed_revision_id=?)" (p,label,basename,path,rev)
      unless (published || (null locked && basename)) (throwE ExpiredReview)
      gen <- generation p (T.pack path)
      pure (Pin gen Nothing)
    _ -> throwE ExpiredReview

acceptPin :: Provider -> Operation -> Revision -> Pin -> Tx ()
acceptPin p op rev (Pin gen acceptance) = do
  change "INSERT INTO deployment.pinned_generations(provider_id,deployment_id,generation_id) VALUES (?,?,?)" (p,op,gen)
  case acceptance of
    Nothing -> pure ()
    Just review -> do
      result <- rows "UPDATE deployment.preparations SET accepting_operation_id=?,consumed_at=clock_timestamp() \
        \WHERE provider_id=? AND id=? AND starting_revision_id=? AND generation_id=? AND consumed_at IS NULL \
        \AND withdrawn_at IS NULL AND (expires_at IS NULL OR clock_timestamp()<expires_at) RETURNING id"
        (op,p,review,rev,gen)
      unless (result == [Only review]) (throwE ExpiredReview)

checkPin :: Provider -> Operation -> Revision -> Text -> Text -> Tx ()
checkPin p op rev label path = do
  decisions <- rows "SELECT r.accepting_operation_id=? AND r.starting_revision_id=?, \
    \EXISTS (SELECT FROM deployment.published_preparations published WHERE published.provider_id=r.provider_id \
    \AND published.public_name=r.public_name AND published.confirmed_revision_id=?) \
    \FROM deployment.preparations r JOIN deployment.generations g ON (g.provider_id,g.id)=(r.provider_id,r.generation_id) \
    \WHERE r.provider_id=? AND r.public_name=? AND g.store_path=?" (op,rev,rev,p,label,path)
  unless (label == T.pack (takeFileName (T.unpack path)) ||
          any (\(accepted,published) -> accepted == Just True || published) decisions) $
    throwE (Broken p op "Compare the pinned generation with the accepted or published review before resuming.")

saveReview :: Claim -> G.Preparation -> Tx Text
saveReview (Claim p op _ _ _) saved = do
  (rev,branch,commit) <- one "SELECT c.submitted_revision_id,s.branch,r.commit_hash FROM deployment.client_requests c \
    \JOIN deployment.operations o ON (o.provider_id,o.id)=(c.provider_id,c.operation_id) \
    \JOIN repository.sources s ON (s.provider_id,s.id)=(c.provider_id,c.source_id) \
    \JOIN repository.revisions r ON (r.repository_id,r.id)=(s.repository_id,c.submitted_revision_id) \
    \WHERE c.provider_id=? AND c.operation_id=? AND o.kind='prepare'" (p,op)
  unless (T.takeWhile (/='\n') saved.revision == "# branch.oid " <> commit && not (null saved.hashes)) (throwE Incomplete)
  prior <- rows "SELECT id,public_name FROM deployment.preparations WHERE provider_id=? AND operation_id=?" (p,op)
  case prior of
    [(review,name)] -> do
      same <- matches p review saved
      unless same (throwE Conflict)
      pure name
    [] -> do
      gen <- generation p (T.pack saved.store)
      start <- traverse (generation p . T.pack) saved.selected
      void $ onConnection $ \c -> execute c
        "UPDATE deployment.preparations SET withdrawn_at=clock_timestamp() WHERE provider_id=? AND generation_id=? \
        \AND consumed_at IS NULL AND withdrawn_at IS NULL" (p,gen)
      let label = takeFileName saved.store
      (review,name) <- one "INSERT INTO deployment.preparations(provider_id,operation_id,generation_id,public_name,\
        \branch,starting_generation_id,starting_revision_id,checkout_status) \
        \VALUES (?,?,?,CASE WHEN EXISTS(SELECT FROM deployment.preparations WHERE provider_id=? AND public_name=?) THEN gen_random_uuid()::text||'-hostenv-provider' ELSE ? END,?,?,?,?) RETURNING id,public_name"
        (p,op,gen,p,label,label,branch :: Text,start,rev :: Revision,saved.revision)
      void $ onConnection $ \c -> execute c
        "INSERT INTO deployment.preparation_files(provider_id,preparation_id,path,originally_present,original_hash,input_position,publication_position) \
        \SELECT ?,?,path,h IS NOT NULL,decode(h,'hex'),i,j FROM unnest(?::text[],?::text[]) WITH ORDINALITY a(path,h,i) \
        \FULL JOIN unnest(?::text[]) WITH ORDINALITY b(path,j) USING(path)"
        (p,review,PGArray (map fst saved.hashes),PGArray (map snd saved.hashes),PGArray saved.files)
      same <- matches p review saved
      unless same (throwE Incomplete)
      void $ onConnection $ \c -> execute c
        "INSERT INTO deployment.generation_revisions(provider_id,generation_id,input_name,revision_id) \
        \VALUES (?,?,'provider',?) ON CONFLICT DO NOTHING" (p,gen,rev)
      pure name
    _ -> throwE UnexpectedRows
