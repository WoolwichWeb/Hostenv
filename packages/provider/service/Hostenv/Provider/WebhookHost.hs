{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.WebhookHost
  ( pendingWebhookUpdates
  , updateOneWebhook
  , registeredWebhookHosts
  , normaliseHost
  ) where

import Control.Monad (forM_)
import qualified Data.Set as Set
import Data.Set (Set)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Hostenv.Provider.DB.Hooks as Hooks
import Network.URI (URI(..), URIAuth(..), parseURI)

import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..))
import Hostenv.Provider.Storage (requireDB)
import Hostenv.Provider.Gitlab (accessGitlabConnection, updateGitlabWebhookUrl)
import Hostenv.Provider.Util (readInt64)

registeredWebhookHosts :: AppConfig -> IO (Set Text)
registeredWebhookHosts cfg = do
  urls <- requireDB (Hooks.knownAddresses cfg.appDatabase)
  pure $ Set.fromList [host | url <- urls, Just host <- [webhookHostname url]]

webhookHostname :: Text -> Maybe Text
webhookHostname url = case parseURI (T.unpack url) of
  Just URI { uriAuthority = Just auth } -> Just (normaliseHost (T.pack (uriRegName auth)))
  _ -> Nothing

normaliseHost :: Text -> Text
normaliseHost = T.toLower . T.dropWhileEnd (== '.') . T.strip

pendingParams :: AppConfig -> (Text,Text,Text)
pendingParams cfg = (cfg.appRepository.projectPath,cfg.appWebhookHost,normaliseHost cfg.appWebhookHost)

pendingWebhookUpdates :: AppConfig -> IO [(Text, Text, Maybe Text, Maybe Text)]
pendingWebhookUpdates cfg = requireDB (Hooks.pendingUpdates cfg.appDatabase (pendingParams cfg))

updateOneWebhook :: AppConfig -> IO ()
updateOneWebhook cfg = do
  pending <- requireDB (Hooks.nextUpdate cfg.appDatabase (pendingParams cfg))
  forM_ pending $ \update -> do
      let (host,repo,hook,target,secret,tokenId) = Hooks.details update
      result <- case (readInt64 repo, readInt64 hook) of
        (Just repoId, Just hookId) -> do
          credential <- accessGitlabConnection cfg tokenId
          case credential of
            Right token -> updateGitlabWebhookUrl cfg host token repoId hookId target secret
            Left failure -> pure (Left failure)
        _ -> pure (Left (False, "Hostenv could not read the saved project or webhook ID. Set up the webhook again from Projects."))
      requireDB (Hooks.finishUpdate cfg.appDatabase update result)
