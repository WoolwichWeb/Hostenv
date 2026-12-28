{-# LANGUAGE OverloadedRecordDot, OverloadedStrings, ImportQualifiedPost #-}
module Hostenv.Provider.Queue (enqueue, follow, processQueue, workerReady, publisherFor, report, reportOn, Report(..), newHistory, HistoryCache) where

import Control.Concurrent.MVar
import Control.Concurrent (threadDelay)
import Control.Monad (void,when)
import Control.Monad.Trans.Except (runExceptT)
import Data.Int (Int64)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime)
import Hostenv.Provider.Config (AppConfig(..),ProviderRepository(..),appWorkDir)
import Hostenv.Provider.Generation qualified as Gen
import System.FilePath ((</>),takeFileName)
import Hostenv.Provider.DB qualified as DB
import Hostenv.Provider.DB.Deliveries qualified as Auto
import Hostenv.Provider.DB.Reports qualified as Reports
import Hostenv.Provider.DB.Requests qualified as Requests
import Hostenv.Provider.DB.Worker qualified as Worker
import Hostenv.Provider.Storage (ProjectRow,requireDB,describeProblem)
import Hostenv.Provider.Progress qualified as E
import Hostenv.Provider.Handoff (MoveStatus(..),handoffStatus)
import Hostenv.Provider.Protocol.V1 qualified as V
import Hostenv.Provider.Publisher qualified as Publisher
import Hostenv.Provider.Publication
import Hostenv.Provider.Reconcile (reconcile)
import Hostenv.Provider.Service (WebhookError(..))
import Hostenv.Provider.RepositoryCheck (CheckedBranch(..))
import Hostenv.Provider.Util (trySynchronous, serviceFailure)

enqueue :: AppConfig -> Int -> Text -> Text -> V.Task -> IO (Either Text ())
enqueue cfg owner key revision task = do
  let repo = cfg.appRepository
      root = appWorkDir cfg </> Gen.localRoot
      db = cfg.appDatabase
      inputs = Requests.Inputs repo.url repo.branch revision task
  selected <- case task of
    V.Deploy (Just name) _ -> do
      open <- requireDB (Reports.reviewPath db name)
      case open of
        Just path -> do
          review <- runExceptT (Gen.storedPreparation root (takeFileName path))
          pure (either Requests.LookupFailed (maybe Requests.Absent (Requests.Reviewed . snd)) review)
        Nothing -> do
          current <- runExceptT (Gen.current root)
          pure (either Requests.LookupFailed (maybe Requests.Absent Requests.Selected) current)
    _ -> pure Requests.Absent
  accepted <- Requests.submitRequest db (DB.Login owner) (DB.RequestId key) inputs selected
  pure $ case accepted of
    Left DB.Conflict -> Left "This request identifier is already in use. Check status before submitting a different request."
    Left issue -> Left (describeProblem issue)
    Right _ -> Right ()

follow :: AppConfig -> Int -> Text -> Int -> IO [V.Reply]
follow cfg owner key cursor =
  requireDB (Requests.followRequest cfg.appDatabase (DB.Login owner) (DB.RequestId key) cursor)

data Recorded = Recorded (Maybe UTCTime) (Maybe UTCTime) (Maybe UTCTime)
data Observations = Observations Int64 E.History (Map.Map E.Target Recorded) [Text]
type HistoryCache = MVar Observations

newHistory :: IO HistoryCache
newHistory = newMVar (Observations 0 E.emptyHistory Map.empty [])

data Report = Report
  { changeNumber :: Int64
  , reviews :: [(Text,Text)]
  , requests :: [Text]
  , progress :: [Text]
  , pauses :: [(Text,Text)]
  }

report :: AppConfig -> IO Report
report cfg = do
  cache <- newHistory
  snd <$> reportOn cache cfg False

