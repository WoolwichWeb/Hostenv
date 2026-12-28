{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.Webhook
  ( webhookHandler
  , webhookPausedForMove
  , loadPlan
  , runWebhookWorker
  , runWebhookWorkerWhile
  ) where

import Control.Concurrent (threadDelay)
import Control.Applicative ((<|>))
import Control.Exception (SomeException)
import Control.Monad (forM_, unless, void, when)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT)
import qualified Data.Aeson as A
import Data.Aeson.Types (Parser, parseMaybe)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BL
import Data.Int (Int64)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import System.IO (stderr)
import Servant

import Hostenv.Provider.Command (commandErrorText, runProviderGit)
import Hostenv.Provider.Util (randomToken,serviceFailure, trySynchronous)
import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..))
import Hostenv.Provider.Storage (requireDB,queueIsOpen,repositoryChangesAllowed)
import qualified Hostenv.Provider.DB.Publication as Publication
import Hostenv.Provider.DB (Problem(Denied,Stale))
import qualified Hostenv.Provider.DB.Intake as Intake
import qualified Hostenv.Provider.DB.Deliveries as Delivery
import qualified Hostenv.Provider.DB.Worker as Worker
import Hostenv.Provider.Handoff (recoverExpiredHandoff)
import qualified Hostenv.Provider.Decision as D
import Hostenv.Provider.RepositoryCheck (CheckedBranch(..), retryChecks)
import Hostenv.Provider.Publication (FleetOutcome(..), webhookErrorText, checkProviderBranch, releaseProposal, runFleetDeployment, runHandoffCutover, runHandoffRetirement, runPublication)
import Hostenv.Provider.Repo (tryWithCheckoutLock)
import Hostenv.Provider.Queue (processQueue)
import Hostenv.Provider.Http (ErrorResponse(..), errorWithBody)
import Hostenv.Provider.WebhookHost (updateOneWebhook)
import Hostenv.Provider.Service
  ( CommandError(..)
  , CommandOutput(..)
  , DeployResult(..)
  , WebhookConfig(..)
  , WebhookError(..)
  , externalRunnerStatus
  , verifyGitHubSignature
  , verifyGitLabToken
  )


loadPlan :: AppConfig -> IO BL.ByteString
loadPlan cfg =
  let AppConfig { appWebhookConfig = WebhookConfig { whPlanPath = planPath } } = cfg
   in BL.readFile planPath

webhookPausedForMove :: BL.ByteString
webhookPausedForMove = "This server cannot accept webhooks while Hostenv moves the provider service. Retry shortly."

webhookHandler :: AppConfig -> Text -> Maybe Text -> Maybe Text -> Maybe Text -> Maybe Text -> Maybe Text -> BL.ByteString -> Handler NoContent
webhookHandler cfg address mHubSig mGitlabToken key gitlab github rawBody =
  do
    registered <- liftIO (Intake.lookupEndpoint cfg.appDatabase address)
    endpoint <- case registered of
      Left Denied -> paused
      Right Nothing -> throwError err404
      other -> liftIO (requireDB (pure other)) >>= maybe (throwError err404) pure
    let provider = address == "provider"
    verifyWebhook (TE.encodeUtf8 endpoint.secret) (if provider then Nothing else mHubSig) mGitlabToken rawBody
    ref <- if provider then case A.decode rawBody >>= parseMaybe (A.withObject "GitLab push" parseProviderPush) of
      Just ("push", projectId, branch) | projectId == endpoint.project -> pure branch
      _ -> throwError (errorWithBody err400 (ErrorResponse "Send a GitLab push event from the configured provider project." Nothing Nothing Nothing Nothing))
      else pure "*"
    external <- case key <|> gitlab <|> github of
      Just value | not (T.null (T.strip value)) -> pure value
      _ -> liftIO (randomToken 24)
    let revision sha
          | elem (T.length sha) [40,64] && T.all (\c -> elem c ("0123456789abcdef" :: String)) sha = Just sha
          | otherwise = Nothing
        push = case sourcePush rawBody of
          Just (name,old,new) | not (T.null (T.strip name)) -> Delivery.Push external name (revision old) (revision new)
          _ -> Delivery.Push external ref Nothing Nothing
    result <- liftIO (Intake.accept cfg.appDatabase endpoint push)
    case result of
      Left Denied -> paused
      Left Stale -> throwError err404
      other -> liftIO (requireDB (pure other)) >> pure NoContent
  where
    paused :: Handler a
    paused = throwError err503 { errBody = webhookPausedForMove, errHeaders = [("Retry-After","5")] }
    parseProviderPush :: A.Object -> Parser (Text,Int64,Text)
    parseProviderPush obj = (,,) <$> obj A..: "object_kind" <*> obj A..: "project_id" <*> obj A..: "ref"

