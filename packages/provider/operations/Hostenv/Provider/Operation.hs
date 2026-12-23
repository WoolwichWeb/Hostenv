{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE ScopedTypeVariables #-}

module Hostenv.Provider.Operation
    ( Step(..), Problem(..), Outcome(..), Progress(..), Report(..)
    , Provider, hosted, withSources, bindProvider, captureBaseline, checkAuthority, repairProfile, reconcileSelection, acceptedRevision, reviewPlacement, reassess
    , checkMoveMigrations, captureMove, Change(..), proposal, apply, applyPrepared, applyGeneration, applyGenerationAt, applyTransferred, Handoff(..), handoff, reopen, restore
    , profileStatus, profileSummary, verifyInstalled, reviewHosted, runLocal, runLocalWith, observe, withOutput, reopenWith, describe, problemText, commandFailure, validProfileName, validNodeName
    ) where

import Control.Concurrent (threadDelay)
import Control.Exception (ErrorCall(..), IOException, SomeException, SomeAsyncException, fromException, finally, try, tryJust)
import Control.Monad (filterM, forM, forM_, unless, void, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (catchE, withExceptT, ExceptT(..), runExceptT, throwE)
import Data.Aeson ((.!=), (.:), (.:?), (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as K
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (iparseEither, parseEither, parseJSON)
import Data.ByteString.Lazy qualified as BL
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import Data.ByteString qualified as BS
import Data.Char (isAlphaNum, isHexDigit, toUpper)
import Data.Foldable (asum, toList)
import Data.List ((\\))
import Data.Map.Strict qualified as M
import Data.Maybe (catMaybes, fromMaybe, isJust, isNothing, listToMaybe, mapMaybe)
import Data.Set qualified as S
import Data.String (fromString)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Hostenv.Provider.DeployGuidance (FlakeKeyStatus (..), localTrustSetupLines, remoteNodeTrustLines)
import Hostenv.Provider.DeployPreflight qualified as Preflight
import Hostenv.Provider.DeployVerification (NodeConnection (..), nodeConnectionFor)
import Hostenv.Provider.DeployVerification qualified as Verify
import Hostenv.Provider.EnvironmentState qualified as EnvironmentState
import Hostenv.Provider.Migration.Import qualified as TackMigration
import Hostenv.Provider.MigrationHandoff qualified as MigrationHandoff
import Hostenv.Provider.PlanTransition qualified as PlanTransition
import Hostenv.Provider.Generation qualified as Gen
import Hostenv.Provider.GenerationTransfer qualified as Transfer
import Hostenv.Provider.HandoffFiles qualified as HandoffFiles
import Hostenv.Provider.Recovery qualified as Recovery
import Hostenv.Provider.Reservations (validProfileName)
import Hostenv.Provider.Decision (validNodeName)
import Hostenv.Provider.Reservations qualified as Reservations
import System.IO.Temp (withSystemTempDirectory)
import Hostenv.Provider.Registration (ensureProjectPin)
import Hostenv.Provider.ProjectUpdates qualified as ProjectUpdates
import Hostenv.Provider.Dns qualified as Dns
import Hostenv.Provider.DnsBackoff (backoffDelays)
import Hostenv.Provider.DnsTransition (
    DnsItem (..),
    collectDnsItems,
    isHostenvManagedDnsItem,
 )
import Hostenv.Provider.Shell (shellEscape)
import Hostenv.Provider.SigningTarget (deployProfilePathInstallableAt, systemToplevelAt)
import Hostenv.Provider.TlsReadiness qualified as TlsReadiness
import Hostenv.Provider.UserLifecycle qualified as UserLifecycle
import System.Directory qualified as Dir
import System.Environment qualified as Env
import System.Exit (ExitCode (..))
import Control.Monad.IO.Class (MonadIO, liftIO)
import Control.Monad.Trans.State.Strict (StateT(..), gets, modify', runStateT)
import Data.List.NonEmpty qualified as NE
import Hostenv.Provider.Decision qualified as D
import Hostenv.Provider.Request qualified as R
import Hostenv.Provider.Events
import System.FilePath qualified as FP
import System.IO.Error (ioeGetErrorString, ioeGetFileName, tryIOError)
import System.IO (hClose, openTempFile)
import System.Process (readProcessWithExitCode)
import Turtle (FilePath, (<|>))
import Turtle qualified as Sh
import Prelude hiding (FilePath)

data Outcome = Previewed | Proposed D.Plan | Published | Deployed D.Targets | Held Problem | Migrated TackMigration.MigrationResult | Completed deriving (Eq, Show)
data Progress = Progress
    { generation :: Maybe FilePath
    , targets :: D.Targets
    , completed :: [Step]
    , events :: [ProgressEvent]
    , diagnostics :: [Text]
    } deriving (Eq, Show)
data Report = Report Outcome Progress deriving (Eq, Show)

data Runtime = Runtime {output :: Output, prior :: History, details :: Progress, received :: IORef [ProgressEvent]}

type Action = ExceptT Problem (StateT Runtime IO)

updateProgress :: (Progress -> Progress) -> Action ()
updateProgress f = lift (modify' (\run -> run{details = f run.details}))

perform :: Output -> History -> Action Outcome -> IO Report
perform output history action = do
    (result, details) <- runAction output history action
    pure (Report (either Held id result) details)

runAction :: Output -> History -> Action a -> IO (Either Problem a, Progress)
runAction output history action = do
    received <- newIORef []
    let record event = modifyIORef' received (event:) >> output.receive event
        initial = Runtime output{receive = record} history (Progress Nothing D.PublishOnly [] [] []) received
    (result, run) <- runStateT (runExceptT action) initial
    events <- reverse <$> readIORef received
    pure (result, run.details{events = events})

fileFailure :: IOException -> Text
fileFailure err =
    "Could not complete the operation" <> maybe "" ((" on " <>) . T.pack) (ioeGetFileName err)
        <> " (" <> T.pack (ioeGetErrorString err) <> "). Check the path and your permissions before retrying."

-- Keep the command's diagnostic, without GHC's call site or the argument
-- list (which can include an authorisation header).
commandFailure :: SomeException -> Text
commandFailure exception
    | Just err <- fromException exception = fileFailure err
    | Just (Sh.ProcFailed command _ (ExitFailure code)) <- fromException exception =
        command <> " exited with status " <> T.pack (show code) <> ". Check the command output above before retrying."
    | Just (ErrorCall reason) <- fromException exception = T.pack reason
    | otherwise = "An unexpected error interrupted the command. Check the preceding output and the deployment state before retrying. Report the failure if it persists."

attempt :: Step -> IO a -> Action a
attempt step action = do
    result <- liftIO (tryAny action)
    either (throwE . Failure step . commandFailure) pure result

emit :: ProgressEvent -> Action ()
emit event = do
    handler <- lift (gets (.output.receive))
    attempt Recording (handler event) >>= either throwE pure

progress :: Step -> Action ()
progress step = do
    updateProgress $ \p -> p{completed = p.completed ++ [step]}
    emit (StepCompleted step)

activationResult :: Target -> ExitCode -> Action ()
activationResult target ExitSuccess = emit (Activated target) >> progress Activation
activationResult target (ExitFailure code) = emit (TargetFailed target
    (Failure Activation ("Deployment exited with status " <> T.pack (show code) <> ".")))

checkResult :: Target -> Bool -> Verify.EnvVerificationSpec -> Either Text () -> Action ()
checkResult target skipped spec result = do
    let checks
            | skipped = ChecksSkipped
            | not spec.evEnable || null spec.evChecks = NoChecksRequired
            | otherwise = either ChecksFailed (const ChecksPassed) result
    emit (VerificationFinished target checks)
    when (checks == ChecksPassed) (progress Verification)

environmentTarget :: EnvInfo -> Target
environmentTarget env = Target env.node env.userName

recordDiagnostic :: Text -> Action ()
recordDiagnostic message = updateProgress (\p -> p{diagnostics = p.diagnostics ++ [message]})

warn :: Text -> Action ()
warn message = do
    output <- lift (gets (.output))
    recordDiagnostic message
    printProviderErrLine output message

stop :: Step -> Text -> Action a
stop step = throwE . Failure step

-- -------- Shared helpers --------
tryAny :: IO a -> IO (Either SomeException a)
tryAny = tryJust $ \err -> case fromException err :: Maybe SomeAsyncException of
    Just _ -> Nothing
    Nothing -> Just err

lookupText :: KM.Key -> KM.KeyMap A.Value -> Maybe Text
lookupText k o = case KM.lookup k o of
    Just (A.String t) -> Just t
    _ -> Nothing

lookupObj :: KM.Key -> KM.KeyMap A.Value -> Maybe (KM.KeyMap A.Value)
lookupObj k o = case KM.lookup k o of
    Just (A.Object x) -> Just x
    _ -> Nothing

lookupTextList :: KM.Key -> KM.KeyMap A.Value -> [Text]
lookupTextList k o = case KM.lookup k o of
    Just (A.Array arr) -> mapMaybe asText (toList arr)
    _ -> []
  where
    asText (A.String t) = Just t
    asText _ = Nothing

lookupBool :: KM.Key -> KM.KeyMap A.Value -> Maybe Bool
lookupBool k o = case KM.lookup k o of
    Just (A.Bool b) -> Just b
    _ -> Nothing

prettyJson :: BL.ByteString -> ProjectUpdates.Planning BL.ByteString
prettyJson raw = do
    (code, out, err) <- lift $ readProcessWithExitCode "jq" ["-S", "."] (T.unpack (TE.decodeUtf8 (BL.toStrict raw)))
    case code of
        ExitSuccess -> pure (BL.fromStrict (TE.encodeUtf8 (T.pack out)))
        ExitFailure c ->
            throwE ("jq failed while formatting JSON (exit " <> T.pack (show c) <> "): " <> T.pack err)

withTempBytesFile :: String -> BL.ByteString -> (FilePath -> IO a) -> IO a
withTempBytesFile template content action = do
    tmpDir <- Dir.getTemporaryDirectory
    (tmpPath, handle) <- openTempFile tmpDir template
    BL.hPut handle content
    hClose handle
    action tmpPath
        `finally` do
            _ <- try (Dir.removeFile tmpPath) :: IO (Either SomeException ())
            pure ()

printUnifiedDiff :: Output -> Text -> BL.ByteString -> BL.ByteString -> ProjectUpdates.Planning ()
printUnifiedDiff output path oldContent newContent = ExceptT $
    withTempBytesFile "hostenv-provider-old-XXXXXX.json" oldContent $ \oldPath ->
        withTempBytesFile "hostenv-provider-new-XXXXXX.json" newContent $ \newPath -> do
            let oldLabel = T.unpack (path <> " (current)")
            let newLabel = T.unpack (path <> " (proposed)")
            (code, out, err) <- readProcessWithExitCode "diff" ["-u", "--label", oldLabel, "--label", newLabel, oldPath, newPath] ""
            case code of
                ExitSuccess -> pure (Right ())
                ExitFailure 1 -> do
                    output.message (T.pack out)
                    pure (Right ())
                ExitFailure c -> pure (Left ("Could not compare " <> path <> ". Check diff and try again. Exit status " <> T.pack (show c) <> ". " <> T.pack err))

-- -------- Migration helpers --------
data EnvInfo = EnvInfo
    { userName :: Text
    , environmentName :: Maybe Text
    , repository :: Maybe Text
    , gitRef :: Maybe Text
    , node :: Text
    , migrateBackups :: [Text]
    , runtimeDir :: Text
    , hostname :: Text
    , uid :: Integer
    }

-- Note: check the nix code that generates plan.json
-- (modules/entrypoints/provider/plan.nix)
-- The name key is always == userName. So, it's okay to use
-- userName here as the environment name/identifier.
toNamed :: [EnvInfo] -> [(Text, EnvInfo)]
toNamed = map (\e -> (e.userName, e))

instance A.FromJSON EnvInfo where
    parseJSON = A.withObject "EnvInfo" $ \o -> do
        hostenvObj <- o .: "hostenv"
        userName <- hostenvObj .: "userName"
        runtimeDir <- hostenvObj .: "runtimeDir"
        hostname <- hostenvObj .: "hostname"
        node <- o .: "node"
        migrateBackups <- o .:? "migrations" .!= []
        uid <- o .: "uid"
        pure $
            EnvInfo
                { userName = userName
                , environmentName = lookupText "environmentName" hostenvObj
                , repository = lookupObj "repo" o >>= repositoryLabel
                , gitRef = asum [lookupObj "repo" o >>= lookupText "ref", lookupText "gitRef" hostenvObj]
                , node = node
                , migrateBackups = migrateBackups
                , runtimeDir = runtimeDir
                , hostname = hostname
                , uid = uid
                }

repositoryLabel :: KM.KeyMap A.Value -> Maybe Text
repositoryLabel repo =
    case lookupText "url" repo of
        Just url ->
            -- A repository URL can contain credentials in its authority or query.
            let (scheme, rest) = T.breakOn "://" (T.takeWhile (`notElem` ['?', '#']) url)
             in Just $
                    if T.null rest
                        then scheme
                        else
                            let (authority, path) = T.breakOn "/" (T.drop 3 rest)
                             in scheme <> "://" <> snd (T.breakOnEnd "@" authority) <> path
        Nothing -> do
            forge <- lookupText "type" repo
            owner <- lookupText "owner" repo
            name <- lookupText "repo" repo
            pure (forge <> ":" <> owner <> "/" <> name)

data Snapshot = Snapshot {snapId :: Text}

instance A.FromJSON Snapshot where
    parseJSON = A.withObject "Snapshot" $ \v -> Snapshot <$> v .: "id"

parseSnapshotId :: Text -> Maybe Text
parseSnapshotId out =
    case A.eitherDecode' (BL.fromStrict (TE.encodeUtf8 out)) of
        Right (snaps :: [Snapshot]) ->
            case snaps of
                (s : _) -> Just s.snapId
                _ -> Nothing
        Left _ -> Nothing

parseSnapshotIdFromJournal :: Text -> Maybe Text
parseSnapshotIdFromJournal out =
    let parseLine line =
            let ws = T.words line
             in case dropWhile (/= "snapshot") ws of
                    ("snapshot" : snap : rest)
                        | "saved" `elem` rest ->
                            let snapId = T.takeWhile isHexDigit snap
                             in if T.null snapId then Nothing else Just snapId
                    _ -> Nothing
     in listToMaybe (mapMaybe parseLine (reverse (T.lines out)))

-- -------- Cloudflare helpers --------
data CFRecord = CFRecord
    { id :: Text
    , rType :: Text
    , name :: Text
    , content :: Text
    , proxied :: Maybe Bool
    }

instance A.FromJSON CFRecord where
    parseJSON = A.withObject "CFRecord" $ \v ->
        CFRecord
            <$> v .: "id"
            <*> v .: "type"
            <*> v .: "name"
            <*> v .: "content"
            <*> v .:? "proxied"

data CFList = CFList {lSuccess :: Bool, lResult :: [CFRecord]}
instance A.FromJSON CFList where
    parseJSON = A.withObject "CFList" $ \v ->
        CFList
            <$> v .: "success"
            <*> v .: "result"

data CFError = CFError
    { cfErrorCode :: Maybe Int
    , cfErrorMessage :: Text
    }

instance A.FromJSON CFError where
    parseJSON = A.withObject "CFError" $ \v ->
        CFError
            <$> v .:? "code"
            <*> v .:? "message" .!= "unknown error"

data CFWrite = CFWrite
    { wSuccess :: Bool
    , wErrors :: [CFError]
    }

instance A.FromJSON CFWrite where
    parseJSON = A.withObject "CFWrite" $ \v ->
        CFWrite
            <$> v .: "success"
            <*> v .:? "errors" .!= []

formatCFError :: CFError -> Text
formatCFError cfErr =
    case cfErr.cfErrorCode of
        Just code -> "[" <> T.pack (show code) <> "] " <> cfErr.cfErrorMessage
        Nothing -> cfErr.cfErrorMessage

cfWriteFailureReason :: CFWrite -> Text
cfWriteFailureReason resp =
    if null resp.wErrors
        then "Cloudflare rejected the update without explaining why"
        else T.intercalate "; " (map formatCFError resp.wErrors)

data CFZoneInfo = CFZoneInfo {zName :: Text}
instance A.FromJSON CFZoneInfo where
    parseJSON = A.withObject "CFZoneInfo" $ \v ->
        CFZoneInfo <$> v .: "name"

data CFZoneResp = CFZoneResp {zSuccess :: Bool, zResult :: CFZoneInfo}
instance A.FromJSON CFZoneResp where
    parseJSON = A.withObject "CFZoneResp" $ \v ->
        CFZoneResp
            <$> v .: "success"
            <*> v .: "result"

cfListByName :: Text -> Text -> Text -> IO [CFRecord]
cfListByName token zoneId name = do
    let url = "https://api.cloudflare.com/client/v4/zones/" <> zoneId <> "/dns_records?per_page=1000&name=" <> name
    out <-
        Sh.strict $
            Sh.inproc
                "curl"
                [ "-sS"
                , "-H"
                , "Authorization: Bearer " <> token
                , "-H"
                , "Content-Type: application/json"
                , url
                ]
                Sh.empty
    let bs = BL.fromStrict (TE.encodeUtf8 out)
    case A.eitherDecode' bs of
        Left _ -> pure []
        Right (lst :: CFList) -> if lst.lSuccess then pure lst.lResult else pure []

cfWriteCall :: [String] -> IO (Either Text ())
cfWriteCall curlArgs = do
    (code, out, err) <- readProcessWithExitCode "curl" curlArgs ""
    case code of
        ExitFailure c ->
            pure (Left ("curl failed with exit " <> T.pack (show c) <> ": " <> T.pack err))
        ExitSuccess ->
            let outBs = BL.fromStrict (TE.encodeUtf8 (T.pack out))
             in case A.eitherDecode' outBs of
                    Left decodeErr ->
                        pure (Left ("invalid Cloudflare response: " <> T.pack decodeErr))
                    Right (resp :: CFWrite) ->
                        if resp.wSuccess
                            then pure (Right ())
                            else pure (Left (cfWriteFailureReason resp))

cfDeleteRecord :: Text -> Text -> Text -> IO (Either Text ())
cfDeleteRecord token zoneId rid = do
    let url = "https://api.cloudflare.com/client/v4/zones/" <> zoneId <> "/dns_records/" <> rid
    let curlArgs =
            [ "-sS"
            , "-X"
            , "DELETE"
            , "-H"
            , "Authorization: Bearer " <> T.unpack token
            , "-H"
            , "Content-Type: application/json"
            , T.unpack url
            ]
    cfWriteCall curlArgs

cfUpsertCname :: Text -> Text -> Text -> Text -> IO (Either Text ())
cfUpsertCname token zoneId name target = do
    existingRes <- try (cfListByName token zoneId name) :: IO (Either SomeException [CFRecord])
    existing <- case existingRes of
        Left err ->
            pure (Left ("failed to list existing DNS records: " <> commandFailure err))
        Right rows ->
            pure (Right rows)
    case existing of
        Left err -> pure (Left err)
        Right rows -> do
            let isConflictType rec = rec.rType `elem` ["A", "AAAA", "CNAME"]
            let conflicts = filter isConflictType rows
            let mAnchor =
                    case filter ((== "CNAME") . (.rType)) conflicts of
                        (c : _) -> Just c
                        [] ->
                            case conflicts of
                                (rec : _) -> Just rec
                                [] -> Nothing
            let staleConflicts =
                    case mAnchor of
                        Just anchor -> filter (\rec -> rec.id /= anchor.id) conflicts
                        Nothing -> []
            deleteResult <- foldlM deleteConflict (Right ()) staleConflicts
            case deleteResult of
                Left err ->
                    pure (Left err)
                Right () -> do
                    let (method, url) =
                            case mAnchor of
                                Just anchor ->
                                    ("PUT", "https://api.cloudflare.com/client/v4/zones/" <> zoneId <> "/dns_records/" <> anchor.id)
                                Nothing ->
                                    ("POST", "https://api.cloudflare.com/client/v4/zones/" <> zoneId <> "/dns_records")
                    let body = "{\"type\":\"CNAME\",\"name\":\"" <> name <> "\",\"content\":\"" <> target <> "\",\"proxied\":false}"
                    let curlArgs =
                            [ "-sS"
                            , "-X"
                            , T.unpack method
                            , "-H"
                            , "Authorization: Bearer " <> T.unpack token
                            , "-H"
                            , "Content-Type: application/json"
                            , "--data"
                            , T.unpack body
                            , T.unpack url
                            ]
                    cfWriteCall curlArgs
  where
    foldlM f z [] = pure z
    foldlM f z (x : xs) = f z x >>= \z' -> foldlM f z' xs
    deleteConflict acc rec =
        case acc of
            Left err -> pure (Left err)
            Right () -> do
                deleteResp <- cfDeleteRecord token zoneId rec.id
                case deleteResp of
                    Left err ->
                        pure
                            ( Left
                                ( "failed to delete conflicting "
                                    <> rec.rType
                                    <> " record (id "
                                    <> rec.id
                                    <> ") before CNAME upsert: "
                                    <> err
                                )
                            )
                    Right () -> pure (Right ())

cfZoneName :: Text -> Text -> IO (Maybe Text)
cfZoneName token zoneId = do
    let url = "https://api.cloudflare.com/client/v4/zones/" <> zoneId
    out <-
        Sh.strict $
            Sh.inproc
                "curl"
                [ "-sS"
                , "-H"
                , "Authorization: Bearer " <> token
                , "-H"
                , "Content-Type: application/json"
                , url
                ]
                Sh.empty
    let bs = BL.fromStrict (TE.encodeUtf8 out)
    case A.eitherDecode' bs of
        Left _ -> pure Nothing
        Right (resp :: CFZoneResp) ->
            if resp.zSuccess
                then pure (Just resp.zResult.zName)
                else pure Nothing

isSubdomainOf :: Text -> Text -> Bool
isSubdomainOf host zone =
    let host' = Dns.normalizeName host
        zone' = Dns.normalizeName zone
     in host' == zone' || T.isSuffixOf ("." <> zone') host'

type DnsKey = (Text, Text)

data DnsUpsertEligibility = UpsertEligible | UpsertIneligible Text

dnsKey :: DnsItem -> DnsKey
dnsKey item = (item.diDiscoveryHost, item.diExpectedHost)

uniqueDnsItems :: [DnsItem] -> [DnsItem]
uniqueDnsItems =
    reverse . fst . foldl step ([], S.empty)
  where
    step (acc, seen) item =
        let key = dnsKey item
         in if S.member key seen
                then (acc, seen)
                else (item : acc, S.insert key seen)

classifyUpsertEligibility :: Maybe Text -> Maybe Text -> Maybe Text -> Text -> DnsUpsertEligibility
classifyUpsertEligibility mToken mZoneId mZoneName vhName
    | isNothing mToken = UpsertIneligible "the Cloudflare API token is missing"
    | isNothing mZoneId = UpsertIneligible "the Cloudflare zone ID is missing"
    | isNothing mZoneName = UpsertIneligible "the Cloudflare zone could not be verified"
    | otherwise =
        case mZoneName of
            Just zoneName ->
                if isSubdomainOf vhName zoneName
                    then UpsertEligible
                    else UpsertIneligible ("the domain is outside the configured Cloudflare zone " <> zoneName)
            Nothing -> UpsertIneligible "the Cloudflare zone could not be verified"

waitForDnsPropagationBy :: Output ->
    IO (DnsItem -> IO (Either Dns.DnsLookupFailure Bool)) ->
    [DnsItem] ->
    IO (Either Dns.DnsLookupFailure (S.Set DnsKey, [DnsItem]))
waitForDnsPropagationBy output newPhaseCheck items =
    -- Propagation can wait for a known mismatch, but an indeterminate lookup
    -- is different: return its typed cause immediately. Callers can safely
    -- abort and retry without pretending the DNS state was observed.
    partitionByDns items >>= \case
        Left err -> pure (Left err)
        Right (resolved0, unresolved0) ->
            go resolved0 unresolved0 (backoffDelays 1 30 600)
  where
    partitionByDns recs = do
        pointsToExpected <- newPhaseCheck
        checks <- forM recs $ \item -> do
            result <- pointsToExpected item
            pure (item, result)
        case [err | (_, Left err) <- checks] of
            err : _ -> pure (Left err)
            [] ->
                pure
                    ( Right
                        ( [ item
                          | (item, Right True) <- checks
                          ]
                        , [ item
                          | (item, Right False) <- checks
                          ]
                        )
                    )
    go resolved [] _ =
        pure (Right (S.fromList (map dnsKey resolved), []))
    go resolved unresolved [] =
        pure (Right (S.fromList (map dnsKey resolved), unresolved))
    go resolved unresolved (delaySec : restDelays) = do
        let remaining = length unresolved
        printProviderLine output
            ( "DNS is still updating for "
                <> T.pack (show remaining)
                <> (if remaining == 1 then " hostname" else " hostnames")
                <> ". Checking again in "
                <> T.pack (show delaySec)
                <> " seconds."
            )
        threadDelay (delaySec * 1000000)
        partitionByDns unresolved >>= \case
            Left err -> pure (Left err)
            Right (resolvedNow, unresolvedNow) ->
                go (resolved <> resolvedNow) unresolvedNow restDelays

waitForAuthoritativeDnsPropagation :: Output ->
    Dns.LookupCache ->
    [DnsItem] ->
    IO (Either Dns.DnsLookupFailure (S.Set DnsKey, [DnsItem]))
waitForAuthoritativeDnsPropagation output dnsCache =
    waitForDnsPropagationBy output $
        pure $ \item ->
            Dns.checkAuthoritativeTarget dnsCache item.diDiscoveryHost item.diExpectedHost

loadPlanCloudflareContext ::
    Maybe Text ->
    Maybe Text ->
    KM.KeyMap A.Value ->
    IO (Maybe Text, Maybe Text, Maybe Text)
loadPlanCloudflareContext mTokenOverride mZoneOverride plan = do
    let cfPlan = lookupObj (K.fromString "cloudflare") plan
    mToken <-
        case mTokenOverride of
            Just token -> pure (Just token)
            Nothing ->
                case cfPlan >>= lookupText (K.fromString "apiTokenFile") of
                    Just path -> Just . T.strip . T.pack <$> readFile (T.unpack path)
                    Nothing -> fmap T.pack <$> Env.lookupEnv "CF_API_TOKEN"
    mZone <-
        case mZoneOverride of
            Just zoneId -> pure (Just zoneId)
            Nothing ->
                case cfPlan >>= lookupText (K.fromString "zoneId") of
                    Just zoneId -> pure (Just zoneId)
                    Nothing -> fmap T.pack <$> Env.lookupEnv "CF_ZONE_ID"
    mZoneName <-
        case (mToken, mZone) of
            (Just token, Just zoneId) -> cfZoneName token zoneId
            _ -> pure Nothing
    pure (mToken, mZone, mZoneName)

environmentDnsItems :: Text -> KM.KeyMap A.Value -> EnvInfo -> [DnsItem]
environmentDnsItems hostenvHostname envs envInfo =
    case KM.lookup (K.fromText envInfo.userName) envs of
        Nothing -> []
        Just envValue ->
            uniqueDnsItems $
                collectDnsItems
                    hostenvHostname
                    (KM.singleton (K.fromText envInfo.userName) envValue)

checkDnsItems ::
    Dns.LookupCache ->
    Dns.ObservationCache (Either Dns.DnsLookupFailure [Text]) ->
    [DnsItem] ->
    IO [(DnsItem, Either Dns.DnsLookupFailure Bool)]
checkDnsItems dnsCache observationCache items =
    forM items $ \item -> do
        pointsToDestination <-
            Dns.pointsToObservedHost
                dnsCache
                observationCache
                item.diDiscoveryHost
                item.diExpectedHost
        pure (item, pointsToDestination)

ensureEnvironmentDns :: Output ->
    Dns.LookupCache ->
    Maybe Text ->
    Maybe Text ->
    KM.KeyMap A.Value ->
    EnvInfo ->
    [DnsItem] ->
    IO (Either Text ())
ensureEnvironmentDns output dnsCache mTokenOverride mZoneOverride plan envInfo items = do
    observationCache <- Dns.newObservationCache
    checks <- checkDnsItems dnsCache observationCache items
    let pending =
            [ (item, lookupFailure)
            | (item, result) <- checks
            , lookupFailure <-
                case result of
                    Right True -> []
                    Right False -> [Nothing]
                    Left err -> [Just err]
            ]
    if null pending
        then do
            when (not (null items)) $
                printProviderLine output
                    ( "DNS already points to "
                        <> envInfo.node
                        <> " for "
                        <> envInfo.userName
                    )
            pure (Right ())
        else do
            cloudflareContext <- tryAny (loadPlanCloudflareContext mTokenOverride mZoneOverride plan)
            case cloudflareContext of
                Left err ->
                    pure
                        ( Left
                            ( "Hostenv could not read its Cloudflare settings: "
                                <> commandFailure err
                                <> ". Check the configured token file and zone, then rerun deploy."
                            )
                        )
                Right (mToken, mZone, mZoneName) -> do
                    upsertResults <-
                        forM pending $ \(item, lookupFailure) ->
                            case classifyUpsertEligibility mToken mZone mZoneName item.diDiscoveryHost of
                                UpsertIneligible reason ->
                                    pure
                                        ( Left
                                            ( "DNS for "
                                                <> item.diDiscoveryHost
                                                <> ( case lookupFailure of
                                                        Nothing -> " does not point to " <> item.diExpectedHost <> ". "
                                                        Just _ -> " could not be checked. "
                                                   )
                                                <> "Hostenv cannot update it automatically ("
                                                <> reason
                                                <> "). Check that its DNS record points to "
                                                <> item.diExpectedHost
                                                <> ", or correct your Cloudflare settings, then rerun deploy."
                                            )
                                        )
                                UpsertEligible ->
                                    case (mToken, mZone) of
                                        (Just token, Just zoneId) -> do
                                            printProviderLine output
                                                ( "Updating DNS "
                                                    <> item.diDiscoveryHost
                                                    <> " -> "
                                                    <> item.diExpectedHost
                                                )
                                            result <- cfUpsertCname token zoneId item.diDiscoveryHost item.diExpectedHost
                                            pure $
                                                case result of
                                                    Right () -> Right item
                                                    Left err ->
                                                        Left
                                                            ( "Cloudflare could not update DNS for "
                                                                <> item.diDiscoveryHost
                                                                <> ": "
                                                                <> err
                                                                <> ". Check the Cloudflare zone and API token, then rerun deploy."
                                                            )
                                        _ ->
                                            pure
                                                ( Left
                                                    ( "DNS for "
                                                        <> item.diDiscoveryHost
                                                        <> " needs checking. Add Cloudflare credentials or update its DNS record to point to "
                                                        <> item.diExpectedHost
                                                        <> ", then rerun deploy."
                                                    )
                                                )
                    let failures = [err | Left err <- upsertResults]
                    if not (null failures)
                        then pure (Left (T.intercalate "; " failures))
                        else do
                            let updatedItems = [item | Right item <- upsertResults]
                            printProviderLine output
                                ( "Waiting for DNS updates for "
                                    <> envInfo.userName
                                )
                            waitForAuthoritativeDnsPropagation output dnsCache updatedItems >>= \case
                                Left _ ->
                                    pure
                                        ( Left
                                            ( "Hostenv could not confirm the DNS updates for "
                                                <> T.intercalate ", " (map (.diDiscoveryHost) updatedItems)
                                                <> ". Check that their nameservers are responding, then rerun deploy."
                                            )
                                        )
                                Right (_, timedOutItems) ->
                                    if null timedOutItems
                                        then pure (Right ())
                                        else
                                            pure
                                                ( Left
                                                    ( "DNS changes have not reached every nameserver for "
                                                        <> T.intercalate
                                                            ", "
                                                            [ item.diDiscoveryHost <> " -> " <> item.diExpectedHost
                                                            | item <- timedOutItems
                                                            ]
                                                        <> ". Allow more time for DNS to update, then rerun deploy."
                                                    )
                                                )

-- -------- Plan --------
healthDiagnostics :: KM.KeyMap A.Object -> ([Text], [Text])
healthDiagnostics environments =
    let (warnings, errors) = unzip (map check (KM.toList environments))
     in (concat warnings, concat errors)
  where
    check (key, env) =
        let hostenv = fromMaybe KM.empty (lookupObj "hostenv" env)
            label = "Health check for "
                <> maybe "" (\name -> "environment " <> name <> ", ") (lookupText "environmentName" hostenv)
                <> "Unix account " <> K.toText key
                <> maybe "" (\input -> ", provider input " <> input) (lookupText "providerInput" env) <> ". "
            parsed = Verify.parseEnvVerificationSpec env
            (field, problems) = case parsed of
                Left reason -> ("deploymentVerification", [reason])
                Right spec -> ("deploymentVerification.checks", Verify.verificationSettingsErrors spec)
            warnings = map (("Warning: " <> label) <>) (either (const []) Verify.verificationSettingsWarnings parsed)
            errors = map (label <>) problems
                <> ["Correct " <> field <> " for this environment in the project's .hostenv/hostenv.nix." | not (null problems)]
         in (warnings, errors)

checkCandidate :: Output -> Gen.Check
checkCandidate output previous reservations proposed = do
    let (warnings, errors) = healthDiagnostics proposed.environments
    lift (mapM_ (printProviderErrLine output) warnings)
    unless (null errors) $
        throwE (T.unlines errors <> "Plan rejected before publishing generated files. See 'Fix a rejected health check' in docs/provider-reference.md.")
    PlanTransition.validatePlanTransition (planTransitionOps output) previous reservations proposed

checkPlanning :: IO (Either Problem a) -> Action a
checkPlanning action = attempt Planning action >>= either throwE pure

planOperations :: ProjectUpdates.UpdatePins -> Gen.Context -> (Gen.CheckedGeneration -> ProjectUpdates.Planning a) ->
    Action (ProjectUpdates.PinBackend, ProjectUpdates.Ops a)
planOperations updatePins ctx use = do
    output <- lift (gets (.output))
    backend <- checkPlanning (ProjectUpdates.readPinBackend ctx.checkout)
    starting <- case backend of
        ProjectUpdates.NativePins -> planning Planning (Gen.nativeInputs ctx)
        ProjectUpdates.TackPins -> pure ctx.starting
    let ops = ProjectUpdates.Ops
            { updatePins = updatePins
            , checkout = ctx.checkout
            , checkHealth = healthDiagnostics
            , startingFiles = starting
            , finish = Gen.withCheckedGeneration ctx (checkCandidate output) use
            , formatPlan = prettyJson
            , report = printProviderLine output
            , reportError = printProviderErrLine output
            }
    pure (backend, ops)

preparePlan :: ProjectUpdates.UpdatePins -> Gen.Context -> Maybe ProjectUpdates.UpdateRequest -> Action D.Targets
preparePlan = preparePlanWith (\_ _ -> pure ())

preparePlanWith :: (FilePath -> Reservations.Reservations -> ProjectUpdates.Planning ()) ->
    ProjectUpdates.UpdatePins -> Gen.Context -> Maybe ProjectUpdates.UpdateRequest -> Action D.Targets
preparePlanWith inspect updatePins ctx request = do
    output <- lift (gets (.output))
    (backend, inputs) <- planOperations updatePins ctx (Gen.finish ctx{Gen.output = output} inspect (printUnifiedDiff output))
    ProjectUpdates.UpdateResult targets accepted rejected <- case request of
        Just update -> checkPlanning (ProjectUpdates.updateProjects backend inputs update)
        Nothing -> do
            checkPlanning (ProjectUpdates.planProvider backend inputs)
            pure (ProjectUpdates.UpdateResult D.PublishOnly [] [])
    when (null accepted && not (null rejected)) $ throwE (ProjectsRejected [] rejected)
    progress Planning
    progress Validation
    when (ctx.mode == Gen.Publish) $ do
        selected <- planning Publication (Gen.current ctx.root)
        updateProgress $ \p -> p{generation = selected, targets = targets}
        progress Publication
    unless (null rejected) $
        throwE (ProjectsRejected (if ctx.mode `elem` [Gen.Publish, Gen.Export] then accepted else []) rejected)
    pure targets

planning :: Step -> ProjectUpdates.Planning a -> Action a
planning step action = attempt step (runExceptT action) >>= either (stop step) pure

locked :: FilePath -> Action a -> Action a
locked checkout action = ExceptT $ StateT $ \initial -> do
    result <- tryIOError (ProjectUpdates.withPlanLock checkout (runStateT (runExceptT action) initial))
    pure $ case result of
        Left reason -> (Left (Failure Planning (T.pack (show reason))), initial)
        Right (Left reason) -> (Left (Failure Planning reason), initial)
        Right (Right value) -> value

-- -------- Deploy wrapper --------
pickTag :: Text -> Text -> Text
pickTag base body =
    let go n =
            let tag =
                    if n == 0
                        then base
                        else base <> "_" <> T.pack (show n)
             in if T.isInfixOf tag body then go (n + 1) else tag
     in go 0

heredocSubst :: Text -> Text -> Text
heredocSubst tag body =
    let body' = if T.isSuffixOf "\n" body then body else body <> "\n"
     in "\"$(cat <<'" <> tag <> "'\n" <> body' <> tag <> "\n)\""

bashLcCommand :: Text -> Text
bashLcCommand cmd =
    let tag = pickTag "HOSTENV_CMD" cmd
     in "bash -lc " <> heredocSubst tag cmd

sudoBashLcCommand :: Text -> Text -> Text
sudoBashLcCommand user cmd =
    "sudo -u " <> shellEscape user <> " -H -- " <> bashLcCommand cmd

scriptForArgs :: [Text] -> Text
scriptForArgs args =
    let header = "#!/usr/bin/env bash\nset -euo pipefail\n"
     in case args of
            ["bash", "-lc", cmd] ->
                header <> bashLcCommand cmd <> "\n"
            ["sudo", "-u", user, "-H", "--", "bash", "-lc", cmd] ->
                header <> sudoBashLcCommand user cmd <> "\n"
            _ ->
                header <> "exec " <> T.intercalate " " (map shellEscape args) <> "\n"

data SshTarget = SshTarget
    { targetUserHost :: Text
    , targetHost :: Text
    , targetSshOpts :: [Text]
    }

mkSshTarget :: Text -> NodeConnection -> SshTarget
mkSshTarget user conn =
    SshTarget
        { targetUserHost = user <> "@" <> conn.hostname
        , targetHost = conn.hostname
        , targetSshOpts = conn.sshOpts
        }

runRemoteScript :: SshTarget -> Text -> IO ExitCode
runRemoteScript target script = do
    let runner =
            "tmp=$(mktemp /tmp/hostenv-provider-XXXXXX.sh); "
                <> "cat > \"$tmp\"; "
                <> "bash \"$tmp\"; "
                <> "status=$?; "
                <> "rm -f \"$tmp\"; "
                <> "exit $status"
    let sshArgs = ["-o", "BatchMode=yes"] ++ target.targetSshOpts ++ [target.targetUserHost, runner]
    (code, _out, _err) <- readProcessWithExitCode "ssh" (map T.unpack sshArgs) (T.unpack script)
    pure code

runRemoteScriptOutput :: SshTarget -> Text -> IO (ExitCode, Text, Text)
runRemoteScriptOutput target script = do
    let runner =
            "tmp=$(mktemp /tmp/hostenv-provider-XXXXXX.sh); "
                <> "cat > \"$tmp\"; "
                <> "bash \"$tmp\"; "
                <> "status=$?; "
                <> "rm -f \"$tmp\"; "
                <> "exit $status"
    runSshOutput target runner script

runSshOutput :: SshTarget -> Text -> Text -> IO (ExitCode, Text, Text)
runSshOutput target command input = do
    let sshArgs = ["-o", "BatchMode=yes"] ++ target.targetSshOpts ++ [target.targetUserHost, command]
    (code, out, err) <- readProcessWithExitCode "ssh" (map T.unpack sshArgs) (T.unpack input)
    pure (code, T.pack out, T.pack err)

runRemoteScriptStrict :: SshTarget -> Text -> ProjectUpdates.Planning Text
runRemoteScriptStrict target script = do
    let runner =
            "tmp=$(mktemp /tmp/hostenv-provider-XXXXXX.sh); "
                <> "cat > \"$tmp\"; "
                <> "bash \"$tmp\"; "
                <> "status=$?; "
                <> "rm -f \"$tmp\"; "
                <> "exit $status"
    let sshArgs = ["-o", "BatchMode=yes"] ++ target.targetSshOpts ++ [target.targetUserHost, runner]
    (code, out, err) <- lift $ readProcessWithExitCode "ssh" (map T.unpack sshArgs) (T.unpack script)
    case code of
        ExitSuccess -> pure (T.pack out)
        ExitFailure c ->
            throwE . T.pack $
                ( "ssh failed for "
                    <> T.unpack target.targetUserHost
                    <> " (exit "
                    <> show c
                    <> "): "
                    <> err
                )

runRemote :: SshTarget -> [Text] -> IO ExitCode
runRemote target args =
    runRemoteScript target (scriptForArgs args)

runRemoteStrict :: SshTarget -> [Text] -> ProjectUpdates.Planning Text
runRemoteStrict target args =
    runRemoteScriptStrict target (scriptForArgs args)

runRemoteOutput :: SshTarget -> [Text] -> IO (ExitCode, Text, Text)
runRemoteOutput target args =
    runRemoteScriptOutput target (scriptForArgs args)

mkUserLifecycleOps :: Output -> Text -> (Text -> NodeConnection) -> UserLifecycle.Ops
mkUserLifecycleOps output deployUser resolveNodeConnection =
    UserLifecycle.Ops
        { runRemote = \nodeName args ->
            runRemote (mkSshTarget deployUser (resolveNodeConnection nodeName)) args
        , runRemoteOutput = \nodeName args ->
            runRemoteOutput (mkSshTarget deployUser (resolveNodeConnection nodeName)) args
        , runRemoteScriptOutput = \nodeName script ->
            runRemoteScriptOutput (mkSshTarget deployUser (resolveNodeConnection nodeName)) script
        , printLine = printProviderLine output
        , printErrLine = printProviderErrLine output
        }

planTransitionOps :: Output -> PlanTransition.Ops
planTransitionOps output =
    PlanTransition.Ops
        { makeUserLifecycleOps = mkUserLifecycleOps output }

data SigningKeyInfo = SigningKeyInfo
    { secretKeyPath :: Text
    , publicKeyPath :: Text
    , publicKey :: Text
    , wasGenerated :: Bool
    }

defaultSigningKeyPath :: Text
defaultSigningKeyPath = "secrets/signing/secret.key"

resolveSigningKeyPath :: Maybe Text -> IO Text
resolveSigningKeyPath mArg = do
    envPath <- Env.lookupEnv "HOSTENV_SIGNING_KEY_FILE"
    pure $
        fromMaybe
            defaultSigningKeyPath
            (mArg <|> (T.pack <$> envPath))

sanitizeKeyName :: Text -> Text
sanitizeKeyName =
    T.map (\c -> if isAlphaNum c || c `elem` ['.', '-', '_'] then c else '-')

signingKeyNameFor :: Text -> Text
signingKeyNameFor hostenvHostname =
    let normalized = sanitizeKeyName (T.toLower (T.strip hostenvHostname))
     in if T.null normalized
            then "hostenv-provider-1"
            else normalized <> "-hostenv-provider-1"

localCommandFailure :: Text -> [Text] -> ExitCode -> Text -> Text -> Text
localCommandFailure context args code out err =
    let out' = T.strip out
        err' = T.strip err
        detail =
            if T.null err'
                then out'
                else err'
     in context
            <> ": "
            <> T.unwords (map shellEscape args)
            <> " (exit "
            <> T.pack (show code)
            <> ")"
            <> if T.null detail then "" else " - " <> detail

convertSecretToPublic :: Text -> ProjectUpdates.Planning Text
convertSecretToPublic secret = do
    (code, out, err) <- lift $ readProcessWithExitCode "nix" ["key", "convert-secret-to-public"] (T.unpack secret <> "\n")
    case code of
        ExitSuccess ->
            let pub = T.strip (T.pack out)
             in if T.null pub
                    then throwE "Could not derive the public signing key because Nix returned no output"
                    else pure pub
        ExitFailure _ ->
            throwE (localCommandFailure "Could not derive the public signing key" ["nix", "key", "convert-secret-to-public"] code (T.pack out) (T.pack err))

chmodPath :: Text -> Text -> ProjectUpdates.Planning ()
chmodPath mode path = do
    (code, out, err) <- lift $ readProcessWithExitCode "chmod" [T.unpack mode, T.unpack path] ""
    case code of
        ExitSuccess -> pure ()
        ExitFailure _ ->
            throwE (localCommandFailure "Could not set file permissions" ["chmod", mode, path] code (T.pack out) (T.pack err))

ensureSigningKeyInfo :: Output -> Text -> Maybe Text -> ProjectUpdates.Planning SigningKeyInfo
ensureSigningKeyInfo output hostenvHostname mKeyPath = do
    keyPath <- lift $ resolveSigningKeyPath mKeyPath
    let keyPathS = T.unpack keyPath
    let keyDirS = FP.takeDirectory keyPathS
    let pubPathS = keyDirS FP.</> "public.key"
    let pubPath = T.pack pubPathS
    keyExists <- lift $ Dir.doesFileExist keyPathS
    if keyExists
        then do
            secret <- T.strip . T.pack <$> lift (readFile keyPathS)
            when (T.null secret) $
                throwE ("Signing key exists but is empty. Check " <> keyPath)
            pub <- convertSecretToPublic secret
            lift $ Dir.createDirectoryIfMissing True keyDirS
            sidecarRes <- lift $ runExceptT $ do
                ProjectUpdates.io "Could not write the public key" (writeFile pubPathS (T.unpack pub <> "\n"))
                chmodPath "0644" pubPath
            case sidecarRes of
                Left err -> lift $ printProviderErrLine output ("Warning: could not update the public key file at " <> pubPath <> ": " <> err)
                Right _ -> pure ()
            pure
                SigningKeyInfo
                    { secretKeyPath = keyPath
                    , publicKeyPath = pubPath
                    , publicKey = pub
                    , wasGenerated = False
                    }
        else do
            lift $ Dir.createDirectoryIfMissing True keyDirS
            when (keyDirS /= "." && keyDirS /= "") $
                chmodPath "0700" (T.pack keyDirS)
            let keyName = signingKeyNameFor hostenvHostname
            let generateArgs = ["key", "generate-secret", "--key-name", keyName]
            (genCode, genOut, genErr) <- lift $ readProcessWithExitCode "nix" (map T.unpack generateArgs) ""
            case genCode of
                ExitFailure _ ->
                    throwE (localCommandFailure "Could not generate the signing key" ("nix" : generateArgs) genCode (T.pack genOut) (T.pack genErr))
                ExitSuccess -> do
                    let secret = T.strip (T.pack genOut)
                    when (T.null secret) $
                        throwE "Generated signing key is empty"
                    lift $ writeFile keyPathS (T.unpack secret <> "\n")
                    chmodPath "0600" keyPath
                    pub <- convertSecretToPublic secret
                    lift $ writeFile pubPathS (T.unpack pub <> "\n")
                    chmodPath "0644" pubPath
                    pure
                        SigningKeyInfo
                            { secretKeyPath = keyPath
                            , publicKeyPath = pubPath
                            , publicKey = pub
                            , wasGenerated = True
                            }

signInstallable :: Output -> SigningKeyInfo -> Text -> Text -> IO ExitCode
signInstallable output keyInfo installable target = do
    let evalArgs =
            [ "eval"
            , "--raw"
            , installable
            ]
    (evalCode, evalOut, evalErr) <- readProcessWithExitCode "nix" (map T.unpack evalArgs) ""
    case evalCode of
        ExitFailure _ -> do
            printProviderErrLine output (localCommandFailure "Could not evaluate the deployment target for signing" ("nix" : evalArgs) evalCode (T.pack evalOut) (T.pack evalErr))
            pure (ExitFailure 1)
        ExitSuccess -> do
            let outputPath = T.strip (T.pack evalOut)
            if T.null outputPath
                then do
                    printProviderErrLine output ("Nix produced no output path for " <> target)
                    pure (ExitFailure 1)
                else do
                    let buildArgs =
                            [ "build"
                            , "--no-link"
                            , "--print-build-logs"
                            , "--print-out-paths"
                            , installable
                            ]
                    printProviderLine output ("Running nix " <> T.unwords buildArgs)
                    buildCode <- runNix output buildArgs Sh.empty
                    case buildCode of
                        ExitFailure code -> do
                            printProviderErrLine output ("Could not realise deployment target for signing " <> target <> " (exit " <> T.pack (show code) <> ")")
                            pure (ExitFailure 1)
                        ExitSuccess -> do
                            let args =
                                    [ "store"
                                    , "sign"
                                    , "-r"
                                    , "-k"
                                    , keyInfo.secretKeyPath
                                    , outputPath
                                    ]
                            printProviderLine output ("Signing " <> target)
                            runNix output args Sh.empty

printProviderLine :: MonadIO m => Output -> Text -> m ()
printProviderLine output line = liftIO (output.message line)

printProviderErrLine :: MonadIO m => Output -> Text -> m ()
printProviderErrLine output line = liftIO (output.diagnostic line)

runNix :: Output -> [Text] -> Sh.Shell Sh.Line -> IO ExitCode
runNix output args input = do
    (code, out, err) <- Sh.procStrictWithErr "nix" args input
    unless (T.null out) (output.message (T.stripEnd out))
    unless (T.null err) (output.diagnostic (T.stripEnd err))
    pure code

sentenceCase :: Text -> Text
sentenceCase value =
    case T.uncons value of
        Nothing -> value
        Just (first, rest) -> T.cons (toUpper first) rest

printProviderLines :: MonadIO m => Output -> [Text] -> m ()
printProviderLines output =
    mapM_ (printProviderErrLine output)

printRemediationBlock :: MonadIO m => Output -> [Text] -> m ()
printRemediationBlock output =
    mapM_ (printProviderErrLine output . ("  " <>))

detectFlakeKeyStatus :: Text -> IO FlakeKeyStatus
detectFlakeKeyStatus key = do
    let flakePath = "flake.nix"
    flakeExists <- Dir.doesFileExist flakePath
    if not flakeExists
        then pure (FlakeKeyUnknown "flake.nix not found in current working directory")
        else do
            flakeRead <- try (readFile flakePath) :: IO (Either SomeException String)
            pure $ case flakeRead of
                Left err ->
                    FlakeKeyUnknown (commandFailure err)
                Right contents ->
                    if key `T.isInfixOf` T.pack contents
                        then FlakeKeyPresent
                        else FlakeKeyMissing

planTrustedPublicKeys :: KM.KeyMap A.Value -> [Text]
planTrustedPublicKeys plan =
    case lookupObj (K.fromString "nixSigning") plan of
        Just signingObj -> lookupTextList (K.fromString "trustedPublicKeys") signingObj
        Nothing -> []

planNodeRemoteBuild :: KM.KeyMap A.Value -> KM.KeyMap A.Value
planNodeRemoteBuild plan =
    fromMaybe KM.empty (lookupObj (K.fromString "nodeRemoteBuild") plan)

providerNodesInCnames :: Text -> [Text] -> [Text]
providerNodesInCnames hostenvHostname =
    filter (not . T.null) . mapMaybe (T.stripSuffix suffix . Dns.normalizeName)
  where
    suffix = "." <> Dns.normalizeName hostenvHostname

nodeUsesRemoteBuild :: KM.KeyMap A.Value -> Text -> Bool
nodeUsesRemoteBuild remoteBuildMap nodeName =
    fromMaybe False (lookupBool (K.fromText nodeName) remoteBuildMap)

runNodeDeployPreflight :: (Text -> NodeConnection) -> Text -> Text -> Bool -> Maybe Text -> IO (Maybe Preflight.PreflightFailure)
runNodeDeployPreflight resolveNodeConnection deployUser nodeName requiresTrustedKey signingPublicKey = do
    let target = mkSshTarget deployUser (resolveNodeConnection nodeName)
    Preflight.runPreflight
        Preflight.DeployPreflightConfig
            { nodeName = nodeName
            , deployUser = deployUser
            , requiresTrustedKey = requiresTrustedKey
            , signingPublicKey = signingPublicKey
            , runRemote = runRemoteOutput target
            }

runMigrationBackup :: Output -> Text -> (Text -> NodeConnection) -> EnvInfo -> Text -> Text -> ProjectUpdates.Planning Text
runMigrationBackup output deployUser nodeConnection envInfo prevNode backupName = do
    let sourceTarget = mkSshTarget deployUser (nodeConnection prevNode)
    let sourceHost = sourceTarget.targetHost
    let sudoArgs cmd =
            [ "sudo"
            , "-u"
            , envInfo.userName
            , "-H"
            , "--"
            , "bash"
            , "-lc"
            , cmd
            ]
    let unitFor name = "restic-backups-" <> name <> ".service"
    let userBusPrefix = "export XDG_RUNTIME_DIR=/run/user/$(id -u); "
    let loadStateCmd unit =
            userBusPrefix
                <> "systemctl --user show -p LoadState "
                <> unit
                <> " 2>/dev/null || echo \"LoadState=not-found\""
    let parseState t =
            let trimmed = T.strip t
             in fromMaybe trimmed (T.stripPrefix "LoadState=" trimmed)
    let chooseBackupName = do
            state <- fmap parseState (runRemoteStrict sourceTarget (sudoArgs (loadStateCmd (unitFor backupName))))
            if state == "loaded"
                then pure backupName
                else case T.stripSuffix "-migrate" backupName of
                    Just baseName -> do
                        baseState <- fmap parseState (runRemoteStrict sourceTarget (sudoArgs (loadStateCmd (unitFor baseName))))
                        if baseState == "loaded"
                            then do
                                printProviderLine output
                                    ( "Migration backup unit "
                                        <> unitFor backupName
                                        <> " was not found on "
                                        <> sourceHost
                                        <> "; using "
                                        <> baseName
                                    )
                                pure baseName
                            else throwE . T.pack $ ("Migration backup unit " <> T.unpack (unitFor backupName) <> " was not found, and fallback unit " <> T.unpack (unitFor baseName) <> " was also missing.")
                    Nothing -> throwE . T.pack $ ("Migration backup unit was not found: " <> T.unpack (unitFor backupName))
    effectiveName <- chooseBackupName
    let unit = unitFor effectiveName
    let startCmd =
            "set -euo pipefail; "
                <> userBusPrefix
                <> "systemctl --user start --wait "
                <> unit
    startExit <- lift $ runRemote sourceTarget (sudoArgs startCmd)
    case startExit of
        ExitSuccess -> pure ()
        ExitFailure code -> throwE . T.pack $ ("Migration backup failed for " <> T.unpack envInfo.userName <> ":" <> T.unpack backupName <> " (exit " <> show code <> ")")

    let wrapperPath = "~/.local/bin/restic-" <> effectiveName
    let wrapperCheckCmd = "test -x " <> wrapperPath
    wrapperExit <- lift $ runRemote sourceTarget (sudoArgs wrapperCheckCmd)
    if wrapperExit == ExitSuccess
        then do
            let snapshotCmdTagged =
                    "set -euo pipefail; "
                        <> wrapperPath
                        <> " snapshots --latest 1 --tag "
                        <> effectiveName
                        <> " --json"
            snapOutTagged <- runRemoteStrict sourceTarget (sudoArgs snapshotCmdTagged)
            case parseSnapshotId snapOutTagged of
                Just snap -> pure snap
                Nothing -> do
                    let snapshotCmdUntagged =
                            "set -euo pipefail; "
                                <> wrapperPath
                                <> " snapshots --latest 1 --json"
                    snapOutUntagged <- runRemoteStrict sourceTarget (sudoArgs snapshotCmdUntagged)
                    case parseSnapshotId snapOutUntagged of
                        Just snap -> do
                            printProviderErrLine output
                                ( "Warning: no tagged Restic snapshot found for "
                                    <> effectiveName
                                    <> " on "
                                    <> sourceHost
                                    <> "; using latest untagged snapshot"
                                )
                            pure snap
                        Nothing -> throwE . T.pack $ ("Could not find a snapshot ID for " <> T.unpack envInfo.userName <> ":" <> T.unpack backupName <> " (tagged or untagged).")
        else do
            printProviderLine output ("Restic wrapper not found for " <> effectiveName <> " on " <> sourceHost <> "; reading the snapshot ID from the journal")
            let invocationCmd = userBusPrefix <> "systemctl --user show -p InvocationID --value " <> unit
            invOut <- runRemoteStrict sourceTarget (sudoArgs invocationCmd)
            let invocation = T.strip invOut
            let journalCmd =
                    userBusPrefix
                        <> if T.null invocation
                            then "journalctl --user -u " <> unit <> " -n 200 -o cat --no-pager || true"
                            else "journalctl --user _SYSTEMD_INVOCATION_ID=" <> invocation <> " -o cat --no-pager || true"
            logOut <- runRemoteStrict sourceTarget (sudoArgs journalCmd)
            case parseSnapshotIdFromJournal logOut of
                Just snap -> pure snap
                Nothing -> throwE . T.pack $ ("Could not find a snapshot ID in the journal for " <> T.unpack envInfo.userName <> ":" <> T.unpack backupName <> ".")

clearRestorePlan :: Output -> Text -> (Text -> NodeConnection) -> EnvInfo -> ProjectUpdates.Planning ()
clearRestorePlan output deployUser nodeConnection envInfo = do
    let target = mkSshTarget deployUser (nodeConnection envInfo.node)
    let restorePath = envInfo.runtimeDir <> "/restore/plan.json"
    let clearCmd =
            "if sudo test -f "
                <> shellEscape restorePath
                <> "; then sudo rm -f "
                <> shellEscape restorePath
                <> "; echo removed; else echo absent; fi"
    status <- T.strip <$> runRemoteStrict target ["bash", "-lc", clearCmd]
    case status of
        "removed" ->
            printProviderLine output ("Removed pending restore plan for skipped environment " <> envInfo.userName)
        _ ->
            printProviderLine output ("No pending restore plan for skipped environment " <> envInfo.userName)

-- The destination application writes its receipt after restoring the data.
-- Read as that account so a symlink cannot expose another user's files.
checkRestore :: SshTarget -> EnvInfo -> [(Text, Text)] -> ProjectUpdates.Planning ()
checkRestore remote env snapshots = forM_ snapshots $ \(backup,expected) -> do
    let failure detail = throwE ("Could not confirm " <> backup <> " snapshot " <> expected <> " for "
            <> env.userName <> " on " <> env.node <> ". Check the destination restore plan and snapshot receipt before retrying. "
            <> detail)
    name <- case T.stripSuffix "-migrate" backup of
        Just key | validProfileName key -> pure key
        _ -> failure "The backup name must end in -migrate and identify an application."
    let marker = "/home/" <> env.userName <> "/.local/state/hostenv/restored/" <> name
        inspect = "set -eu\nif [ -e \"$1\" ]; then echo 'The restore plan is still present.' >&2; exit 1; fi\ncat -- \"$2\""
    (code, out, err) <- lift (runRemoteOutput remote
        ["sudo","-n","-u",env.userName,"--","sh","-c",inspect,"hostenv-check-restore",env.runtimeDir <> "/restore/plan.json",marker])
    unless (code == ExitSuccess) (failure (T.strip err))
    unless (T.strip out == expected) (failure ("The destination reported " <> T.strip out <> "."))

writeRestorePlan :: Text -> (Text -> NodeConnection) -> EnvInfo -> Text -> [(Text, Text)] -> ProjectUpdates.Planning ()
writeRestorePlan deployUser nodeConnection envInfo prevNode snapshots = do
    let deployTarget = mkSshTarget deployUser (nodeConnection envInfo.node)
    let runtimeDir = envInfo.runtimeDir
    let restoreDir = runtimeDir <> "/restore"
    let restorePath = restoreDir <> "/plan.json"
    let ownerSpec = T.pack (show envInfo.uid)
    let runtimeGroup = "users"
    let groupSpec = ownerSpec
    let snapObj = KM.fromList (map (\(name, sid) -> (K.fromText name, A.String sid)) snapshots)
    let payload =
            A.object
                [ "sourceNode" .= prevNode
                , "snapshots" .= A.Object snapObj
                ]

    let dirCmd =
            let
                args :: (Monoid a) => a -> [a] -> a
                args x ys = x <> mconcat ys
             in
                T.intercalate
                    " && "
                    [ "sudo mkdir -p " <> runtimeDir
                    , "sudo chmod 2700 " <> runtimeDir
                    , "sudo chown " `args` [ownerSpec, ":", runtimeGroup, " ", runtimeDir]
                    , "sudo mkdir -p " <> restoreDir
                    , "sudo chmod 0700 " <> restoreDir
                    , "sudo chown " `args` [ownerSpec, ":", groupSpec, " ", restoreDir]
                    ]
    dirExit <- lift $
        runRemote
            deployTarget
            [ "bash"
            , "-lc"
            , dirCmd
            ]
    case dirExit of
        ExitSuccess -> pure ()
        ExitFailure code -> throwE . T.pack $ ("Could not create the restore directory on " <> T.unpack deployTarget.targetUserHost <> " (exit " <> show code <> ").")

    fileExit <- lift $ runRemote deployTarget ["bash", "-lc", "sudo install -m 0600 /dev/null " <> restorePath <> " && sudo chown " <> ownerSpec <> ":" <> groupSpec <> " " <> restorePath]
    case fileExit of
        ExitSuccess -> pure ()
        ExitFailure code -> throwE . T.pack $ ("Could not create the restore-plan file on " <> T.unpack deployTarget.targetUserHost <> " (exit " <> show code <> ").")

    let payloadText = TE.decodeUtf8 (BL.toStrict (A.encode payload))
    let payloadTag = pickTag "HOSTENV_JSON" payloadText
    let writeCmd =
            T.unlines
                [ "sudo tee " <> shellEscape restorePath <> " >/dev/null <<'" <> payloadTag <> "'"
                , payloadText
                , payloadTag
                ]
    writeExit <- lift $ runRemote deployTarget ["bash", "-lc", writeCmd]
    case writeExit of
        ExitSuccess -> pure ()
        ExitFailure code -> throwE . T.pack $ ("Could not write the restore plan for " <> T.unpack envInfo.userName <> " (exit " <> show code <> ").")

data MigrationSourceResolution
    = NoMigrationSource
    | ResolvedMigrationSource Text
    | UnresolvedMigrationSource [Text] Text
    | DeferredMigrationSource [Text] Text

data ProviderHandoffPreparation = ProviderHandoffPreparation
    { handoffId :: Text
    , credential :: Text
    , profile :: Text
    , destination :: Text
    , revision :: Text
    , generationPath :: Maybe FilePath
    , reservation :: A.Value
    , ticket :: A.Value
    }

readProviderHandoff :: Text -> IO (Either Text ProviderHandoffPreparation)
readProviderHandoff file = do
    result <- HandoffFiles.readPrivateFile (T.unpack file)
    pure $ do
        raw <- result
        case A.eitherDecodeStrict' raw >>= parseEither parseTicket of
            Right preparation -> Right preparation
            Left _ -> Left ("Hostenv could not read the ticket for the move at " <> file <> ". Use the ticket saved for this move.")
  where
    parseTicket ticket = flip (A.withObject "provider handoff ticket") ticket $ \o -> do
        handoff <- o .: "handoff"
        revision <- o .: "revision"
        profile <- o .: "profile"
        source <- o .: "source"
        destination <- o .: "destination"
        token <- o .: "token"
        generationPath <- o .:? "generation"
        tokenDigest <- o .: "tokenHash"
        ownershipDigest <- o .: "ownershipHash"
        let hex widths value = T.length value `elem` widths && T.all (\c -> c `elem` ("0123456789abcdef" :: String)) value
        unless (hex [48] handoff && hex [40, 64] revision && all (hex [64]) [token, tokenDigest, ownershipDigest] &&
            validProfileName profile && all validNodeName [source, destination] && source /= destination) $
            fail "Incomplete provider handoff ticket."
        let reservation = A.object
                [ "handoff" .= handoff, "revision" .= revision
                , "tokenHash" .= tokenDigest, "ownershipHash" .= ownershipDigest
                ]
        pure ProviderHandoffPreparation { handoffId = handoff, credential = token, profile, destination, revision, generationPath, reservation, ticket }

checkReviewedHandoffCheckout :: FilePath -> Text -> IO (Either Text ())
checkReviewedHandoffCheckout checkout revision = runExceptT $ do
    headCommit <- inspect ["rev-parse", "HEAD"]
    unless (T.strip headCommit == revision) (throwE mismatch)
    void (inspect ["ls-files", "--error-unmatch", "--", "generated/plan.json", "state.json"])
    void (inspect ["diff", "--quiet", "HEAD", "--", "."])
  where
    mismatch = "Run from a checkout of provider commit " <> revision <> " with generated/plan.json and state.json from that commit."
    inspect args = do
        let failure detail = throwE ("Could not inspect provider commit " <> revision <> " with git " <>
                T.unwords (map T.pack args) <> ". Check the checkout and its permissions. " <> detail)
        result <- lift (tryIOError (readProcessWithExitCode "git" (if checkout == "." then args else ["-C", checkout] <> args) ""))
        case result of
            Left err -> failure (fileFailure err)
            Right (ExitSuccess, out, _) -> pure (T.pack out)
            Right (ExitFailure 1, _, _) | "diff" : _ <- args -> throwE mismatch
            Right (ExitFailure code, _, err) -> failure ("Exit status " <> T.pack (show code) <> ". " <> T.strip (T.pack err))

verifyEnvironmentHealth :: Output -> Text -> EnvInfo -> Verify.EnvVerificationSpec -> IO (Either Text ())
verifyEnvironmentHealth output namespace environment verificationSpec
    | not verificationSpec.evEnable || null verificationSpec.evChecks = pure (Right ())
    | otherwise = do
        let envName = environment.userName
        let verificationHost = Verify.canonicalNodeHostname namespace environment.node
        let statusSuffix mStatus =
                case mStatus of
                    Nothing -> ""
                    Just status -> " (HTTP " <> T.pack (show status) <> ")"
        printProviderLine output ("Verifying deployment for " <> envName <> " via " <> verificationHost)
        verificationRes <- try (Verify.runEnvVerification verificationHost verificationSpec) :: IO (Either SomeException [Verify.VerificationCheckResult])
        case verificationRes of
            Left err -> do
                let message = "verification failed for " <> envName <> ": " <> commandFailure err
                pure (Left message)
            Right checkResults -> do
                let failedChecks = filter (not . (.vcrPassed)) checkResults
                forM_ checkResults $ \checkResult ->
                    if checkResult.vcrPassed
                        then
                            printProviderLine output
                                ( "Verification check "
                                    <> checkResult.vcrName
                                    <> " passed for "
                                    <> envName
                                    <> statusSuffix checkResult.vcrHttpStatus
                                )
                        else
                            printProviderErrLine output
                                ( "Warning: verification check "
                                    <> checkResult.vcrName
                                    <> " failed for "
                                    <> envName
                                    <> statusSuffix checkResult.vcrHttpStatus
                                    <> " ("
                                    <> T.intercalate "; " checkResult.vcrFailures
                                    <> ")"
                                )
                if null failedChecks
                    then pure (Right ())
                    else pure (Left (T.unlines [envName <> " " <> r.vcrName <> ": " <> T.intercalate "; " r.vcrFailures | r <- failedChecks]))

-- Enforcement governs whether deployment continues. The recorded
-- verification outcome always describes what the checks observed.
enforceVerification :: Output -> Verify.EnvVerificationSpec -> Either Text () -> IO (Either Text ())
enforceVerification output spec (Left reason) | not spec.evEnforce = do
    printProviderErrLine output ("Warning: " <> reason <> " (deploymentVerification.enforce=false)")
    pure (Right ())
enforceVerification output _ result = pure result

cutoverProviderHandoff :: Output -> FilePath -> ProviderHandoffPreparation -> Maybe Text -> Maybe Text -> Bool -> IO (Either Text ())
cutoverProviderHandoff output checkout handoff tokenOverride zoneOverride verifyOnly = runExceptT $ do
    ExceptT (checkReviewedHandoffCheckout checkout handoff.revision)
    raw <- lift (BL.readFile (checkout FP.</> Gen.plan))
    plan <- either (throwE . ("Could not read generated/plan.json for the move. " <>) . T.pack) pure (A.eitherDecode raw)
    connections <- either throwE pure (Verify.readConnections "generated/plan.json" plan)
    let namespace = Verify.connectionDomain connections
    envs <- maybe (throwE "The plan for the move lists no environments. Check the service project's configuration and generate the plan again.") pure (lookupObj "environments" plan)
    (environment, verification) <- case KM.lookup (K.fromText handoff.profile) envs of
        Just value@(A.Object definition) -> case A.fromJSON value of
            A.Success entry | entry.userName == handoff.profile && entry.node == handoff.destination -> do
                spec <- either (throwE . verificationError . (: [])) pure (Verify.parseEnvVerificationSpec definition)
                pure (entry, spec)
            _ -> missing
        _ -> missing
    let destination = mkSshTarget (Verify.connectionUser connections) (nodeConnectionFor connections handoff.destination)
        target = destination { targetSshOpts = ["-o", "StrictHostKeyChecking=yes", "-o", "UpdateHostKeys=no", "-o", "ConnectTimeout=5"] <> destination.targetSshOpts }
        action = "cd \"$HOME\" && " <> T.unwords (map shellEscape ["exec", "hostenv-provider-handoff", "--check-handoff-owner", handoff.handoffId, handoff.revision])
        command = T.unwords (map shellEscape ["sudo", "-n", "-H", "-u", handoff.profile, "--", "bash", "-lc", action])
        checkOwner = do
            (code, out, err) <- lift (runSshOutput target command (handoff.credential <> "\n"))
            case (code, T.words out) of
                (ExitSuccess, hosts@(_:_)) -> pure hosts
                _ -> throwE ("Hostenv could not confirm that " <> handoff.destination <> " can take over deployments and receive webhooks. Check the provider service log on that server before changing DNS. " <>
                    T.replace handoff.credential "[redacted]" err)
    webhookHosts <- checkOwner
    when verification.evEnforce $ do
        let errors = Verify.verificationSettingsErrors verification
        unless (null errors) (throwE (verificationError errors))
        withExceptT (("The health checks for " <> handoff.profile <> " failed before DNS cutover. ") <>) $
            ExceptT (verifyEnvironmentHealth output namespace environment verification >>= enforceVerification output verification)
    items <- webhookDnsItems namespace envs environment webhookHosts
    unless verifyOnly $ do
        cache <- lift Dns.newLookupCache
        let managed = filter (isHostenvManagedDnsItem namespace) items
        unless (null managed) $
            ExceptT (ensureEnvironmentDns output cache tokenOverride zoneOverride plan environment managed)
        waitForDns cache items
    let tls = [(item.diDiscoveryHost, item.diExpectedHost) | item <- items, item.diTlsEnabled]
    unless (null tls) $ do
        unless verifyOnly $ ExceptT (retryCertificates target handoff.destination (map fst tls))
        unresolved <- lift (TlsReadiness.waitForTrustedHttpsWith
            (\seconds -> threadDelay (seconds * 1000000)) (backoffDelays 1 30 1200)
            TlsReadiness.trustedHttpsReady tls)
        unless (null unresolved) $
            throwE ("Trusted HTTPS is still unavailable on " <> handoff.destination <> " for " <> T.intercalate ", " (map fst unresolved) <>
                ". Check the certificate service log on the new server. The old server remains in place while Hostenv verifies HTTPS.")
    confirmed <- checkOwner
    unless (confirmed == webhookHosts) $
        throwE "The new server reported different webhook hostnames after the DNS update. Check the service project's virtualHosts and the current DNS records before retrying."
    -- Earlier checks can finish at different times. Recheck all the records
    -- together before allowing the old server to stop accepting deliveries.
    verifyWebhookDns items
  where
    waitForDns cache items = do
        convergence <- lift (waitForAuthoritativeDnsPropagation output cache items)
        case convergence of
            Left problem -> dnsFailure problem
            Right (_, unresolved) -> unless (null unresolved) (dnsMismatch unresolved)

    verificationError reasons =
        "Hostenv could not run the provider service's health checks before DNS cutover. Correct deploymentVerification in the service project's .hostenv/hostenv.nix and regenerate the plan. " <>
            T.intercalate " " reasons

    missing = throwE "The plan and the ticket for the move name different destinations for the provider service. Check generated/plan.json and use the ticket for that move."

webhookDnsItems :: Text -> KM.KeyMap A.Value -> EnvInfo -> [Text] -> ExceptT Text IO [DnsItem]
webhookDnsItems namespace envs environment webhookHosts = do
    let planned = environmentDnsItems namespace envs environment
    forM webhookHosts $ \host ->
        case [entry | entry <- planned, Dns.normalizeName entry.diDiscoveryHost == Dns.normalizeName host] of
            [entry] -> pure entry
            _ -> throwE ("Hostenv needs one DNS entry for " <> host <> " in generated/plan.json. Check that the service project lists it in virtualHosts, then generate the plan again.")

verifyWebhookDns :: [DnsItem] -> ExceptT Text IO ()
verifyWebhookDns items = do
    finalCache <- lift Dns.newLookupCache
    finalDns <- lift $ forM items $ \item ->
        fmap ((,) item) (Dns.checkAuthoritativeTarget finalCache item.diDiscoveryHost item.diExpectedHost)
    forM_ finalDns $ \(item, result) ->
        case result of
            Left problem -> dnsFailure problem
            Right True -> pure ()
            Right False -> dnsMismatch [item]

dnsFailure :: Dns.DnsLookupFailure -> ExceptT Text IO a
dnsFailure problem =
    throwE ("Could not confirm authoritative DNS for the webhook hostnames. Check that their nameservers are responding, then retry the move. " <>
        Dns.renderLookupFailure problem)

dnsMismatch :: [DnsItem] -> ExceptT Text IO a
dnsMismatch items =
    throwE (T.unlines
        [ "Point " <> item.diDiscoveryHost <> " to " <> item.diExpectedHost <>
            " on all authoritative nameservers so Hostenv can finish the move."
        | item <- items
        ])

retryCertificates :: SshTarget -> Text -> [Text] -> IO (Either Text ())
retryCertificates target nodeName hosts
    | null hosts = pure (Right ())
    | otherwise = do
        attempt <- tryAny $
            runRemoteOutput target (["sudo", "-n", "/run/current-system/sw/bin/hostenv-acme-deploy", "retry", "--"] <> hosts)
        let failure = "Could not request certificates on " <> nodeName <> " for " <> T.intercalate ", " hosts
            nextStep = ". Check the certificate service log on that server before trying again."
        pure $ case attempt of
            Left err -> Left (failure <> nextStep <> " " <> commandFailure err)
            Right (ExitSuccess, _, _) -> Right ()
            Right (ExitFailure code, out, err) ->
                let details = filter (not . T.null) (map T.strip (T.lines (out <> "\n" <> err)))
                    explanation = case reverse details of
                        [] -> ""
                        detail : _ -> " " <> detail
                 in Left (failure <> " (exit code " <> T.pack (show code) <> ")" <> nextStep <> explanation)

installProviderHandoff :: SshTarget -> EnvInfo -> HandoffFiles.Paths -> ProviderHandoffPreparation -> IO (Either Text ())
installProviderHandoff target env files preparation = do
    -- Send credentials on standard input. The public reservation contains
    -- only hashes and is installed first so a reboot still reserves the queue.
    let script = T.unlines
            [ "set -euo pipefail"
            , "umask 077"
            , "test \"$(id -u)\" = \"$1\""
            , "reservation=$2"
            , "ticket=$3"
            , "state=${reservation%/*}"
            , "runtime=${ticket%/*}"
            , "mkdir -p -- \"$state\""
            , "staged=$(mktemp -- \"$state/.reservation.XXXXXX\")"
            , "private=$(mktemp -- \"$runtime/.handoff.XXXXXX\")"
            , "trap 'rm -f -- \"$staged\" \"$private\"' EXIT"
            , "IFS= read -r metadata"
            , "printf '%s\\n' \"$metadata\" > \"$staged\""
            , "cat > \"$private\""
            , "if ! ln -T -- \"$staged\" \"$reservation\" 2>/dev/null; then"
            , "  if [[ ! -f $reservation || -L $reservation ]] || ! cmp -s -- \"$staged\" \"$reservation\"; then"
            , "    echo 'Could not save the move record on the new server. Check whether the service account already has a record from a previous move.' >&2"
            , "    exit 1"
            , "  fi"
            , "fi"
            , "mv -fT -- \"$private\" \"$ticket\""
            ]
        command = T.unwords (map shellEscape
            ["sudo", "-n", "-H", "-u", env.userName, "--", "bash", "-c", script, "hostenv-prepare-handoff",
             T.pack (show env.uid), T.pack files.reservation, T.pack files.ticket])
        request = TE.decodeUtf8 (BL.toStrict (A.encode preparation.reservation <> "\n" <> A.encode preparation.ticket <> "\n"))
        strictTarget = target { targetSshOpts = ["-o", "StrictHostKeyChecking=yes", "-o", "UpdateHostKeys=no"] <> target.targetSshOpts }
    attempt <- tryIOError (runSshOutput strictTarget command request)
    pure $ case attempt of
        Right (ExitSuccess, _, _) -> Right ()
        Right (code, _, err) -> Left ("Could not install the ticket for the move on " <> env.node <> ". SSH exited with status " <> T.pack (show code) <> ". " <> err)
        Left err -> Left ("Could not open the deployment SSH connection to " <> env.node <> ". " <> T.pack (show err))

data ProviderSourceRetirement = ProviderSourceRetirement Text Text Text Text [Text]

-- Inspect accounts and migration markers before a restricted deployment.
-- A marker can outlive both the source account and its runtime.
data Observations = Observations
    { accounts :: EnvironmentState.NodeUsers
    , runtimes :: M.Map Text (S.Set Text)
    , failures :: [UserLifecycle.ObservationFailure]
    }

observeAccounts :: UserLifecycle.Ops -> A.Object -> [Text] -> IO Observations
observeAccounts ops state nodes = do
    users <- mapM (UserLifecycle.readNodeUsers ops) nodes
    let accounts = M.fromList [row | Right row <- users]
    runtimes <- mapM (UserLifecycle.readNodeRuntimeUsers ops (EnvironmentState.managedIdentities state)) (M.keys accounts)
    pure (Observations accounts (M.fromList [row | Right row <- runtimes])
        ([err | Left err <- users] <> [err | Left err <- runtimes]))

departures :: Observations -> M.Map Text Text -> A.Object -> Text -> [(Text,Integer)]
departures observed desired state node =
    EnvironmentState.managedUsersToRetire node desired
        (M.findWithDefault M.empty node observed.accounts)
        (M.findWithDefault S.empty node observed.runtimes) state

checkServerScope :: UserLifecycle.Ops -> R.DeploymentRequest -> [Text] -> M.Map Text Text ->
    A.Object -> Observations -> ExceptT Problem IO ()
checkServerScope ops request inventory desired state observed = case request.scope of
    Gen.Nodes selected -> do
        let cancelled = [(user,node) | R.CancelledMove user node <- request.cancelledMoves]
            leaving = [(user,node) | node <- M.keys observed.accounts, (user,_) <- departures observed desired state node]
        either throwE pure (D.checkDepartures (NE.toList selected) desired cancelled leaving)
        forM_ inventory $ \node -> do
            markers <- withExceptT (Failure Activation) (ExceptT (UserLifecycle.readNodeMigrationHandoffs ops node))
            either throwE pure (D.checkHandoffs (EnvironmentState.managedIdentities state) node
                [(uid,MigrationHandoff.handoffSourceNode marker) | (uid,marker) <- markers])
    _ -> pure ()

previewScope :: Output -> R.DeploymentRequest -> FilePath -> Reservations.Reservations -> ProjectUpdates.Planning ()
previewScope output request store reservations = case request.scope of
    Gen.Nodes selected -> do
        plan <- Gen.storedPlan store
        connections <- either throwE pure (Verify.readConnections "generated/plan.json" plan.settings)
        environments <- forM (KM.elems plan.environments) $ \env ->
            either (throwE . ("Check the proposed environments in generated/plan.json. " <>) . T.pack) pure
                (parseEither parseJSON (A.Object env) :: Either String EnvInfo)
        let checkedConnection node =
                let connection = nodeConnectionFor connections node
                in connection{sshOpts = ["-o","StrictHostKeyChecking=yes","-o","UpdateHostKeys=no"] <> connection.sshOpts}
            ops = mkUserLifecycleOps output (Verify.connectionUser connections) checkedConnection
            inventory = map K.toText (KM.keys plan.machines)
            desired = M.fromList [(env.userName,env.node) | env <- environments]
            sources = [source | (user,R.FromServer source) <- M.toList request.migrationChoices,
                       Just node <- [M.lookup user desired], node `elem` selected]
            nodes = D.inspectionNodes (D.Servers selected) inventory (Verify.connectionNodes connections <> sources)
            state = Reservations.toObject reservations
        observed <- lift (observeAccounts ops state nodes)
        forM_ observed.failures $ \err ->
            unless (err.observationNode `elem` sources && err.observationNode `notElem` inventory) $
                throwE (sentenceCase err.observationReason <> ". Check server access before repeating the preview.")
        withExceptT problemText (checkServerScope ops request inventory desired state observed)
    _ -> pure ()

data SystemTask
    = ActivateSystems FilePath (Maybe (NE.NonEmpty Text))
    | ProvisionDestination ProviderHandoffPreparation
    | RetireSource ProviderSourceRetirement

deploySystems :: Gen.Deployment -> R.DeploymentAccess -> R.DeploymentRequest -> R.Intent -> SystemTask -> Action ()
deploySystems deployment access request intent task = do
    output <- lift (gets (.output))
    let (selection, mHandoff, mRetirement) = case task of
            ActivateSystems _ nodes -> (nodes, Nothing, Nothing)
            ProvisionDestination move -> (Just (NE.singleton move.destination), Just move, Nothing)
            RetireSource move@(ProviderSourceRetirement _ _ source _ _) -> (Just (NE.singleton source), Nothing, Just move)
        scoped = case task of
            ActivateSystems _ (Just _) -> True
            _ -> False
        R.DeploymentAccess mCfTokenOverride mCfZoneOverride mSigningKeyPath = access
        forceRemoteBuild = request.buildMode == R.ForceRemoteBuild
        skipVerification = request.verification == R.SkipChecks
        ignoreMigrationErrors = request.onMigrationFailure == R.ContinueOnFailure
        dryRun = intent == R.Preview
        skipMigrations = [name | (name,R.SkipMigration) <- M.toList request.migrationChoices]
        migrationSources = [(name,node) | (name,R.FromServer node) <- M.toList request.migrationChoices]
    -- The old activation remains pinned. Inspect departures and UID
    -- reservations against the current placement of the other accounts.
    let inventory = case task of
            ActivateSystems path _ -> path
            _ -> deployment.store
        planPath = T.pack (inventory FP.</> Gen.plan)
        statePath = T.pack (inventory FP.</> Gen.state)
    let generatedFlake = deployment.reference
    planExists <- attempt Validation $ Sh.testfile (fromString (T.unpack planPath))
    when (not planExists) $ do
        printProviderErrLine output "generated/plan.json was not found. Run 'nix run .#provider-cli -- deploy --publish-only' before deploying."
        stop Validation "Restore generated/plan.json before deploying."

    raw <- attempt Validation $ BS.readFile (T.unpack planPath)
    case A.eitherDecodeStrict' raw of
        Left err -> stop Validation ("Could not parse " <> planPath <> ". Review the file and run hostenv deploy --dry-run again. " <> T.pack err)
        Right (plan :: KM.KeyMap A.Value) -> do
            -- Check the accepted Tack pins before starting migration or DNS work.
            when (KM.member "_tackLock" plan) $
                attempt Validation (runNix output
                    [ "eval", "--no-update-lock-file", "--no-write-lock-file", "--raw"
                    , generatedFlake <> "#deploy.nodes", "--apply", "nodes: builtins.seq nodes \"\""
                    ] Sh.empty) >>= failedCommand
            connections <- either (stop Validation) pure (Verify.readConnections planPath plan)
            let hostenvHostname = Verify.connectionDomain connections
                resolveNodeConnection = nodeConnectionFor connections
            let envs = fromMaybe KM.empty (lookupObj (K.fromString "environments") plan)
            -- Reconciliation is destructive: the desired environment set must
            -- decode atomically before any node observation or cleanup begins.
            envRowsParsed <- forM (KM.elems envs) $ \env ->
                case iparseEither parseJSON env of
                    Left err ->
                        pure
                            ( Left
                                ( "error reading from plan JSON at '"
                                    <> T.pack (show $ fst err)
                                    <> " - '"
                                    <> T.pack (snd err)
                                    <> "'"
                                )
                            )
                    Right envInfo -> pure (Right (envInfo, env))

            let envParseErrors = [err | Left err <- envRowsParsed]
            unless (null envParseErrors) $ do
                forM_ envParseErrors $
                    warn . sentenceCase
                warn "Cannot deploy because generated/plan.json is incomplete or invalid"
                stop Activation "Check the deployment details before retrying."

            let envRows = [row | Right row <- envRowsParsed]
            let desiredNodesByUser = M.fromList [(envInfo.userName, envInfo.node) | (envInfo, _) <- envRows]
            forM_ mRetirement $ \(ProviderSourceRetirement revision profile source destination _) -> do
                reviewed <- attempt Activation $ checkReviewedHandoffCheckout deployment.sourceDirectory revision
                either (stop Activation) pure reviewed
                unless (M.lookup profile desiredNodesByUser == Just destination && source /= destination) $
                    stop Activation "The plan does not match the servers recorded for this move. Check the provider service's server assignment in generated/plan.json."

            -- Check all requested servers together before activating any of them.
            let selectedRows =
                    case (mHandoff, mRetirement, selection) of
                        (_, Just _, _) -> []
                        (Just handoff, _, _) -> filter (\(e, _) -> e.node == handoff.destination && e.userName == handoff.profile) envRows
                        (Nothing, Nothing, Nothing) -> envRows
                        (Nothing, Nothing, Just nodes) -> filter (\(e, _) -> e.node `elem` nodes) envRows
            preparedHandoff <- forM mHandoff $ \handoff -> do
                env <- case selectedRows of
                    [(_, row)] -> pure row
                    _ -> stop Activation ("Assign " <> handoff.profile <> " to " <> handoff.destination <> " in the deployment plan before preparing the move.")
                files <- case parseEither (A.withObject "environment" (.: "hostenv")) env of
                    Left err -> stop Validation ("Check hostenv.stateDir and hostenv.runtimeDir for " <> handoff.profile <> " in generated/plan.json and generate the plan again. " <> T.pack err)
                    Right paths -> pure paths
                reviewed <- attempt Activation $ checkReviewedHandoffCheckout deployment.sourceDirectory handoff.revision
                either (\err -> warn err >> stop Activation "Check the deployment details before retrying.") pure reviewed
                pure (handoff, files)
            let verificationRows = case mRetirement of
                    Just (ProviderSourceRetirement _ profile _ _ _) -> filter (\(envInfo, _) -> envInfo.userName == profile) envRows
                    Nothing -> selectedRows
            let verificationSpecs =
                    [ (envInfo, Verify.parseEnvVerificationSpec env)
                    | not skipVerification
                    , (envInfo, A.Object env) <- verificationRows
                    ]
            forM_ verificationSpecs $ \(envInfo, parsed) ->
                forM_ (either (const []) Verify.verificationSettingsWarnings parsed) $ \warning ->
                    warn ("Warning: Health check for " <> envInfo.userName <> " on " <> envInfo.node <> ". " <> warning)
            let invalidChecks =
                    [ (envInfo, field, errors)
                    | (envInfo, parsed) <- verificationSpecs
                    , let (field, errors) = case parsed of
                            Left reason -> ("deploymentVerification", [reason])
                            Right spec -> ("deploymentVerification.checks", [reason | spec.evEnforce, reason <- Verify.verificationSettingsErrors spec])
                    , not (null errors)
                    ]
            unless (null invalidChecks) $ do
                forM_ invalidChecks $ \(envInfo, field, errors) -> do
                    let action = if dryRun then "Dry run: a live deployment would defer " else "Deferring "
                    warn (action <> "the system and application deployments on " <> envInfo.node
                        <> " because " <> envInfo.userName <> " has invalid health check settings in generated/plan.json.")
                    forM_ errors warn
                    warn ("Correct environments.<name>." <> field <> " in the project's .hostenv/hostenv.nix, replacing <name> with the environment name.")
                warn "For a Git-backed project, publish the fix and run 'nix flake update INPUT' from the provider directory, using the project's input name. Then run 'nix run .#provider-cli -- deploy --publish-only' from the provider directory."
                forM_ mRetirement $ \_ ->
                    stop Activation "Hostenv could not run the provider service's health checks. Correct the deploymentVerification settings before removing the old account."
            let initiallyDeferredNodes = S.fromList [envInfo.node | (envInfo, _, _) <- invalidChecks]
            let envInfosSelected = map fst selectedRows
            -- Keep skipped applications in desiredNodesByUser so the source
            -- cleanup still requires a successful destination deployment.
            let candidateEnvironments = filter (\envInfo -> envInfo.node `S.notMember` initiallyDeferredNodes) envInfosSelected
            let envVerificationSpecs = [(envInfo.userName, spec) | (envInfo, Right spec) <- verificationSpecs]
            let verificationSpecFor envName = fromMaybe Verify.defaultEnvVerificationSpec (lookup envName envVerificationSpecs)

            let skipHits =
                    filter
                        (\s -> any (\e -> e.userName == s) envInfosSelected)
                        skipMigrations
            let skipMisses = skipMigrations \\ skipHits
            let selectedSourceOverrides =
                    filter (\(envName, _) -> any (\e -> e.userName == envName) envInfosSelected) migrationSources
            let sourceHits =
                    filter (\(envName, _) -> any (\e -> e.userName == envName) candidateEnvironments) selectedSourceOverrides
            let sourceMisses = map fst migrationSources \\ map fst selectedSourceOverrides
            let sourceFor envName = lookup envName sourceHits
            let inventoryNodes = PlanTransition.planSystemTargetNodes plan Nothing
            let sshOnlyOverrides = S.fromList (map snd selectedSourceOverrides) S.\\ S.fromList inventoryNodes
            forM_ selection $ \nodes ->
                printProviderLine output ("Deploying only " <> T.intercalate ", " (NE.toList nodes))
            printProviderLine output ("Selected environments: " <> T.pack (show (length envInfosSelected)))
            when (not (null skipHits)) $
                printProviderLine output ("Skipping migration for: " <> T.intercalate ", " skipHits)
            when (not (null skipMisses)) $
                warn ("Warning: --skip-migrations did not match: " <> T.intercalate ", " skipMisses)
            forM_ sourceHits $ \(envName, sourceNode) ->
                printProviderLine output ("Migration source set: " <> envName <> " -> " <> sourceNode)
            when (not (null sourceMisses)) $
                warn ("Warning: --migration-source did not match: " <> T.intercalate ", " sourceMisses)
            when ignoreMigrationErrors $
                warn "Warning: migration errors will be ignored; destination data may be stale"

            -- System profiles come from plan.nodes, not plan.environments.
            -- A node may intentionally have no current environments while it
            -- receives one final system deployment to retire lingering users.
            let selectedNodes = maybe inventoryNodes (filter (`elem` inventoryNodes) . NE.toList . NE.nub) selection
            let candidateNodes = filter (`S.notMember` initiallyDeferredNodes) selectedNodes
            stateResult <- liftIO $ tryIOError (BS.readFile (T.unpack statePath))
            let stateFailure reason = stop Validation $
                    "Could not load " <> statePath <> " (" <> reason <> "). Compare it with the last deployed state before retrying. See docs/provider-reference.md#a-plan-or-deployment-failed."
            stateRaw <- either (stateFailure . T.pack . ioeGetErrorString) pure stateResult
            state <- either (stateFailure . T.pack) pure (A.eitherDecodeStrict' stateRaw :: Either String (KM.KeyMap A.Value))
            -- Validation checked that both sets of reservations agree. Include
            -- new allocations from this generation and later checkout additions
            -- in UID checks. A later reservation alone cannot authorise cleanup.
            let accountState = case deployment.currentReservations of
                    Just current -> KM.union (Reservations.toObject current) state
                    Nothing -> state

            let deployArgs flakeRef useCheckSigs useDryActivate deployArgM =
                    let remoteBuildArgs =
                            if forceRemoteBuild then ["--remote-build"] else []
                        targetArgs = case deployArgM of
                            Just (node, profile) -> [flakeRef <> "#" <> quoteDeployTarget node profile]
                            Nothing -> [flakeRef]
                        sigArgs = if useCheckSigs then ["--checksigs"] else []
                        dryActivateArgs = if useDryActivate then ["--dry-activate"] else []
                     in [ "run"
                        , flakeRef <> "#deploy-rs"
                        , "--"
                        , "--skip-checks"
                        ]
                            <> sigArgs
                            <> dryActivateArgs
                            <> remoteBuildArgs
                            <> targetArgs
            let runEnvironmentDeploy envInfo args = do
                    printProviderLine output ("Running nix " <> T.unwords args)
                    printProviderLine output
                        ( "Deploying environment "
                            <> fromMaybe envInfo.userName envInfo.environmentName
                            <> " on " <> envInfo.node
                            <> " (repository: " <> fromMaybe "unknown" envInfo.repository
                            <> ", configured Git ref: " <> fromMaybe "unknown" envInfo.gitRef <> ")"
                        )
                    deployCommand args

            if dryRun then do
                printProviderLine output "Dry run: skipping migrations, signing, and deployment preflight checks"
                let dryArgs = deployArgs generatedFlake False True
                systemDeployRes <-
                    forM selectedNodes $ \nodeName -> do
                        let args = dryArgs (Just (nodeName, "system"))
                        printProviderLine output ("Running nix " <> T.unwords args)
                        res <- deployCommand args
                        pure (nodeName, res)

                envDeployRes <- forM (toNamed envInfosSelected) $ \(envName, envInfo) -> do
                    let args = dryArgs (Just (envInfo.node, envInfo.userName))
                    let systemStatus = case filter ((==) envInfo.node . fst) systemDeployRes of
                            [] -> Left "node not in system deployment list"
                            (_, ExitSuccess) : [] -> Right ExitSuccess
                            (_, code) : [] -> Left ("system deployment failed for node " <> envInfo.node <> " (exit " <> T.pack (show code) <> ")")
                            _moreThanOneNode -> Left "multiple matching nodes found in system deployment list"

                    case systemStatus of
                        Left err -> warn err >> pure (envName, ExitFailure 1)
                        Right ExitSuccess -> do
                            res <- runEnvironmentDeploy envInfo args
                            pure (envName, res)

                let systemDeploymentFailures = any (\(_, code) -> code /= ExitSuccess) systemDeployRes
                let environmentDeploymentFailures = any (\(_, code) -> code /= ExitSuccess) envDeployRes
                let failures = systemDeploymentFailures || environmentDeploymentFailures
                when failures $ warn "Dry-run deployment finished with errors"
                when failures (stop Activation "Dry-run deployment failed.")

            else do
                let deployUser = Verify.connectionUser connections
                let userLifecycleOps = mkUserLifecycleOps output deployUser resolveNodeConnection
                let checkNodeOs nodeName =
                        let target = mkSshTarget deployUser (resolveNodeConnection nodeName)
                         in Preflight.checkNodeOs nodeName deployUser $ \args ->
                                runSshOutput target (T.unwords (map shellEscape args)) ""
                let nodeOsFailureLine problem =
                        "Could not confirm NixOS on " <> problem.failureNode <> ". " <> sentenceCase problem.failureReason <> "."
                let readHandoff envInfo = do
                        result <- UserLifecycle.readMigrationHandoff userLifecycleOps envInfo.userName envInfo.uid envInfo.node
                        case result of
                            Right handoff -> pure (Right handoff)
                            Left failure -> do
                                osFailure <- checkNodeOs envInfo.node
                                pure . Left $ case osFailure of
                                    Just problem@Preflight.UnsupportedNodeOs{} -> T.intercalate "\n" $
                                        nodeOsFailureLine problem : problem.failureRemediation ++ [failure.handoffReadReason]
                                    _ -> UserLifecycle.renderHandoffReadFailure failure
                let readHandoffForDeployment envInfo = do
                        result <- attempt Activation $ readHandoff envInfo
                        case result of
                            Left reason -> do
                                warn reason
                                stop Activation "Check the deployment details before retrying."
                            Right handoff -> pure handoff

                let lifecycleEnvInfos =
                        filter
                            (\envInfo -> envInfo.userName `notElem` skipMigrations)
                            candidateEnvironments
                let observationNodes
                        | scoped || not (null lifecycleEnvInfos) =
                            D.inspectionNodes (maybe D.WholeFleet D.Servers selection)
                                inventoryNodes (Verify.connectionNodes connections ++ map snd selectedSourceOverrides)
                        | otherwise = candidateNodes
                let stopOnObservationErrors :: [UserLifecycle.ObservationFailure] -> Action ()
                    stopOnObservationErrors results =
                        case [err | err <- results, err.observationNode `S.notMember` sshOnlyOverrides] of
                            [] -> pure ()
                            errors -> do
                                forM_ errors $ \failure -> do
                                    warn (sentenceCase failure.observationReason)
                                    if failure.observationExitStatus == 255
                                        then printRemediationBlock output [Preflight.sshAccessRemediation deployUser]
                                        else do
                                            let nodeName = failure.observationNode
                                            -- Reading os-release directly also works on targets without Bash.
                                            osFailure <- attempt Activation $ checkNodeOs nodeName
                                            case osFailure of
                                                Just problem -> do
                                                    warn (nodeOsFailureLine problem)
                                                    printRemediationBlock output problem.failureRemediation
                                                Nothing -> printRemediationBlock output ["Check the reported command error on " <> nodeName <> ", then run deploy again."]
                                stop Activation "Check the deployment details before retrying."
                observed <- attempt Activation (observeAccounts userLifecycleOps accountState observationNodes)
                stopOnObservationErrors observed.failures
                -- A cancelled destination may still have the same account and
                -- runtime as the live service. Never restore its stale backups.
                let abandoned user node = R.CancelledMove user node `elem` request.cancelledMoves && M.lookup user desiredNodesByUser /= Just node
                let observedNodeUsers = observed.accounts
                    observedNodeRuntimeUsers = observed.runtimes
                -- Failed probes on override hosts outside the inventory still matter
                -- for source discovery. Only deployments that need the result stop.
                let unobservedSourceFailures = observed.failures
                let unobservedSources = map (.observationNode) unobservedSourceFailures
                let unobservedSourceReason =
                        T.intercalate "\n" (map (sentenceCase . (.observationReason)) unobservedSourceFailures)
                            <> "\nCheck SSH access and fix any reported command errors on those nodes, then run deploy again."
                let normalizedInventory = S.fromList (map Dns.normalizeName inventoryNodes)

                let uidMismatches =
                        [ (nodeName, userName,
                            "Hostenv account UID mismatch on " <> nodeName <> ": " <> userName
                                <> " observed=" <> T.pack (show observedUid) <> " expected=" <> T.pack (show expectedUid))
                        | (nodeName, users) <- M.toList observedNodeUsers
                        , (userName, expectedUid, observedUid) <-
                            EnvironmentState.managedUserUidMismatches users accountState
                        ]
                let uidOwnerConflicts =
                        [ (nodeName, userName,
                            "Reserved Hostenv UID conflict on " <> nodeName <> ": " <> userName
                                <> " expects UID " <> T.pack (show expectedUid) <> ", which is owned by " <> owner)
                        | (nodeName, users) <- M.toList observedNodeUsers
                        , (userName, expectedUid, owner) <-
                            EnvironmentState.managedReservedUidConflicts users accountState
                        ]
                let uidProblems = uidMismatches ++ uidOwnerConflicts
                let requiredUidErrors = [reason | (nodeName, _, reason) <- uidProblems, nodeName `S.notMember` sshOnlyOverrides]
                let overrideUidErrors =
                        M.fromListWith (++)
                            [(userName, [(nodeName, reason)]) | (nodeName, userName, reason) <- uidProblems, nodeName `S.member` sshOnlyOverrides]
                unless (null requiredUidErrors) $ do
                    forM_ requiredUidErrors warn
                    warn ("Deployment stopped. Compare the accounts above with state.json and resolve the UID conflicts before deploying.")
                    stop Activation "Check the deployment details before retrying."

                let retirementsForNode = departures observed desiredNodesByUser state
                when scoped $ do
                    result <- attempt Activation (runExceptT (checkServerScope userLifecycleOps request inventoryNodes desiredNodesByUser accountState observed))
                    either throwE pure result

                -- A handoff can survive a crash after the source system has already
                -- removed the old account. Remember markers whose source is still
                -- part of this deployment and has no account or runtime left. The
                -- marker is cleared only after that source system deploy succeeds,
                -- so a failed reconciliation remains recoverable.
                handoffRows <- forM lifecycleEnvInfos $ \envInfo -> attempt Activation $ (envInfo,) <$> readHandoff envInfo
                let observedHandoffs = M.fromList [(envInfo.userName, handoff) | (envInfo, handoff) <- handoffRows]
                let observedCompletedHandoffs =
                        [ (sourceNode, envInfo)
                        | (envInfo, Right (Just handoff)) <- handoffRows
                        , let sourceNode = MigrationHandoff.handoffSourceNode handoff
                        , sourceNode `elem` inventoryNodes, sourceNode `elem` selectedNodes
                        , (M.lookup sourceNode observedNodeUsers >>= M.lookup envInfo.userName) /= Just envInfo.uid
                        , envInfo.userName `S.notMember` M.findWithDefault S.empty sourceNode observedNodeRuntimeUsers
                        ]

                migrationResolutions <-
                    forM candidateEnvironments $ \envInfo -> fmap ((,) envInfo) $ do
                        let discoveryUsers = M.filterWithKey (\node _ -> not (abandoned envInfo.userName node)) observedNodeUsers
                        let accountSources = EnvironmentState.observedNodesForUser envInfo.userName envInfo.uid discoveryUsers
                        let orphanRuntimeSources =
                                [ nodeName
                                | (nodeName, runtimeUsers) <- M.toList observedNodeRuntimeUsers
                                , nodeName /= envInfo.node
                                , not (abandoned envInfo.userName nodeName)
                                , S.member envInfo.userName runtimeUsers
                                ]
                        let possibleSources otherSources =
                                S.toList (S.delete envInfo.node (S.fromList (accountSources ++ orphanRuntimeSources ++ otherSources)))
                        let unresolved otherSources = UnresolvedMigrationSource (possibleSources otherSources)
                        let incompleteDiscovery =
                                DeferredMigrationSource (possibleSources unobservedSources)
                                    ("Could not determine the migration source for " <> envInfo.userName <> ".\n" <> unobservedSourceReason)
                        let observedHandoff = M.lookup envInfo.userName observedHandoffs
                        case sourceFor envInfo.userName of
                            _ | envInfo.userName `elem` skipMigrations -> pure NoMigrationSource
                            _ | Just conflicts <- M.lookup envInfo.userName overrideUidErrors ->
                                pure (DeferredMigrationSource (possibleSources (map fst conflicts))
                                    (T.unlines (map snd conflicts)
                                        <> "Check the account and its reserved UID in state.json before running deploy again."))
                            explicitSource | Just (Left reason) <- observedHandoff ->
                                pure (unresolved (toList explicitSource) reason)
                            Just sourceNode | sourceNode `notElem` inventoryNodes ->
                                pure (unresolved [] ("The --migration-source override for " <> envInfo.userName <> " names " <> sourceNode
                                    <> ", which is missing from provider.nodeSystems. Use a node in provider.nodeSystems or restore the source node to the provider configuration."))
                            explicitSource -> do
                                let resolution =
                                        EnvironmentState.resolveMigrationSourceNode
                                            envInfo.node
                                            envInfo.userName
                                            envInfo.uid
                                            explicitSource
                                            discoveryUsers
                                case resolution of
                                    Right (Just sourceNode)
                                        | sourceNode `notElem` inventoryNodes ->
                                            pure
                                                ( unresolved [sourceNode]
                                                    ( "migration source "
                                                        <> sourceNode
                                                        <> " for "
                                                        <> envInfo.userName
                                                        <> " is reachable but is not in provider.nodeSystems. "
                                                        <> "Keep source nodes in provider.nodeSystems until migration and retirement are complete."
                                                    )
                                                )
                                    Right (Just _) | not (null unobservedSources) ->
                                        pure incompleteDiscovery
                                    Right (Just sourceNode) -> do
                                        case explicitSource of
                                            Just _ ->
                                                printProviderLine output
                                                    ("Migration source for " <> envInfo.userName <> " set by --migration-source: " <> sourceNode)
                                            Nothing ->
                                                printProviderLine output
                                                    ("Migration source for " <> envInfo.userName <> " found on node: " <> sourceNode)
                                        pure (ResolvedMigrationSource sourceNode)
                                    Right Nothing ->
                                        case orphanRuntimeSources of
                                            [] | Just (Right (Just handoff)) <- observedHandoff
                                               , let sourceNode = MigrationHandoff.handoffSourceNode handoff
                                               , sourceNode `elem` unobservedSources ->
                                                pure (unresolved [sourceNode] ("Migration recovery for " <> envInfo.userName
                                                    <> " still refers to " <> sourceNode <> ", which is missing from provider.nodeSystems. Restore the source node to the provider configuration."))
                                            [] -> do
                                                cnameResult <- attempt Activation $ Dns.queryRecursiveRecord 1 envInfo.hostname "CNAME"
                                                pure $ case cnameResult of
                                                    Left dnsFailure ->
                                                        unresolved []
                                                            ( "could not determine whether "
                                                                <> envInfo.hostname
                                                                <> " still points to a removed provider node: "
                                                                <> Dns.renderLookupFailure dnsFailure
                                                                <> ". Cannot treat the environment as new until DNS can be verified."
                                                            )
                                                    Right cnames
                                                        | Just removedNode <-
                                                            listToMaybe (filter (`S.notMember` normalizedInventory) (providerNodesInCnames hostenvHostname cnames)) ->
                                                            unresolved [removedNode]
                                                                ( "DNS for "
                                                                    <> envInfo.hostname
                                                                    <> " points to provider node "
                                                                    <> removedNode
                                                                    <> ", but that node is not in provider.nodeSystems. "
                                                                    <> "Restore the source node to provider.nodeSystems until migration and retirement are complete."
                                                                )
                                                        | null unobservedSources -> NoMigrationSource
                                                        | otherwise ->
                                                            DeferredMigrationSource (possibleSources unobservedSources)
                                                                ("Could not determine whether " <> envInfo.userName <> " needs migration.\n" <> unobservedSourceReason)
                                            [sourceNode] | sourceNode `notElem` inventoryNodes ->
                                                pure (unresolved [sourceNode] ("Hostenv runtime for " <> envInfo.userName
                                                    <> " remains on " <> sourceNode <> ", which is missing from provider.nodeSystems. Restore the source node to the provider configuration."))
                                            [_] | not (null unobservedSources) -> pure incompleteDiscovery
                                            [sourceNode] -> do
                                                let completedHandoff = either (const Nothing) id =<< observedHandoff
                                                if null envInfo.migrateBackups
                                                    then do
                                                        printProviderLine output
                                                            ( "Hostenv runtime for "
                                                                <> envInfo.userName
                                                                <> " remains on "
                                                                <> sourceNode
                                                                <> " without a Unix account; no migration backups are configured, so source clean-up can resume after the destination is accepted"
                                                            )
                                                        pure (ResolvedMigrationSource sourceNode)
                                                    else
                                                        if maybe False ((== sourceNode) . MigrationHandoff.handoffSourceNode) completedHandoff
                                                            then do
                                                                printProviderLine output
                                                                    ( "Hostenv runtime for "
                                                                        <> envInfo.userName
                                                                        <> " remains on "
                                                                        <> sourceNode
                                                                        <> " without a Unix account, but the destination records completed migration progress; resuming source clean-up"
                                                                    )
                                                                pure (ResolvedMigrationSource sourceNode)
                                                            else
                                                                pure
                                                                    ( unresolved []
                                                                        ( "Hostenv runtime for "
                                                                            <> envInfo.userName
                                                                            <> " remains on "
                                                                            <> sourceNode
                                                                            <> " but the Unix account is missing. Cannot treat the destination as new because the migration data cannot be recovered safely.\n\n"
                                                                            <> "Restore the source Unix account and runtime state, or resolve the environment manually."
                                                                        )
                                                                    )
                                            sources ->
                                                pure
                                                    ( unresolved []
                                                        ( "Hostenv runtime for "
                                                            <> envInfo.userName
                                                            <> " remains on multiple possible source nodes without a matching Unix account: "
                                                            <> T.intercalate ", " sources
                                                            <> ". Migration cannot continue until the remaining runtime state is cleaned up."
                                                        )
                                                    )
                                    Left err -> pure (unresolved (toList explicitSource) err)

                let resolvedMigrations =
                        [ (envInfo, sourceNode)
                        | (envInfo, ResolvedMigrationSource sourceNode) <- migrationResolutions
                        ]
                let unresolvedMigrations =
                        [(envInfo, sources, reason) | (envInfo, UnresolvedMigrationSource sources reason) <- migrationResolutions]
                let deferredMigrations =
                        [(envInfo, sources, reason) | (envInfo, DeferredMigrationSource sources reason) <- migrationResolutions]

                let movedSourceUsers nodeName =
                        [ userName
                        | (userName, _) <- retirementsForNode nodeName
                        , M.member userName desiredNodesByUser
                        ]

                -- A move needs both its source and destination. Use the observed
                -- retirements to find sources even when the destination was
                -- excluded before migration discovery. Completed handoffs only
                -- need marker cleanup after the source node reconciles.
                let moveDependencies = resolvedMigrations
                        ++ [(envInfo, sourceNode) | (envInfo, sources, _) <- unresolvedMigrations ++ deferredMigrations, sourceNode <- sources]
                let sourceDependencies =
                        [ (sourceNode, userName, destinationNode)
                        | sourceNode <- candidateNodes
                        , userName <- movedSourceUsers sourceNode
                        , Just destinationNode <- [M.lookup userName desiredNodesByUser]
                        ]
                let deferDependentNodes deferred = do
                        let blockedDestinations =
                                [ (envInfo, sourceNode)
                                | (envInfo, sourceNode) <- moveDependencies
                                , sourceNode `S.member` deferred
                                , envInfo.node `S.notMember` deferred
                                ]
                        let blockedSources =
                                [ (sourceNode, userName, destinationNode)
                                | (sourceNode, userName, destinationNode) <- sourceDependencies
                                , destinationNode `S.member` deferred
                                , sourceNode `S.notMember` deferred
                                ]
                        let newlyBlocked = S.fromList
                                ([envInfo.node | (envInfo, _) <- blockedDestinations] ++ [sourceNode | (sourceNode, _, _) <- blockedSources])
                        if S.null newlyBlocked
                            then pure deferred
                            else do
                                forM_ blockedDestinations $ \(envInfo, sourceNode) ->
                                    warn ("Deferring the system and application deployments on " <> envInfo.node
                                        <> " because " <> envInfo.userName <> " needs to finish its move from deferred source " <> sourceNode <> ".")
                                forM_ blockedSources $ \(sourceNode, userName, destinationNode) ->
                                    warn ("Deferring the system and application deployments on " <> sourceNode
                                        <> " to keep " <> userName <> " in place while its destination " <> destinationNode <> " is deferred.")
                                deferDependentNodes (deferred `S.union` newlyBlocked)
                forM_ deferredMigrations $ \(envInfo, _, reason) ->
                    warn ("Deferring the system and application deployments on " <> envInfo.node <> ". " <> reason)
                let deferredDestinations = S.fromList [envInfo.node | (envInfo, _, _) <- deferredMigrations]
                deferredNodes <- deferDependentNodes (initiallyDeferredNodes `S.union` deferredDestinations)
                let canDeploy nodeName = nodeName `S.notMember` deferredNodes
                let targetNodes = filter canDeploy candidateNodes
                let envInfosFiltered = filter (canDeploy . (.node)) candidateEnvironments
                let migrations = filter (canDeploy . (.node) . fst) resolvedMigrations
                let completedMigrationHandoffs =
                        filter (\(sourceNode, envInfo) -> canDeploy sourceNode && canDeploy envInfo.node) observedCompletedHandoffs

                forM_ unresolvedMigrations $ \(envInfo, sources, reason) ->
                    when (not (null sources) && not (canDeploy envInfo.node)) $
                        warn ("Deferred move for " <> envInfo.userName <> ". " <> reason)
                let migrationFatalErrors =
                        [ err
                        | (envInfo, _, err) <- unresolvedMigrations
                        , canDeploy envInfo.node
                        ]
                unless (null migrationFatalErrors) $ do
                    forM_ migrationFatalErrors (warn . sentenceCase)
                    stop Activation "Check the deployment details before retrying."

                -- Also cover a source found from the application's UID if a
                -- standalone deployment directory lacks its reservation.
                when scoped $ forM_ migrations $ \(env, source) ->
                    either throwE pure (D.checkDepartures selectedNodes desiredNodesByUser [] [(env.userName,source)])

                let remoteBuildMap = planNodeRemoteBuild plan
                let usesRemoteBuild nodeName = forceRemoteBuild || nodeUsesRemoteBuild remoteBuildMap nodeName
                let requiresLocalPush nodeName = not (usesRemoteBuild nodeName)
                let nodesRequiringLocalPush = filter requiresLocalPush targetNodes
                let trustedPublicKeys = planTrustedPublicKeys plan
                let localPushSet = S.fromList nodesRequiringLocalPush

                signingKeyInfo <-
                    if null nodesRequiringLocalPush
                        then pure Nothing
                        else do
                            keyInfo <- planning Activation $ ensureSigningKeyInfo output hostenvHostname mSigningKeyPath
                            when keyInfo.wasGenerated $ do
                                printProviderLine output ("Generated signing key at " <> keyInfo.secretKeyPath)
                                printProviderLine output ("Wrote corresponding public key to " <> keyInfo.publicKeyPath)
                            pure (Just keyInfo)

                flakeKeyStatus <- attempt Activation $ forM signingKeyInfo (detectFlakeKeyStatus . (.publicKey))

                forM_ signingKeyInfo $ \keyInfo -> do
                    let keyStatus = fromMaybe (FlakeKeyUnknown "signing key flake status unavailable") flakeKeyStatus
                    when (null trustedPublicKeys) $ do
                        warn "Cannot deploy: provider.nixSigning.trustedPublicKeys is empty in generated/plan.json"
                        printProviderLines output (localTrustSetupLines keyStatus keyInfo.publicKey)
                        stop Activation "Check the deployment details before retrying."
                    when (keyInfo.publicKey `notElem` trustedPublicKeys) $ do
                        warn "Cannot deploy: the local signing key is not listed in provider.nixSigning.trustedPublicKeys"
                        warn ("Signing key public value: " <> keyInfo.publicKey)
                        printProviderLines output (localTrustSetupLines keyStatus keyInfo.publicKey)
                        warn "Alternatively, pass --signing-key-file with a key already listed in trustedPublicKeys."
                        stop Activation "Check the deployment details before retrying."

                when forceRemoteBuild $
                    printProviderLine output "--remote-build is enabled; local signing trust checks are not required"
                forM_ targetNodes $ \nodeName ->
                    when (not forceRemoteBuild && not (S.member nodeName localPushSet)) $
                        printProviderLine output ("Node " <> nodeName <> " builds remotely; skipping the local signing trust check")

                preflightFailures <- fmap catMaybes $
                    forM targetNodes $ \nodeName -> do
                        let requiresTrustedKey = S.member nodeName localPushSet
                        attempt Activation $ runNodeDeployPreflight
                            resolveNodeConnection
                            deployUser
                            nodeName
                            requiresTrustedKey
                            ((.publicKey) <$> signingKeyInfo)

                when (not (null preflightFailures)) $ do
                    forM_ preflightFailures $ \failure -> do
                        warn ("Preflight check failed on node " <> failure.failureNode <> ": " <> failure.failureReason)
                        let remediationLines =
                                if failure.failureReason == Preflight.signingKeyNotTrustedReason
                                    then case (signingKeyInfo, flakeKeyStatus) of
                                        (Just keyInfo, Just keyStatus) -> remoteNodeTrustLines keyStatus keyInfo.publicKey
                                        (Just keyInfo, Nothing) -> remoteNodeTrustLines (FlakeKeyUnknown "signing key flake status unavailable") keyInfo.publicKey
                                        _ -> failure.failureRemediation
                                    else failure.failureRemediation
                        warn ("To fix " <> failure.failureNode <> ":")
                        printRemediationBlock output remediationLines
                    warn "Deployment stopped because one or more preflight checks failed"
                    stop Activation "Check the deployment details before retrying."

                -- A failed inspection must stop the retry before any user
                -- services are stopped, including on a departing provider.
                let remote node = mkSshTarget deployUser (resolveNodeConnection node)
                    inspect node = resumeVerification deployment (remote node) node
                matching <- filterM (\node -> inspect node "system") targetNodes
                afterLocal <- lift (gets (isJust . (.prior.sinceLocalDeployment)))
                -- A system profile can point to a configuration that never
                -- became active. Check the booted system before reusing it.
                resumableSystems <- if not afterLocal then pure [] else
                    filterM (\node -> do
                        -- The guarded deploy-rs profile wraps this closure.
                        expected <- T.strip <$> planning Activation (ProjectUpdates.nix "."
                            ["eval","--raw","--no-update-lock-file","--no-write-lock-file",
                             T.unpack (systemToplevelAt deployment.reference node) <> ".outPath"])
                        (code,_,_) <- attempt Activation $ runRemoteOutput (remote node)
                            ["sudo","-n","sh","-c","test /run/current-system -ef \"$1\"",
                             "hostenv-check-running-system",expected]
                        pure (code == ExitSuccess && null (retirementsForNode node))) matching
                forM_ targetNodes $ \node ->
                    forM_ (retirementsForNode node) $ \(user, _) ->
                        void (installedProfile (remote node) (Target node user))
                resumableProfiles <- S.fromList <$> filterM (uncurry inspect)
                    [(envInfo.node, envInfo.userName) | envInfo <- envInfosFiltered]

                let skippedEnvInfos =
                        filter (\envInfo -> envInfo.userName `elem` skipHits) envInfosFiltered
                planning Migration $ forM_ skippedEnvInfos $
                    clearRestorePlan output deployUser resolveNodeConnection

                deployDnsCache <- attempt Activation $ Dns.newLookupCache
                preflightDnsObservation <- attempt Activation $ Dns.newObservationCache
                dnsStateRows <-
                    forM envInfosFiltered $ \envInfo -> do
                        let items = environmentDnsItems hostenvHostname envs envInfo
                        let managedItems = filter (isHostenvManagedDnsItem hostenvHostname) items
                        -- Preflight is informational and happens before deployment.
                        -- A failed observation is not evidence that DNS is wrong,
                        -- but it is also not "ready": carry it forward so the
                        -- reconciliation step can either repair it via Cloudflare or
                        -- return the typed lookup failure.
                        dnsChecks <- attempt Activation $ checkDnsItems deployDnsCache preflightDnsObservation managedItems
                        let mismatched =
                                [ item
                                | (item, Right False) <- dnsChecks
                                ]
                        let lookupFailures =
                                [ (item, dnsFailure)
                                | (item, Left dnsFailure) <- dnsChecks
                                ]
                        let pendingHosts =
                                [ item.diDiscoveryHost | item <- mismatched ]
                                    <> [ item.diDiscoveryHost | (item, _) <- lookupFailures ]
                        unless (null pendingHosts) $
                            printProviderLine output
                                ( "DNS for "
                                    <> envInfo.userName
                                    <> " will be checked after deployment: "
                                    <> T.intercalate ", " pendingHosts
                                )
                        pure (envInfo.userName, items)
                let dnsItemsByUser = M.fromList dnsStateRows
                -- Keep all virtual hosts for certificate handling, but reconcile
                -- only hostnames under the provider's Hostenv DNS namespace.
                let managedDnsItemsByUser = M.map (filter (isHostenvManagedDnsItem hostenvHostname)) dnsItemsByUser

                migrationHandoffStates <-
                    forM migrations $ \migration@(envInfo, prevNode) -> do
                        completedHandoff <- readHandoffForDeployment envInfo
                        alreadyQuiesced <-
                            case completedHandoff of
                                Nothing -> pure False
                                Just handoff
                                    | MigrationHandoff.handoffSourceNode handoff /= prevNode ->
                                        stop Migration ("The migration record for " <> envInfo.userName <> " on " <> envInfo.node
                                            <> " names " <> MigrationHandoff.handoffSourceNode handoff <> " as its source. Check both copies before moving it from " <> prevNode <> ".")
                                    | (M.lookup envInfo.node observedNodeUsers >>= M.lookup envInfo.userName) /= Just envInfo.uid ->
                                        stop Migration ("Check the destination account and UID for " <> envInfo.userName <> " on " <> envInfo.node
                                            <> " before using its migration record.")
                                    | otherwise -> do
                                        let sourceAccountPresent =
                                                (M.lookup prevNode observedNodeUsers >>= M.lookup envInfo.userName)
                                                    == Just envInfo.uid
                                        if not sourceAccountPresent
                                            then do
                                                printProviderLine output
                                                    ( "Migration recovery for "
                                                        <> envInfo.userName
                                                        <> " from "
                                                        <> prevNode
                                                        <> " has no remaining Unix account; resuming source clean-up without another backup"
                                                    )
                                                pure True
                                            else do
                                                sourceQuiesced <-
                                                    planning Migration $ UserLifecycle.managedUserIsQuiescedOnNode
                                                        userLifecycleOps
                                                        envInfo.userName
                                                        envInfo.uid
                                                        prevNode
                                                if sourceQuiesced
                                                    then do
                                                        planning Migration $ when (MigrationHandoff.handoffPhase handoff == MigrationHandoff.HandoffAccepted) $
                                                            UserLifecycle.writeMigrationHandoffQuiesced
                                                                userLifecycleOps
                                                                envInfo.userName
                                                                envInfo.uid
                                                                envInfo.node
                                                                prevNode
                                                        printProviderLine output
                                                            ( "Migration recovery for "
                                                                <> envInfo.userName
                                                                <> " from "
                                                                <> prevNode
                                                                <> " already has stopped source services; resuming without another backup"
                                                            )
                                                        pure True
                                                    else do
                                                        when (MigrationHandoff.handoffPhase handoff == MigrationHandoff.HandoffQuiesced) $ do
                                                            warn
                                                                ( "Warning: migration recovery state says the source is stopped for "
                                                                    <> envInfo.userName
                                                                    <> " from "
                                                                    <> prevNode
                                                                    <> ", but the source is running; taking a new migration backup"
                                                                )
                                                            planning Migration $ UserLifecycle.clearMigrationHandoffOnNode
                                                                userLifecycleOps
                                                                envInfo.userName
                                                                envInfo.uid
                                                                envInfo.node
                                                        pure False
                        pure (migration, alreadyQuiesced)

                let migrationsToRun =
                        [ migration
                        | (migration@(envInfo, _), alreadyQuiesced) <- migrationHandoffStates
                        , not alreadyQuiesced
                        , not (null envInfo.migrateBackups)
                        ]

                let runMigration (envInfo, prevNode) = do
                        snapshots <- forM envInfo.migrateBackups $ \backupName -> do
                            snap <- runMigrationBackup output deployUser resolveNodeConnection envInfo prevNode backupName
                            pure (backupName, snap)
                        writeRestorePlan deployUser resolveNodeConnection envInfo prevNode snapshots
                        let snapshotPairs = map (\(name, sid) -> name <> "=" <> sid) snapshots
                        printProviderLine output ("Prepared restore data for " <> envInfo.userName <> " (snapshots: " <> T.intercalate ", " snapshotPairs <> ")")
                        pure snapshots

                when (null migrationsToRun) (printProviderLine output "No migration backups required")
                unless (null migrationsToRun) $
                    printProviderLine output ("Environments needing migration backups: " <> T.pack (show (length migrationsToRun)))
                backups <- forM migrationsToRun $ \move@(envInfo, source) -> do
                    let name = envInfo.userName
                    printProviderLine output ("Migration backup for " <> name <> " from " <> source <> " -> " <>
                        envInfo.node <> " (" <> T.intercalate ", " envInfo.migrateBackups <> ")")
                    result <- attempt Migration (runExceptT (runMigration move))
                    case result of
                        Right snapshots -> do
                            emit (RestorePrepared (environmentTarget envInfo) source snapshots)
                            pure (name, Just snapshots)
                        Left err -> do
                            emit (TargetFailed (environmentTarget envInfo) (Failure Migration err))
                            unless ignoreMigrationErrors (stop Migration err)
                            warn ("Warning: migration failed for " <> name <> ": " <> err)
                            pure (name, Nothing)
                let ignoredMigrationFailures = [name | (name,Nothing) <- backups]
                    preparedRestores = M.fromList [(name,snapshots) | (name,Just snapshots) <- backups]
                unless (null ignoredMigrationFailures) $ warn
                    ("Warning: keeping migration source nodes after ignored failures for " <> T.intercalate ", " ignoredMigrationFailures)
                let acceptedMigrationSources =
                        M.fromList
                            [ (envInfo.userName, prevNode)
                            | (envInfo, prevNode) <- migrations
                            , envInfo.userName `notElem` ignoredMigrationFailures
                            ]

                let protectedSourceUsers =
                        S.fromList (skipHits ++ ignoredMigrationFailures)

                let protectedOn node user = abandoned user node || user `S.member` protectedSourceUsers
                let envsForNode nodeName =
                        filter (\envInfo -> envInfo.node == nodeName) envInfosFiltered
                let envInfoByUser =
                        M.fromList [(envInfo.userName, envInfo) | envInfo <- envInfosFiltered]

                let rollbackRetiredCleanedUsers nodeName cleanedUsers = do
                        let rollbackUsers =
                                filter
                                    (\(userName, _) -> M.notMember userName desiredNodesByUser)
                                    cleanedUsers
                        attempt Activation $ UserLifecycle.rollbackManagedUserCleanupOnNode
                            userLifecycleOps
                            nodeName
                            rollbackUsers

                let deploySystemNode nodeName = do
                        let target = Target nodeName "system"
                        code <- if nodeName `elem` resumableSystems
                            then printProviderLine output ("Verified the running system on " <> nodeName <> ".") >> pure ExitSuccess
                            else activateSystem nodeName
                        activationResult target code
                        when (code == ExitSuccess) $ do
                            emit (VerificationFinished target NoChecksRequired)
                            emit (TargetConfirmed target)
                        pure code

                    activateSystem nodeName = do
                        let target = nodeName <> ".system"
                        let targetInstallable = deployProfilePathInstallableAt generatedFlake nodeName "system"
                        signRes <-
                            if S.member nodeName localPushSet
                                then case signingKeyInfo of
                                    Just keyInfo -> attempt Activation $ signInstallable output keyInfo targetInstallable target
                                    Nothing -> do
                                        warn ("Signing configuration is missing for node " <> nodeName)
                                        pure (ExitFailure 1)
                                else pure ExitSuccess
                        if signRes /= ExitSuccess
                            then do
                                warn ("Could not sign deployment target " <> target)
                                pure signRes
                            else do
                                let args = deployArgs generatedFlake True False (Just (nodeName, "system"))
                                printProviderLine output ("Running nix " <> T.unwords args)
                                res <- deployCommand args
                                when (res == ExitSuccess) $
                                    printProviderLine output ("System deployment succeeded for " <> nodeName)
                                pure res

                let deployEnvironment envInfo = do
                        -- The restore plan is written outside the Nix store. Even an
                        -- unchanged profile must activate to process a fresh snapshot.
                        let resume = (envInfo.node, envInfo.userName) `S.member` resumableProfiles
                                && envInfo.userName `M.notMember` preparedRestores
                        outcome@(_, code) <- if resume then pure (envInfo.userName, ExitSuccess) else do
                            emit (ActivationStarted (environmentTarget envInfo))
                            activateEnvironment envInfo
                        activationResult (environmentTarget envInfo) code
                        when (code == ExitSuccess) $
                            forM_ (M.lookup envInfo.userName preparedRestores) $ \snapshots -> do
                                let remote = mkSshTarget deployUser (resolveNodeConnection envInfo.node)
                                checked <- attempt Migration (runExceptT (checkRestore remote envInfo snapshots))
                                case checked of
                                    Left reason -> do
                                        emit (TargetFailed (environmentTarget envInfo) (Failure Migration reason))
                                        stop Migration reason
                                    Right () -> emit (RestoreConfirmed (environmentTarget envInfo) snapshots)
                        pure outcome
                    activateEnvironment envInfo = do
                        let envName = envInfo.userName
                        let target = envInfo.node <> "." <> envInfo.userName
                        let targetInstallable = deployProfilePathInstallableAt generatedFlake envInfo.node envInfo.userName
                        let args = deployArgs generatedFlake True False (Just (envInfo.node, envInfo.userName))
                        signRes <-
                            if S.member envInfo.node localPushSet
                                then case signingKeyInfo of
                                    Just keyInfo -> attempt Activation $ signInstallable output keyInfo targetInstallable target
                                    Nothing -> do
                                        warn ("Signing configuration is missing for node " <> envInfo.node)
                                        pure (ExitFailure 1)
                                else pure ExitSuccess
                        if signRes /= ExitSuccess
                            then do
                                warn ("Could not sign deployment target " <> target)
                                pure (envName, signRes)
                            else do
                                res <- runEnvironmentDeploy envInfo args
                                when (res == ExitSuccess) $
                                    printProviderLine output ("Environment activation succeeded for " <> envName <> " on " <> envInfo.node)
                                pure (envName, res)

                let retryCertificateOrders envInfo = do
                        let hosts =
                                S.toList . S.fromList $
                                    [ item.diDiscoveryHost
                                    | item <- M.findWithDefault [] envInfo.userName dnsItemsByUser
                                    , item.diTlsEnabled
                                    ]
                        retryCertificates (mkSshTarget deployUser (resolveNodeConnection envInfo.node)) envInfo.node hosts

                let reconcileDnsAfterDeployment envInfo = do
                        dnsResult <-
                            ensureEnvironmentDns output
                                deployDnsCache
                                mCfTokenOverride
                                mCfZoneOverride
                                plan
                                envInfo
                                (M.findWithDefault [] envInfo.userName managedDnsItemsByUser)
                        case dnsResult of
                            Left err -> pure (Left err)
                            Right () -> retryCertificateOrders envInfo

                let waitForTrustedHttps envInfo = do
                        let tlsTargets =
                                S.toList . S.fromList $
                                    [ (item.diDiscoveryHost, item.diExpectedHost)
                                    | item <- M.findWithDefault [] envInfo.userName dnsItemsByUser
                                    , item.diTlsEnabled
                                    ]
                        if null tlsTargets
                            then pure (Right ())
                            else do
                                printProviderLine output
                                    ( "Waiting for trusted HTTPS for "
                                        <> envInfo.userName
                                        <> " on the destination after the DNS change"
                                    )
                                unresolved <-
                                    TlsReadiness.waitForTrustedHttpsWith
                                        (\delaySeconds -> do
                                            printProviderLine output
                                                ( "Waiting "
                                                    <> T.pack (show delaySeconds)
                                                    <> "s before rechecking trusted HTTPS for "
                                                    <> envInfo.userName
                                                )
                                            threadDelay (delaySeconds * 1000000)
                                        )
                                        (backoffDelays 1 30 1200)
                                        TlsReadiness.trustedHttpsReady
                                        tlsTargets
                                pure $
                                    if null unresolved
                                        then Right ()
                                        else
                                            Left
                                                ( "trusted HTTPS did not become available on the destination for "
                                                    <> T.intercalate
                                                        ", "
                                                        [ publicHost <> " -> " <> destinationHost
                                                        | (publicHost, destinationHost) <- unresolved
                                                        ]
                                                    <> " within 20 minutes"
                                                )

                when skipVerification $
                    printProviderLine output "--skip-verification is enabled; skipping post-deployment verification checks"

                let confirmEnvironment env = do
                        emit (DnsCompleted (environmentTarget env))
                        emit (TargetConfirmed (environmentTarget env))
                    verifyDeployedEnvironment envInfo = do
                        let envName = envInfo.userName
                        verification <- if skipVerification then pure (Right ())
                            else attempt Verification $ verifyEnvironmentHealth output hostenvHostname envInfo (verificationSpecFor envName)
                        checkResult (environmentTarget envInfo) skipVerification (verificationSpecFor envName) verification
                        outcome <- liftIO (enforceVerification output (verificationSpecFor envName) verification)
                        accepted <- either (\reason -> emit (TargetFailed (environmentTarget envInfo) (Failure Verification reason)) >> warn reason >> pure False) (const (pure True)) outcome
                        pure (accepted, if accepted then Nothing else Just envName)

                let deployEnvironmentAndVerify envInfo = do
                        envResult@(envName, deployCode) <- deployEnvironment envInfo
                        case deployCode of
                            ExitFailure _ -> pure (envResult, False, Nothing)
                            ExitSuccess -> do
                                (accepted, verificationFailure) <- verifyDeployedEnvironment envInfo
                                if not accepted
                                    then pure (envResult, False, verificationFailure)
                                    else
                                        case M.lookup envName acceptedMigrationSources of
                                            Just sourceNode -> do
                                                handoffResult <-
                                                    attempt Migration $ UserLifecycle.writeMigrationHandoffAccepted
                                                        userLifecycleOps
                                                        envInfo.userName
                                                        envInfo.uid
                                                        envInfo.node
                                                        sourceNode
                                                case handoffResult of
                                                    Right () -> do
                                                        emit (MigrationAccepted (environmentTarget envInfo) sourceNode)
                                                        pure (envResult, True, verificationFailure)
                                                    Left reason -> do
                                                        emit (TargetFailed (environmentTarget envInfo) (Failure Migration reason))
                                                        warn ("Environment " <> envName <> " was activated on " <> envInfo.node
                                                            <> ", but its migration could not continue. " <> reason)
                                                        pure ((envName, ExitFailure 1), False, verificationFailure)
                                            Nothing ->
                                                if envName `S.member` protectedSourceUsers
                                                    then pure (envResult, True, verificationFailure)
                                                    else do
                                                        dnsResult <- attempt Dns $ reconcileDnsAfterDeployment envInfo
                                                        case dnsResult of
                                                            Right () -> do
                                                                confirmEnvironment envInfo
                                                                printProviderLine output ("Environment deployment succeeded for " <> envName <> " on " <> envInfo.node)
                                                                pure (envResult, True, verificationFailure)
                                                            Left err -> do
                                                                emit (TargetFailed (environmentTarget envInfo) (Failure Dns err))
                                                                warn
                                                                    ( "Environment "
                                                                        <> envName
                                                                        <> " was activated on "
                                                                        <> envInfo.node
                                                                        <> ", but domain setup could not finish: "
                                                                        <> err
                                                                    )
                                                                pure ((envName, ExitFailure 1), False, verificationFailure)

                case (preparedHandoff, mRetirement) of
                  (Just (handoff, files), _) -> case (targetNodes, envInfosFiltered) of
                    ([nodeName], [envInfo])
                        | nodeName == handoff.destination && null (retirementsForNode nodeName) -> do
                            emit (ActivationStarted (Target nodeName "system"))
                            systemCode <- deploySystemNode nodeName
                            unless (systemCode == ExitSuccess) (failedCommand systemCode)
                            staged <- attempt Activation $ installProviderHandoff (mkSshTarget deployUser (resolveNodeConnection nodeName)) envInfo files handoff
                            case staged of
                                Left err -> warn err >> stop Activation "Check the deployment details before retrying."
                                Right () -> do
                                    (_, code) <- deployEnvironment envInfo
                                    failedCommand code
                    _ -> do
                        warn ("Hostenv cannot prepare " <> handoff.profile <> " on " <> handoff.destination <>
                            " while that server has a deployment on hold or accounts to remove. Check the deployment output for the cause before trying the move again.")
                        stop Activation "Check the deployment details before retrying."

                  (_, Just (ProviderSourceRetirement _ profile source destination hosts)) -> do
                    environment <- maybe (stop Activation "Restore the provider service environment in generated/plan.json before removing the old account.") pure $
                        listToMaybe [entry | (entry, _) <- envRows, entry.userName == profile]
                    let sourceUsers = M.findWithDefault M.empty source observedNodeUsers
                        sourceRuntime = M.findWithDefault S.empty source observedNodeRuntimeUsers
                        expectedUid = environment.uid
                    unless (lookup profile (EnvironmentState.managedIdentities accountState) == Just expectedUid &&
                        maybe True (== expectedUid) (M.lookup profile sourceUsers)) $
                        stop Activation ("The service account or its numeric user ID on " <> source <> " differs from the one saved in the provider repository. Compare the account with generated/plan.json and state.json before removing it.")
                    unless (targetNodes == [source] && all ((== profile) . fst) (retirementsForNode source)) $
                        stop Activation ("Hostenv cannot remove the service account on " <> source <> " while that server has a deployment on hold or another account to remove. Check the deployment output and the plan before retrying.")
                    (verified, _) <- verifyDeployedEnvironment environment
                    unless verified $
                        stop Activation ("The health checks for " <> profile <> " on " <> destination <>
                            " failed. Correct the failures reported above before Hostenv removes the old account.")
                    attempt Verification (runExceptT (webhookDnsItems hostenvHostname envs environment hosts >>= verifyWebhookDns))
                        >>= either (stop Activation) pure
                    emit (ActivationStarted (Target source "system"))
                    cleaned <- attempt Activation $ UserLifecycle.prepareManagedUserCleanupOnNode
                        userLifecycleOps
                        desiredNodesByUser
                        sourceUsers
                        sourceRuntime
                        state
                        source
                        (\_ _ -> pure ())
                    (cleanedUsers, cleanupFailures) <- either (stop Activation) pure cleaned
                    unless (null cleanupFailures) $
                        stop Activation ("Could not stop the provider service on " <> source <> ". Check the service log on that server before trying to remove the account again.")
                    systemCode <- deploySystemNode source
                    when (systemCode /= ExitSuccess) $ do
                        attempt Activation $ UserLifecycle.rollbackManagedUserCleanupOnNode userLifecycleOps source cleanedUsers
                        failedCommand systemCode
                    observation <- attempt Activation $ UserLifecycle.readNodeUsers userLifecycleOps source
                    (_, users) <- either (stop Activation . (.observationReason)) pure observation
                    when (M.member profile users) $
                        stop Activation ("The provider service account still exists on " <> source <> ". Check the system deployment on that server before trying to remove the account again.")
                    confirmEnvironment environment
                    printProviderLine output ("Removed the provider service account " <> profile <> " on " <> source <> ".")


                  _ -> do
                    let deployReadyNodes pendingNodes systemResults envResults successfulEnvironments verificationFailures =
                            let ready nodeName =
                                    let movedUsers = movedSourceUsers nodeName
                                        hasProtectedSource = any (protectedOn nodeName) movedUsers
                                        destinationsSucceeded =
                                            all (`S.member` successfulEnvironments) movedUsers
                                     in not hasProtectedSource && destinationsSucceeded
                                readyNodes = filter ready pendingNodes
                             in if null readyNodes
                                    then pure (pendingNodes, systemResults, envResults, successfulEnvironments, verificationFailures)
                                    else do
                                        roundResults <-
                                            forM readyNodes $ \nodeName -> do
                                                let onCleaned userName uid =
                                                        case M.lookup userName desiredNodesByUser of
                                                            Nothing ->
                                                                UserLifecycle.clearMigrationHandoffOnNode
                                                                    userLifecycleOps
                                                                    userName
                                                                    uid
                                                                    nodeName
                                                            Just _ ->
                                                                forM_ (M.lookup userName envInfoByUser) $ \envInfo -> do
                                                                    UserLifecycle.clearMigrationHandoffOnNode
                                                                        userLifecycleOps
                                                                        envInfo.userName
                                                                        envInfo.uid
                                                                        nodeName
                                                                    case M.lookup userName acceptedMigrationSources of
                                                                        Just sourceNode
                                                                            | sourceNode == nodeName ->
                                                                                UserLifecycle.writeMigrationHandoffQuiesced
                                                                                    userLifecycleOps
                                                                                    envInfo.userName
                                                                                    envInfo.uid
                                                                                    envInfo.node
                                                                                    sourceNode
                                                                        Just sourceNode ->
                                                                            throwE . T.pack $
                                                                                ( "Migration source mismatch for "
                                                                                    <> T.unpack userName
                                                                                    <> ": Hostenv is cleaning "
                                                                                    <> T.unpack nodeName
                                                                                    <> ", but the recorded source is "
                                                                                    <> T.unpack sourceNode
                                                                                    <> ".\n\nKeep both nodes in provider.nodeSystems and rerun an unfiltered deploy."
                                                                                )
                                                                        Nothing ->
                                                                            throwE . T.pack $
                                                                                ( "Missing migration source for "
                                                                                    <> T.unpack userName
                                                                                    <> " while cleaning "
                                                                                    <> T.unpack nodeName
                                                                                    <> ".\n\nKeep both nodes in provider.nodeSystems and rerun an unfiltered deploy."
                                                                                )
                                                emit (ActivationStarted (Target nodeName "system"))
                                                prepared <-
                                                    attempt Activation $ UserLifecycle.prepareManagedUserCleanupOnNode
                                                        userLifecycleOps
                                                        desiredNodesByUser
                                                        (M.findWithDefault M.empty nodeName observedNodeUsers)
                                                        (M.findWithDefault S.empty nodeName observedNodeRuntimeUsers)
                                                        state
                                                        nodeName
                                                        onCleaned
                                                case prepared of
                                                    Left err -> do
                                                        warn (sentenceCase err)
                                                        let failedEnvs =
                                                                [ ((envInfo.userName, ExitFailure 1), False, Nothing)
                                                                | envInfo <- envsForNode nodeName
                                                                ]
                                                        pure (nodeName, ExitFailure 1, failedEnvs)
                                                    Right (cleanedUsers, cleanupFailures) -> do
                                                        if null cleanupFailures
                                                            then do
                                                                let movedCleanedUsers =
                                                                        [ userName
                                                                        | (userName, _) <- cleanedUsers
                                                                        , M.member userName desiredNodesByUser
                                                                        ]
                                                                dnsFailures <-
                                                                    fmap catMaybes $
                                                                        forM movedCleanedUsers $ \userName ->
                                                                            case M.lookup userName envInfoByUser of
                                                                                Nothing ->
                                                                                    pure
                                                                                        ( Just
                                                                                            ( userName
                                                                                                <> ": destination environment metadata is missing"
                                                                                            )
                                                                                        )
                                                                                Just envInfo -> do
                                                                                    let managedItems = M.findWithDefault [] userName managedDnsItemsByUser
                                                                                    result <-
                                                                                        attempt Activation $ ensureEnvironmentDns output
                                                                                            deployDnsCache
                                                                                            mCfTokenOverride
                                                                                            mCfZoneOverride
                                                                                            plan
                                                                                            envInfo
                                                                                            managedItems
                                                                                    case result of
                                                                                        Left err -> pure (Just (userName <> ": " <> err))
                                                                                        Right () -> do
                                                                                            attempt Activation (waitForAuthoritativeDnsPropagation output deployDnsCache managedItems) >>= \case
                                                                                                Left dnsFailure ->
                                                                                                    pure
                                                                                                        ( Just
                                                                                                            ( userName
                                                                                                                <> ": authoritative DNS propagation could not be verified: "
                                                                                                                <> Dns.renderLookupFailure dnsFailure
                                                                                                            )
                                                                                                        )
                                                                                                Right (_, pendingDns) ->
                                                                                                    if not (null pendingDns)
                                                                                                        then
                                                                                                            pure
                                                                                                                ( Just
                                                                                                                    ( userName
                                                                                                                        <> ": DNS has not converged on every authoritative nameserver for "
                                                                                                                        <> T.intercalate ", " (map (.diDiscoveryHost) pendingDns)
                                                                                                                    )
                                                                                                                )
                                                                                                        else do
                                                                                                            httpsResult <- attempt Activation (retryCertificateOrders envInfo) >>= \case
                                                                                                                Left err -> pure (Left err)
                                                                                                                Right () -> attempt Activation $ waitForTrustedHttps envInfo
                                                                                                            pure $
                                                                                                                case httpsResult of
                                                                                                                    Right () -> Nothing
                                                                                                                    Left err -> Just (userName <> ": " <> err)
                                                                if not (null dnsFailures)
                                                                    then do
                                                                        forM_ dnsFailures $ \err ->
                                                                            warn
                                                                                ( "Migration cannot finish after the source was stopped: "
                                                                                    <> err
                                                                                    <> ". The source remains stopped.\n\nFix DNS or HTTPS, then run deploy again."
                                                                                )
                                                                        rollbackRetiredCleanedUsers nodeName cleanedUsers
                                                                        let failedEnvs =
                                                                                [ ((envInfo.userName, ExitFailure 1), False, Nothing)
                                                                                | envInfo <- envsForNode nodeName
                                                                                ]
                                                                        pure (nodeName, ExitFailure 1, failedEnvs)
                                                                    else do
                                                                        systemCode <- deploySystemNode nodeName
                                                                        when (systemCode /= ExitSuccess && not (null cleanedUsers)) $
                                                                            rollbackRetiredCleanedUsers nodeName cleanedUsers
                                                                        when (systemCode == ExitSuccess) $ do
                                                                            let finishEnvironmentMove envInfo = do
                                                                                    UserLifecycle.clearMigrationHandoffOnNode
                                                                                        userLifecycleOps
                                                                                        envInfo.userName
                                                                                        envInfo.uid
                                                                                        envInfo.node
                                                                                    printProviderLine output
                                                                                        ( "Environment "
                                                                                            <> envInfo.userName
                                                                                            <> " moved from "
                                                                                            <> nodeName
                                                                                            <> " to "
                                                                                            <> envInfo.node
                                                                                        )
                                                                            forM_ movedCleanedUsers $ \userName ->
                                                                                forM_ (M.lookup userName envInfoByUser) $ \envInfo -> do
                                                                                    planning Migration (finishEnvironmentMove envInfo)
                                                                                    emit (MigrationCompleted (environmentTarget envInfo) nodeName)
                                                                                    confirmEnvironment envInfo
                                                                            forM_
                                                                                [ envInfo
                                                                                | (sourceNode, envInfo) <- completedMigrationHandoffs
                                                                                , sourceNode == nodeName
                                                                                ]
                                                                                $ \envInfo -> do
                                                                                    printProviderLine output
                                                                                        ( "Clearing completed migration recovery state for "
                                                                                            <> envInfo.userName
                                                                                            <> " after reconciling source node "
                                                                                            <> nodeName
                                                                                        )
                                                                                    planning Migration $ finishEnvironmentMove envInfo
                                                                                    emit (MigrationCompleted (environmentTarget envInfo) nodeName)
                                                                        nodeEnvResults <-
                                                                            if systemCode == ExitSuccess
                                                                                then forM (envsForNode nodeName) deployEnvironmentAndVerify
                                                                                else do
                                                                                    forM_ (envsForNode nodeName) $ \envInfo ->
                                                                                        warn
                                                                                            ( "System deployment failed for node "
                                                                                                <> nodeName
                                                                                                <> "; skipping environment "
                                                                                                <> envInfo.userName
                                                                                            )
                                                                                    pure
                                                                                        [ ((envInfo.userName, ExitFailure 1), False, Nothing)
                                                                                        | envInfo <- envsForNode nodeName
                                                                                        ]
                                                                        pure (nodeName, systemCode, nodeEnvResults)
                                                            else do
                                                                warn
                                                                    ( "Could not prepare Hostenv account retirement on "
                                                                        <> nodeName
                                                                        <> ": "
                                                                        <> T.intercalate ", " cleanupFailures
                                                                    )
                                                                let failedEnvs =
                                                                        [ ((envInfo.userName, ExitFailure 1), False, Nothing)
                                                                        | envInfo <- envsForNode nodeName
                                                                        ]
                                                                pure (nodeName, ExitFailure 1, failedEnvs)
                                        let roundSystemResults =
                                                [(nodeName, code) | (nodeName, code, _) <- roundResults]
                                        let roundEnvOutcomes = concat [results | (_, _, results) <- roundResults]
                                        let roundEnvResults = [envResult | (envResult, _, _) <- roundEnvOutcomes]
                                        let roundSuccessful =
                                                S.fromList
                                                    [ envName
                                                    | ((envName, ExitSuccess), True, _) <- roundEnvOutcomes
                                                    ]
                                        let roundVerificationFailures =
                                                catMaybes [failure | (_, _, failure) <- roundEnvOutcomes]
                                        deployReadyNodes
                                            (pendingNodes \\ readyNodes)
                                            (systemResults ++ roundSystemResults)
                                            (envResults ++ roundEnvResults)
                                            (successfulEnvironments `S.union` roundSuccessful)
                                            (verificationFailures ++ roundVerificationFailures)

                    (pendingNodes, systemDeployRes, envDeployRes, successfulEnvironments, verificationFatalFailures) <-
                        deployReadyNodes targetNodes [] [] S.empty [envInfo.userName | (envInfo, _, _) <- invalidChecks]

                    let pendingNodeDetails =
                            [ ( nodeName
                              , movedSourceUsers nodeName
                              , filter (protectedOn nodeName) (movedSourceUsers nodeName)
                              , filter
                                    (\userName ->
                                        not (protectedOn nodeName userName)
                                            && not (S.member userName successfulEnvironments)
                                    )
                                    (movedSourceUsers nodeName)
                              )
                            | nodeName <- pendingNodes
                            ]
                    let cancelledDestinations =
                            [ (node, user)
                            | (node, _, protected, _) <- pendingNodeDetails
                            , user <- protected
                            , abandoned user node
                            ]
                    let deferredOnly =
                            [ (nodeName, protected)
                            | (nodeName, movedUsers, protected, blocked) <- pendingNodeDetails
                            , null blocked
                            , not (any (\user -> abandoned user nodeName) protected)
                            , not (null movedUsers)
                            , not (null protected)
                            ]
                    let unsafePending =
                            [ (nodeName, blocked)
                            | (nodeName, _, _, blocked) <- pendingNodeDetails
                            , not (null blocked)
                            ]
                    forM_ deferredOnly $ \(nodeName, protected) ->
                        warn
                            ( "Warning: deferred source clean-up on "
                                <> nodeName
                                <> " to preserve migration sources: "
                                <> T.intercalate ", " protected
                            )
                    forM_ unsafePending $ \(nodeName, blocked) ->
                        warn
                            ( "Cannot safely clean up source node "
                                <> nodeName
                                <> "; destination deployment or verification failed for: "
                                <> T.intercalate ", " blocked
                            )

                    let systemDeploymentFailures = any (\(_, code) -> code /= ExitSuccess) systemDeployRes
                    let environmentDeploymentFailures = any (\(_, code) -> code /= ExitSuccess) envDeployRes
                    let finalizationFailures = not (null unsafePending)
                    let deploymentFailures =
                            systemDeploymentFailures || environmentDeploymentFailures || finalizationFailures || not (null deferredMigrations)
                    let verificationFailures = not (null verificationFatalFailures)
                    when deploymentFailures $ warn "Deployment finished with errors"
                    when verificationFailures $
                        warn ("Deployment verification failed for: " <> T.intercalate ", " verificationFatalFailures)
                    -- Keep the deployment queued until the operator clears the copy.
                    unless (null cancelledDestinations) $ do
                        forM_ cancelledDestinations $ \(node, user) ->
                            warn
                                ( "Deployment incomplete. Skipped " <> node <> " because a cancelled move left a copy of "
                                    <> user <> " there. Other servers may already have been updated. "
                                    <> "Follow docs/provider-service-reference.md#recover-a-provider-service-handoff to remove the abandoned copy, then select Retry deployment on Projects."
                                )
                        throwE (Cancelled "Remove the abandoned copy before retrying.")
                    when verificationFailures (stop Verification ("Health checks failed for " <> T.intercalate ", " verificationFatalFailures))
                    when deploymentFailures $ do
                        events <- lift (gets (.received)) >>= liftIO . readIORef
                        case [problem | TargetFailed _ problem <- events] of
                            (problem@(Failure Dns _):_) -> throwE problem
                            (problem@(Failure Migration _):_) -> throwE problem
                            _ -> stop Activation "One or more deployments failed."

-- Profile-only deployments are for existing accounts. The full deploy
-- command handles placement, system profiles and environment migrations.
deployCommand :: [Text] -> Action ExitCode
deployCommand args = do
    output <- lift (gets (.output))
    (code, out, err) <- attempt Activation (Sh.procStrictWithErr "nix" args Sh.empty)
    unless (T.null out) (printProviderLine output (T.stripEnd out))
    unless (T.null err) (printProviderErrLine output (T.stripEnd err))
    case code of
        ExitSuccess -> pure ()
        ExitFailure status -> do
            -- Keep the cause in the service report without printing the build output twice.
            recordDiagnostic (localCommandFailure "Deployment failed" ("nix" : args) code out err)
            printProviderErrLine output ("Command failed with exit status " <> T.pack (show status) <> ": nix " <> T.unwords args)
    pure code

-- Standalone deployment plans may have no fleet inventory. Resolve a
-- single profile from the same environment definitions as a managed plan.
prepareProfile :: Gen.Deployment -> Text -> Maybe Text -> Maybe Text -> Bool -> Action (D.Targets, Action ())
prepareProfile deployment name expected signingKey dryRun = do
    output <- lift (gets (.output))
    plan <- planning Validation (Gen.parse (deployment.store FP.</> Gen.plan))
    let definition = lookupObj "environments" plan >>= lookupObj (K.fromText name)
    (targets, settings) <- either (throwE . Review) pure (D.resolveProfile name expected definition)
    environment <- either (throwE . Review . invalid . T.pack) pure (parseEither parseJSON (A.Object settings))
    let activate = if dryRun
            then printProviderLine output ("Would deploy environment profile " <> name <> " on " <> environment.node <> ".")
            else do
                printProviderLine output ("Deploying environment profile " <> name <> " on " <> environment.node <> ".")
                deployExistingProfile deployment plan settings environment signingKey
    pure (targets, activate)
  where
    invalid detail = "Check the plan entry for " <> name <> " in generated/plan.json and regenerate the plan. " <> detail

resumeVerification :: Gen.Deployment -> SshTarget -> Text -> Text -> Action Bool
resumeVerification deployment remote node target = inspectProfile deployment remote node target False

installedProfile :: SshTarget -> Target -> Action Text
installedProfile remote profile@(Target node target) = do
    let inspect = T.unlines
            [ "set -eu"
            , "profiles=${NIX_STATE_DIR:-/nix/var/nix}/profiles"
            , "if [ \"$1\" = system ]; then path=$profiles/system"
            , "elif [ -d \"$profiles/per-user/$1\" ]; then path=$profiles/per-user/$1/$1"
            , "else"
            , "  account=$(getent passwd \"$1\") || { [ $? = 2 ] && { echo absent; exit 0; }; exit 1; }"
            , "  path=$(printf '%s' \"$account\" | cut -d: -f6)/.local/state/nix/profiles/$1"
            , "fi"
            , "if [ -L \"$path\" ]; then readlink -e -- \"$path\"; else echo absent; fi"
            ]
        failure reason = stop Activation ("Could not check the installed profile " <> target <> " on " <> node <>
            ". Check the last deployment and SSH access before retrying. " <> T.strip reason)
    (code, out, err) <- attempt Activation $ runRemoteOutput remote
        ["sudo","-n","sh","-c",inspect,"hostenv-check-profile",target]
    let installed = T.strip out
    unless (code == ExitSuccess && (installed == "absent" || "/nix/store/" `T.isPrefixOf` installed)) $ do
        emit (InspectionFailed profile (code == ExitFailure 255))
        failure (err <> out)
    emit (ProfileInspected profile (if installed == "absent" then Nothing else Just (T.unpack installed)))
    pure installed

inspectProfile :: Gen.Deployment -> SshTarget -> Text -> Text -> Bool -> Action Bool
inspectProfile deployment remote node target requireMatch
    | null deployment.store = pure False
    | otherwise = do
        history <- lift (gets (.prior))
        let profile = Target node target
        installed <- installedProfile remote profile
        if requireMatch || D.mayResume history profile deployment.store then do
                let installable = deployProfilePathInstallableAt deployment.reference node target
                expected <- T.strip <$> planning Activation (ProjectUpdates.nix "."
                    ["eval","--raw","--no-update-lock-file","--no-write-lock-file",T.unpack installable <> ".outPath"])
                when (requireMatch && installed /= expected) $
                    stop Validation ("The installed system configuration on " <> node <>
                        " differs from the requested generation. Deploy the server before deploying this profile.")
                pure (installed == expected)
            else pure False

deployExistingProfile :: Gen.Deployment -> A.Object -> A.Object -> EnvInfo -> Maybe Text -> Action ()
deployExistingProfile deployment plan settings environment mSigningKeyPath = do
    output <- lift (gets (.output))
    connections <- either (stop Validation) pure (Verify.readConnections "generated/plan.json" plan)
    let host = Verify.connectionDomain connections
    let nodeName = environment.node
        profile = environment.userName
        flakeRef = deployment.reference
        target = nodeName <> "." <> profile
        path = deployProfilePathInstallableAt flakeRef nodeName profile
        resolveNode = nodeConnectionFor connections
        user = Verify.connectionUser connections
        useRemote = nodeUsesRemoteBuild (planNodeRemoteBuild plan) nodeName
    -- Evaluation checks the accepted plan against its Tack pins before SSH.
    evaluated <- attempt Activation $ runNix output ["eval", "--raw", "--no-update-lock-file", "--no-write-lock-file", path <> ".drvPath"] Sh.empty
    unless (evaluated == ExitSuccess) (stop Activation ("Could not evaluate " <> target <> " in " <> flakeRef <> ". Review the Nix error above before retrying."))

    (code, out, err) <- attempt Activation $ runRemoteOutput (mkSshTarget user (resolveNode nodeName)) ["id", "-u", "--", profile]
    unless (code == ExitSuccess) $
        stop Activation ("Could not check the account for " <> profile <> " on " <> nodeName <> ". Check SSH access and whether the account exists. " <> T.strip err)
    unless (T.strip out == T.pack (show environment.uid)) $
        throwE . Review $ "The existing account UID differs from generated/plan.json. Review the placement and run a full deployment."

    key <- if useRemote then pure Nothing else Just <$> planning Activation (ensureSigningKeyInfo output host mSigningKeyPath)
    forM_ key $ \signingKey ->
        unless (signingKey.publicKey `elem` planTrustedPublicKeys plan) $
            stop Activation "The local signing key is absent from provider.nixSigning.trustedPublicKeys. Configure a trusted key before deploying."
    preflight <- attempt Activation $ runNodeDeployPreflight resolveNode user nodeName (not useRemote) ((.publicKey) <$> key)
    forM_ preflight $ \failure -> do
        warn ("Preflight check failed on " <> failure.failureNode <> ". " <> failure.failureReason)
        printRemediationBlock output failure.failureRemediation
        stop Activation "Check the deployment details before retrying."
    let remote = mkSshTarget user (resolveNode nodeName)
    void (inspectProfile deployment remote nodeName "system" True)
    resume <- resumeVerification deployment remote nodeName profile
    unless resume $ do
        forM_ key $ \signingKey -> do
            result <- attempt Activation $ signInstallable output signingKey path target
            unless (result == ExitSuccess) (failedCommand result)
        emit (ActivationStarted (Target nodeName profile))
        code <- deployCommand ["run", flakeRef <> "#deploy-rs", "--", "--checksigs", flakeRef <> "#" <> quoteDeployTarget nodeName profile]
        unless (code == ExitSuccess) $ do
            activationResult (Target nodeName profile) code
            failedCommand code
    unless (null deployment.store) $ do
        emit (Activated (Target nodeName profile))
        progress Activation
        spec <- either (stop Activation) pure (Verify.parseEnvVerificationSpec settings)
        verification <- attempt Verification $ verifyEnvironmentHealth output host environment spec
        let deployed = Target nodeName profile
        checkResult deployed False spec verification
        liftIO (enforceVerification output spec verification) >>= \case
            Left reason -> emit (TargetFailed deployed (Failure Verification reason)) >> stop Verification reason
            Right () -> do
                previous <- lift (gets (M.lookup deployed . (.prior.latest)))
                if maybe False (.awaitingCompletion) previous
                    then emit (ApplicationVerified deployed)
                    else emit (TargetConfirmed deployed)

failedCommand :: ExitCode -> Action ()
failedCommand ExitSuccess = pure ()
failedCommand (ExitFailure code) = stop Activation ("The deployment command exited with status " <> T.pack (show code) <> ".")

quoteDeployTarget :: Text -> Text -> Text
quoteDeployTarget node profile = quoteDeployToken node <> "." <> quoteDeployToken profile
  where
    quoteDeployToken token =
        "\"" <> T.replace "\"" "\\\"" token <> "\""

-- A temporary worktree supplies source files. Only the persistent checkout
-- bound to the queue supplies authority, reservations and accepted results.
data Provider = Provider
    { fetchSources :: FilePath -> ExceptT Problem IO ()
    , updateSources :: ProjectUpdates.UpdatePins
    , publisher :: FilePath
    , identity :: Text
    , running :: Maybe D.Service
    , history :: History
    , output :: Output
    }

hosted :: (Text, Text) -> Maybe D.Service -> Provider
hosted (identifier, checkout) running = Provider (const (pure ())) ProjectUpdates.localPins (T.unpack checkout) identifier running emptyHistory quiet

withSources :: (FilePath -> ExceptT Problem IO ()) -> ProjectUpdates.UpdatePins -> Provider -> Provider
withSources fetch update provider = provider{fetchSources = fetch, updateSources = update}

prepareSources :: Provider -> FilePath -> Action ()
prepareSources provider checkout =
    attempt RepositoryAccess (runExceptT (provider.fetchSources checkout)) >>= either throwE pure

observe :: History -> Output -> Provider -> Provider
observe history output provider = provider{history = history, output = output}

withOutput :: Output -> Provider -> Provider
withOutput output provider = observe provider.history output provider

hostedOperation :: Provider -> Action Outcome -> IO Report
hostedOperation provider = perform provider.output provider.history

records :: Provider -> FilePath
records provider = provider.publisher FP.</> Gen.localRoot

bindProvider :: Provider -> IO (Either Text ())
bindProvider provider = runExceptT $ do
    Gen.checkRecords provider.publisher
    let root = records provider
    Gen.register root

captureBaseline :: Provider -> IO (Either Text ())
captureBaseline provider = fmap (void . describe) $ hostedOperation provider $ locked provider.publisher $ do
    authorise provider
    planning Publication (Gen.rememberBaseline provider.output (records provider))
    pure Completed

reconcileSelection :: Provider -> IO (Either Text (Maybe ProgressEvent))
reconcileSelection provider = runExceptT $ do
    selected <- Gen.current (records provider)
    pure (selectionOutcome selected provider.history)

reopen :: FilePath -> IO (Either Text Gen.Status)
reopen = reopenWith emptyHistory

reopenWith :: History -> FilePath -> IO (Either Text Gen.Status)
reopenWith history checkout = do
    result <- ProjectUpdates.withPlanLock checkout (runExceptT (Gen.reopen history checkout))
    pure (result >>= id)

restore :: Provider -> String -> Bool -> IO Report
restore provider generation confirm = hostedOperation provider $ locked provider.publisher $ do
    let output = provider.output
    authorise provider
    ctx <- planning Authority (Gen.beginAt output provider.history provider.publisher (records provider) provider.identity True provider.running Gen.Publish)
    selected <- planning Publication (Gen.restore ctx (checkCandidate output) generation (pure confirm))
    pure (if selected then Published else Previewed)

authorise :: Provider -> Action ()
authorise provider = do
    planning Authority $ do
        Gen.checkRecords provider.publisher
        void (ProjectUpdates.run provider.publisher "git" ["rev-parse","--git-common-dir"])
    progress Authority

-- A source outside the installation may be previewed. Only a clean
-- worktree of the managed repository may supply a confirmed revision.
authoriseSource :: Provider -> FilePath -> Action ()
authoriseSource provider checkout = do
    authorise provider
    planning Authority $ do
        let common dir = ProjectUpdates.run dir "git" ["rev-parse", "--path-format=absolute", "--git-common-dir"]
        owner <- common provider.publisher
        source <- common checkout
        unless (owner == source) $
            throwE "Use the managed provider checkout or one of its worktrees to deploy this revision."
        changes <- ProjectUpdates.run checkout "git" ["status","--porcelain=v1","-uno"]
        unless (T.null changes) $
            throwE "The managed checkout has local edits. Review git status before retrying this delivery."

data Change = Registration Text Text Text Text (Maybe Text) | ProjectPush Text | Configuration deriving (Eq, Show)

-- Export is restricted to a disposable checkout. Publication comes later,
-- after the installation has confirmed the Git revision.
proposal :: Provider -> FilePath -> Change -> IO Report
proposal provider checkout change = hostedOperation provider $ locked checkout $ do
    authorise provider
    owner <- planning Authority (Gen.canonical provider.publisher)
    directory <- planning Authority (Gen.canonical checkout)
    when (directory == owner) $ stop Authority "Prepare the proposal in a separate checkout."
    managed <- liftIO $ Dir.doesDirectoryExist (directory FP.</> Gen.localRoot)
    when managed $ stop Authority "Use a disposable checkout without a provider profile for the preview."
    prepareSources provider checkout
    case change of
        Registration input host url path branch ->
            planning Planning (ensureProjectPin provider.updateSources checkout input host url path branch)
        _ -> pure ()
    ctx <- planning Planning (Gen.beginAt provider.output provider.history checkout (records provider) provider.identity True provider.running Gen.Export)
    let update = case change of
            ProjectPush input -> Just (ProjectUpdates.WebhookUpdate input)
            _ -> Nothing
    targets <- preparePlan provider.updateSources ctx update
    plan <- readPlanAt checkout
    case change of
        Registration input _ _ _ _ | KM.null (D.project input plan) ->
            stop Validation ("The proposed plan has no enabled environment for " <> input <> ". Check the project configuration.")
        _ -> pure ()
    updateProgress $ \p -> p{targets = targets}
    pure (Proposed plan)

readPlanAt :: FilePath -> Action D.Plan
readPlanAt directory = do
    bytes <- planning Validation (ProjectUpdates.readBytes (directory FP.</> Gen.plan))
    either (stop Validation) pure (D.readPlan bytes)

accepted :: Provider -> Action FilePath
accepted provider = fromMaybe provider.publisher <$> planning Validation (Gen.current (records provider))

-- A successful publication can leave earlier application updates waiting
-- for deployment. Compare each neighbour with its own last confirmation.
reassess :: Provider -> Text -> D.Targets -> D.Inputs -> D.Inputs -> IO (Either Text D.Targets)
reassess provider input targets requested current@(D.Inputs plan _) = runExceptT $ do
    ExceptT (checkAuthority provider)
    confirmed <- case targets of
        D.Servers nodes -> do
            let history = M.elems provider.history.latest
            let relevant r = r.node `elem` nodes && r.target /= "system" &&
                    KM.member (K.fromText r.target) plan.environments &&
                    not (KM.member (K.fromText r.target) (D.project input plan))
            forM [(r, path) | r <- history, relevant r, Just path <- [r.confirmed]] $ \(r, path) -> do
                previous <- ProjectUpdates.readBytes (path FP.</> Gen.plan) >>= either throwE pure . D.readPlan
                pins <- Gen.parse (path FP.</> ".tack/pins.lock.json")
                pure ((r.node, r.target), D.Inputs previous pins)
        _ -> pure []
    either throwE pure (D.retryAgainst confirmed input targets requested current)

checkMoveMigrations :: FilePath -> [(Target,Text)] -> ProjectUpdates.Planning ()
checkMoveMigrations store pending = unless (null pending) $ do
    plan <- Gen.parse (store FP.</> Gen.plan)
    connections <- either throwE pure (Verify.readConnections "generated/plan.json" plan)
    let lifecycle = mkUserLifecycleOps quiet (Verify.connectionUser connections) (nodeConnectionFor connections)
    state <- ProjectUpdates.readBytes (store FP.</> Gen.state) >>= Gen.readState
    forM_ pending $ \(Target node user,source) -> do
        let missing = throwE ("Check the migration of " <> user <> " from " <> source <> " to " <> node <>
                ". Recover the destination handoff record or complete the migration before moving the provider.")
        uid <- maybe missing pure (M.lookup user (Reservations.accounts state))
        markers <- ExceptT (UserLifecycle.readNodeMigrationHandoffs lifecycle node)
        unless (any (\(u,marker) -> u == uid && MigrationHandoff.handoffSourceNode marker == source) markers) missing

beginHosted :: Provider -> FilePath -> Gen.Mode -> Action Gen.Context
beginHosted provider checkout mode = do
    authoriseSource provider checkout
    prepareSources provider checkout
    output <- lift (gets (.output))
    planning Planning (Gen.beginAt output provider.history checkout (records provider) provider.identity True provider.running mode)

captureMove :: Provider -> FilePath -> Maybe String -> [FilePath] -> IO (Either Text Transfer.Manifest)
captureMove provider checkout saved required = do
    (result, details) <- runAction provider.output provider.history $ locked checkout $ do
        ctx <- beginHosted provider checkout Gen.Prepare
        let capture = Transfer.capture ctx required
        case saved of
            Just name -> planning Validation $ Gen.checkedPreparation ctx (checkCandidate ctx.output) name >>= \case
                Nothing -> throwE ("Restore the preparation for " <> T.pack name <> " or review a new generation.")
                Just p -> capture p.store
            Nothing -> do
                (backend, inputs) <- planOperations provider.updateSources ctx $ \(Gen.CheckedGeneration store _ _) -> capture store
                checkPlanning (ProjectUpdates.planProvider backend inputs)
    pure (either (Left . describeFailure details) Right result)

reviewPlacement :: Provider -> FilePath -> IO (Either Text D.Placement)
reviewPlacement provider checkout = runExceptT $ do
    selected <- Gen.current (records provider)
    let readAt directory = ProjectUpdates.readBytes (directory FP.</> Gen.plan) >>= either throwE pure . D.readPlan
    before <- readAt (fromMaybe provider.publisher selected)
    after <- readAt checkout
    either throwE pure (D.placement provider.running before after)

withTemp :: (FilePath -> Action a) -> Action a
withTemp action = ExceptT $ StateT $ \initial ->
    withSystemTempDirectory "hostenv-deploy" $ \temp -> runStateT (runExceptT (action temp)) initial

select :: ProjectUpdates.UpdatePins -> Gen.Context -> FilePath -> Bool -> Action Gen.Deployment
select update ctx temp reuse = do
    output <- lift (gets (.output))
    selected <- if reuse then planning Validation (Gen.acceptedRequest ctx (checkCandidate output)) else pure Nothing
    when (isNothing selected) (void (preparePlan update ctx Nothing))
    store <- planning Publication (Gen.current ctx.root) >>= maybe (stop Publication "Check the selected generation before deploying.") pure
    planning Publication (Gen.pinGeneration temp ctx store)

apply :: Provider -> FilePath -> R.Publication -> R.DeploymentAccess -> IO Report
apply provider checkout = applyFrom provider checkout Nothing

applyGeneration :: Provider -> FilePath -> R.Publication -> R.DeploymentAccess -> IO Report
applyGeneration provider = applyGenerationAt provider provider.publisher

applyGenerationAt :: Provider -> FilePath -> FilePath -> R.Publication -> R.DeploymentAccess -> IO Report
applyGenerationAt provider checkout store = applyFrom provider checkout (Just (Right store))

-- The current selection remains authoritative. Use the original path for
-- the authorised target only, after rechecking its immutable inputs.
applyTransferred :: Provider -> FilePath -> Text -> D.Inputs -> R.Publication -> R.DeploymentAccess -> IO Report
applyTransferred provider store revision original publication access =
    hostedOperation provider $ withTemp $ \temp -> locked provider.publisher $ do
        request <- case publication of
            R.PublishAndDeploy request -> pure request
            _ -> stop Validation "Check the deployment scope of the transferred generation."
        validateRequest request
        ctx <- beginHosted provider provider.publisher Gen.Publish
        selected <- planning Validation (Gen.acceptedRequest ctx (checkCandidate ctx.output)) >>=
            maybe (stop Validation "Check the selected generation and current provider revision before retrying the older request.") pure
        planning Validation $ do
            Gen.verifyGeneration store
            saved <- Gen.providerRevision (Just store)
            plan <- Gen.storedPlan store
            pins <- Gen.parse (store FP.</> ".tack/pins.lock.json")
            unless (saved == Just revision && D.Inputs plan pins == original) $
                throwE ("Check the revision, plan and pins of the requested generation " <> T.pack store <> ".")
        deployment <- planning Publication (Gen.pinGeneration temp ctx store)
        let D.Inputs plan _ = original
        targets <- either (stop Validation) pure (D.resolveScope plan.environments request.scope)
        current <- planning Validation (Gen.storedPlan selected)
        either (stop Validation) pure (D.checkPinnedScope targets plan current)
        runDeployWithInventory selected deployment access request R.Execute

applyPrepared :: Provider -> FilePath -> String -> R.Publication -> R.DeploymentAccess -> IO Report
applyPrepared provider checkout name = applyFrom provider checkout (Just (Left name))

applyFrom :: Provider -> FilePath -> Maybe (Either String FilePath) -> R.Publication -> R.DeploymentAccess -> IO Report
applyFrom provider checkout expected publication access = hostedOperation provider $ withTemp $ \temp -> locked checkout $ do
    output <- lift (gets (.output))
    scope <- case publication of
        R.PublishPlan -> pure Nothing
        R.PublishAndDeploy request -> validateRequest request >> pure (Just request.scope)
    authoriseSource provider checkout
    prepareSources provider checkout
    when (isNothing expected) (planning Publication (Gen.rememberBaseline provider.output (records provider)))
    base <- planning Planning (Gen.beginAt output provider.history checkout (records provider) provider.identity True provider.running Gen.Publish)
    forM_ (selectionOutcome base.selected provider.history) emit
    lift (modify' (\runtime -> runtime{prior = base.history}))
    let ctx = base{Gen.requested = scope}
    deployment <- case expected of
        Nothing -> select provider.updateSources ctx temp True
        Just (Left name) -> planning Publication (Gen.accept ctx (checkCandidate output) name >>= Gen.pinGeneration temp ctx)
        Just (Right store) -> do
            let held = stop Validation ("The requested generation " <> T.pack store <>
                    " is no longer selected at this provider revision. Review the selection and the saved request before retrying.")
            unless (base.selected == Just store) held
            accepted <- planning Validation (Gen.acceptedRequest ctx (checkCandidate output))
            unless (accepted == Just store) held
            -- A worker interrupted just after switching the profile may
            -- still have the preparation for the now selected generation.
            planning Publication (Gen.releasePreparation ctx.root store)
            planning Publication (Gen.pinGeneration temp ctx store)
    case publication of
        R.PublishPlan -> pure Published
        R.PublishAndDeploy request -> runDeploy deployment access request R.Execute

validateRequest :: R.DeploymentRequest -> Action ()
validateRequest request = do
    let check scope = either (stop Validation) pure (D.checkScopeNames scope)
    check request.scope
    forM_ (M.toList request.migrationChoices) $ \(name,choice) ->
        check (Gen.Profile name (case choice of
            R.FromServer node -> Just node
            R.SkipMigration -> Nothing))
    forM_ request.cancelledMoves $ \(R.CancelledMove name node) -> check (Gen.Profile name (Just node))
    case request.scope of
        Gen.Profile{} -> unless (request.buildMode == R.ConfiguredBuild && request.verification == R.RunChecks &&
                M.null request.migrationChoices && request.onMigrationFailure == R.StopOnFailure) $
            stop Validation "Use a server deployment for build, verification or migration overrides."
        _ -> pure ()

runDeploy :: Gen.Deployment -> R.DeploymentAccess -> R.DeploymentRequest -> R.Intent -> Action Outcome
runDeploy deployment = runDeployWithInventory deployment.store deployment

runDeployWithInventory :: FilePath -> Gen.Deployment -> R.DeploymentAccess -> R.DeploymentRequest -> R.Intent -> Action Outcome
runDeployWithInventory inventory deployment access request intent = do
    let deploy node = deploySystems deployment access request intent (ActivateSystems inventory node)
    (targets, activate) <- case request.scope of
        Gen.Profile name expected -> prepareProfile deployment name expected access.signingKey (intent == R.Preview)
        Gen.Fleet -> pure (D.WholeFleet, deploy Nothing)
        Gen.Nodes nodes -> pure (D.Servers nodes, deploy (Just nodes))
    updateProgress $ \p -> p{targets = targets, generation = Just deployment.store}
    when (intent == R.Execute && not (null deployment.store)) $ do
        events <- lift (gets (.received)) >>= liftIO . readIORef
        unless (any (\case DeploymentPlanned{} -> True; _ -> False) events) $ do
            planned <- planning Validation (Gen.deploymentIntent deployment.root deployment.sourceDirectory deployment.store request.scope)
            emit planned
        emit DeploymentStarted
    activate
    pure (if intent == R.Preview then Previewed else Deployed targets)

-- An older ticket has no saved generation. New moves use the same
-- immutable source for provisioning, transfer and eventual selection.
provisionGeneration :: FilePath -> FilePath -> FilePath -> ProviderHandoffPreparation -> Action Gen.Deployment -> Action Gen.Deployment
provisionGeneration temp root checkout move fallback = case move.generationPath of
    Nothing -> fallback
    Just store -> planning Validation $ do
        Gen.verifyGeneration store
        revision <- Gen.providerRevision (Just store)
        proposal <- Gen.storedPlan store
        reviewed <- Gen.storedPlan checkout
        unless (revision == Just move.revision && proposal == reviewed) $
            throwE ("Check the ticket for " <> T.pack store <> ". It must match the reviewed plan at " <> move.revision <> ".")
        deployment <- Gen.pin temp root store
        pure deployment{Gen.sourceDirectory = checkout}

provision :: Gen.Deployment -> R.DeploymentAccess -> R.BuildMode -> R.Intent -> ProviderHandoffPreparation -> Action ()
provision deployment access build intent move =
    deploySystems deployment access (R.serverDeployment move.destination)
        { R.buildMode = build, R.migrationChoices = M.singleton move.profile R.SkipMigration }
        intent (ProvisionDestination move)

retire :: Gen.Deployment -> R.BuildMode -> ProviderSourceRetirement -> Action ()
retire deployment build retirement@(ProviderSourceRetirement _ _ source _ _) =
    deploySystems deployment R.defaultAccess (R.serverDeployment source){R.buildMode = build}
        R.Execute (RetireSource retirement)

data Handoff = Prepare Text (Maybe Text) | Cutover Text Bool | Retire Text Text Text Text [Text]

handoff :: Provider -> FilePath -> Handoff -> IO Report
handoff provider checkout request = hostedOperation provider $ withTemp $ \temp -> locked checkout $ do
    let output = provider.output
    authoriseSource provider checkout
    let freeze = planning Validation (Gen.handoffAt temp (records provider) checkout)
        ticket path = attempt Validation (readProviderHandoff path) >>= either (stop Validation) pure
    case request of
        Prepare path key -> do
            prepareSources provider checkout
            move <- ticket path
            deployment <- provisionGeneration temp (records provider) checkout move freeze
            provision deployment R.defaultAccess{R.signingKey = key} R.ConfiguredBuild R.Execute move
        Cutover path verifyOnly -> do
            move <- ticket path
            planning Verification (ExceptT (cutoverProviderHandoff output checkout move Nothing Nothing verifyOnly))
        Retire revision profile source destination hosts -> do
            deployment <- freeze
            retire deployment R.ConfiguredBuild
                (ProviderSourceRetirement revision profile source destination hosts)
    pure Completed

runLocal :: R.Operation -> IO Report
runLocal = runLocalWith quiet

runLocalWith :: Output -> R.Operation -> IO Report
runLocalWith output op = perform output emptyHistory $ case op of
    R.Plan request -> locked "." $ do
        let dryRun = request.intent == R.Preview
        update <- case request.change of
            R.ProjectDelivery project | not dryRun -> pure (Just (ProjectUpdates.WebhookUpdate project))
            R.ProjectDelivery _ -> stop Planning "A delivery requires publication. Preview the project update separately."
            R.UpdateProjects inputs -> pure (Just (ProjectUpdates.ManualUpdate dryRun inputs))
            R.CurrentInputs -> pure Nothing
        ctx <- planning Authority (Gen.begin output (if dryRun then Gen.Preview else Gen.Publish))
        void (preparePlan ProjectUpdates.localPins ctx update)
        pure (if dryRun then Previewed else Published)
    R.Initialise -> locked "." (planning Authority (Gen.initialise output False)) >> pure Completed
    R.Adopt -> locked "." (planning Authority (Gen.initialise output True)) >> pure Completed
    R.Recover archive confirm unmanaged -> locked "." (planning Planning (Recovery.recover output (planTransitionOps output) (checkCandidate output) archive confirm unmanaged)) >> pure Completed
    R.Repair number confirm -> locked "." (planning Publication (Gen.repair output number confirm)) >> pure Completed
    R.CompareOrRestore number confirm -> locked "." $ do
        ctx <- planning Authority (Gen.begin output Gen.Preview)
        selected <- planning Publication (Gen.restore ctx (checkCandidate output) number confirm)
        pure (if selected then Published else Previewed)
    R.PrepareGeneration -> locked "." $ do
        ctx <- planning Authority (Gen.begin output Gen.Prepare)
        void (preparePlan ProjectUpdates.localPins ctx Nothing)
        pure Previewed
    R.PrepareReview request -> locked "." $ do
        ctx <- planning Authority (Gen.begin output Gen.Prepare)
        void (preparePlanWith (previewScope output request) ProjectUpdates.localPins
            ctx{Gen.requested = Just request.scope} Nothing)
        pure Previewed
    R.Deploy source access request -> runRequest source access request R.Execute
    R.PreviewDeployment access request -> runRequest R.WorkingTree access request R.Preview
    R.PrepareMove path expected access build intent -> withTemp $ \temp -> do
        move <- attempt Validation (readProviderHandoff path) >>= either (stop Validation) pure
        unless (maybe True (== move.destination) expected) $
            stop Validation "Use the new server named in the ticket for this move and omit the migration options."
        deployment <- case move.generationPath of
            Nothing -> handoffDeployment temp
            Just _ -> locked "." $ do
                (root,_) <- planning Authority Gen.installation
                provisionGeneration temp root "." move (planning Validation (Gen.handoff temp))
        provision deployment access build intent move
        pure (if intent == R.Preview then Previewed else Deployed (D.Servers (NE.singleton move.destination)))
    R.ImportTack importOnly mode -> do
        (result, messages) <- attempt Migration $ Dir.getCurrentDirectory >>= TackMigration.migrate importOnly (mode == R.Preview)
        mapM_ (printProviderErrLine output) messages
        migration <- either (stop Migration) pure result
        pure (Migrated migration)
    R.Cutover file (R.DeploymentAccess mTok mZone _) verifyOnly -> do
        provider <- liftIO (Dir.doesFileExist "flake.nix")
        when provider $ void (planning Authority Gen.installation)
        ticket <- attempt Validation (readProviderHandoff file) >>= either (stop Validation) pure
        planning Verification (ExceptT (cutoverProviderHandoff output "." ticket mTok mZone verifyOnly))
        pure Completed
    R.RetireSource revision profile source destination build hosts -> do
        unless (T.length revision `elem` [40, 64] && T.all isHexDigit revision &&
            validProfileName profile && all validNodeName [source, destination]) $
            stop Validation "Copy the full commit ID, the service account name and both server names from the move notice on Projects."
        withTemp $ \temp -> do
            deployment <- handoffDeployment temp
            retire deployment build (ProviderSourceRetirement revision profile source destination hosts)
            pure Completed

handoffDeployment :: FilePath -> Action Gen.Deployment
handoffDeployment temp = do
    provider <- liftIO (Dir.doesFileExist "flake.nix")
    if provider then locked "." (planning Validation (Gen.handoff temp)) else pure Gen.standalone

runRequest :: R.Source -> R.DeploymentAccess -> R.DeploymentRequest -> R.Intent -> Action Outcome
runRequest source access request intent = do
    output <- lift (gets (.output))
    validateRequest request
    withTemp $ \temp -> do
        let dry = intent == R.Preview
        provider <- liftIO (Dir.doesFileExist "flake.nix")
        managed <- liftIO (Dir.doesDirectoryExist Gen.localRoot)
        when (managed && not provider) $
            stop Activation "Restore the provider flake.nix before deploying from this installation."
        selection <- if not provider then case source of
            R.SavedGeneration _ -> stop Validation "Deploy a saved generation from the provider directory containing flake.nix."
            R.WorkingTree -> pure (Just Gen.standalone)
          else locked "." $ do
            base <- planning Authority (Gen.begin output (if dry then Gen.Preview else Gen.Publish))
            let ctx = base{Gen.requested = Just request.scope}
            case source of
                R.SavedGeneration name -> Just <$> planning Publication (Gen.accept ctx (checkCandidate output) name >>= Gen.pinGeneration temp ctx)
                R.WorkingTree | dry -> preparePlanWith (previewScope output request) ProjectUpdates.localPins ctx Nothing >> pure Nothing
                              | otherwise -> Just <$> select ProjectUpdates.localPins ctx temp False
        case selection of
            Nothing -> pure Previewed
            Just deployment -> runDeploy deployment access request intent

describeFailure :: Progress -> Problem -> Text
describeFailure details problem = T.unlines (problemText problem : details.diagnostics)

describe :: Report -> Either Text Progress
describe (Report (Held problem) details) = Left (describeFailure details problem)
describe (Report _ details) = Right details

repairProfile :: Provider -> IO Report
repairProfile provider = hostedOperation provider $ locked provider.publisher $ do
    authorise provider
    void (planning Publication (Gen.repairProfile provider.output provider.history (records provider)))
    pure Completed

checkAuthority :: Provider -> IO (Either Text ())
checkAuthority provider = fmap (void . describe) (hostedOperation provider (authorise provider >> pure Completed))

-- Read the owner's accepted revision even if a fleet deployment has not
-- yet advanced its working copy.
acceptedRevision :: Provider -> IO (Either Text (Maybe Text))
acceptedRevision provider = runExceptT $ do
    selected <- Gen.current (records provider)
    Gen.providerRevision selected

-- Report each observation independently. A working profile link says
-- which build is installed, but cannot establish the health check result.
profileStatus :: FilePath -> A.Object -> IO (Either Text [Text])
profileStatus = inspectProfiles (" " <>)

-- Keep command errors available to the CLI. A saved browser summary
-- records an unknown result without retaining arbitrary SSH or Nix output.
profileSummary :: FilePath -> A.Object -> IO (Either Text [Text])
profileSummary = inspectProfiles (const " Run hostenv status to check the cause.")

inspectProfiles :: (Text -> Text) -> FilePath -> A.Object -> IO (Either Text [Text])
inspectProfiles detail store plan = runExceptT $ do
    connections <- either throwE pure (Verify.readConnections "generated/plan.json" plan)
    parsed <- either throwE pure (D.readPlan (A.encode plan))
    reference <- Gen.entryPoint store
    let targets = D.deploymentTargets parsed D.WholeFleet
    let lifecycle = mkUserLifecycleOps quiet (Verify.connectionUser connections) (nodeConnectionFor connections)
    migrations <- forM (KM.keys parsed.machines) $ \key -> do
        let node = K.toText key
        lift (UserLifecycle.readNodeMigrationHandoffs lifecycle node) >>= \case
            Left why -> pure [node <> "  Migration status unknown." <> detail why]
            Right markers -> pure
                [node <> "  Migration for UID " <> T.pack (show uid) <> " from " <>
                 MigrationHandoff.handoffSourceNode marker <> case MigrationHandoff.handoffPhase marker of
                    MigrationHandoff.HandoffAccepted -> " accepted. Check the destination before retiring the source."
                    MigrationHandoff.HandoffQuiesced -> " paused. Check the transfer before restarting the source."
                | (uid,marker) <- markers]
    profiles <- forM targets $ \t@(Target node name) -> do
        let remote = mkSshTarget (Verify.connectionUser connections) (nodeConnectionFor connections node)
            installable = deployProfilePathInstallableAt reference node name
            label = node <> "." <> name <> "  "
        Report outcome info <- lift $ perform quiet emptyHistory $ do
            _ <- installedProfile remote t
            pure Completed
        case outcome of
            Held (Failure _ why) -> pure (label <> "Unknown." <> detail why)
            Held err -> pure (label <> "Unknown." <> detail (problemText err))
            _ -> case info.events of
                [ProfileInspected _ (Just path)] -> do
                    result <- lift $ runExceptT $ ProjectUpdates.nix "."
                        ["eval","--raw","--no-update-lock-file","--no-write-lock-file",T.unpack installable <> ".outPath"]
                    pure (label <> T.pack path <> case result of
                        Left why -> "  Could not compare with the selected generation." <> detail why
                        Right expected | T.strip expected == T.pack path -> "  Matches the selected generation."
                                       | otherwise -> "  Expected " <> T.strip expected)
                _ -> pure (label <> "No installed profile.")

    pure (profiles <> concat migrations)

-- Reuse requires a fresh observation of every profile. Resolve the running
-- system separately because its activation package wraps the NixOS closure.
verifyInstalled :: FilePath -> [Target] -> IO (Either Text Bool)
verifyInstalled store targets = runExceptT $ do
    plan <- Gen.parse (store FP.</> Gen.plan)
    connections <- either throwE pure (Verify.readConnections "generated/plan.json" plan)
    reference <- Gen.entryPoint store
    matches <- forM targets $ \t@(Target node name) -> do
        let remote = mkSshTarget (Verify.connectionUser connections) (nodeConnectionFor connections node)
            output installable = T.strip <$> ProjectUpdates.nix "."
                ["eval","--raw","--no-update-lock-file","--no-write-lock-file",T.unpack installable <> ".outPath"]
        expected <- output (deployProfilePathInstallableAt reference node name)
        Report outcome info <- lift $ perform quiet emptyHistory $ do
            _ <- installedProfile remote t
            pure Completed
        case outcome of
            Held problem -> throwE (problemText problem)
            _ | [ProfileInspected _ (Just path)] <- info.events, T.pack path == expected ->
                if name /= "system" then pure True else do
                    toplevel <- output (systemToplevelAt reference node)
                    (code,_,_) <- lift $ runRemoteOutput remote
                        ["sudo","-n","sh","-c","test /run/current-system -ef \"$1\"",
                         "hostenv-check-running-system",toplevel]
                    pure (code == ExitSuccess)
              | otherwise -> pure False
    pure (and matches)

reviewHosted :: Provider -> FilePath -> Gen.Mode -> Maybe R.DeploymentRequest -> Maybe [Text]
    -> Maybe (Gen.Preparation -> ProjectUpdates.Planning Text) -> IO Report
reviewHosted provider checkout mode request updates register = hostedOperation provider $ locked checkout $ do
    base <- beginHosted provider checkout mode
    let starting = if isJust request then base.original else base.starting
        inspect = maybe (\_ _ -> pure ()) (previewScope provider.output) request
    void (preparePlanWith inspect provider.updateSources base{Gen.requested = (.scope) <$> request, Gen.starting = starting, Gen.registerReview = register}
            (ProjectUpdates.ManualUpdate (mode == Gen.Preview) <$> updates))
    pure Previewed
