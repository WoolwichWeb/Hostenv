{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.Webhook
  ( webhookHandler
  , loadPlan
  , runWebhookWorker
  ) where

import Control.Concurrent (threadDelay)
import Control.Exception (SomeAsyncException, SomeException, displayException, fromException, tryJust)
import Control.Monad (forever, unless, when)
import Control.Monad.IO.Class (liftIO)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BL
import Data.Int (Int64)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Database.PostgreSQL.Simple (Only (..), execute, query, query_, withTransaction)
import System.FilePath ((</>))
import System.IO (stderr)
import Servant

import Hostenv.Provider.Command (commandErrorText, runCommand)
import Hostenv.Provider.Config (AppConfig(..))
import Hostenv.Provider.DB (withDb)
import Hostenv.Provider.Repo (tryWithCheckoutLock)
import Hostenv.Provider.Http (ErrorResponse(..), errorWithBody)
import Hostenv.Provider.Service
  ( DeployResult(..)
  , ProjectRef(..)
  , WebhookConfig(..)
  , WebhookError(..)
  , WebhookResult(..)
  , projectForHash
  , runWebhookWith
  , verifyGitHubSignature
  , verifyGitLabToken
  )
import Hostenv.Provider.Util (pickFirstExisting, readSecret)


loadPlan :: AppConfig -> IO BL.ByteString
loadPlan cfg =
  let AppConfig { appWebhookConfig = WebhookConfig { whPlanPath = planPath } } = cfg
   in BL.readFile planPath

webhookHandler :: AppConfig -> Text -> Maybe Text -> Maybe Text -> BL.ByteString -> Handler NoContent
webhookHandler cfg address mHubSig mGitlabToken rawBody = do
  (credential, ref, secret) <- resolveWebhook cfg address
  verifyWebhook secret mHubSig mGitlabToken rawBody
  saved <- liftIO $ withDb cfg $ \conn -> case credential of
    DatabaseSecret pid ->
      execute conn
        "INSERT INTO webhook_events (project_id) SELECT projects.id FROM projects JOIN webhooks ON webhooks.project_id = projects.id WHERE projects.id = ? AND projects.default_env_hash = ? AND webhooks.secret = ? FOR KEY SHARE OF projects, webhooks ON CONFLICT (project_id) DO UPDATE SET generation = webhook_events.generation + 1"
        (pid, address, TE.decodeUtf8 <$> secret)
    LegacyFileSecret (Just pid) -> withTransaction conn $ do
      -- Serialise with insertion of the project's database credential.
      matches <- query conn
        "SELECT id FROM projects WHERE id = ? AND default_env_hash = ? AND org = ? AND project = ? FOR UPDATE"
        (pid, address, ref.prOrg, ref.prProject)
      if matches == [Only pid]
        then execute conn
          "INSERT INTO webhook_events (project_id) SELECT ? WHERE NOT EXISTS (SELECT FROM webhooks WHERE project_id = ?) ON CONFLICT (project_id) DO UPDATE SET generation = webhook_events.generation + 1"
          (pid, pid)
        else pure 0
    LegacyFileSecret Nothing -> withTransaction conn $ do
      registrations <- query conn "SELECT id FROM projects WHERE org = ? AND project = ? FOR KEY SHARE" (ref.prOrg, ref.prProject)
      case registrations of
        [Only pid] ->
          execute conn
            "INSERT INTO webhook_events (project_id) VALUES (?) ON CONFLICT (project_id) DO UPDATE SET generation = webhook_events.generation + 1"
            (Only (pid :: Int64))
        _ ->
          execute conn
            "INSERT INTO webhook_events (legacy_org, legacy_project) VALUES (?, ?) ON CONFLICT (legacy_org, legacy_project) DO UPDATE SET generation = webhook_events.generation + 1"
            (ref.prOrg, ref.prProject)
  unless (saved == 1) (throwError err404)
  pure NoContent


-- Webhook signature resolution

data WebhookCredential = DatabaseSecret Int64 | LegacyFileSecret (Maybe Int64)

resolveWebhook :: AppConfig -> Text -> Handler (WebhookCredential, ProjectRef, Maybe BS.ByteString)
resolveWebhook cfg address = do
  registrations <- liftIO $ case cfg.appDbConnString of
    Nothing -> pure []
    Just _ -> withDb cfg $ \conn ->
      query conn
        "SELECT projects.id, projects.org, projects.project, webhooks.secret FROM projects LEFT JOIN webhooks ON webhooks.project_id = projects.id WHERE projects.default_env_hash = ?"
        (Only address)
  case registrations of
    [(projectId, org, project, Just secret)] ->
      pure (DatabaseSecret projectId, ProjectRef org project, Just (TE.encodeUtf8 secret))
    [(projectId, org, project, Nothing)]
      | isStableAddress -> pure (DatabaseSecret projectId, ProjectRef org project, Nothing)
      | otherwise -> do
          ref <- resolvePlanAddress
          unless (ref == ProjectRef org project) (throwError err404)
          fileCredential (Just projectId) ref
    []
      | isStableAddress -> throwError err404
      | otherwise -> resolvePlanAddress >>= fileCredential Nothing
    _ -> throwError (errorWithBody err500 (ErrorResponse "More than one project has this webhook address. Check the provider database before retrying." Nothing Nothing Nothing Nothing))
  where
    isStableAddress = "project-" `T.isPrefixOf` address
    resolvePlanAddress = do
      planRaw <- liftIO (loadPlan cfg)
      case projectForHash address planRaw of
        Left "webhook hash not found in plan.json" -> throwError err404
        Left msg -> throwError (errorWithBody err500 (ErrorResponse msg Nothing Nothing Nothing Nothing))
        Right ref -> pure ref
    fileCredential projectId ref = do
      secret <- liftIO (resolveFileSecret cfg address ref)
      pure (LegacyFileSecret projectId, ref, secret)

verifyWebhook :: Maybe BS.ByteString -> Maybe Text -> Maybe Text -> BL.ByteString -> Handler ()
verifyWebhook secretValue mHubSig mGitlabToken rawBody = do
  let hasGitHub = mHubSig /= Nothing
  let hasGitLab = mGitlabToken /= Nothing
  case secretValue of
    Nothing ->
      if hasGitHub || hasGitLab
        then throwError (errorWithBody err401 (ErrorResponse "Webhook secret could not be loaded." Nothing Nothing Nothing Nothing))
        else throwError (errorWithBody err401 (ErrorResponse "Webhook signature is missing." Nothing Nothing Nothing Nothing))
    Just secret ->
      case (mHubSig, mGitlabToken) of
        (Nothing, Nothing) ->
          throwError (errorWithBody err401 (ErrorResponse "Webhook signature is missing." Nothing Nothing Nothing Nothing))
        _ -> do
          let githubOk = maybe False (\sigText -> verifyGitHubSignature secret rawBody (TE.encodeUtf8 sigText)) mHubSig
          let gitlabOk = maybe False (\tokText -> verifyGitLabToken secret (TE.encodeUtf8 tokText)) mGitlabToken
          unless (githubOk || gitlabOk) $
            throwError (errorWithBody err401 (ErrorResponse "Webhook signature is invalid." Nothing Nothing Nothing Nothing))

resolveFileSecret :: AppConfig -> Text -> ProjectRef -> IO (Maybe BS.ByteString)
resolveFileSecret cfg hash ref = do
  fromDir <- case cfg.appWebhookSecretsDir of
    Nothing -> pure Nothing
    Just dir ->
      pickFirstExisting [dir </> T.unpack hash, dir </> T.unpack (ref.prOrg <> "__" <> ref.prProject)]
  case fromDir of
    Just secret -> pure (Just secret)
    Nothing -> traverse readSecret cfg.appWebhookSecretFile


-- Hold the checkout lock until the outcome is recorded. Close the read
-- connection before running commands and open a fresh one for the result.
runWebhookWorker :: AppConfig -> IO ()
runWebhookWorker cfg = forever $ do
  result <- trySynchronous $ tryWithCheckoutLock cfg $ do
    rows <- withDb cfg $ \conn -> query_ conn
      "SELECT event.id, event.generation, COALESCE(project.org, event.legacy_org), COALESCE(project.project, event.legacy_project) FROM webhook_events AS event LEFT JOIN projects AS project ON project.id = event.project_id WHERE event.available_at <= now() ORDER BY event.available_at, event.id LIMIT 1"
    case rows of
      [(eventId, generation, org, project)] -> do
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
          runWebhookWith (runCommand cfg) (logNodeDeployment projectName) BL.readFile cfg.appWebhookConfig (ProjectRef org project)
        case outcome of
          Right (Right success) | success.webhookOk -> do
            logOperator ("Finished the delivery for " <> projectName <> ".")
            finish
          Right (Left (WebhookFleetDeployRequired msg)) -> do
            logOperator (projectName <> ". " <> msg)
            finish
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
