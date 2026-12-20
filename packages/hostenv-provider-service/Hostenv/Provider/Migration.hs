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
  , reviewedKeyState
  , prepareChange
  , publishChange
  ) where

import Control.Concurrent (forkFinally)
import Control.Concurrent.MVar (MVar, modifyMVar, modifyMVar_, newMVar, readMVar)
import Control.Exception (mask_, try)
import Control.Monad (void)
import Data.Int (Int64)
import Data.Text (Text)
import Data.Time (UTCTime, getCurrentTime)
import Database.PostgreSQL.Simple (Only(..), execute, execute_, query, withTransaction)

import Hostenv.Provider.Util (serviceFailure)
import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..))
import Hostenv.Provider.DB (withDb)
import Hostenv.Provider.HostKeys (DeploymentIdentity(..), deploymentIdentity)
import Hostenv.Provider.RepositoryCheck
  ( Comparison(..), KeySource(..), KeyState(Missing), ServerKey(..), RepositoryStatus(..)
  , Result(..), correctsKeys, repositoryStatus, reserveComparison )
import Hostenv.Provider.Migration.Checkout (Change(..), Preview(..), KeyAdvice(..), changeDescription, prepareCheckout, publishCheckout)
import Hostenv.Provider.Repo (withCheckoutLock, withQueueChanges)

data ChangeState
  = AwaitingPreview Text
  | KeySetup KeyAdvice Text
  | Preparing
  | ReadyToPublish Preview Text (Maybe Text)
  | SupersededPublication Text Text
  | Publishing
  | Published [Text] Text UTCTime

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

-- Sign-in confirms access to the running servers. It cannot resolve a
-- failure to prepare or publish the next deployment plan.
clearSetupError :: AppConfig -> ReviewedChange -> IO ()
clearSetupError cfg (ReviewedChange state) = modifyMVar_ state $ \current ->
  case current of
    AwaitingPreview _ -> pure (AwaitingPreview "")
    KeySetup ManualSetup{} _ -> forgetAdvice cfg >> pure (AwaitingPreview "")
    KeySetup (Overridden _) _ -> pure (AwaitingPreview "")
    KeySetup (KeyProblem ProviderSettings _) _ -> pure (AwaitingPreview "")
    _ -> pure current

-- The worker can confirm a correction in a different process. Reconcile
-- before displaying or accepting a preview, keeping publication failures.
reviewedKeyState :: AppConfig -> ReviewedChange -> Either Text DeploymentIdentity -> IO (ChangeState, RepositoryStatus)
reviewedKeyState cfg (ReviewedChange state) identity = modifyMVar state $ \current -> do
  saved <- repositoryStatus cfg identity
  -- If PostgreSQL could not mark the old comparison historical, keep it
  -- out of both pages' current advice until a fresh check succeeds.
  let (change, status) = case (current, saved.result) of
        (Published (_:_) output published, Latest comparison)
          | comparison.checked <= published ->
              (current, saved { result = Historical comparison })
          | otherwise -> (Published [] output published, saved)
        _ -> (current, saved)
      keys = case status.result of
        Latest comparison -> comparison.keys
        _ -> []
      next = case change of
        _ | null keys -> change
        KeySetup (AlreadyConfigured _) _ -> AwaitingPreview ""
        KeySetup (Restricted _) _ -> AwaitingPreview ""
        KeySetup (DuplicateKey _) _ -> AwaitingPreview ""
        -- Comparing the branch repeats the provider check. It cannot
        -- resolve a plan failure while any server still needs the key.
        KeySetup (KeyProblem ProviderSettings _) _ -> AwaitingPreview ""
        KeySetup (KeyProblem ProposedPlan _) _
          | any ((== Missing) . (.state)) keys -> change
        _ | not (correctsKeys keys) -> change
        KeySetup {} -> AwaitingPreview ""
        AwaitingPreview _ -> AwaitingPreview ""
        ReadyToPublish _ _ Nothing -> AwaitingPreview ""
        _ -> change
  pure (next, (next, status))