reportOn :: HistoryCache -> AppConfig -> Bool -> IO ([(ProjectRow,Bool)],Report)
reportOn cache cfg savedOnly = do
  move <- handoffStatus savedOnly cfg
  let moving = case move of
        Just (Moving notice) -> [notice]
        Just (Stalled notice) -> [notice]
        Just (Finished notice) -> [notice]
        Nothing -> []
  modifyMVar cache $ \prior@(Observations pos _ _ _) -> do
    Reports.Dashboard number registered saved held notes statuses pending next <-
      requireDB (Reports.dashboard cfg.appDatabase savedOnly pos observe prior)
    let Observations _ history dates events = next
        outcomes = [describe r (Map.lookup t dates) | (t,r) <- Map.toList history.latest]
        work = moving <> notes <> map status statuses <> map request pending <> outcomes
    pure (next,(registered,Report number saved work (if savedOnly then [] else events) held))
  where
    stamp = maybe "" (\date -> " at " <> T.pack (show date))
    describe (E.Result node profile generation activated checks confirmed _ pending _) dated =
      let Recorded started verified passed = fromMaybe (Recorded Nothing Nothing Nothing) dated
      in node <> "." <> profile <> (if activated then "  Activated " else "  Requested ") <>
        T.pack generation <> stamp started <> (if pending then "  Outstanding" else "  Confirmed") <>
        "  Last confirmed " <> maybe "none" T.pack confirmed <> stamp passed <>
        case checks of
          Just (E.ChecksFailed _) -> "  Verification failed" <> stamp verified
          Just E.ChecksPassed -> "  Verification passed" <> stamp verified
          _ -> ""
    status (server,profile,configured,confirmed,failure,observed,installed,path) =
      T.intercalate "  " ([server <> "." <> profile, "Configured " <> configured,
        maybe "Unconfirmed" ("Last confirmed " <>) confirmed, case (observed :: Maybe Text,installed :: Text) of
          (Nothing,_) -> "Awaiting inspection"
          (Just "unreachable",_) -> "Server unreachable. Installed profile unknown."
          (Just "reachable","missing") -> "Server reachable. Profile missing."
          (Just "reachable","installed") -> maybe "Installed profile unknown." ("Installed " <>) path
          _ -> "Inspection failed. Installed profile unknown."] <> maybe [] (pure . ("Failed. " <>)) failure)
    request (Reports.RequestLine key rev kind server profile names preview result paths done waiting) =
      let target = case profile of
            Nothing -> fromMaybe "all servers" server
            Just name -> name <> maybe "" (" on " <>) server
          action = case kind of
            "prepare" -> "Prepare generation"
            "preview" -> "Preview " <> target
            "review" -> "Prepare for review on " <> target
            "deploy" -> "Deploy to " <> target
            "update" -> (if preview then "Preview updates to " else "Update ") <>
              (if null names then "all projects" else T.intercalate ", " names)
            _ -> "Check the saved request"
          group label entries = [label <> T.intercalate ", " entries | not (null entries)]
      in T.unwords ([key,T.take 12 rev,action] <> paths <> group "Confirmed " done <> group "Outstanding " waiting <> [result])

observe :: Observations -> Reports.Recorded -> E.ProgressEvent -> Observations
observe (Observations _ history dates events) (Reports.Recorded pos at _ revision _) event =
  let next = E.advance history event
      change t f = Map.alter (Just . f . fromMaybe (Recorded Nothing Nothing Nothing)) t dates
      start (Recorded _ _ confirmed) = Recorded (Just at) Nothing confirmed
      stamps = case event of
        E.DeploymentStarted | Just (_,_,targets) <- history.planned ->
          foldl' (\m t -> Map.alter (Just . start . fromMaybe (Recorded Nothing Nothing Nothing)) t m) dates targets
        E.ActivationStarted t -> change t start
        E.Activated t -> change t start
        E.VerificationFinished t _ -> change t (\(Recorded a _ c) -> Recorded a (Just at) c)
        E.TargetConfirmed t -> Map.intersection
          (change t (\(Recorded a b _) -> Recorded a b (Just at))) next.latest
        _ -> dates
      recent = case event of
        E.StepCompleted{} -> events
        _ -> (T.take 12 (fromMaybe "" revision) <> "  " <> E.describeEvent event) : take 24 events
  in next `seq` stamps `seq` recent `seq` Observations pos next stamps recent

