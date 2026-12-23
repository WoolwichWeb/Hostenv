-- | The caller chooses where to send diagnostics and how to retain progress.
-- Only structured events take part in deployment decisions.
module Hostenv.Provider.Progress where

import Data.Aeson (FromJSON, ToJSON)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as M
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Generics (Generic)

data Step = Authority | RepositoryAccess | SourcePin | Planning | Validation | Publication | Activation | Verification | Dns | Migration | Cleanup | Recording
    deriving (Eq, Show, Generic)
data Problem = Failure Step Text | Review Text | Unavailable Text | Cancelled Text
    | AccessRequired Text Text
    | ProjectsRejected {publishedProjects :: [Text], rejectedProjects :: [Text]}
    deriving (Eq, Show, Generic)

problemText :: Problem -> Text
problemText (Failure step reason) = T.pack (show step) <> " failed. " <> reason
problemText (ProjectsRejected published rejected) =
    (if null published then "" else "Published updates for " <> T.intercalate ", " published <> ". ") <>
    "Kept the previous revisions for " <> T.intercalate ", " rejected <>
    ". See 'Update project revisions' in docs/provider-reference.md."
problemText (Review reason) = reason
problemText (Unavailable reason) = reason
problemText (Cancelled reason) = reason
problemText (AccessRequired _ reason) = reason

data Target = Target {serverName :: Text, profileName :: Text}
    deriving (Eq, Ord, Show, Generic)
data CheckResult = ChecksPassed | ChecksFailed Text | ChecksSkipped | NoChecksRequired
    deriving (Eq, Show, Generic)

data ProgressEvent
    = StepCompleted Step
    | RetiredDnsRecord Text Text
    | GenerationPrepared Text
    | DeploymentPlanned FilePath (Maybe Text) [Target]
    | DeploymentStarted
    | SelectionNotMade
    | ApplicationVerified Target
    | ProfileInspected Target (Maybe FilePath)
    | InspectionFailed Target Bool
    | DnsCompleted Target
    | ActivationStarted Target
    | Activated Target
    | VerificationFinished Target CheckResult
    | RestorePrepared Target Text [(Text,Text)]
    | RestoreConfirmed Target [(Text,Text)]
    | MigrationAccepted Target Text
    | MigrationCompleted Target Text
    | TargetFailed Target Problem
    | TargetConfirmed Target
    deriving (Eq, Show, Generic)

instance ToJSON Step
instance FromJSON Step
instance ToJSON Problem
instance FromJSON Problem
instance ToJSON Target
instance FromJSON Target
instance ToJSON CheckResult
instance FromJSON CheckResult
instance ToJSON ProgressEvent
instance FromJSON ProgressEvent

retiredDnsWarning :: Text -> Text -> Text
retiredDnsWarning host destination =
    "Warning. The retired hostname " <> host <> " still points to " <> destination <>
    ". Check the CNAME record and remove it if it is no longer needed. Keep the reservation in state.json."

-- | Summarise the caller's history for scope and retry checks. Starting an
-- attempt preserves the previous confirmation, even for the same store path.
data Result = Result
    { node :: Text, target :: Text, generation :: FilePath
    , activated :: Bool, verification :: Maybe CheckResult, confirmed :: Maybe FilePath
    , assignments :: [Text], pending :: Bool, awaitingCompletion :: Bool
    } deriving (Eq, Show, Generic)
instance ToJSON Result
instance FromJSON Result

data History = History
    { latest :: Map Target Result
    , checkoutBase :: Maybe (FilePath, Text)
    , planned :: Maybe (FilePath, Maybe Text, [Target])
    , requests :: [Target]
    , sinceLocalDeployment :: Maybe (Map Target Result)
    } deriving (Eq, Show)

emptyHistory :: History
emptyHistory = History M.empty Nothing Nothing [] Nothing

-- An interrupted switch can have taken effect even if the caller received
-- no reply. The queue still owns the request in either case.
selectionOutcome :: Maybe FilePath -> History -> Maybe ProgressEvent
selectionOutcome selected history = do
    (store,_,_) <- history.planned
    pure (if selected == Just store then DeploymentStarted else SelectionNotMade)

reconcile :: Maybe FilePath -> History -> History
reconcile selected history = maybe history (advance history) (selectionOutcome selected history)

