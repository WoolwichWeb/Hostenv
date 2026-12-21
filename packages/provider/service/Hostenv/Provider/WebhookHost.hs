{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.WebhookHost
  ( pendingWebhookUpdates
  , updateOneWebhook
  , registeredWebhookHosts
  , rememberWebhookAddress
  , normaliseHost
  ) where

import Control.Monad (void)
import qualified Data.Set as Set
import Data.Set (Set)
import Data.Text (Text)
import qualified Data.Text as T
import Database.PostgreSQL.Simple (Connection, Only(..), Query, execute, query, withTransaction)
import Network.URI (URI(..), URIAuth(..), parseURI)

import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..))
import Hostenv.Provider.DB (withDb)
import Hostenv.Provider.Gitlab (accessGitlabConnection, updateGitlabWebhookUrl)
import Hostenv.Provider.Util (readInt64)

registeredWebhookHosts :: AppConfig -> IO (Set Text)
registeredWebhookHosts cfg = do
  let repo = cfg.appRepository
  urls <- withDb cfg $ \conn -> query conn
    "SELECT address FROM webhooks \
    \CROSS JOIN LATERAL unnest(possible_webhook_urls || ARRAY[webhook_url, update_target]) AS urls(address) \
    \WHERE address IS NOT NULL AND (project_id IS NOT NULL OR (provider_host, provider_url) = (?, ?))"
    (repo.identityHost, repo.url)
  pure $ Set.fromList [host | Only url <- urls, Just host <- [webhookHostname url]]

webhookHostname :: Text -> Maybe Text
webhookHostname url = case parseURI (T.unpack url) of
  Just URI { uriAuthority = Just auth } -> Just (normaliseHost (T.pack (uriRegName auth)))
  _ -> Nothing

normaliseHost :: Text -> Text
normaliseHost = T.toLower . T.dropWhileEnd (== '.') . T.strip

-- An update can reach GitLab even when Hostenv loses the response. Keep its
-- possible addresses until GitLab confirms a replacement.
rememberWebhookAddress :: Connection -> Int -> Text -> IO ()
rememberWebhookAddress conn row url =
  void $ execute conn
    "UPDATE webhooks SET possible_webhook_urls = ARRAY( \
    \SELECT DISTINCT address FROM unnest(possible_webhook_urls || ARRAY[update_target, ?]) AS urls(address) \
    \WHERE address IS NOT NULL AND address IS DISTINCT FROM webhook_url) WHERE id = ?"
    (url, row)

-- The confirmed URL is the durable record of how GitLab delivers this hook.
-- Include hooks without usable credentials so Projects can still show them.
pendingHooks :: Query
pendingHooks =
  "WITH pending AS ( \
  \SELECT hook.*, COALESCE(project.git_host, hook.provider_host) AS git_host, \
  \COALESCE(project.repo_path, ?) AS repo_path, COALESCE(project.repo_id::text, hook.provider_repo_id) AS repo_id, \
  \COALESCE(assigned.user_id, hook.provider_webhook_user_id, account.user_id) AS owner_id, \
  \'https://' || ? || '/webhook/' || (CASE WHEN project.id IS NULL THEN 'provider' ELSE project.webhook_address END) AS target \
  \FROM webhooks AS hook LEFT JOIN projects AS project ON project.id = hook.project_id \
  \LEFT JOIN LATERAL (SELECT user_id FROM gitlab_tokens WHERE project_id = project.id ORDER BY id DESC LIMIT 1) AS assigned ON true \
  \LEFT JOIN provider_git_account AS account ON account.provider_url = hook.provider_url \
  \WHERE (hook.webhook_url IS NOT NULL OR cardinality(hook.possible_webhook_urls) > 0) AND (project.id IS NOT NULL OR (hook.provider_host, hook.provider_url) = (?, ?)) \
  \AND (hook.update_target IS NOT NULL OR cardinality(hook.possible_webhook_urls) > 0 \
  \OR lower(rtrim(split_part(hook.webhook_url, '/', 3), '.')) <> ?)) "

