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
import Control.Exception (SomeException)
import Control.Monad (forM_, unless, void, when)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT)
import qualified Data.Aeson as A
import Data.Aeson.Types (Parser, parseMaybe)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BL
import Data.Int (Int64)
import Data.Maybe (isJust)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Database.PostgreSQL.Simple (Connection, Only(..), execute, query, query_, withTransaction)
import System.IO (stderr)
import Servant

import Hostenv.Provider.Command (commandErrorText, runProviderGit)
import Hostenv.Provider.Util (serviceFailure, trySynchronous)
import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..))
import Hostenv.Provider.DB (WebhookIntake(..), enqueueProjectPush, enqueueProviderPush, finishProjectDelivery, isOwnProviderPush, lockWebhookIntake, queueIsOpen, repositoryChangesAllowed, providerProjectId, providerPushProjectId, withDb)
import Hostenv.Provider.Handoff (recoverExpiredHandoff)
import qualified Hostenv.Provider.Decision as D
import Hostenv.Provider.RepositoryCheck (CheckedBranch(..), retryChecks)
import Hostenv.Provider.Publication (FleetOutcome(..), checkProviderBranch, releaseProposal, runFleetDeployment, runHandoffCutover, runHandoffRetirement, runPublication)
import Hostenv.Provider.Repo (tryWithCheckoutLock)
import Hostenv.Provider.Http (ErrorResponse(..), errorWithBody)
import Hostenv.Provider.WebhookHost (updateOneWebhook)
import Hostenv.Provider.Service
  ( CommandError(..)
  , CommandOutput(..)
  , DeployResult(..)
  , WebhookConfig(..)
  , WebhookError(..)
  , WebhookResult(..)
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

webhookHandler :: AppConfig -> Text -> Maybe Text -> Maybe Text -> BL.ByteString -> Handler NoContent
webhookHandler cfg address mHubSig mGitlabToken rawBody =
  Handler $ ExceptT $ withDb cfg $ \conn -> withTransaction conn $ do
    intake <- lockWebhookIntake conn
    runHandler $ case intake of
      Nothing -> throwError (err503
        { errBody = webhookPausedForMove
        , errHeaders = [("Retry-After", "5")]
        })
      Just mode
        | address == "provider" -> acceptProviderPush cfg conn mode mGitlabToken rawBody
        | otherwise -> acceptProjectPush cfg conn mode address mHubSig mGitlabToken rawBody

acceptProviderPush :: AppConfig -> Connection -> WebhookIntake -> Maybe Text -> BL.ByteString -> Handler NoContent
acceptProviderPush cfg conn intake mGitlabToken rawBody = do
  let repo = cfg.appRepository
  registration <- liftIO $ do
    project <- providerProjectId conn repo
    case project of
      Nothing -> pure Nothing
      Just (repoId, key) -> do
        secrets <- query conn "SELECT secret FROM webhooks WHERE (provider_host, provider_repo_id) = (?, ?) FOR SHARE" (repo.identityHost, key)
        pure $ case secrets of
          [Only secret] -> Just (repoId, secret)
          _ -> Nothing
  (repoId, secret) <- maybe (throwError err404) pure registration
  verifyWebhook (TE.encodeUtf8 secret) Nothing mGitlabToken rawBody
  case A.decode rawBody >>= parseMaybe (A.withObject "GitLab push" parseProviderPush) of
    Just ("push", projectId, ref)
      | projectId == repoId -> do
          liftIO $ when (ref == "refs/heads/" <> repo.branch) $ case intake of
            QueueDeliveries -> enqueueProviderPush conn repo
            BufferDeliveries -> void $ execute conn "INSERT INTO provider_delivery_buffer DEFAULT VALUES" ()
          pure NoContent
    _ -> throwError (errorWithBody err400 (ErrorResponse "Send a GitLab push event from the configured provider project." Nothing Nothing Nothing Nothing))
  where
    parseProviderPush :: A.Object -> Parser (Text, Int64, Text)
    parseProviderPush obj = (,,) <$> obj A..: "object_kind" <*> obj A..: "project_id" <*> obj A..: "ref"
acceptProjectPush :: AppConfig -> Connection -> WebhookIntake -> Text -> Maybe Text -> Maybe Text -> BL.ByteString -> Handler NoContent
acceptProjectPush cfg conn intake address mHubSig mGitlabToken rawBody = do
  registrations <- liftIO $
    query conn
      "SELECT projects.id, webhooks.secret, projects.git_host, projects.repo_id FROM projects JOIN webhooks ON webhooks.project_id = projects.id WHERE projects.webhook_address = ? FOR SHARE OF projects, webhooks"
      (Only address)
  case registrations of
    [(pid, secret, host, repoId)] -> do
      verifyWebhook (TE.encodeUtf8 secret) mHubSig mGitlabToken rawBody
      let push = sourcePush rawBody
          (ref, before, after) = maybe ("", "", "") id push
      liftIO $ do
        ownPush <- isOwnProviderPush conn cfg.appRepository host repoId push
        unless ownPush $ case intake of
          QueueDeliveries -> enqueueProjectPush conn pid (ref, before, after)
          BufferDeliveries -> void $ execute conn
            "INSERT INTO provider_delivery_buffer (project_id, ref, before_commit, after_commit) VALUES (?, ?, ?, ?)"
            (pid, ref, before, after)
      pure NoContent
    _ -> throwError err404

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
  running <- keepRunning
  when running $ do
    runWebhookIteration cfg
    runWebhookWorkerWhile cfg keepRunning

runWebhookIteration :: AppConfig -> IO ()
runWebhookIteration cfg = do
  result <- trySynchronous $ tryWithCheckoutLock cfg $ do
    open <- queueIsOpen cfg
    -- A receiving destination may need to retry an approval before
    -- retirement can finish. Keep deliveries paused until the queue opens.
    canReview <- if open then pure True else withDb cfg repositoryChangesAllowed
    when canReview (retryChecks cfg)
    if open
      then do
        updateOneWebhook cfg
        -- A later fleet deployment can cover a pending project publication.
        -- Keep accepting pushes, but resume neither path without operator review.
        blocked <- withDb cfg $ \conn -> query_ conn
          "SELECT EXISTS (SELECT FROM provider_branch_deployment WHERE waiting_for_cleanup) OR EXISTS (SELECT FROM webhook_events WHERE waiting_for_cleanup)"
        if blocked == [Only False]
          then do
            fleet <- runFleetIteration cfg
            maybe (runProjectIteration cfg) pure fleet
          else pure False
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
runFleetIteration :: AppConfig -> IO (Maybe Bool)
runFleetIteration cfg = do
  let repo = cfg.appRepository
  rows <- withDb cfg $ \conn ->
    query conn "SELECT seen_commit, delivery_generation, COALESCE(retry_at <= now(), false) FROM provider_branch_deployment WHERE (provider_url, provider_branch) = (?, ?) AND (retry_at IS NOT NULL OR pending_ssh IS NOT NULL)"
      (repo.url, repo.branch)
  case rows of
    [(seen, generation, True)] -> check repo seen generation >> pure (Just True)
    [(_, _, False)] -> pure (Just False)
    _ -> pure Nothing
  where
    check repo seen generation = do
      outcome <- trySynchronous $ runExceptT $ do
        baseline <- if T.null seen
          then do
            headCommit <- ExceptT (fmap (either (Left . WebhookCommandError) (Right . T.strip . (.outStdout))) $
              runProviderGit cfg cfg.appDataDir ["rev-parse", "HEAD"])
            liftIO $ withDb cfg $ \conn -> void $ execute conn
              "UPDATE provider_branch_deployment SET seen_commit = ? WHERE (provider_url, provider_branch) = (?, ?)"
              (headCommit, repo.url, repo.branch)
            pure headCommit
          else pure seen
        checkProviderBranch cfg repo baseline
      case outcome of
        Right (Right (tip, Just targets)) -> deploy repo tip generation targets
        Right (Right (CheckedBranch tip _, Nothing)) ->
          withDb cfg $ \conn -> void $ execute conn
            "UPDATE provider_branch_deployment SET seen_commit = ?, attempted_commit = NULL, pending_ssh = NULL, retry_at = CASE WHEN delivery_generation = ? THEN NULL ELSE retry_at END, status = CASE WHEN status IN ('Could not check the provider branch', 'Fleet deployment is waiting for SSH host key approval', 'Fleet deployment is waiting for SSH access') THEN '' ELSE status END, details = CASE WHEN status = 'Could not check the provider branch' THEN '' ELSE details END WHERE (provider_url, provider_branch) = (?, ?)"
            (tip, generation, repo.url, repo.branch)
        failure -> retry repo generation "Could not check the provider branch" (failureDetails failure)

    deploy repo (CheckedBranch commit confirmAdvance) generation targets = do
      withDb cfg $ \conn -> void $ execute conn
        "UPDATE provider_branch_deployment SET attempted_commit = ?, access_scope = NULL, status = 'Preparing or deploying the fleet', details = ? WHERE (provider_url, provider_branch) = (?, ?)"
        (commit, "Deploying changes from the provider branch " <> repo.branch <> ".", repo.url, repo.branch)
      outcome <- trySynchronous (runExceptT (runFleetDeployment cfg repo commit targets))
      case outcome of
        Right (Right (FleetDeployed covered)) -> do
          proposals <- withDb cfg $ \conn -> withTransaction conn $ do
            _ <- execute conn
              "UPDATE provider_branch_deployment SET seen_commit = ?, deployed_commit = ?, attempted_commit = NULL, pending_ssh = NULL, status = 'Fleet deployment succeeded', details = '', retry_at = CASE WHEN delivery_generation = ? THEN NULL ELSE retry_at END WHERE (provider_url, provider_branch) = (?, ?)"
              (commit, commit, generation, repo.url, repo.branch)
            case covered of
              Nothing -> pure []
              Just (eventId, projectGeneration) -> do
                _ <- execute conn
                  "UPDATE provider_project_deployment SET status = 'Project update deployed with the fleet' WHERE event_id = ?" (Only eventId)
                finishProjectDelivery conn eventId projectGeneration
          confirmAdvance
          forM_ proposals $ \(Only proposal) -> releaseProposal cfg proposal
        Right (Left (WebhookPaused reason details)) -> do
          logOperator (reason <> ". " <> details)
          withDb cfg $ \conn -> void $ execute conn
            "UPDATE provider_branch_deployment SET waiting_for_cleanup = true, retry_at = NULL, pending_ssh = NULL, status = ?, details = ? WHERE (provider_url, provider_branch) = (?, ?)"
            (reason, details, repo.url, repo.branch)
        Right (Right (FleetWaitingForHostKeys keys)) -> do
          let status = "Fleet deployment is waiting for SSH access" :: Text
          logOperator (status <> ". Open Servers to see which servers are waiting.")
          withDb cfg $ \conn -> void $ execute conn
            "UPDATE provider_branch_deployment SET pending_ssh = ?::jsonb, status = ?, details = '', retry_at = CASE WHEN delivery_generation = ? THEN NULL ELSE retry_at END WHERE (provider_url, provider_branch) = (?, ?)"
            (keys, status, generation, repo.url, repo.branch)
        Right (Left (WebhookExternalRunnerRequired details)) -> do
          logOperator details
          withDb cfg $ \conn -> void $ execute conn
            "UPDATE provider_branch_deployment SET pending_ssh = NULL, status = ?, details = ?, retry_at = CASE WHEN delivery_generation = ? THEN NULL ELSE retry_at END WHERE (provider_url, provider_branch) = (?, ?)"
            (externalRunnerStatus, details, generation, repo.url, repo.branch)
        Right (Left (WebhookPinError reason)) -> withDb cfg $ \conn -> void $ execute conn
          "UPDATE provider_branch_deployment SET pending_ssh=NULL, status='Check the provider pins', details=?, retry_at=CASE WHEN delivery_generation=? THEN 'infinity' ELSE retry_at END WHERE (provider_url,provider_branch)=(?,?)"
          (reason,generation,repo.url,repo.branch)
        Right (Left (WebhookNeedsAccess scope reason)) -> withDb cfg $ \conn -> void $ execute conn
          "UPDATE provider_branch_deployment SET pending_ssh=NULL, status='Review repository access', details=?, access_scope=?, retry_at=CASE WHEN delivery_generation=? THEN 'infinity' ELSE retry_at END WHERE (provider_url,provider_branch)=(?,?)"
          (reason,scope,generation,repo.url,repo.branch)
        failure -> do
          let details = case failure of
                Right (Left (WebhookCommandError err)) -> commandErrorText err <> err.errStdout
                _ -> failureDetails failure
          retry repo generation "Fleet deployment failed" details

    retry :: ProviderRepository -> Int64 -> Text -> Text -> IO ()
    retry repo generation status details = do
      logOperator (status <> ". Will retry the provider branch " <> repo.branch <> ". " <> details)
      withDb cfg $ \conn -> void $ execute conn
        "UPDATE provider_branch_deployment SET status = ?, details = ?, pending_ssh = NULL, retry_at = CASE WHEN delivery_generation = ? THEN clock_timestamp() + interval '30 seconds' ELSE retry_at END WHERE (provider_url, provider_branch) = (?, ?)"
        (status, details, generation, repo.url, repo.branch)

runProjectIteration :: AppConfig -> IO Bool
runProjectIteration cfg = do
    -- Skip the event only if every saved delivery matches a Hostenv push.
    let repo = cfg.appRepository
    rows <- withDb cfg $ \conn -> do
      providerProject <- providerPushProjectId conn repo
      query conn
        "SELECT event.id, COALESCE(publication.generation, event.generation), project.org, project.project, project.flake_input, publication.event_id IS NOT NULL, \
        \COALESCE((SELECT bool_and(published.repository_host IS NOT NULL) FROM webhook_event_push AS delivery \
        \LEFT JOIN provider_published_push AS published ON published.repository_host = ? AND published.repository_host = project.git_host \
        \AND published.repository_id = ? AND project.repo_id = ? \
        \AND published.ref = delivery.ref AND published.before_commit = delivery.before_commit AND published.after_commit = delivery.after_commit \
        \WHERE delivery.event_id = event.id), false) \
        \FROM webhook_events AS event JOIN projects AS project ON project.id = event.project_id LEFT JOIN provider_publication AS publication ON publication.event_id = event.id \
        \WHERE (NOT event.waiting_for_host_key OR (publication.deploy_commit IS NULL AND publication.generation > 0 AND event.generation > publication.generation)) \
        \AND event.move_review_generation IS DISTINCT FROM event.generation \
        \AND event.available_at <= now() AND (publication.event_id IS NOT NULL OR NOT EXISTS (SELECT FROM provider_publication)) \
        \ORDER BY event.available_at, event.id LIMIT 1"
        (repo.identityHost, snd <$> providerProject, fst <$> providerProject) :: IO [(Int64, Int64, Text, Text, Text, Bool, Bool)]
    case rows of
      [(eventId, generation, org, project, input, pending, onlyPublishedPushes)] -> do
        let finishWith update = do
              proposals <- withDb cfg $ \conn -> withTransaction conn $ do
                update conn
                finishProjectDelivery conn eventId generation
              forM_ proposals $ \(Only commit) -> releaseProposal cfg commit
            finish = finishWith (const (pure ()))
            retry message = withDb cfg $ \conn -> void $ execute conn
              "UPDATE webhook_events SET available_at = clock_timestamp() + interval '30 seconds', \
              \failure = ?, failure_details = deployment.details, waiting_for_access=false, access_scope=NULL FROM provider_project_deployment AS deployment \
              \WHERE webhook_events.id = ? AND deployment.event_id = webhook_events.id"
              (message, eventId)
        let projectName = org <> "/" <> project
        let describeProject = "Project " <> projectName
            reportScope scope = withDb cfg $ \conn -> void $ execute conn
              "UPDATE provider_project_deployment SET details = ? WHERE event_id = ?" (scope, eventId)
            report deploy = do
              logNodeDeployment projectName deploy
              withDb cfg $ \conn -> void $ execute conn
                "UPDATE provider_project_deployment SET details = details || ? WHERE event_id = ?"
                ("\n" <> deploymentDetails deploy, eventId)
            status message = withDb cfg $ \conn -> void $ execute conn
              "UPDATE provider_project_deployment SET status = ? WHERE event_id = ?" (describeProject <> message, eventId)
            -- A published revision still owns this delivery when another push
            -- has advanced the event. Leave the newer generation queued.
            pauseSource message reason target = do
              let summary = describeProject <> message
              changed <- withDb cfg $ \conn -> withTransaction conn $ do
                count <- execute conn
                  "UPDATE webhook_events AS event SET available_at='infinity', waiting_for_access=?, access_scope=?, failure=?, failure_details=? \
                  \WHERE event.id=? AND COALESCE((SELECT generation FROM provider_publication \
                  \WHERE event_id=event.id AND (deploy_commit IS NOT NULL OR generation=0)),event.generation)=?"
                  (isJust target, target :: Maybe Text, summary, reason :: Text, eventId, generation)
                when (count == 1) $ void $ execute conn
                  "UPDATE provider_project_deployment SET status=?, details=? WHERE event_id=?"
                  (summary,reason,eventId)
                pure count
              unless (changed == 1) $
                logOperator (describeProject <> " changed during the source check. The worker will check the latest push.")
            waitForHostKeys keys = do
              withDb cfg $ \conn -> void $ execute conn
                "UPDATE webhook_events SET failure = NULL, failure_details = NULL, waiting_for_host_key = true, pending_ssh = ?::jsonb WHERE id = ?"
                (keys :: Maybe Text, eventId)
              status " is waiting for SSH access."
              logOperator (describeProject <> " is waiting for SSH access. Open Servers to review access.")
        withDb cfg $ \conn -> void $ execute conn
          "INSERT INTO provider_project_deployment (singleton, event_id, generation, status) VALUES (TRUE, ?, ?, ?) \
          \ON CONFLICT (singleton) DO UPDATE SET event_id = EXCLUDED.event_id, generation = EXCLUDED.generation, status = EXCLUDED.status, details = ''"
          (eventId, generation, describeProject <> " is being prepared or deployed.")
        outcome <- trySynchronous $ do
          if not pending && onlyPublishedPushes
            then pure (Right (Just (WebhookResult D.PublishOnly [] [] True)))
            else runPublication cfg cfg.appRepository eventId generation input reportScope report
        case outcome of
          Right (Right Nothing) -> do
            logOperator ("A newer push for " <> projectName <> " will replace the project update that has yet to reach the provider branch.")
            finish
          Right (Right (Just success)) | success.webhookOk -> do
            status $ case success.webhookTargets of
              D.PublishOnly | not pending && onlyPublishedPushes -> " push already handled by Hostenv."
                 | otherwise -> " was added to the provider repository."
              _ -> " deployment succeeded."
            logOperator ("Finished handling the GitLab push for " <> projectName <> ".")
            finish
          Right (Left (WebhookExternalRunnerRequired msg)) -> do
            let notice = describeProject <> ". " <> msg
            finishWith $ \conn -> do
              void $ execute conn
                "INSERT INTO provider_project_manual_notice (event_id, generation, project_id, details) SELECT id, ?, project_id, ? FROM webhook_events WHERE id = ? ON CONFLICT (event_id, generation) DO NOTHING"
                (generation, notice, eventId)
              void $ execute conn "DELETE FROM provider_project_deployment WHERE event_id = ?" (Only eventId)
            logOperator notice
          Right (Left (WebhookPinError reason)) ->
            pauseSource " needs a correction to the provider pins." reason Nothing
          Right (Left (WebhookNeedsAccess scope reason)) ->
            pauseSource " is waiting for repository access." reason (Just scope)
          Right (Left (WebhookProjectUnavailable msg)) -> do
            status (". " <> msg)
            logOperator (projectName <> ". " <> msg)
            finish
          Right (Left (WebhookPaused reason details)) -> do
            let message = reason <> " for " <> projectName
            logOperator (message <> ". " <> details)
            withDb cfg $ \conn -> void $ execute conn
              "UPDATE webhook_events SET waiting_for_cleanup = true, failure = ?, failure_details = deployment.details || E'\\n' || ? \
              \FROM provider_project_deployment AS deployment WHERE webhook_events.id = ? AND deployment.event_id = webhook_events.id"
              (message, details, eventId)
          Right (Left (WebhookWaitingForHostKeys keys)) -> waitForHostKeys (Just keys)
          Right (Left (WebhookMoveConfirmation node)) -> do
            -- Release the unpublished proposal so other projects can proceed.
            -- Confirmation will plan the saved deliveries again.
            proposals <- withDb cfg $ \conn -> withTransaction conn $ do
              void $ execute conn
                "UPDATE webhook_events SET move_review_generation = ?, failure = NULL, failure_details = NULL WHERE id = ?"
                (generation, eventId)
              query conn "DELETE FROM provider_publication WHERE event_id = ? AND deploy_commit IS NULL RETURNING proposed_commit" (Only eventId)
            forM_ proposals $ \(Only commit) -> releaseProposal cfg commit
            status (" would repeat the cancelled move to " <> node <> ".")
          Right (Left (WebhookHandoffStarted msg)) -> do
            withDb cfg $ \conn -> void $ execute conn
              "UPDATE webhook_events SET failure = NULL, failure_details = NULL WHERE id = ?" (Only eventId)
            status " triggered a move of the provider service. See the move notice on the Projects page."
            logOperator msg
          _ -> do
            let message = describeProject <> " will be retried. " <> failureDetails outcome
            retry message
            logOperator message
        pure $ case outcome of
          Right (Left WebhookPinError{}) -> False
          Right (Left WebhookNeedsAccess{}) -> False
          _ -> True
      _ -> pure False

failureDetails :: Either SomeException (Either WebhookError a) -> Text
failureDetails = \case
  Left err -> serviceFailure err
  Right (Left (WebhookCommandError err)) -> commandErrorText err
  Right (Left (WebhookPlanError msg)) -> msg
  Right (Left (WebhookNeedsAccess _ msg)) -> msg
  Right (Left (WebhookPinError msg)) -> msg
  Right (Left (WebhookProjectUnavailable msg)) -> msg
  Right (Left (WebhookExternalRunnerRequired msg)) -> msg
  Right (Left (WebhookMoveConfirmation node)) -> "Confirm the move to " <> node <> " on Deployments."
  Right (Left (WebhookHandoffStarted msg)) -> msg
  Right (Left (WebhookPaused _ msg)) -> msg
  Right (Left (WebhookWaitingForHostKeys _)) -> "Review the pending SSH host keys before retrying."
  Right (Right _) -> "See the node deployment results above."

logNodeDeployment :: Text -> DeployResult -> IO ()
logNodeDeployment project deploy =
  logOperator $
    "Deployment command for " <> project <> " on " <> deploy.deployNode <> deploymentOutcome deploy

deploymentDetails :: DeployResult -> Text
deploymentDetails deploy =
  "Deployment target " <> deploy.deployNode <> deploymentOutcome deploy

deploymentOutcome :: DeployResult -> Text
deploymentOutcome deploy
  | deploy.deploySuccess = " succeeded."
  | otherwise = " failed.\n" <> T.strip (deploy.deployStdout <> "\n" <> deploy.deployStderr)

logOperator :: Text -> IO ()
logOperator message = BS.hPut stderr (TE.encodeUtf8 ("Provider webhook. " <> message <> "\n"))
