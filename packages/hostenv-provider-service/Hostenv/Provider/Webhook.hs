{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.Webhook
  ( webhookHandler
  , loadPlan
  ) where

import Control.Concurrent.MVar (MVar, withMVar)
import Control.Monad (unless)
import Control.Monad.IO.Class (liftIO)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BL
import Data.Int (Int64)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Database.PostgreSQL.Simple (Only (..), query)
import System.FilePath ((</>))
import Servant

import Hostenv.Provider.Command (exitCodeToInt, renderCommand, runCommand)
import Hostenv.Provider.Config (AppConfig(..))
import Hostenv.Provider.DB (withDb)
import Hostenv.Provider.Http (ErrorResponse(..), errorWithBody)
import Hostenv.Provider.Service
  ( CommandError(..)
  , CommandOutput(..)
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

webhookHandler :: MVar () -> AppConfig -> Text -> Maybe Text -> Maybe Text -> BL.ByteString -> Handler WebhookResult
webhookHandler webhookLock cfg address mHubSig mGitlabToken rawBody = do
  (_, projectRef, secretInfo) <- resolveWebhook cfg address
  verifyWebhook secretInfo mHubSig mGitlabToken rawBody
  let AppConfig { appWebhookConfig = webhookCfg } = cfg
  result <- liftIO $ withMVar webhookLock (\_ -> runWebhookWith (runCommand cfg) (loadPlan cfg) webhookCfg projectRef)
  case result of
    Left err -> throwError (serverError err)
    Right okResult ->
      let WebhookResult { webhookOk = ok } = okResult
       in if ok
            then pure okResult
            else throwError (errorWithBody err500 okResult)


-- Webhook signature resolution

resolveWebhook :: AppConfig -> Text -> Handler (Maybe Int64, ProjectRef, Maybe BS.ByteString)
resolveWebhook cfg address = do
  registrations <- liftIO $ case cfg.appDbConnString of
    Nothing -> pure []
    Just _ -> withDb cfg $ \conn ->
      query conn
        "SELECT projects.id, projects.org, projects.project, webhooks.secret FROM projects LEFT JOIN webhooks ON webhooks.project_id = projects.id WHERE projects.default_env_hash = ?"
        (Only address)
  case registrations of
    [(projectId, org, project, secret)] ->
      pure (Just projectId, ProjectRef org project, TE.encodeUtf8 <$> secret)
    []
      | "project-" `T.isPrefixOf` address -> throwError err404
      | otherwise -> do
          planRaw <- liftIO (loadPlan cfg)
          case projectForHash address planRaw of
            Left "webhook hash not found in plan.json" -> throwError err404
            Left msg -> throwError (errorWithBody err500 (ErrorResponse msg Nothing Nothing Nothing Nothing))
            Right ref -> do
              secret <- liftIO (resolveFileSecret cfg address ref)
              pure (Nothing, ref, secret)
    _ -> throwError (errorWithBody err500 (ErrorResponse "More than one project has this webhook address. Check the provider database before retrying." Nothing Nothing Nothing Nothing))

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


-- Webhook error -> HTTP

serverError :: WebhookError -> ServerError
serverError err =
  case err of
    WebhookPlanError msg -> errorWithBody err500 (ErrorResponse msg Nothing Nothing Nothing Nothing)
    WebhookCommandError cmdErr ->
      let CommandError spec exitCodeRaw stdoutText stderrText = cmdErr
          cmd = renderCommand spec
          exitCode = exitCodeToInt exitCodeRaw
          response = ErrorResponse "Provider command failed." (Just cmd) exitCode (Just stdoutText) (Just stderrText)
       in errorWithBody err500 response
