{-# LANGUAGE OverloadedStrings, OverloadedRecordDot #-}
module Hostenv.Provider.Reconcile (reconcile) where

import Control.Monad (forM_)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except
import Data.Int (Int64)
import Data.Text (Text)
import qualified Data.Text as T
import System.FilePath ((</>))

import Hostenv.Provider.Command (commandErrorText,runProviderGit)
import Hostenv.Provider.Config (AppConfig(..),ProviderRepository(..),appWorkDir)
import Hostenv.Provider.Service (CommandOutput(..))
import Hostenv.Provider.Storage (databaseResult)
import qualified Hostenv.Provider.DB.Recovery as R
import qualified Hostenv.Provider.Generation as G
import qualified Hostenv.Provider.GenerationTransfer as Transfer

-- The caller holds the checkout lock until the last decision commits.
-- Git and the selected link are inspected outside the database transaction.
reconcile :: AppConfig -> IO (Either Text ())
reconcile cfg = runExceptT $ do
  attempts <- ExceptT (databaseResult (R.abandoned db))
  forM_ attempts $ \attempt -> do
    observation <- case R.intendedGeneration attempt of
      Nothing -> pure R.Unavailable
      Just _ -> lift (either (const R.Unavailable) id <$> runExceptT observe)
    _ <- ExceptT (databaseResult (R.recoverAttempt db attempt observation))
    pure ()
  where
    db = cfg.appDatabase
    root = appWorkDir cfg </> G.localRoot
    observe = do
      let git args = withExceptT commandErrorText (ExceptT (runProviderGit cfg cfg.appDataDir args))
      _ <- git ["fetch","--no-tags","--","origin","refs/heads/" <> cfg.appRepository.branch]
      tip <- git ["rev-parse","FETCH_HEAD"]
      selected <- G.current root
      number <- Transfer.selection root
      let observed = R.Observed (T.strip tip.outStdout)
      case (selected,number) of
        (Nothing,Nothing) -> pure (observed R.Missing)
        (Just path,Just n) | n>0 && n<=fromIntegral (maxBound :: Int64) -> pure (observed (R.Selected path (fromIntegral n)))
        _ -> pure R.Unavailable