-- The comparison and the advice must belong to the same request. Discard
-- the publish action too if another check started while we prepared it.
saveKeyPreview :: AppConfig -> Text -> ChangeState -> Int64 -> ChangeState -> IO ChangeState
saveKeyPreview cfg key previous request next = withDb cfg $ \conn -> withTransaction conn $ do
  -- A preview can fail before reaching GitLab. Only a repository check
  -- can replace the previous comparison error.
  accepted <- execute conn
    "UPDATE provider_repository_check SET historical = true WHERE request = ?" (Only request)
  if accepted /= 1 then pure fallback else do
    let repo = cfg.appRepository
    case next of
      KeySetup (ManualSetup reason file) _ -> void $ execute conn
        "INSERT INTO provider_key_advice (provider_url, branch, public_key, reason, key_file) VALUES (?, ?, ?, ?, ?) \
        \ON CONFLICT (provider_url, branch) DO UPDATE SET public_key = EXCLUDED.public_key, reason = EXCLUDED.reason, key_file = EXCLUDED.key_file"
        (repo.url, repo.branch, key, reason, file)
      _ -> void $ execute conn "DELETE FROM provider_key_advice WHERE provider_url = ? AND branch = ?" (repo.url, repo.branch)
    pure next
  where
    fallback = case previous of
      -- Preparing a replacement removes the reviewed checkout. Keep the
      -- failed push for diagnosis, but never offer its tree for retry.
      ReadyToPublish _ output (Just reason) -> SupersededPublication reason output
      ReadyToPublish _ _ Nothing -> AwaitingPreview ""
      _ -> previous

prepareChange :: AppConfig -> Change -> ReviewedChange -> IO Bool
prepareChange cfg change job =
  launch job keyPreview start $ \_ -> do
    (result, logOutput) <- withCheckoutLock cfg (prepareCheckout cfg change)
    pure $ case result of
      Left reason -> AwaitingPreview (logOutput <> "\nCould not complete " <> changeDescription change <> ". " <> reason)
      Right (Left advice) -> KeySetup advice logOutput
      Right (Right preview) -> ReadyToPublish preview logOutput Nothing
  where
    keyPreview = case change of
      DeploymentKey key -> Just (cfg, key)
      TackMigration -> Nothing
    start (KeySetup _ _) = Just (Preparing, AwaitingPreview)
    start (AwaitingPreview _) = Just (Preparing, AwaitingPreview)
    start (ReadyToPublish _ _ _) = Just (Preparing, AwaitingPreview)
    start SupersededPublication{} = Just (Preparing, AwaitingPreview)
    start Published{} | DeploymentKey _ <- change = Just (Preparing, AwaitingPreview)
    start _ = Nothing

publishChange :: AppConfig -> Change -> ReviewedChange -> IO () -> Text -> IO Bool
publishChange cfg change job activate reviewedTree =
  launch job Nothing start $ \current ->
    case current of
      ReadyToPublish preview _ _ -> do
        guarded <- withQueueChanges cfg (Right <$> publishCheckout cfg change reviewedTree)
        let (result, logOutput) = either (\reason -> (Left reason, "")) id guarded
        case result of
          Left reason -> pure (ReadyToPublish preview logOutput (Just reason))
          Right warnings -> do
            activation <- try activate
            let detail = case activation of
                  Left err -> "\nPublished " <> changeDescription change <> ". Check the provider-service journal and restart the service. " <>
                    serviceFailure err
                  Right () -> ""
            Published (preview.warnings <> warnings) (logOutput <> detail) <$> getCurrentTime
      _ -> pure current
  where
    start (ReadyToPublish preview _ _)
      | preview.tree == reviewedTree = Just (Publishing, \reason -> ReadyToPublish preview "" (Just reason))
    start _ = Nothing

launch :: ReviewedChange -> Maybe (AppConfig, Text)
       -> (ChangeState -> Maybe (ChangeState, Text -> ChangeState)) -> (ChangeState -> IO ChangeState) -> IO Bool
launch (ReviewedChange state) keyPreview begin action = mask_ $ do
  job <- modifyMVar state $ \current -> case begin current of
    Nothing -> pure (current, Nothing)
    Just (running, failed) -> do
      finish <- case keyPreview of
        Nothing -> pure pure
        Just (cfg, key) -> saveKeyPreview cfg key current <$> reserveComparison cfg
      pure (running, Just (current, failed, finish))
  case job of
    Nothing -> pure False
    Just (previous, failed, finish) -> do
      void $ forkFinally (action previous) $ \result ->
        modifyMVar_ state $ \_ -> do
          saved <- try $ finish (either (failed . serviceFailure) id result)
          pure (either (failed . serviceFailure) id saved)
      pure True
