{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.Migration
  ( ReviewedChange
  , Change(..)
  , ChangeState(..)
  , Preview(..)
  , KeyAdvice(..)
  , clearSetupError
  , newReviewedChange
  , newKeyPreview
  , reviewedChangeState
  , prepareChange
  , publishChange
  ) where

import Control.Concurrent (forkFinally)
import Control.Concurrent.MVar (MVar, modifyMVar, modifyMVar_, newMVar, readMVar, swapMVar)
import Control.Exception (mask_, try)
import Control.Monad (void)
import Data.Text (Text)
import Database.PostgreSQL.Simple (execute, execute_, query)

import Hostenv.Provider.Util (serviceFailure)
import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..))
import Hostenv.Provider.DB (withDb)
import Hostenv.Provider.HostKeys (DeploymentIdentity(..), deploymentIdentity)
import Hostenv.Provider.RepositoryCheck (reserveComparison, invalidateComparison)
import Hostenv.Provider.Migration.Checkout (Change(..), Preview(..), KeyAdvice(..), changeDescription, prepareCheckout, publishCheckout)
import Hostenv.Provider.Repo (withCheckoutLock, withQueueChanges)

data ChangeState
  = AwaitingPreview Text
  | KeySetup KeyAdvice Text
  | Preparing
  | ReadyToPublish Preview Text (Maybe Text)
  | Publishing
  | Published [Text] Text

newtype ReviewedChange = ReviewedChange (MVar ChangeState)

newReviewedChange :: Text -> IO ReviewedChange
newReviewedChange = fmap ReviewedChange . newMVar . AwaitingPreview

reviewedChangeState :: ReviewedChange -> IO ChangeState
reviewedChangeState (ReviewedChange state) = readMVar state

-- Only restore manual setup advice for the same repository, branch and
-- service key. Keep command output and permission to push in memory only.
newKeyPreview :: AppConfig -> IO ReviewedChange
newKeyPreview cfg = do
  let repo = cfg.appRepository
  saved <- withDb cfg $ \conn -> do
    -- A request from the previous service configuration may still be running.
    void $ execute_ conn "UPDATE provider_repository_check SET request = request + 1"
    query conn "SELECT public_key, reason, key_file FROM provider_key_advice WHERE provider_url = ? AND branch = ?"
      (repo.url, repo.branch)
  case saved of
    [(key, reason, file)] -> do
      identity <- deploymentIdentity cfg
      if identity == Right (ManagedIdentity key)
        then ReviewedChange <$> newMVar (KeySetup (ManualSetup reason file) "")
        else forgetAdvice cfg >> newReviewedChange ""
    _ -> newReviewedChange ""

forgetAdvice :: AppConfig -> IO ()
forgetAdvice cfg = withDb cfg $ \conn -> do
  let repo = cfg.appRepository
  void $ execute conn "DELETE FROM provider_key_advice WHERE provider_url = ? AND branch = ?" (repo.url, repo.branch)

-- A successful sign-in resolves setup advice, never a publication failure.
clearSetupError :: AppConfig -> ReviewedChange -> IO ()
clearSetupError cfg (ReviewedChange state) = modifyMVar_ state $ \current ->
  case current of
    AwaitingPreview _ -> pure (AwaitingPreview "")
    KeySetup ManualSetup{} _ -> forgetAdvice cfg >> pure (AwaitingPreview "")
    KeySetup (Overridden _) _ -> pure (AwaitingPreview "")
    _ -> pure current

prepareChange :: AppConfig -> Change -> ReviewedChange -> IO Bool
prepareChange cfg change job =
  launch job start $ \_ -> do
    invalidate <- case change of
      DeploymentKey _ -> invalidateComparison cfg <$> reserveComparison cfg
      TackMigration -> pure (pure ())
    (result, logOutput) <- withCheckoutLock cfg (prepareCheckout cfg change)
    invalidate
    case (change, result) of
      (DeploymentKey key, Right (Left (ManualSetup reason file))) -> withDb cfg $ \conn -> do
        let repo = cfg.appRepository
        void $ execute conn
          "INSERT INTO provider_key_advice (provider_url, branch, public_key, reason, key_file) VALUES (?, ?, ?, ?, ?) \
          \ON CONFLICT (provider_url, branch) DO UPDATE SET public_key = EXCLUDED.public_key, reason = EXCLUDED.reason, key_file = EXCLUDED.key_file"
          (repo.url, repo.branch, key, reason, file)
      (DeploymentKey _, _) -> forgetAdvice cfg
      _ -> pure ()
    pure $ case result of
      Left reason -> AwaitingPreview (logOutput <> "\nCould not complete " <> changeDescription change <> ". " <> reason)
      Right (Left advice) -> KeySetup advice logOutput
      Right (Right preview) -> ReadyToPublish preview logOutput Nothing
  where
    start (KeySetup _ _) = Just (Preparing, AwaitingPreview)
    start (AwaitingPreview _) = Just (Preparing, AwaitingPreview)
    start (ReadyToPublish _ _ _) = Just (Preparing, AwaitingPreview)
    start _ = Nothing

publishChange :: AppConfig -> Change -> ReviewedChange -> IO () -> Text -> IO Bool
publishChange cfg change job activate reviewedTree =
  launch job start $ \current ->
    case current of
      ReadyToPublish preview _ _ -> do
        guarded <- withQueueChanges cfg (Right <$> publishCheckout cfg change reviewedTree)
        let (result, logOutput) = either (\reason -> (Left reason, "")) id guarded
        case result of
          Left reason -> pure (ReadyToPublish preview logOutput (Just reason))
          Right () -> do
            activation <- try activate
            let detail = case activation of
                  Left err -> "\nPublished " <> changeDescription change <> ". Check the provider-service journal and restart the service. " <>
                    serviceFailure err
                  Right () -> ""
            pure (Published preview.warnings (logOutput <> detail))
      _ -> pure current
  where
    start (ReadyToPublish preview _ _)
      | preview.tree == reviewedTree = Just (Publishing, \reason -> ReadyToPublish preview "" (Just reason))
    start _ = Nothing

launch :: ReviewedChange -> (ChangeState -> Maybe (ChangeState, Text -> ChangeState)) -> (ChangeState -> IO ChangeState) -> IO Bool
launch (ReviewedChange state) begin action = mask_ $ do
  job <- modifyMVar state $ \current -> case begin current of
    Nothing -> pure (current, Nothing)
    Just (running, failed) -> pure (running, Just (current, failed))
  case job of
    Nothing -> pure False
    Just (previous, failed) -> do
      void $ forkFinally (action previous) $ \result ->
        void (swapMVar state (either (failed . serviceFailure) id result))
      pure True
