{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.Migration
  ( Migration
  , MigrationState(..)
  , Preview(..)
  , newMigration
  , migrationState
  , prepareMigration
  , publishMigration
  ) where

import Control.Concurrent (forkFinally)
import Control.Concurrent.MVar (MVar, modifyMVar, newMVar, readMVar, swapMVar)
import Control.Exception (SomeException, displayException, mask_, try)
import Control.Monad (void)
import Data.Text (Text)
import qualified Data.Text as T

import Hostenv.Provider.Config (AppConfig, appWorkDir)
import Hostenv.Provider.Migration.Checkout (Preview(..), prepareCheckout, publishCheckout)
import Hostenv.Provider.Repo (withCheckoutLock)

data MigrationState
  = AwaitingMigration Text
  | Preparing
  | ReadyToPublish Preview Text
  | Publishing
  | Published [Text] Text

newtype Migration = Migration (MVar MigrationState)

newMigration :: Text -> IO Migration
newMigration = fmap Migration . newMVar . AwaitingMigration

migrationState :: Migration -> IO MigrationState
migrationState (Migration state) = readMVar state

prepareMigration :: AppConfig -> Migration -> IO Bool
prepareMigration cfg migration =
  launch migration start $ \_ -> do
    (result, logOutput) <- withCheckoutLock cfg (prepareCheckout (appWorkDir cfg))
    pure $ case result of
      Left reason -> AwaitingMigration (logOutput <> "\nCould not complete the Tack migration. " <> reason)
      Right preview -> ReadyToPublish preview logOutput
  where
    start (AwaitingMigration _) = Just (Preparing, AwaitingMigration)
    start (ReadyToPublish _ _) = Just (Preparing, AwaitingMigration)
    start _ = Nothing

publishMigration :: AppConfig -> Migration -> IO () -> Text -> IO Bool
publishMigration cfg migration activate reviewedTree =
  launch migration start $ \current ->
    case current of
      ReadyToPublish preview _ -> do
        (result, logOutput) <- withCheckoutLock cfg (publishCheckout (appWorkDir cfg) reviewedTree)
        case result of
          Left reason -> pure (ReadyToPublish preview (logOutput <> "\nCould not complete the Tack migration. " <> reason))
          Right () -> do
            activation <- try activate
            let detail = case activation of
                  Left err -> "\nThe migration was published. Check the provider-service journal and restart the service. " <>
                    T.pack (displayException (err :: SomeException))
                  Right () -> ""
            pure (Published preview.warnings (logOutput <> detail))
      _ -> pure current
  where
    start (ReadyToPublish preview _)
      | preview.tree == reviewedTree = Just (Publishing, ReadyToPublish preview)
    start _ = Nothing

launch :: Migration -> (MigrationState -> Maybe (MigrationState, Text -> MigrationState)) -> (MigrationState -> IO MigrationState) -> IO Bool
launch (Migration state) begin action = mask_ $ do
  job <- modifyMVar state $ \current -> case begin current of
    Nothing -> pure (current, Nothing)
    Just (running, failed) -> pure (running, Just (current, failed))
  case job of
    Nothing -> pure False
    Just (previous, failed) -> do
      void $ forkFinally (action previous) $ \result ->
        void (swapMVar state (either (failed . T.pack . displayException) id result))
      pure True
