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
import qualified Data.Text.IO as TIO
import Data.Maybe (fromMaybe, isJust)
import Network.HTTP.Types (methodPost, status503)
import qualified Network.Socket as Socket
import Network.Wai (Application, pathInfo, requestMethod, responseLBS)
import Network.Wai.Handler.Warp (defaultSettings, runSettingsSocket, setBeforeMainLoop)
import Servant
import System.IO (stderr)

import Hostenv.Provider.Config (AppConfig(..), ProviderRepository)
import Hostenv.Provider.HostKeys (ensureDeploymentIdentity)
import Hostenv.Provider.Migration (ReviewedChange, newReviewedChange)
import Hostenv.Provider.Repo (openUnixSocket, withCheckoutLock)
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

runServer :: AppConfig -> Maybe (ReviewedChange, IO ()) -> IO ()
runServer cfg migration = serveProvider cfg (Right migration)

runSetupServer :: AppConfig -> ProviderRepository -> IO (Either Text (Maybe (ReviewedChange, IO ()))) -> IO ()
runSetupServer cfg repository connect = serveProvider cfg (Left (repository, connect))

serveProvider :: AppConfig -> Either (ProviderRepository, IO (Either Text (Maybe (ReviewedChange, IO ())))) (Maybe (ReviewedChange, IO ())) -> IO ()
serveProvider cfg initial = do
  ready <- newEmptyMVar
  connection <- newMVar initial
  deploymentKey <- traverse (const (newReviewedChange "")) cfg.appRepository
  let markReady = void (tryPutMVar ready ())
      prepareSsh = do
        result <- withCheckoutLock cfg (ensureDeploymentIdentity cfg)
        either (TIO.hPutStrLn stderr . ("Could not set up the deployment SSH key. Open SSH host keys for details. " <>)) pure result
      activate = fmap (\(job, initialise) -> (job, initialise >> prepareSsh >> markReady))
      completeSetup = modifyMVar connection $ \current -> case current of
        Right _ -> do
          active <- isJust <$> tryReadMVar ready
          pure (current, Right (if active then "/host-keys" else "/migration"))
        Left (_, connect) -> do
          result <- connect
          case result of
            Left problem -> pure (current, Left problem)
            Right migration -> do
              path <- case migration of
                Nothing -> prepareSsh >> markReady >> pure "/host-keys"
                Just _ -> pure "/migration"
              pure (Right migration, Right path)
  case initial of
    Right Nothing -> markReady
    _ -> pure ()
  let serveSocket = bracket (openUnixSocket listenSocket) Socket.close $ \sock ->
        runSettingsSocket settings sock $ \request respond -> do
          current <- fromMaybe initial <$> tryReadMVar connection
          active <- isJust <$> tryReadMVar ready
          case current of
            Left (repository, _) -> app cfg False Nothing deploymentKey (Just (handleRepositorySetup cfg repository completeSetup)) request respond
            Right migration -> app cfg active (activate migration) deploymentKey Nothing request respond
  case cfg.appWorkerGenerationFile of
    Just _ -> serveSocket
    Nothing -> withAsync (readMVar ready >> runWebhookWorker cfg) $ \worker -> do
      link worker
      serveSocket
  where
    AppConfig { appListenSocket = listenSocket } = cfg
    settings = setBeforeMainLoop (putStrLn ("hostenv-provider-service: listening on " <> listenSocket)) defaultSettings

app :: AppConfig -> Bool -> Maybe (ReviewedChange, IO ()) -> Maybe ReviewedChange -> Maybe Application -> Application
app cfg active migration deploymentKey setup request respond =
  case pathInfo request of
    ["webhook", address] | address /= "" && requestMethod request == methodPost ->
      if active
        then serve api (webhookHandler cfg) request respond
        else respond (responseLBS status503 [] (case setup of
          Just _ -> "Complete provider repository setup before retrying this webhook."
          Nothing -> "Migrate the provider checkout before retrying this webhook."))
    _ -> uiApp cfg active migration deploymentKey setup request respond
