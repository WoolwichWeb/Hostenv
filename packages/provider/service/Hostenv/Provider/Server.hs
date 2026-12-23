{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE DataKinds #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TypeOperators #-}

module Hostenv.Provider.Server
  ( runServer
  , runSetupServer
  ) where

import qualified Data.Text
import Hostenv.Provider.Config (uiPath)
import qualified Hostenv.Provider.Auth as Auth
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (link, withAsync)
import Control.Concurrent.MVar (modifyMVar, newEmptyMVar, newMVar, readMVar, tryPutMVar, tryReadMVar)
import Control.Exception (bracket)
import Control.Monad (unless, void, when)
import qualified Data.ByteString.Lazy as BL
import qualified Data.Text.Encoding as TE
import Data.Text (Text)
import qualified Data.Text.IO as TIO
import Data.Maybe (fromMaybe, isJust)
import Network.HTTP.Types (methodGet, methodPost, status204, status503)
import qualified Network.Socket as Socket
import Network.Wai (Application, pathInfo, requestMethod, responseLBS)
import Network.Wai.Handler.Warp (defaultSettings, runSettingsSocket, setBeforeMainLoop, setGracefulShutdownTimeout, setInstallShutdownHandler)
import Servant hiding (Handler)
import System.Directory (doesDirectoryExist, doesFileExist)
import System.IO (stderr)
import qualified System.Posix.Signals as Signals

import Hostenv.Provider.Config (AppConfig(..), ProviderRepository)
import Hostenv.Provider.DB (WebhookIntake(..), lockWebhookIntake, withDb)
import Database.PostgreSQL.Simple (withTransaction)
import Hostenv.Provider.HostKeys (ensureDeploymentIdentity, newMonitor, monitorAccess)
import Hostenv.Provider.RepositoryAccess (retryMigration)
import Hostenv.Provider.Util (serviceFailure, trySynchronous)
import Hostenv.Provider.Migration (Change(TackMigration), prepareChange, ReviewedChange, newKeyPreview, clearSetupError)
import Hostenv.Provider.Repo (openUnixSocket, tryWithCheckoutLock, withCheckoutLock)
import Hostenv.Provider.Administration (Handler, dispatch, AccessSetup(..))
import Hostenv.Provider.Util (randomToken)
import qualified Hostenv.Provider.API as API
import Hostenv.Provider.Webhook (runWebhookWorker, webhookHandler, webhookPausedForMove)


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
    :> Header "Idempotency-Key" Text
    :> Header "X-Gitlab-Event-UUID" Text
    :> Header "X-GitHub-Delivery" Text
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
  reserved <- maybe (pure False) doesFileExist cfg.appHandoffReservationFile
  job <- newKeyPreview cfg
  monitor <- newMonitor
  feed <- API.newHostedFeed cfg monitor
  secret <- TE.encodeUtf8 <$> randomToken 32
  let deploymentKey = AccessSetup monitor secret job
  let markReady = void (tryPutMVar ready ())
      prepareSsh = do
        result <- withCheckoutLock cfg (ensureDeploymentIdentity cfg)
        either (TIO.hPutStrLn stderr . ("Could not set up the deployment SSH key. Open Set up deployment access for details. " <>)) pure result
      activate = fmap (\(job, initialise) -> (job, initialise >> prepareSsh >> markReady))
      completeSetup = modifyMVar connection $ \current -> case current of
        Right _ -> do
          active <- isJust <$> tryReadMVar ready
          pure (current, Right (not active))
        Left (_, connect) -> do
          result <- connect
          case result of
            Left problem -> pure (current, Left problem)
            Right migration -> do
              migrating <- case migration of
                Nothing -> do
                  unless reserved prepareSsh
                  markReady
                  pure False
                Just _ -> pure True
              pure (Right migration, Right migrating)
  case initial of
    Right Nothing -> markReady
    _ -> pure ()
  let resolve = do
        current <- fromMaybe initial <$> tryReadMVar connection
        active <- isJust <$> tryReadMVar ready
        pure $ case current of
          Left (repository, _) -> (False,reserved,Nothing,Just (repository,completeSetup))
          Right migration -> (active,False,activate migration,Nothing)
      routes = do
        (active,_,migration,setup) <- resolve
        pure (active,dispatch cfg active migration deploymentKey setup)
      serveSocket = bracket (openUnixSocket listenSocket) Socket.close $ \sock ->
        runSettingsSocket settings sock $ \request respond -> do
          (active,preparing,_,setup) <- resolve
          app feed routes cfg active preparing deploymentKey (isJust setup) request respond
      runWithWorker = case cfg.appWorkerGenerationFile of
        Just _ -> serveSocket
        Nothing -> withAsync (readMVar ready >> runWebhookWorker cfg) $ \worker -> do
          link worker
          serveSocket
      -- Both deployment workers wait for Tack. The web service owns
      -- the migration preview and can retry its approvals before then.
      waitForApprovals = do
        active <- isJust <$> tryReadMVar ready
        unless active $ do
          current <- tryReadMVar connection
          case current of
            Just (Right (Just (migration,_))) -> do
              result <- trySynchronous (tryWithCheckoutLock cfg (retryMigration cfg))
              case result of
                Right (Just True) -> void (prepareChange cfg TackMigration migration)
                Left err -> TIO.hPutStrLn stderr ("Could not retry the migration approval. " <> serviceFailure err)
                _ -> pure ()
            _ -> pure ()
          threadDelay 1000000
          waitForApprovals
      waitForImport = do
        imported <- doesDirectoryExist cfg.appDataDir
        if imported
          then do
            result <- completeSetup
            case result of
              Right _ -> pure ()
              Left err -> TIO.hPutStrLn stderr err >> retryImport
          else retryImport
      retryImport = threadDelay 1000000 >> waitForImport
  withAsync (readMVar ready >> monitorAccess cfg monitor (clearSetupError cfg job)) $ \checks -> do
    link checks
    withAsync waitForApprovals $ \approvals -> do
      link approvals
      case initial of
        Left _ | reserved -> withAsync waitForImport $ \setup -> link setup >> runWithWorker
        _ -> runWithWorker
  where
    AppConfig { appListenSocket = listenSocket } = cfg
    -- Stop accepting requests on SIGTERM. A slow client must not hold up
    -- the restart while the deployment worker waits for activation.
    settings = setInstallShutdownHandler onShutdown
      $ setGracefulShutdownTimeout (Just 10)
      $ setBeforeMainLoop (putStrLn ("hostenv-provider-service: listening on " <> listenSocket)) defaultSettings
    onShutdown closeSocket =
      void (Signals.installHandler Signals.sigTERM (Signals.Catch closeSocket) Nothing)

app :: API.HostedFeed -> IO (Bool,Handler) -> AppConfig -> Bool -> Bool -> AccessSetup -> Bool -> Application
app feed routes cfg active preparingMove deploymentKey setup request respond =
  case pathInfo request of
    "api":_ | AccessSetup monitor _ _ <- deploymentKey -> API.hosted feed routes cfg monitor request respond
    _ | requestMethod request == methodGet, "/" <> Data.Text.intercalate "/" (pathInfo request) == uiPath cfg "/session" -> API.session cfg active request respond
    ["hostenv-handoff-ready"] | requestMethod request == methodGet -> do
      intake <- if active then withDb cfg (\conn -> withTransaction conn (lockWebhookIntake conn)) else pure Nothing
      respond $ responseLBS (case intake of Just QueueDeliveries -> status204; _ -> status503) [] ""
    ["webhook", address]
      | address /= "" && requestMethod request == methodPost ->
          if active
            then serve api (webhookHandler cfg) request respond
            else if preparingMove
              then respond (responseLBS status503 [("Retry-After", "5")] webhookPausedForMove)
              else respond (responseLBS status503 [] (case setup of
                True -> "Open Hostenv and select Connect repository before resending this webhook."
                False -> "Open Hostenv and finish the migration to Tack before resending this webhook."))
    _ -> Auth.application cfg request respond