pendingParams :: AppConfig -> (Text, Text, Text, Text, Text)
pendingParams cfg = (repo.projectPath, cfg.appWebhookHost, repo.identityHost, repo.url, normaliseHost cfg.appWebhookHost)
  where repo = cfg.appRepository

pendingWebhookUpdates :: AppConfig -> IO [(Text, Text, Maybe Text, Maybe Text)]
pendingWebhookUpdates cfg = withDb cfg $ \conn -> query conn
  (pendingHooks <> "SELECT pending.git_host || '/' || pending.repo_path, COALESCE(pending.webhook_url, pending.possible_webhook_urls[1]), users.username, \
    \CASE WHEN pending.target IS NULL OR pending.webhook_id IS NULL \
    \THEN 'GitLab has not confirmed this webhook. Retry setup for this repository to check for an existing webhook.' \
    \WHEN pending.owner_id IS NULL THEN 'Set up the webhook again with a GitLab account that can manage it.' \
    \WHEN pending.target = pending.update_target THEN pending.update_error END \
    \FROM pending LEFT JOIN users ON users.id = pending.owner_id ORDER BY 1")
  (pendingParams cfg)

-- Run under the checkout lock, alongside registration and deployments. A new
-- personal token from the connected user makes their pending hooks due again.
updateOneWebhook :: AppConfig -> IO ()
updateOneWebhook cfg = withDb cfg $ \conn -> do
  rows <- query conn (pendingHooks <>
    "SELECT pending.id, pending.git_host, pending.repo_id, pending.webhook_id, pending.target, pending.secret, credential.id \
    \FROM pending JOIN LATERAL (SELECT id, scopes FROM gitlab_tokens \
    \WHERE user_id = pending.owner_id AND git_host = pending.git_host AND project_id IS NULL ORDER BY id DESC LIMIT 1) AS credential ON true \
    \WHERE pending.target IS NOT NULL AND pending.webhook_id IS NOT NULL AND 'api' = ANY (string_to_array(credential.scopes, ' ')) \
    \AND (pending.update_target IS DISTINCT FROM pending.target OR pending.update_token_id IS DISTINCT FROM credential.id \
    \OR pending.update_retry_at <= now()) ORDER BY pending.id LIMIT 1")
    (pendingParams cfg)
  case rows of
    [(row, host, repo, hook, target, secret, tokenId)] -> do
      -- Remember an in-flight change before contacting GitLab. If the process
      -- stops mid-request, the next worker still has to confirm the address.
      withTransaction conn $ do
        rememberWebhookAddress conn row target
        void $ execute conn
          "UPDATE webhooks SET update_target = ?, update_token_id = ?, update_retry_at = now() + interval '1 minute', \
          \update_error = NULL WHERE id = ?"
          (target, tokenId :: Int, row)
      result <- case (readInt64 repo, readInt64 hook) of
        (Just repoId, Just hookId) -> do
          credential <- accessGitlabConnection cfg conn tokenId
          case credential of
            Right token -> updateGitlabWebhookUrl cfg host token repoId hookId target secret
            Left failure -> pure (Left failure)
        _ -> pure (Left (False, "Hostenv could not read the saved project or webhook ID. Set up the webhook again from Projects."))
      case result of
        Right () -> void $ execute conn
          "UPDATE webhooks SET webhook_url = ?, updated_at = now(), update_target = NULL, update_token_id = NULL, \
          \update_retry_at = NULL, update_error = NULL, possible_webhook_urls = '{}' WHERE id = ?"
          (target, row)
        Left (retry, problem) -> void $ execute conn
          "UPDATE webhooks SET update_error = ?, update_retry_at = CASE WHEN ? THEN now() + interval '1 minute' END WHERE id = ?"
          (problem, retry, row)
    _ -> pure ()
