{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE DataKinds #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TypeOperators #-}

module Hostenv.Provider.Server
  ( runServer
  ) where

import Control.Concurrent.Async (link, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, readMVar, tryReadMVar)
import Control.Exception (bracket)
import qualified Data.ByteString.Lazy as BL
import Data.Text (Text)
import Data.Maybe (isJust)
import Network.HTTP.Types (methodPost, status503)
import qualified Network.Socket as Socket
import Network.Wai (Application, pathInfo, requestMethod, responseLBS)
import Network.Wai.Handler.Warp (defaultSettings, runSettingsSocket, setBeforeMainLoop)
import Servant

import Hostenv.Provider.Config (AppConfig(..))
import Hostenv.Provider.Migration (Migration)
import Hostenv.Provider.Repo (openUnixSocket)
import Hostenv.Provider.UI.Router (uiApp)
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
runServer cfg migration = do
  ready <- newEmptyMVar
  case migration of
    Nothing -> putMVar ready ()
    Just _ -> pure ()
  let activate = fmap (\(job, initialise) -> (job, initialise >> putMVar ready ())) migration
  let serveSocket = bracket (openUnixSocket listenSocket) Socket.close $ \sock ->
        runSettingsSocket settings sock $ \request respond -> do
          active <- isJust <$> tryReadMVar ready
          app cfg active activate request respond
  case cfg.appWorkerGenerationFile of
    Just _ -> serveSocket
    Nothing -> withAsync (readMVar ready >> runWebhookWorker cfg) $ \worker -> do
      link worker
      serveSocket
  where
    AppConfig { appListenSocket = listenSocket } = cfg
    settings = setBeforeMainLoop (putStrLn ("hostenv-provider-service: listening on " <> listenSocket)) defaultSettings

app :: AppConfig -> Bool -> Maybe (Migration, IO ()) -> Application
app cfg active migration request respond =
  case pathInfo request of
    ["webhook", address] | address /= "" && requestMethod request == methodPost ->
      if active
        then serve api (webhookHandler cfg) request respond
        else respond (responseLBS status503 [] "Migrate the provider checkout before retrying this webhook.")
    _ -> uiApp cfg active migration request respond
