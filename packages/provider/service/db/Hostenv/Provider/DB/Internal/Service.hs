module Hostenv.Provider.DB.Internal.Service where

import Control.Monad (forM_,void,when)
import Data.Int (Int64)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Read qualified as T
import Database.PostgreSQL.Simple (Only(..),execute,(:.)(..))
import Database.PostgreSQL.Simple.FromRow (FromRow(..),field)
import Hostenv.Provider.DB.Internal.Transaction

data ProjectRow = ProjectRow
  { projectId :: Int
  , projectOrg :: Text
  , projectName :: Text
  , projectGitHost :: Text
  , projectRepoId :: Int64
  , projectRepoUrl :: Text
  , projectRepoPath :: Text
  , projectFlakeInput :: Text
  }

instance FromRow ProjectRow where
  fromRow = ProjectRow <$> field <*> field <*> field <*> field <*> field <*> field <*> field <*> field


parseProjectId :: Text -> Maybe Int64
parseProjectId key = case T.decimal key of
  Right (value, rest)
    | T.null rest, value > (0 :: Integer), value <= fromIntegral (maxBound :: Int64) ->
        Just (fromIntegral value)
  _ -> Nothing

pushKey :: Text -> Tx (Maybe (Int64,Text))
pushKey path = do
  found <- rows "SELECT coalesce(h.provider_repo_id,p.repo_id::text) FROM repository.configuration c \
    \LEFT JOIN repository.hook_registrations h ON (h.provider_id,h.provider_host,h.provider_url)=(c.provider_id,c.git_host,c.provider_url) \
    \LEFT JOIN public.projects p ON (p.provider_id,p.git_host,p.repo_path)=(c.provider_id,c.git_host,?)" (Only path)
  pure $ case found of
    [Only (Just key)] -> (,key) <$> parseProjectId key
    _ -> Nothing

recordProviderPushTx :: Text -> Text -> Text -> Text -> Tx ()
recordProviderPushTx path ref before after =
  when (before /= after) $ do
    project <- pushKey path
    forM_ project $ \(_,key) -> void $ onConnection $ \c -> execute c
      "INSERT INTO deployment.provider_published_push(provider_id,repository_host,repository_id,ref,before_commit,after_commit) \
      \SELECT provider_id,git_host,?,?,?,? FROM repository.configuration ON CONFLICT DO NOTHING" (key,ref,before,after)

loadProjectsTx :: Tx [(ProjectRow,Bool)]
loadProjectsTx = do
  result <- rows "SELECT p.id,p.org,p.project,p.git_host,p.repo_id,p.repo_url,p.repo_path,p.flake_input, \
    \EXISTS (SELECT FROM repository.hook_registrations h WHERE (h.provider_id,h.project_id)=(p.provider_id,p.id) AND h.webhook_id IS NOT NULL) \
    \FROM public.projects p JOIN repository.configuration USING(provider_id)" ()
  pure [(project,configured) | project :. Only configured <- result]