advance :: History -> ProgressEvent -> History
advance history event = case event of
    DeploymentPlanned store base targets -> history{planned = Just (store,base,targets)}
    SelectionNotMade -> history{planned = Nothing}
    DeploymentStarted | Just (store,base,targets) <- history.planned ->
        let accounts = M.fromListWith (<>) [(n,[p]) | Target n p <- targets, p /= "system"]
            start t@(Target n p) =
                let lastConfirmed = (.confirmed) =<< M.lookup t history.latest
                    users = if p == "system" then M.findWithDefault [] n accounts else []
                    -- A profile activation cannot complete a server's DNS or
                    -- migration work, even if it passes its own health checks.
                    wider = p /= "system" && (Target n "system" `elem` targets ||
                        maybe False (.awaitingCompletion) (M.lookup t history.latest))
                in Result n p store False Nothing lastConfirmed users True wider
        in history{latest = M.union (M.fromList [(t,start t) | t <- targets]) history.latest,
                   checkoutBase = (store,) <$> base, planned = Nothing}
    ActivationStarted t -> change t (\r -> r{activated = False, verification = Nothing, pending = True})
    Activated t -> change t (\r -> r{activated = True})
    VerificationFinished t checks -> change t (\r -> r{verification = Just checks})
    TargetConfirmed t@(Target n p) ->
        let confirmed = change t (\r -> r{confirmed = Just r.generation, pending = False, awaitingCompletion = False})
        in case M.lookup t confirmed.latest of
            Just r | p == "system" -> confirmed{latest = M.filterWithKey
                (\(Target node name) _ -> node /= n || name == "system" || name `elem` r.assignments) confirmed.latest}
            _ -> confirmed
    _ -> history
  where
    change t f = history{latest = M.adjust f t history.latest}

-- A confirmed system covers its application profiles only while each one
-- still belongs to this generation and has no outstanding work.
confirmedAt :: History -> FilePath -> Target -> Bool
confirmedAt history store target@(Target node profile) =
    case M.lookup target history.latest of
        Nothing -> False
        Just r -> r.confirmed == Just store && not r.pending && not r.awaitingCompletion &&
            (profile /= "system" || all (confirmedAt history store . Target node) r.assignments)

describeEvent :: ProgressEvent -> Text
describeEvent event = case event of
    StepCompleted step -> T.pack (show step) <> " completed"
    RetiredDnsRecord host destination -> retiredDnsWarning host destination
    GenerationPrepared name -> "Prepared generation " <> name
    DeploymentPlanned store _ _ -> "Preparing to deploy " <> T.pack store
    DeploymentStarted -> "Selected the generation for deployment"
    SelectionNotMade -> "The interrupted deployment did not select its generation"
    ApplicationVerified t -> "Verified " <> name t <> ". The server deployment is still pending."
    ProfileInspected t _ -> "Inspected " <> name t
    InspectionFailed t unreachable -> name t <> if unreachable then "  Server unreachable" else "  Profile inspection failed"
    DnsCompleted t -> "Checked DNS for " <> name t
    ActivationStarted t -> "Activating " <> name t
    Activated t -> "Activated " <> name t
    VerificationFinished t checks -> name t <> "  " <> case checks of
      ChecksPassed -> "Checks passed"
      ChecksFailed reason -> "Checks failed. " <> reason
      NoChecksRequired -> "No checks configured"
      ChecksSkipped -> "Checks skipped"
    RestorePrepared t source _ -> "Prepared restore for " <> name t <> " from " <> source
    RestoreConfirmed t _ -> "Confirmed the restored snapshots for " <> name t
    MigrationAccepted t source -> name t <> " accepted the migration from " <> source
    MigrationCompleted t source -> "Completed migration to " <> name t <> " from " <> source
    TargetFailed t problem -> name t <> "  " <> problemText problem
    TargetConfirmed t -> "Confirmed " <> name t
  where
    name (Target server profile) = server <> "." <> profile

-- A restore receipt is meaningful only with the matching backup. An
-- accepted migration still needs the marker on the destination until
-- source retirement has been confirmed.
migrationEvidence :: [ProgressEvent] -> Either Text [(Target,Text)]
migrationEvidence = go M.empty M.empty
  where
    missing (Target server user) = Left ("Check the migration evidence for " <> user <> " on " <> server <>
        ". Restore the deployment history and matching snapshot receipt before moving the provider.")
    go _ pending [] = Right (M.toList pending)
    go backups pending (event:rest) = case event of
        RestorePrepared t source snapshots -> go (M.insert t (source,snapshots,False) backups) pending rest
        RestoreConfirmed t snapshots -> case M.lookup t backups of
            Just (source,expected,_) | expected == snapshots -> go (M.insert t (source,snapshots,True) backups) pending rest
            _ -> missing t
        MigrationAccepted t source -> case M.lookup t backups of
            Just (original,_,checked) | not checked || source /= original -> missing t
            _ -> go backups (M.insert t source pending) rest
        MigrationCompleted t _ -> go (M.delete t backups) (M.delete t pending) rest
        _ -> go backups pending rest