sourcePush :: BL.ByteString -> Maybe (Text, Text, Text)
sourcePush body = A.decode body >>= parseMaybe (A.withObject "push" parsePush)

parsePush :: A.Object -> Parser (Text, Text, Text)
parsePush obj = (,,) <$> obj A..: "ref" <*> obj A..: "before" <*> obj A..: "after"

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
  requireDB (Worker.restart cfg.appDatabase)
  loop
  where
    loop = do
      running <- keepRunning
      when running (runWebhookIteration cfg >> loop)

runWebhookIteration :: AppConfig -> IO ()
runWebhookIteration cfg = do
  result <- trySynchronous $ tryWithCheckoutLock cfg $ do
    open <- queueIsOpen cfg
    -- A receiving destination may need to retry an approval before
    -- retirement can finish. Keep deliveries paused until the queue opens.
    canReview <- if open then pure True else repositoryChangesAllowed cfg
    when canReview (retryChecks cfg)
    if open
      then do
        updateOneWebhook cfg
        processQueue cfg (runDelivery cfg)
      else do
        recoverExpiredHandoff cfg
        runHandoffCutover cfg
        runHandoffRetirement cfg
        pure False
  case result of
    Left err -> do
      logOperator ("Could not process a saved delivery. " <> serviceFailure err)
      threadDelay 5000000
    Right (Just True) -> pure ()
    Right _ -> threadDelay 1000000

