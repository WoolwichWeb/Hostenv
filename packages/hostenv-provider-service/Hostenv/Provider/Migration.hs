{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.Migration
  ( ReviewedChange
  , Change(..)
  , ChangeState(..)
  , Preview(..)
  , newReviewedChange
  , reviewedChangeState
  , prepareChange
  , publishChange
  ) where

import Control.Concurrent (forkFinally)
import Control.Concurrent.MVar (MVar, modifyMVar, newMVar, readMVar, swapMVar)
import Control.Exception (SomeException, displayException, mask_, try)
import Control.Monad (void)
import Data.Text (Text)
import qualified Data.Text as T

import Hostenv.Provider.Config (AppConfig)
import Hostenv.Provider.Migration.Checkout (Change(..), Preview(..), changeDescription, prepareCheckout, publishCheckout)
import Hostenv.Provider.Repo (withCheckoutLock, withQueueChanges)

data ChangeState
  = AwaitingPreview Text
  | Preparing
  | ReadyToPublish Preview Text (Maybe Text)
  | Publishing
  | Published [Text] Text

newtype ReviewedChange = ReviewedChange (MVar ChangeState)

newReviewedChange :: Text -> IO ReviewedChange
newReviewedChange = fmap ReviewedChange . newMVar . AwaitingPreview

reviewedChangeState :: ReviewedChange -> IO ChangeState
reviewedChangeState (ReviewedChange state) = readMVar state

prepareChange :: AppConfig -> Change -> ReviewedChange -> IO Bool
prepareChange cfg change job =
  launch job start $ \_ -> do
    (result, logOutput) <- withCheckoutLock cfg (prepareCheckout cfg change)
    pure $ case result of
      Left reason -> AwaitingPreview (logOutput <> "\nCould not complete " <> changeDescription change <> ". " <> reason)
      Right preview -> ReadyToPublish preview logOutput Nothing
  where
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
                    T.pack (displayException (err :: SomeException))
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
        void (swapMVar state (either (failed . T.pack . displayException) id result))
      pure True
