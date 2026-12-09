{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.Webhook
  ( webhookHandler
  , loadPlan
  , runWebhookWorker
  , runWebhookWorkerWhile
  ) where

import Control.Concurrent (threadDelay)
import Control.Exception (SomeAsyncException, SomeException, displayException, fromException, tryJust)
import Control.Monad (unless, when)
import Control.Monad.IO.Class (liftIO)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BL
import Data.Int (Int64)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Database.PostgreSQL.Simple (Only (..), execute, query, query_, withTransaction)
import System.IO (stderr)
import Servant

import Hostenv.Provider.Command (commandErrorText, runCommand)
import Hostenv.Provider.Config (AppConfig(..))
import Hostenv.Provider.DB (withDb)
import Hostenv.Provider.HostKeys (isHostKeyFailure)
import Hostenv.Provider.Repo (tryWithCheckoutLock)
import Hostenv.Provider.Http (ErrorResponse(..), errorWithBody)
import Hostenv.Provider.Service
  ( DeployResult(..)
  , WebhookConfig(..)
  , WebhookError(..)
  , WebhookResult(..)
  , runWebhookWithProfile
  , verifyGitHubSignature
  , verifyGitLabToken
  )


loadPlan :: AppConfig -> IO BL.ByteString
loadPlan cfg =
  let AppConfig { appWebhookConfig = WebhookConfig { whPlanPath = planPath } } = cfg
   in BL.readFile planPath

webhookHandler :: AppConfig -> Text -> Maybe Text -> Maybe Text -> BL.ByteString -> Handler NoContent
webhookHandler cfg address mHubSig mGitlabToken rawBody = do
  registrations <- liftIO $ withDb cfg $ \conn ->
    query conn
      "SELECT projects.id, webhooks.secret FROM projects JOIN webhooks ON webhooks.project_id = projects.id WHERE projects.webhook_address = ?"
      (Only address)
  case registrations of
    [(pid, secret)] -> do
      verifyWebhook (TE.encodeUtf8 secret) mHubSig mGitlabToken rawBody
      saved <- liftIO $ withDb cfg $ \conn ->
        execute conn
          "INSERT INTO webhook_events (project_id) SELECT projects.id FROM projects JOIN webhooks ON webhooks.project_id = projects.id WHERE projects.id = ? AND projects.webhook_address = ? AND webhooks.secret = ? FOR KEY SHARE OF projects, webhooks ON CONFLICT (project_id) DO UPDATE SET generation = webhook_events.generation + 1"
          (pid :: Int64, address, secret)
      unless (saved == 1) (throwError err404)
      pure NoContent
    _ -> throwError err404

verifyWebhook :: BS.ByteString -> Maybe Text -> Maybe Text -> BL.ByteString -> Handler ()
verifyWebhook secret mHubSig mGitlabToken rawBody =
  case (mHubSig, mGitlabToken) of
    (Nothing, Nothing) ->
      throwError (errorWithBody err401 (ErrorResponse "Webhook signature is missing." Nothing Nothing Nothing Nothing))
    _ -> do
      let githubOk = maybe False (verifyGitHubSignature secret rawBody . TE.encodeUtf8) mHubSig
      let gitlabOk = maybe False (verifyGitLabToken secret . TE.encodeUtf8) mGitlabToken
      unless (githubOk || gitlabOk) $
        throwError (errorWithBody err401 (ErrorResponse "Webhook signature is invalid." Nothing Nothing Nothing Nothing))


-- Hold the checkout lock until the outcome is recorded. Close the read
-- connection before running commands and open a fresh one for the result.
runWebhookWorker :: AppConfig -> IO ()
runWebhookWorker cfg = runWebhookWorkerWhile cfg (pure True)

-- Check the generation between deliveries so a service update never
-- interrupts a deployment that this process is already recording.
runWebhookWorkerWhile :: AppConfig -> IO Bool -> IO ()
runWebhookWorkerWhile cfg keepRunning = do
  running <- keepRunning
  when running $ do
    runWebhookIteration cfg
    runWebhookWorkerWhile cfg keepRunning

runWebhookIteration :: AppConfig -> IO ()
runWebhookIteration cfg = do
  result <- trySynchronous $ tryWithCheckoutLock cfg $ do
    rows <- withDb cfg $ \conn -> query_ conn
      "SELECT event.id, event.generation, project.org, project.project, project.flake_input FROM webhook_events AS event JOIN projects AS project ON project.id = event.project_id WHERE NOT event.waiting_for_host_key AND event.available_at <= now() ORDER BY event.available_at, event.id LIMIT 1"
    case rows of
      [(eventId, generation, org, project, input)] -> do
        let finish = withDb cfg $ \conn -> withTransaction conn $ do
              deleted <- execute conn "DELETE FROM webhook_events WHERE id = ? AND generation = ?" (eventId :: Int64, generation :: Int64)
              -- A newer delivery goes behind the other ready projects.
              when (deleted == 0) $ do
                _ <- execute conn "UPDATE webhook_events SET available_at = clock_timestamp() WHERE id = ?" (Only eventId)
                pure ()
            retry = withDb cfg $ \conn -> do
              _ <- execute conn "UPDATE webhook_events SET available_at = clock_timestamp() + interval '30 seconds' WHERE id = ?" (Only eventId)
              pure ()
        let projectName = org <> "/" <> project
        outcome <- trySynchronous $
          runWebhookWithProfile (runCommand cfg) (logNodeDeployment projectName) cfg.appWebhookConfig cfg.appServiceProfile input
        case outcome of
          Right (Right success) | success.webhookOk -> do
            logOperator ("Finished the delivery for " <> projectName <> ".")
            finish
          Right (Left (WebhookFleetDeployRequired msg)) -> do
            logOperator (projectName <> ". " <> msg)
            finish
          Right (Left (WebhookProjectUnavailable msg)) -> do
            logOperator (projectName <> ". " <> msg)
            finish
          Right (Right failed)
            | any (\deploy -> isHostKeyFailure (deploy.deployStdout <> deploy.deployStderr)) failed.webhookDeploys -> do
                withDb cfg $ \conn -> do
                  _ <- execute conn "UPDATE webhook_events SET waiting_for_host_key = true WHERE id = ?" (Only eventId)
                  pure ()
                logOperator (projectName <> " is waiting for SSH host key approval. Open SSH host keys in the provider-service administration page.")
          _ -> do
            logOperator (projectName <> " will be retried. " <> failureDetails outcome)
            retry
        pure True
      _ -> pure False
  case result of
    Left err -> do
      logOperator ("Could not process a saved delivery. " <> T.pack (displayException err))
      threadDelay 5000000
    Right (Just True) -> pure ()
    Right _ -> threadDelay 1000000

trySynchronous :: IO a -> IO (Either SomeException a)
trySynchronous = tryJust $ \err -> case fromException err :: Maybe SomeAsyncException of
  Just _ -> Nothing
  Nothing -> Just err

failureDetails :: Either SomeException (Either WebhookError WebhookResult) -> Text
failureDetails = \case
  Left err -> T.pack (displayException err)
  Right (Left (WebhookCommandError err)) -> commandErrorText err
  Right (Left (WebhookPlanError msg)) -> msg
  Right (Left (WebhookFleetDeployRequired msg)) -> msg
  Right (Left (WebhookProjectUnavailable msg)) -> msg
  Right (Right _) -> "See the node deployment results above."

logNodeDeployment :: Text -> DeployResult -> IO ()
logNodeDeployment project deploy =
  logOperator $
    "Deployment command for " <> project <> " on " <> deploy.deployNode
      <> if deploy.deploySuccess
          then " succeeded."
          else " failed.\n" <> T.strip (deploy.deployStdout <> "\n" <> deploy.deployStderr)

logOperator :: Text -> IO ()
logOperator message = BS.hPut stderr (TE.encodeUtf8 ("Provider webhook. " <> message <> "\n"))
