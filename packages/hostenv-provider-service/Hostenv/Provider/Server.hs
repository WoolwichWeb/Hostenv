{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE DataKinds #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TypeOperators #-}

module Hostenv.Provider.Server
  ( runServer
  , runSetupServer
  ) where

import Control.Concurrent.Async (link, withAsync)
import Control.Concurrent.MVar (modifyMVar, newEmptyMVar, newMVar, readMVar, tryPutMVar, tryReadMVar)
import Control.Exception (bracket)
import Control.Monad (void)
import qualified Data.ByteString.Lazy as BL
import Data.Text (Text)
import Data.Maybe (fromMaybe, isJust)
import Network.HTTP.Types (methodPost, status503)
import qualified Network.Socket as Socket
import Network.Wai (Application, pathInfo, requestMethod, responseLBS)
import Network.Wai.Handler.Warp (defaultSettings, runSettingsSocket, setBeforeMainLoop)
import Servant

import Hostenv.Provider.Config (AppConfig(..), ProviderRepository)
import Hostenv.Provider.Migration (Migration)
import Hostenv.Provider.Repo (openUnixSocket)
import Hostenv.Provider.UI.Router (uiApp)
import Hostenv.Provider.UI.Handlers (handleRepositorySetup)
import Hostenv.Provider.Webhook (runWebhookWorker, webhookHandler)


-- GitHub signatures cover the original body bytes.
data WebhookJSON

instance Accept WebhookJSON where
  contentTypes _ = contentTypes (Proxy :: Proxy JSON)

instance MimeUnrender WebhookJSON BL.ByteString where
  mimeUnrender _ = Right

type API =
  "webhook"
    :> Capture "hash" Text
    :> Header "X-Hub-Signature-256" Text
    :> Header "X-Gitlab-Token" Text
    :> ReqBody '[WebhookJSON, OctetStream] BL.ByteString
    :> Verb 'POST 202 '[JSON] NoContent

api :: Proxy API
api = Proxy

runServer :: AppConfig -> Maybe (Migration, IO ()) -> IO ()
runServer cfg migration = serveProvider cfg (Right migration)

runSetupServer :: AppConfig -> ProviderRepository -> IO (Either Text (Maybe (Migration, IO ()))) -> IO ()
runSetupServer cfg repository connect = serveProvider cfg (Left (repository, connect))

serveProvider :: AppConfig -> Either (ProviderRepository, IO (Either Text (Maybe (Migration, IO ())))) (Maybe (Migration, IO ())) -> IO ()
serveProvider cfg initial = do
  ready <- newEmptyMVar
  connection <- newMVar initial
  let markReady = void (tryPutMVar ready ())
      activate = fmap (\(job, initialise) -> (job, initialise >> markReady))
      completeSetup = modifyMVar connection $ \current -> case current of
        Right _ -> pure (current, Right ())
        Left (_, connect) -> do
          result <- connect
          case result of
            Left problem -> pure (current, Left problem)
            Right migration -> do
              case migration of
                Nothing -> markReady
                Just _ -> pure ()
              pure (Right migration, Right ())
  case initial of
    Right Nothing -> markReady
    _ -> pure ()
  let serveSocket = bracket (openUnixSocket listenSocket) Socket.close $ \sock ->
        runSettingsSocket settings sock $ \request respond -> do
          current <- fromMaybe initial <$> tryReadMVar connection
          active <- isJust <$> tryReadMVar ready
          case current of
            Left (repository, _) -> app cfg False Nothing (Just (handleRepositorySetup cfg repository completeSetup)) request respond
            Right migration -> app cfg active (activate migration) Nothing request respond
  case cfg.appWorkerGenerationFile of
    Just _ -> serveSocket
    Nothing -> withAsync (readMVar ready >> runWebhookWorker cfg) $ \worker -> do
      link worker
      serveSocket
  where
    AppConfig { appListenSocket = listenSocket } = cfg
    settings = setBeforeMainLoop (putStrLn ("hostenv-provider-service: listening on " <> listenSocket)) defaultSettings

app :: AppConfig -> Bool -> Maybe (Migration, IO ()) -> Maybe Application -> Application
app cfg active migration setup request respond =
  case pathInfo request of
    ["webhook", address] | address /= "" && requestMethod request == methodPost ->
      if active
        then serve api (webhookHandler cfg) request respond
        else respond (responseLBS status503 [] (case setup of
          Just _ -> "Complete provider repository setup before retrying this webhook."
          Nothing -> "Migrate the provider checkout before retrying this webhook."))
    _ -> uiApp cfg active migration setup request respond
