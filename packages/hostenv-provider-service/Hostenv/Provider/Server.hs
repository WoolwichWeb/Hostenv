{-# LANGUAGE DataKinds #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TypeOperators #-}

module Hostenv.Provider.Server
  ( runServer
  , app
  ) where

import Control.Concurrent.Async (link, withAsync)
import Control.Exception (bracket)
import qualified Data.ByteString.Lazy as BL
import Data.Text (Text)
import Network.HTTP.Types (methodPost)
import qualified Network.Socket as Socket
import Network.Wai (Application, pathInfo, requestMethod)
import Network.Wai.Handler.Warp (defaultSettings, runSettingsSocket, setBeforeMainLoop)
import Servant

import Hostenv.Provider.Config (AppConfig(..))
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

runServer :: AppConfig -> IO ()
runServer cfg =
  bracket (openUnixSocket listenSocket) Socket.close $ \sock ->
    withAsync (runWebhookWorker cfg) $ \worker -> do
      link worker
      runSettingsSocket settings sock (app cfg)
  where
    AppConfig { appListenSocket = listenSocket } = cfg
    settings = setBeforeMainLoop (putStrLn ("hostenv-provider-service: listening on " <> listenSocket)) defaultSettings

app :: AppConfig -> Application
app cfg request =
  case pathInfo request of
    ["webhook", address] | address /= "" && requestMethod request == methodPost ->
      serve api (webhookHandler cfg) request
    _ -> uiApp cfg request