workerReady :: AppConfig -> IO Bool
workerReady cfg = requireDB (Worker.ready cfg.appDatabase)

publisherFor :: AppConfig -> Text -> IO (Maybe Text)
publisherFor cfg revision = do
  requireDB (Worker.requestCheck cfg.appDatabase revision)
  let poll remaining = do
        current <- requireDB (Worker.publisher cfg.appDatabase)
        case current of
          Just (_,_,True) | remaining > 0 -> threadDelay 100000 >> poll (remaining-1)
          Just (checked,publisher,False) | checked == revision -> pure publisher
          _ -> pure Nothing
  poll (25 :: Int)

-- All three paths run under the same exclusive checkout lock. The database
-- checks authority and eligibility again before returning a claim.
processQueue :: AppConfig -> (Auto.DeliveryClaim -> CheckedBranch -> IO Bool) -> IO Bool
processQueue cfg automatic = do
  recovered <- reconcile cfg
  case recovered of
    Left issue -> ioError (userError (T.unpack issue))
    Right () -> pure ()
  pending <- requireDB (Worker.poll db)
  case pending of
    Nothing -> pure False
    Just poll -> do
      let save result status comparisons = requireDB (Auto.recordCheck db poll result status comparisons)
      revisions <- if Worker.hasFleet poll then requireDB (Auto.fleetRevisions db poll) else pure []
      checked <- runExceptT $ do
        (branch@(CheckedBranch rev _),publisher) <- branchPublisher cfg (Worker.hasFleet poll)
        comparisons <- case publisher of
          Publisher.Hosted -> compareRevisions cfg rev revisions
          Publisher.Local -> pure []
        pure (branch,publisher,comparisons)
      case checked of
        Left failure -> do
          save Auto.CheckFailed ("Deployment paused. " <> webhookErrorText failure) []
          pure False
        Right (CheckedBranch rev _,Publisher.Local,_) -> do
          save (Auto.Local rev) ("Deployment paused. The provider branch selects local deployment at " <> rev <> ".") []
          pure False
        Right (branch@(CheckedBranch rev _),Publisher.Hosted,comparisons) -> do
          save (Auto.Service rev) "" comparisons
          claimed <- requireDB (Requests.claimNext db)
          case claimed of
            Requests.Held{} -> pure True
            Requests.Idle -> do
              delivery <- requireDB (Auto.claimChecked db poll rev)
              maybe (pure False) (\dc -> automatic dc branch) delivery
            Requests.Ready work -> run rev work >> pure True
  where
    db = cfg.appDatabase
    run rev work = do
      let claim = Requests.workClaim work
          requested = Requests.workRevision work
          finish = void . requireDB . Requests.finishRequest db claim
          send = requireDB . Requests.appendMessage db claim
      moved <- requireDB (Worker.transferredGeneration db claim)
      proposal <- requireDB (Worker.pendingUpdate db work)
      if requested /= rev && moved == Nothing && proposal == Nothing
        then finish (Requests.Failed ("Requested " <> requested <> " but the provider branch is at " <> rev <> ". Review Git history before resubmitting."))
        else do
          when (Worker.retryInspection work) (send "The worker restarted. Checking the accepted request and recorded progress before continuing.")
          result <- trySynchronous (runExceptT (runInteractive cfg work (if requested == rev then Nothing else moved) proposal send))
          case result of
            Left err -> finish (Requests.Failed (serviceFailure err))
            Right (Left (WebhookHandoffStarted _)) -> pure ()
            Right (Left (WebhookWaitingForHostKeys keys)) -> requireDB (Auto.pauseForKeys db claim keys "Waiting for SSH host key approval. Compare the fingerprints on Servers.")
            Right (Left (WebhookPaused reason details)) -> finish (Requests.CleanupFailed (reason <> ". " <> details))
            Right (Left why) -> finish (Requests.Failed (webhookErrorText why))
            Right (Right Nothing) -> finish (Requests.Succeeded "Completed.")
            Right (Right (Just name)) -> finish (Requests.Succeeded ("Prepared generation " <> name))