-- Check under the checkout lock so the deployment and project publication
-- see the same branch history. A delivery can arrive during either operation.
runDelivery :: AppConfig -> Delivery.DeliveryClaim -> CheckedBranch -> IO Bool
runDelivery cfg delivery branch@(CheckedBranch commit confirmAdvance) = do
  scope <- requireDB (Delivery.details db delivery repo.projectPath)
  case scope of
    Delivery.Fleet seen -> do
      outcome <- trySynchronous $ runExceptT $ do
        baseline <- if T.null seen
          then do
            headCommit <- ExceptT (fmap (either (Left . WebhookCommandError) (Right . T.strip . (.outStdout))) $
              runProviderGit cfg cfg.appDataDir ["rev-parse", "HEAD"])
            liftIO $ requireDB (Publication.preserveBaseline db claim headCommit)
            pure headCommit
          else pure seen
        checkProviderBranch cfg repo baseline delivery branch
      case outcome of
        Right (Right (Just targets)) -> deploy targets
        Right (Right Nothing) -> finish Delivery.Unchanged Nothing
        failure -> defer Delivery.Temporary "Could not check the provider branch" (failureDetails failure)
      pure True
    Delivery.ProjectPush eventId generation name input pending own -> do
      let description = "Project " <> name
          record = requireDB . Delivery.reportProject db delivery
          report deployResult = logNodeDeployment name deployResult >> record (Delivery.Append (deploymentDetails deployResult))
          status body = record (Delivery.Status (description <> body))
          done = finish Delivery.Deployed (Just eventId)
      outcome <- trySynchronous $
        if not pending && own then pure (Right (Just D.PublishOnly))
        else runPublication cfg delivery repo eventId generation input (record . Delivery.Details) report
      case outcome of
        Right (Right Nothing) -> do
          logOperator ("A newer push for " <> name <> " will replace the unpublished project update.")
          finish Delivery.Replaced (Just eventId)
        Right (Right (Just targets)) -> do
          status $ case targets of
            D.PublishOnly | not pending && own -> " push already handled by Hostenv."
                          | otherwise -> " was added to the provider repository."
            _ -> " deployment succeeded."
          done
          logOperator ("Finished handling the GitLab push for " <> name <> ".")
        Right (Left (WebhookExternalRunnerRequired msg)) -> do
          let notice = description <> ". " <> msg
          finish (Delivery.Manual notice) (Just eventId)
          logOperator notice
        Right (Left (WebhookPinError reason)) ->
          defer (Delivery.SourceIssue Nothing) (description <> " needs a correction to the provider pins.") reason
        Right (Left (WebhookNeedsAccess scopeKey reason)) ->
          defer (Delivery.SourceIssue (Just scopeKey)) (description <> " is waiting for repository access.") reason
        Right (Left (WebhookProjectUnavailable msg)) -> do
          status (". " <> msg)
          logOperator (name <> ". " <> msg)
          done
        Right (Left (WebhookPaused reason body)) -> defer Delivery.Cleanup (reason <> " for " <> name) body
        Right (Left (WebhookWaitingForHostKeys keys)) -> do
          status " is waiting for SSH access."
          waitForKeys keys (description <> " is waiting for SSH access.")
        Right (Left (WebhookMoveConfirmation node)) ->
          defer Delivery.MoveReview (description <> " would repeat the cancelled move to " <> node <> ".") ""
        Right (Left (WebhookHandoffStarted msg)) -> logOperator msg
        _ -> defer Delivery.Temporary (description <> " will be retried. " <> failureDetails outcome) ""
      pure True
  where
    repo = cfg.appRepository
    db = cfg.appDatabase
    claim = Delivery.deliveryClaim delivery
    finish result key = do
      proposal <- maybe (pure Nothing) (requireDB . Publication.proposalFor db) key
      void (requireDB (Delivery.finish db delivery result))
      forM_ proposal (releaseProposal cfg)
    defer retry status body = do
      logOperator (T.unwords [status,body])
      proposals <- requireDB (Delivery.reschedule db delivery retry status body)
      mapM_ (releaseProposal cfg) proposals
    waitForKeys keys status = do
      logOperator (status <> " Open Servers to review access.")
      requireDB (Delivery.pauseForKeys db claim keys status)
    deploy targets = do
      requireDB (Delivery.startFleet db delivery ("Deploying changes from the provider branch " <> repo.branch <> "."))
      outcome <- trySynchronous (runExceptT (runFleetDeployment cfg delivery repo commit targets))
      case outcome of
        Right (Left (WebhookHandoffStarted message)) -> logOperator message
        Right (Right (FleetDeployed covered)) -> do
          case covered of
            Nothing -> finish Delivery.Deployed Nothing
            Just (key,n,revision) -> finish (Delivery.DeployedWithFleet key n revision) (Just key)
          confirmAdvance
        Right (Left (WebhookPaused reason body)) -> defer Delivery.Cleanup reason body
        Right (Right (FleetWaitingForHostKeys keys)) -> waitForKeys keys "Fleet deployment is waiting for SSH access"
        Right (Left (WebhookExternalRunnerRequired body)) -> defer Delivery.External externalRunnerStatus body
        Right (Left (WebhookPinError reason)) -> defer (Delivery.SourceIssue Nothing) "Check the provider pins" reason
        Right (Left (WebhookNeedsAccess scopeKey reason)) -> defer (Delivery.SourceIssue (Just scopeKey)) "Review repository access" reason
        failure -> do
          let body = case failure of
                Right (Left (WebhookCommandError err)) -> commandErrorText err <> err.errStdout
                _ -> failureDetails failure
          defer Delivery.Temporary "Fleet deployment failed" body

failureDetails :: Either SomeException (Either WebhookError a) -> Text
failureDetails = \case
  Left err -> serviceFailure err
  Right (Left err) -> webhookErrorText err
  Right (Right _) -> "See the node deployment results above."

logNodeDeployment :: Text -> DeployResult -> IO ()
logNodeDeployment project deploy =
  logOperator $
    "Deployment command for " <> project <> " on " <> deploymentOutcome deploy

deploymentDetails :: DeployResult -> Text
deploymentDetails deploy =
  "Deployment target " <> deploymentOutcome deploy

deploymentOutcome :: DeployResult -> Text
deploymentOutcome (DeploySucceeded node) = node <> " succeeded."
deploymentOutcome (DeployFailed node details) = node <> " failed.\n" <> T.strip details

logOperator :: Text -> IO ()
logOperator message = BS.hPut stderr (TE.encodeUtf8 ("Provider webhook. " <> message <> "\n"))
