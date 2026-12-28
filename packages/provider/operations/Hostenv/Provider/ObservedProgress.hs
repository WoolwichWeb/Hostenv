module Hostenv.Provider.ObservedProgress
  ( ObservedProgress, observeProgress, progress, outputs, selection ) where

import Control.Monad (forM, unless)
import Control.Monad.Trans.Except (runExceptT, throwE, withExceptT)
import Data.Int (Int64)
import Data.Text (Text)
import Data.Text qualified as T
import Hostenv.Provider.Generation qualified as G
import Hostenv.Provider.GenerationTransfer qualified as Transfer
import Hostenv.Provider.Progress qualified as E
import Hostenv.Provider.ProjectUpdates (nix)
import Hostenv.Provider.SigningTarget (deployProfilePathInstallableAt)

data ObservedProgress = Observed E.ProgressEvent [(E.Target,Text)] (Maybe (FilePath,Int64))

progress :: ObservedProgress -> E.ProgressEvent
progress (Observed event _ _) = event

outputs :: ObservedProgress -> [(E.Target,Text)]
outputs (Observed _ paths _) = paths

selection :: ObservedProgress -> Maybe (FilePath,Int64)
selection (Observed _ _ selected) = selected

-- Run under the checkout lock, before opening the database transaction.
observeProgress :: FilePath -> E.ProgressEvent -> IO (Either E.Problem ObservedProgress)
observeProgress root event = runExceptT $ withExceptT (E.Failure E.Recording) $ case event of
  E.DeploymentPlanned store _ targets -> do
    ref <- G.entryPoint store
    paths <- forM targets $ \t@(E.Target node profile) -> do
      path <- withExceptT ((node <> "." <> profile <> " ") <>) $
        T.strip <$> nix "." ["eval","--raw","--no-update-lock-file","--no-write-lock-file",
          T.unpack (deployProfilePathInstallableAt ref node profile) <> ".outPath"]
      pure (t,path)
    pure (Observed event paths Nothing)
  E.DeploymentStarted -> do
    selected <- G.current root
    number <- Transfer.selection root
    case (selected,number) of
      (Just path,Just n) | n > 0 && n <= fromIntegral (maxBound :: Int64) ->
        pure (Observed event [] (Just (path,fromIntegral n)))
      _ -> throwE "Check the selected provider-plan link and its generation number before retrying."
  E.SelectionNotMade -> do
    selected <- G.current root
    unless (selected == Nothing) $
      throwE "Compare the existing provider-plan link with the intended generation before retrying."
    pure (Observed event [] Nothing)
  E.GenerationPrepared{} -> throwE "Save the complete preparation before reporting its name."
  _ -> pure (Observed event [] Nothing)
