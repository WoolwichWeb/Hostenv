{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE ScopedTypeVariables #-}

module Hostenv.Provider.Operation
    ( Command(..), DeploymentCommand(..), TackMigrationMode(..), Step(..), Problem(..), Outcome(..), Progress(..), Report(..)
    , Provider, hosted, bindProvider, captureBaseline, checkAuthority, repairProfile, acceptedRevision, reviewPlacement, reassess
    , Change(..), proposal, apply, applyGeneration, Handoff(..), handoff, reopen, restore
    , runLocal, describe, problemText, commandFailure, parseMigrationSource, validProfileName, validNodeName
    ) where

import Control.Concurrent (threadDelay)
import Control.Exception (ErrorCall(..), IOException, SomeException, SomeAsyncException, fromException, finally, try, tryJust)
import Control.Monad (filterM, forM, forM_, unless, void, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (withExceptT, ExceptT(..), runExceptT, throwE)
import Data.Aeson ((.!=), (.:), (.:?), (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as K
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (iparseEither, parseEither, parseJSON)
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Lazy.Char8 qualified as BLC
import Data.Bits ((.&.))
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
import Data.Text.IO qualified as TIO
import Hostenv.Provider.DeployGuidance (FlakeKeyStatus (..), localTrustSetupLines, remoteNodeTrustLines)
import Hostenv.Provider.DeployPreflight qualified as Preflight
import Hostenv.Provider.DeployVerification (NodeConnection (..), nodeConnectionFor)
import Hostenv.Provider.DeployVerification qualified as Verify
import Hostenv.Provider.EnvironmentState qualified as EnvironmentState
import Hostenv.Provider.Migration.Import qualified as TackMigration
import Hostenv.Provider.MigrationHandoff qualified as MigrationHandoff
import Hostenv.Provider.PlanTransition qualified as PlanTransition
import Hostenv.Provider.Generation qualified as Gen
import Hostenv.Provider.Recovery qualified as Recovery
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
import Hostenv.Provider.SigningTarget (deployProfilePathInstallableAt)
import Hostenv.Provider.TlsReadiness qualified as TlsReadiness
import Hostenv.Provider.UserLifecycle qualified as UserLifecycle
import System.Directory qualified as Dir
import System.Environment qualified as Env
import System.Exit (ExitCode (..))
import Control.Monad.IO.Class (MonadIO, liftIO)
import Control.Monad.Trans.State.Strict (StateT(..), modify', runStateT)
import Data.List.NonEmpty qualified as NE
import Hostenv.Provider.Decision qualified as D
import System.FilePath qualified as FP
import System.IO.Error (ioeGetErrorString, ioeGetFileName, tryIOError)
import System.IO (hClose, hFlush, openTempFile, stderr, stdout)
import System.Process (readProcessWithExitCode)
import System.Posix.Files (fileMode, fileOwner, getSymbolicLinkStatus, isRegularFile)
import System.Posix.User (getEffectiveUserID)
import Turtle (FilePath, (<|>))
import Turtle qualified as Sh
import Prelude hiding (FilePath)

data Command
    = CmdPlan {dryRun :: Bool, projectUpdates :: Maybe [Text], webhookProject :: Maybe Text}
    | CmdInitialise Bool
    | CmdRecover (Maybe FilePath) Bool [Text]
    | CmdPrepare
    | CmdRequest (Maybe String) DeploymentCommand
    | CmdRestore String Bool
    | CmdRepair (Maybe Integer) Bool
    | CmdMigrateTack Bool TackMigrationMode
    | CmdCutoverProviderHandoff Text (Maybe Text) (Maybe Text) Bool
    | CmdRetireProviderSource Text Text Text Text Bool [Text]

data DeploymentCommand
    = CmdDeploy
        { node :: Maybe Text
        , token :: Maybe Text
        , zone :: Maybe Text
        , remoteBuild :: Bool
        , skipVerification :: Bool
        , skipMigrations :: [Text]
        , migrationSources :: [Text]
        , cancelledCopies :: [(Text, Text)]
        , ignoreMigrationErrors :: Bool
        , prepareProviderHandoff :: Maybe Text
        , signingKeyFile :: Maybe Text
        , dryRun :: Bool
        }
    | CmdDeployProfile Text (Maybe Text) (Maybe Text) Bool

data TackMigrationMode = PreviewTack | ApplyTack | ApplyTackJson
    deriving (Eq)

data Step = Authority | Planning | Validation | Publication | Activation | Verification | Migration | Cleanup
    deriving (Eq, Show)
data Problem = Failure Step Text | Review Text | Unavailable Text | Cancelled Text deriving (Eq, Show)
data Outcome = Previewed | Published | Deployed D.Targets | Held Problem | Migrated TackMigration.MigrationResult | Completed deriving (Eq, Show)
data Progress = Progress
    { generation :: Maybe FilePath
    , targets :: D.Targets
    , completed :: [Step]
    , results :: [(Text, Text, Text, Text)]
    , diagnostics :: [Text]
    } deriving (Eq, Show)
data Report = Report Outcome Progress deriving (Eq, Show)

type Action = ExceptT Problem (StateT Progress IO)

perform :: Action Outcome -> IO Report
perform action = do
    (result, progress) <- runStateT (runExceptT action) (Progress Nothing D.PublishOnly [] [] [])
    pure (Report (either Held id result) progress)

problemText :: Problem -> Text
problemText (Failure step reason) = T.pack (show step) <> " failed. " <> reason
problemText (Review reason) = reason
problemText (Unavailable reason) = reason
problemText (Cancelled reason) = reason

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

progress :: Step -> Action ()
progress step = lift (modify' (\p -> p{completed = p.completed ++ [step]}))

record :: Gen.Deployment -> Text -> Text -> Text -> Text -> Action ()
record = recordWith Gen.Complete

recordWith :: Gen.Completion -> Gen.Deployment -> Text -> Text -> Text -> Text -> Action ()
recordWith completion deployment node profile activation verification = do
    lift $ modify' $ \p -> p{generation = Just deployment.store,
        results = p.results ++ [(node, profile, activation, verification)]}
    when (activation == "succeeded" && verification `elem` ["pending","not required"]) (progress Activation)
    when (verification == "passed") (progress Verification)
    result <- attempt Publication (runExceptT (Gen.record completion deployment node profile activation verification))
    either (throwE . Failure Publication) pure result

recordDiagnostic :: Text -> Action ()
recordDiagnostic message = lift (modify' (\p -> p{diagnostics = p.diagnostics ++ [message]}))

warn :: Text -> Action ()
warn message = recordDiagnostic message >> printProviderErrLine message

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

printUnifiedDiff :: Text -> BL.ByteString -> BL.ByteString -> ProjectUpdates.Planning ()
printUnifiedDiff path oldContent newContent = ExceptT $
    withTempBytesFile "hostenv-provider-old-XXXXXX.json" oldContent $ \oldPath ->
        withTempBytesFile "hostenv-provider-new-XXXXXX.json" newContent $ \newPath -> do
            let oldLabel = T.unpack (path <> " (current)")
            let newLabel = T.unpack (path <> " (proposed)")
            (code, out, err) <- readProcessWithExitCode "diff" ["-u", "--label", oldLabel, "--label", newLabel, oldPath, newPath] ""
            case code of
                ExitSuccess -> pure (Right ())
                ExitFailure 1 -> do
                    BLC.putStr (BLC.pack out)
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

parseMigrationSource :: Text -> Maybe (Text, Text)
parseMigrationSource raw =
    let (envName, rest) = T.breakOn "=" raw
        nodeName = T.drop 1 rest
     in if T.null envName || T.null rest || T.null nodeName
            then Nothing
            else Just (envName, nodeName)

duplicateValues :: [Text] -> [Text]
duplicateValues =
    S.toList . snd . foldl step (S.empty, S.empty)
  where
    step (seen, dups) value =
        if S.member value seen
            then (seen, S.insert value dups)
            else (S.insert value seen, dups)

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

waitForDnsPropagationBy ::
    IO (DnsItem -> IO (Either Dns.DnsLookupFailure Bool)) ->
    [DnsItem] ->
    IO (Either Dns.DnsLookupFailure (S.Set DnsKey, [DnsItem]))
waitForDnsPropagationBy newPhaseCheck items =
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
        printProviderLine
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

waitForAuthoritativeDnsPropagation ::
    Dns.LookupCache ->
    [DnsItem] ->
    IO (Either Dns.DnsLookupFailure (S.Set DnsKey, [DnsItem]))
waitForAuthoritativeDnsPropagation dnsCache =
    waitForDnsPropagationBy $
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

ensureEnvironmentDns ::
    Dns.LookupCache ->
    Maybe Text ->
    Maybe Text ->
    KM.KeyMap A.Value ->
    EnvInfo ->
    [DnsItem] ->
    IO (Either Text ())
ensureEnvironmentDns dnsCache mTokenOverride mZoneOverride plan envInfo items = do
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
                printProviderLine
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
                                            printProviderLine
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
                            printProviderLine
                                ( "Waiting for DNS updates for "
                                    <> envInfo.userName
                                )
                            waitForAuthoritativeDnsPropagation dnsCache updatedItems >>= \case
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

checkCandidate :: Gen.Check
checkCandidate previous reservations proposed = do
    let (warnings, errors) = healthDiagnostics proposed.environments
    lift (mapM_ printProviderErrLine warnings)
    unless (null errors) $
        throwE (T.unlines errors <> "Plan rejected before publishing generated files. See 'Fix a rejected health check' in docs/provider-reference.md.")
    PlanTransition.validatePlanTransition planTransitionOps previous reservations proposed

preparePlan :: Gen.Context -> Maybe ProjectUpdates.UpdateRequest -> Action D.Targets
preparePlan ctx request = do
    let ops = ProjectUpdates.Ops
            { checkout = ctx.checkout
            , checkHealth = healthDiagnostics
            , startingFiles = ctx.starting
            , finish = Gen.finish ctx checkCandidate printUnifiedDiff
            , formatPlan = prettyJson
            , report = printProviderLine
            , reportError = printProviderErrLine
            }
        checked action = attempt Planning action >>= \case
            Left (ProjectUpdates.UpdateFailed reason) -> stop Validation reason
            Left (ProjectUpdates.WebhookProjectUnavailable reason) -> throwE (Unavailable reason)
            Right value -> pure value
    backend <- checked (ProjectUpdates.readPinBackend ctx.checkout)
    starting <- case backend of
        ProjectUpdates.NativePins -> planning Planning (Gen.nativeInputs ctx)
        ProjectUpdates.TackPins -> pure ctx.starting
    let inputs = ops{ProjectUpdates.startingFiles = starting}
    targets <- checked $ case request of
        Just update -> ProjectUpdates.updateProjects backend inputs update
        Nothing -> ProjectUpdates.planProvider backend inputs
    progress Planning
    progress Validation
    when (ctx.mode == Gen.Publish) $ do
        selected <- planning Publication (Gen.current ctx.root)
        lift $ modify' $ \p -> p{generation = selected}
        progress Publication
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
shellEscape :: Text -> Text
shellEscape t =
    if T.null t
        then "''"
        else "'" <> T.replace "'" "'\\''" t <> "'"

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

mkUserLifecycleOps :: Text -> (Text -> NodeConnection) -> UserLifecycle.Ops
mkUserLifecycleOps deployUser resolveNodeConnection =
    UserLifecycle.Ops
        { runRemote = \nodeName args ->
            runRemote (mkSshTarget deployUser (resolveNodeConnection nodeName)) args
        , runRemoteOutput = \nodeName args ->
            runRemoteOutput (mkSshTarget deployUser (resolveNodeConnection nodeName)) args
        , runRemoteScriptOutput = \nodeName script ->
            runRemoteScriptOutput (mkSshTarget deployUser (resolveNodeConnection nodeName)) script
        , printLine = printProviderLine
        , printErrLine = printProviderErrLine
        }

planTransitionOps :: PlanTransition.Ops
planTransitionOps =
    PlanTransition.Ops
        { makeUserLifecycleOps = mkUserLifecycleOps }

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

ensureSigningKeyInfo :: Text -> Maybe Text -> ProjectUpdates.Planning SigningKeyInfo
ensureSigningKeyInfo hostenvHostname mKeyPath = do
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
                Left err -> lift $ printProviderErrLine ("Warning: could not update the public key file at " <> pubPath <> ": " <> err)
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

signInstallable :: SigningKeyInfo -> Text -> Text -> IO ExitCode
signInstallable keyInfo installable target = do
    let evalArgs =
            [ "eval"
            , "--raw"
            , installable
            ]
    (evalCode, evalOut, evalErr) <- readProcessWithExitCode "nix" (map T.unpack evalArgs) ""
    case evalCode of
        ExitFailure _ -> do
            printProviderErrLine (localCommandFailure "Could not evaluate the deployment target for signing" ("nix" : evalArgs) evalCode (T.pack evalOut) (T.pack evalErr))
            pure (ExitFailure 1)
        ExitSuccess -> do
            let outputPath = T.strip (T.pack evalOut)
            if T.null outputPath
                then do
                    printProviderErrLine ("Nix produced no output path for " <> target)
                    pure (ExitFailure 1)
                else do
                    let buildArgs =
                            [ "build"
                            , "--no-link"
                            , "--print-build-logs"
                            , "--print-out-paths"
                            , installable
                            ]
                    printProviderLine ("Running nix " <> T.unwords buildArgs)
                    buildCode <- Sh.proc "nix" buildArgs Sh.empty
                    case buildCode of
                        ExitFailure code -> do
                            printProviderErrLine ("Could not realise deployment target for signing " <> target <> " (exit " <> T.pack (show code) <> ")")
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
                            printProviderLine ("Signing " <> target)
                            Sh.proc "nix" args Sh.empty

printProviderLine :: MonadIO m => Text -> m ()
printProviderLine line =
    liftIO $ BLC.putStrLn (BLC.pack (T.unpack line))

printProviderErrLine :: MonadIO m => Text -> m ()
printProviderErrLine line =
    liftIO $ BLC.hPutStrLn stderr (BLC.pack (T.unpack line))

sentenceCase :: Text -> Text
sentenceCase value =
    case T.uncons value of
        Nothing -> value
        Just (first, rest) -> T.cons (toUpper first) rest

printProviderLines :: MonadIO m => [Text] -> m ()
printProviderLines =
    mapM_ printProviderErrLine

printRemediationBlock :: MonadIO m => [Text] -> m ()
printRemediationBlock =
    mapM_ (printProviderErrLine . ("  " <>))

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

runMigrationBackup :: Text -> (Text -> NodeConnection) -> EnvInfo -> Text -> Text -> ProjectUpdates.Planning Text
runMigrationBackup deployUser nodeConnection envInfo prevNode backupName = do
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
                                printProviderLine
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
                            printProviderErrLine
                                ( "Warning: no tagged Restic snapshot found for "
                                    <> effectiveName
                                    <> " on "
                                    <> sourceHost
                                    <> "; using latest untagged snapshot"
                                )
                            pure snap
                        Nothing -> throwE . T.pack $ ("Could not find a snapshot ID for " <> T.unpack envInfo.userName <> ":" <> T.unpack backupName <> " (tagged or untagged).")
        else do
            printProviderLine ("Restic wrapper not found for " <> effectiveName <> " on " <> sourceHost <> "; reading the snapshot ID from the journal")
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

clearRestorePlan :: Text -> (Text -> NodeConnection) -> EnvInfo -> ProjectUpdates.Planning ()
clearRestorePlan deployUser nodeConnection envInfo = do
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
            printProviderLine ("Removed pending restore plan for skipped environment " <> envInfo.userName)
        _ ->
            printProviderLine ("No pending restore plan for skipped environment " <> envInfo.userName)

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
    , reservation :: A.Value
    , ticket :: A.Value
    }

validProfileName :: Text -> Bool
validProfileName name = not (T.null name) && T.all (\c -> isAlphaNum c || c == '-' || c == '_') name

validNodeName :: Text -> Bool
validNodeName = all validProfileName . T.splitOn "."

readProviderHandoff :: Text -> IO (Either Text ProviderHandoffPreparation)
readProviderHandoff file = do
    uid <- getEffectiveUserID
    result <- tryIOError $ do
        status <- getSymbolicLinkStatus (T.unpack file)
        if isRegularFile status && fileOwner status == uid && fileMode status .&. 0o077 == 0
            then Just <$> BS.readFile (T.unpack file)
            else pure Nothing
    pure $ case result of
        Left err -> Left ("Could not read the private handoff ticket at " <> file <> ". " <> T.pack (show err))
        Right Nothing -> Left ("Check " <> file <> ". The ticket must be a regular file owned by your account, with no access for other users.")
        Right (Just raw) ->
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
        pure ProviderHandoffPreparation { handoffId = handoff, credential = token, profile, destination, revision, reservation, ticket }

checkReviewedHandoffCheckout :: FilePath -> Text -> IO (Either Text ())
checkReviewedHandoffCheckout checkout revision = runExceptT $ do
    headCommit <- inspect ["rev-parse", "HEAD"]
    unless (T.strip headCommit == revision) (throwE mismatch)
    void (inspect ["ls-files", "--error-unmatch", "--", "generated/plan.json", "generated/state.json"])
    void (inspect ["diff", "--quiet", "HEAD", "--", "."])
  where
    mismatch = "Run from a checkout of provider commit " <> revision <> " with generated/plan.json and generated/state.json from that commit."
    inspect args = do
        let failure detail = throwE ("Could not inspect provider commit " <> revision <> " with git " <>
                T.unwords (map T.pack args) <> ". Check the checkout and its permissions. " <> detail)
        result <- lift (tryIOError (readProcessWithExitCode "git" (if checkout == "." then args else ["-C", checkout] <> args) ""))
        case result of
            Left err -> failure (fileFailure err)
            Right (ExitSuccess, out, _) -> pure (T.pack out)
            Right (ExitFailure 1, _, _) | "diff" : _ <- args -> throwE mismatch
            Right (ExitFailure code, _, err) -> failure ("Exit status " <> T.pack (show code) <> ". " <> T.strip (T.pack err))

verifyEnvironmentHealth :: Text -> EnvInfo -> Verify.EnvVerificationSpec -> IO (Either Text ())
verifyEnvironmentHealth namespace environment verificationSpec
    | not verificationSpec.evEnable || null verificationSpec.evChecks = pure (Right ())
    | otherwise = do
        let envName = environment.userName
        let verificationHost = Verify.canonicalNodeHostname namespace environment.node
        let statusSuffix mStatus =
                case mStatus of
                    Nothing -> ""
                    Just status -> " (HTTP " <> T.pack (show status) <> ")"
        printProviderLine ("Verifying deployment for " <> envName <> " via " <> verificationHost)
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
                            printProviderLine
                                ( "Verification check "
                                    <> checkResult.vcrName
                                    <> " passed for "
                                    <> envName
                                    <> statusSuffix checkResult.vcrHttpStatus
                                )
                        else
                            printProviderErrLine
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
enforceVerification :: Verify.EnvVerificationSpec -> Either Text () -> IO (Either Text ())
enforceVerification spec (Left reason) | not spec.evEnforce = do
    printProviderErrLine ("Warning: " <> reason <> " (deploymentVerification.enforce=false)")
    pure (Right ())
enforceVerification _ result = pure result

cutoverProviderHandoff :: FilePath -> ProviderHandoffPreparation -> Maybe Text -> Maybe Text -> Bool -> IO (Either Text ())
cutoverProviderHandoff checkout handoff tokenOverride zoneOverride verifyOnly = runExceptT $ do
    ExceptT (checkReviewedHandoffCheckout checkout handoff.revision)
    raw <- lift (BL.readFile (checkout FP.</> Gen.plan))
    plan <- either (throwE . ("Could not read generated/plan.json for the move. " <>) . T.pack) pure (A.eitherDecode raw)
    namespace <- maybe (throwE "The plan is missing the provider hostname. Set provider.hostenvHostname in the provider configuration and generate the plan again.") pure (lookupText "hostenvHostname" plan)
    envs <- maybe (throwE "The plan for the move lists no environments. Check the service project's configuration and generate the plan again.") pure (lookupObj "environments" plan)
    (environment, verification) <- case KM.lookup (K.fromText handoff.profile) envs of
        Just value@(A.Object definition) -> case A.fromJSON value of
            A.Success entry | entry.userName == handoff.profile && entry.node == handoff.destination -> do
                spec <- either (throwE . verificationError . (: [])) pure (Verify.parseEnvVerificationSpec definition)
                pure (entry, spec)
            _ -> missing
        _ -> missing
    let destination = mkSshTarget (PlanTransition.planDeployUser plan) (nodeConnectionFor plan namespace handoff.destination)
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
            ExceptT (verifyEnvironmentHealth namespace environment verification >>= enforceVerification verification)
    items <- webhookDnsItems namespace envs environment webhookHosts
    unless verifyOnly $ do
        cache <- lift Dns.newLookupCache
        let managed = filter (isHostenvManagedDnsItem namespace) items
        unless (null managed) $
            ExceptT (ensureEnvironmentDns cache tokenOverride zoneOverride plan environment managed)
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
        convergence <- lift (waitForAuthoritativeDnsPropagation cache items)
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

installProviderHandoff :: SshTarget -> EnvInfo -> ProviderHandoffPreparation -> IO (Either Text ())
installProviderHandoff target env preparation = do
    -- Send credentials on standard input. The public reservation contains
    -- only hashes and is installed first so a reboot still reserves the queue.
    let script = T.unlines
            [ "set -euo pipefail"
            , "umask 077"
            , "test \"$(id -u)\" = \"$2\""
            , "state=$HOME/.local/state/hostenv-provider"
            , "reservation=$state/handoff-reservation.json"
            , "ticket=$1/hostenv-provider-handoff.json"
            , "mkdir -p -- \"$state\""
            , "staged=$(mktemp -- \"$state/.reservation.XXXXXX\")"
            , "private=$(mktemp -- \"$1/.handoff.XXXXXX\")"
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
            ["sudo", "-n", "-H", "-u", env.userName, "--", "bash", "-c", script, "hostenv-prepare-handoff", env.runtimeDir, T.pack (show env.uid)])
        request = TE.decodeUtf8 (BL.toStrict (A.encode preparation.reservation <> "\n" <> A.encode preparation.ticket <> "\n"))
        strictTarget = target { targetSshOpts = ["-o", "StrictHostKeyChecking=yes", "-o", "UpdateHostKeys=no"] <> target.targetSshOpts }
    attempt <- tryIOError (runSshOutput strictTarget command request)
    pure $ case attempt of
        Right (ExitSuccess, _, _) -> Right ()
        Right (code, _, err) -> Left ("Could not install the ticket for the move on " <> env.node <> ". SSH exited with status " <> T.pack (show code) <> ". " <> err)
        Left err -> Left ("Could not open the deployment SSH connection to " <> env.node <> ". " <> T.pack (show err))

data ProviderSourceRetirement = ProviderSourceRetirement Text Text Text Text [Text]

runDeploy :: Gen.Deployment -> Maybe Text -> Maybe Text -> Maybe Text -> Maybe Text -> Bool -> Bool -> [Text] -> [Text] -> [(Text, Text)] -> Bool -> Bool -> Maybe ProviderHandoffPreparation -> Maybe ProviderSourceRetirement -> Action ()
runDeploy deployment mNode mCfTokenOverride mCfZoneOverride mSigningKeyPath forceRemoteBuild skipVerification skipMigrations migrationSourceSpecs copies ignoreMigrationErrors dryRun mHandoff mRetirement = do
    let planPath = T.pack (deployment.store FP.</> Gen.plan)
    let statePath = T.pack (deployment.store FP.</> Gen.legacyState)
    let generatedFlake = deployment.reference
    planExists <- attempt Validation $ Sh.testfile (fromString (T.unpack planPath))
    when (not planExists) $ do
        liftIO $ BLC.hPutStrLn stderr "generated/plan.json was not found. Run 'nix run .#hostenv-provider -- plan' before deploying."
        stop Validation "Restore generated/plan.json before deploying."

    raw <- attempt Validation $ BS.readFile (T.unpack planPath)
    case A.eitherDecodeStrict' raw of
        Left err -> stop Validation ("Could not parse " <> planPath <> ". Review the file and run plan again. " <> T.pack err)
        Right (plan :: KM.KeyMap A.Value) -> do
            -- Check the accepted Tack pins before starting migration or DNS work.
            when (KM.member "_tackLock" plan) $
                attempt Validation (Sh.proc "nix"
                    [ "eval", "--no-update-lock-file", "--no-write-lock-file", "--raw"
                    , generatedFlake <> "#deploy.nodes", "--apply", "nodes: builtins.seq nodes \"\""
                    ] Sh.empty) >>= failedCommand
            hostenvHostname <- case lookupText (K.fromString "hostenvHostname") plan of
                    Nothing -> stop Validation ("Check hostenvHostname in " <> planPath <> ". It must be a string. Correct the provider configuration and run plan again.")
                    Just hostname -> pure hostname
            let resolveNodeConnection = nodeConnectionFor plan hostenvHostname
            let envs = fromMaybe KM.empty (lookupObj (K.fromString "environments") plan)
            migrationSources <-
                forM migrationSourceSpecs $ \raw ->
                    case parseMigrationSource raw of
                        Just parsed -> pure parsed
                        Nothing -> stop Validation ("Invalid --migration-source value '" <> raw <> "'. Expected ENV=NODE.")
            let duplicateOverrides = duplicateValues (map fst migrationSources)
            unless (null duplicateOverrides) $
                stop Validation ("Specify --migration-source only once per environment. Duplicate entries for " <> T.intercalate ", " duplicateOverrides <> ".")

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

            -- Filter environments to node requested by the user.
            let selectedRows =
                    case (mHandoff, mRetirement, mNode) of
                        (_, Just _, _) -> []
                        (Just handoff, _, _) -> filter (\(e, _) -> e.node == handoff.destination && e.userName == handoff.profile) envRows
                        (Nothing, Nothing, Nothing) -> envRows
                        (Nothing, Nothing, Just n) -> filter (\(e, _) -> e.node == n) envRows
            forM_ mHandoff $ \handoff -> do
                unless (length selectedRows == 1) $ do
                    warn ("Assign " <> handoff.profile <> " to " <> handoff.destination <> " in the deployment plan before preparing the move.")
                    stop Activation "Check the deployment details before retrying."
                reviewed <- attempt Activation $ checkReviewedHandoffCheckout deployment.sourceDirectory handoff.revision
                either (\err -> warn err >> stop Activation "Check the deployment details before retrying.") pure reviewed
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
                warn "For a Git-backed project, publish the fix and run 'nix flake update INPUT' from the provider directory, using the project's input name. Then run 'nix run .#hostenv-provider -- plan' from the provider directory."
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
            let discoveryNodes =
                    S.toList . S.fromList $
                        inventoryNodes ++ PlanTransition.planConnectionNodes plan ++ map snd selectedSourceOverrides

            -- Perform data migrations if the environment has moved node.
            case mNode of
                Nothing -> pure ()
                Just n -> printProviderLine ("Deploying only node " <> n)
            printProviderLine ("Selected environments: " <> T.pack (show (length envInfosSelected)))
            when (not (null skipHits)) $
                printProviderLine ("Skipping migration for: " <> T.intercalate ", " skipHits)
            when (not (null skipMisses)) $
                warn ("Warning: --skip-migrations did not match: " <> T.intercalate ", " skipMisses)
            forM_ sourceHits $ \(envName, sourceNode) ->
                printProviderLine ("Migration source set: " <> envName <> " -> " <> sourceNode)
            when (not (null sourceMisses)) $
                warn ("Warning: --migration-source did not match: " <> T.intercalate ", " sourceMisses)
            when ignoreMigrationErrors $
                warn "Warning: migration errors will be ignored; destination data may be stale"

            -- System profiles come from plan.nodes, not plan.environments.
            -- A node may intentionally have no current environments while it
            -- receives one final system deployment to retire lingering users.
            let selectedNodes = PlanTransition.planSystemTargetNodes plan mNode
            let candidateNodes = filter (`S.notMember` initiallyDeferredNodes) selectedNodes
            stateResult <- liftIO $ tryIOError (BS.readFile (T.unpack statePath))
            let stateFailure reason = stop Validation $
                    "Could not load " <> statePath <> " (" <> reason <> "). Compare it with the last deployed state before retrying. See docs/provider-reference.md#a-plan-or-deployment-failed."
            stateRaw <- either (stateFailure . T.pack . ioeGetErrorString) pure stateResult
            state <- either (stateFailure . T.pack) pure (A.eitherDecodeStrict' stateRaw :: Either String (KM.KeyMap A.Value))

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
                    printProviderLine ("Running nix " <> T.unwords args)
                    printProviderLine
                        ( "Deploying environment "
                            <> fromMaybe envInfo.userName envInfo.environmentName
                            <> " on " <> envInfo.node
                            <> " (repository: " <> fromMaybe "unknown" envInfo.repository
                            <> ", configured Git ref: " <> fromMaybe "unknown" envInfo.gitRef <> ")"
                        )
                    attempt Activation $ hFlush stdout
                    deployCommand args

            if dryRun then do
                printProviderLine "Dry run: skipping migrations, signing, and deployment preflight checks"
                let dryArgs = deployArgs generatedFlake False True
                systemDeployRes <-
                    forM selectedNodes $ \nodeName -> do
                        let args = dryArgs (Just (nodeName, "system"))
                        printProviderLine ("Running nix " <> T.unwords args)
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
                let deployUser = PlanTransition.planDeployUser plan
                let userLifecycleOps = mkUserLifecycleOps deployUser resolveNodeConnection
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
                let observationNodes =
                        S.toList . S.fromList $
                            candidateNodes
                                ++ if null lifecycleEnvInfos then [] else discoveryNodes
                let stopOnObservationErrors :: [Either UserLifecycle.ObservationFailure a] -> Action ()
                    stopOnObservationErrors results =
                        case [err | Left err <- results, err.observationNode `S.notMember` sshOnlyOverrides] of
                            [] -> pure ()
                            errors -> do
                                forM_ errors $ \failure -> do
                                    warn (sentenceCase failure.observationReason)
                                    if failure.observationExitStatus == 255
                                        then printRemediationBlock [Preflight.sshAccessRemediation deployUser]
                                        else do
                                            let nodeName = failure.observationNode
                                            -- Reading os-release directly also works on targets without Bash.
                                            osFailure <- attempt Activation $ checkNodeOs nodeName
                                            case osFailure of
                                                Just problem -> do
                                                    warn (nodeOsFailureLine problem)
                                                    printRemediationBlock problem.failureRemediation
                                                Nothing -> printRemediationBlock ["Check the reported command error on " <> nodeName <> ", then run deploy again."]
                                stop Activation "Check the deployment details before retrying."
                observedResults <-
                    attempt Activation $ forM observationNodes $
                        UserLifecycle.readNodeUsers userLifecycleOps
                stopOnObservationErrors observedResults
                -- A cancelled destination may still have the same account and
                -- runtime as the live service. Never restore its stale backups.
                let abandoned user node = (user, node) `elem` copies && M.lookup user desiredNodesByUser /= Just node
                let observedNodeUsers =
                        M.fromList [row | Right row <- observedResults]

                let managedIdentities = EnvironmentState.managedIdentities state
                runtimeResults <-
                    attempt Activation $ forM (M.keys observedNodeUsers) $
                        UserLifecycle.readNodeRuntimeUsers
                            userLifecycleOps
                            managedIdentities
                stopOnObservationErrors runtimeResults
                let observedNodeRuntimeUsers =
                        M.fromList [row | Right row <- runtimeResults]
                -- Failed probes on override hosts outside the inventory still matter
                -- for source discovery. Only deployments that need the result stop.
                let unobservedSourceFailures =
                        [err | Left err <- observedResults] ++ [err | Left err <- runtimeResults]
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
                            EnvironmentState.managedUserUidMismatches users state
                        ]
                let uidOwnerConflicts =
                        [ (nodeName, userName,
                            "Reserved Hostenv UID conflict on " <> nodeName <> ": " <> userName
                                <> " expects UID " <> T.pack (show expectedUid) <> ", which is owned by " <> owner)
                        | (nodeName, users) <- M.toList observedNodeUsers
                        , (userName, expectedUid, owner) <-
                            EnvironmentState.managedReservedUidConflicts users state
                        ]
                let uidProblems = uidMismatches ++ uidOwnerConflicts
                let requiredUidErrors = [reason | (nodeName, _, reason) <- uidProblems, nodeName `S.notMember` sshOnlyOverrides]
                let overrideUidErrors =
                        M.fromListWith (++)
                            [(userName, [(nodeName, reason)]) | (nodeName, userName, reason) <- uidProblems, nodeName `S.member` sshOnlyOverrides]
                unless (null requiredUidErrors) $ do
                    forM_ requiredUidErrors warn
                    warn "Deployment stopped because Hostenv account UIDs do not match generated/state.json. Restore the expected UIDs before deploying."
                    stop Activation "Check the deployment details before retrying."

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
                                        <> "Check the account and its reserved UID in generated/state.json before running deploy again."))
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
                                                printProviderLine
                                                    ("Migration source for " <> envInfo.userName <> " set by --migration-source: " <> sourceNode)
                                            Nothing ->
                                                printProviderLine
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
                                                        printProviderLine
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
                                                                printProviderLine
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

                let retirementsForNode nodeName =
                        EnvironmentState.managedUsersToRetire
                            nodeName
                            desiredNodesByUser
                            (M.findWithDefault M.empty nodeName observedNodeUsers)
                            (M.findWithDefault S.empty nodeName observedNodeRuntimeUsers)
                            state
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

                case mNode of
                    Nothing -> pure ()
                    Just selectedNode -> do
                        let externalMigrationSources =
                                [ (envInfo.userName, sourceNode)
                                | (envInfo, sourceNode) <- migrations
                                , sourceNode /= selectedNode
                                ]
                        unless (null externalMigrationSources) $ do
                            forM_ externalMigrationSources $ \(userName, sourceNode) ->
                                warn
                                    ( "Cannot complete migration "
                                        <> userName
                                        <> " with --node "
                                        <> selectedNode
                                        <> ": source "
                                        <> sourceNode
                                        <> " also needs to be finalised; run an unfiltered deploy"
                                    )
                            -- The provider service treats this status as requiring operator action.
                            throwE (Review "The migration also needs its previous server. Review a fleet deployment.")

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
                            keyInfo <- planning Activation $ ensureSigningKeyInfo hostenvHostname mSigningKeyPath
                            when keyInfo.wasGenerated $ do
                                printProviderLine ("Generated signing key at " <> keyInfo.secretKeyPath)
                                printProviderLine ("Wrote corresponding public key to " <> keyInfo.publicKeyPath)
                            pure (Just keyInfo)

                flakeKeyStatus <- attempt Activation $ forM signingKeyInfo (detectFlakeKeyStatus . (.publicKey))

                forM_ signingKeyInfo $ \keyInfo -> do
                    let keyStatus = fromMaybe (FlakeKeyUnknown "signing key flake status unavailable") flakeKeyStatus
                    when (null trustedPublicKeys) $ do
                        warn "Cannot deploy: provider.nixSigning.trustedPublicKeys is empty in generated/plan.json"
                        printProviderLines (localTrustSetupLines keyStatus keyInfo.publicKey)
                        stop Activation "Check the deployment details before retrying."
                    when (keyInfo.publicKey `notElem` trustedPublicKeys) $ do
                        warn "Cannot deploy: the local signing key is not listed in provider.nixSigning.trustedPublicKeys"
                        warn ("Signing key public value: " <> keyInfo.publicKey)
                        printProviderLines (localTrustSetupLines keyStatus keyInfo.publicKey)
                        warn "Alternatively, pass --signing-key-file with a key already listed in trustedPublicKeys."
                        stop Activation "Check the deployment details before retrying."

                when forceRemoteBuild $
                    printProviderLine "--remote-build is enabled; local signing trust checks are not required"
                forM_ targetNodes $ \nodeName ->
                    when (not forceRemoteBuild && not (S.member nodeName localPushSet)) $
                        printProviderLine ("Node " <> nodeName <> " builds remotely; skipping the local signing trust check")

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
                        printRemediationBlock remediationLines
                    warn "Deployment stopped because one or more preflight checks failed"
                    stop Activation "Check the deployment details before retrying."

                -- A failed inspection must stop the retry before any user
                -- services are stopped, including on a departing provider.
                let inspectProfile nodeName = resumeVerification deployment (mkSshTarget deployUser (resolveNodeConnection nodeName)) nodeName
                forM_ targetNodes $ \nodeName -> void (inspectProfile nodeName "system")
                resumableProfiles <- S.fromList <$> filterM (uncurry inspectProfile)
                    [(envInfo.node, envInfo.userName) | envInfo <- envInfosFiltered]

                let skippedEnvInfos =
                        filter (\envInfo -> envInfo.userName `elem` skipHits) envInfosFiltered
                planning Migration $ forM_ skippedEnvInfos $
                    clearRestorePlan deployUser resolveNodeConnection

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
                            printProviderLine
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
                                    | MigrationHandoff.handoffSourceNode handoff /= prevNode -> do
                                        warn
                                            ( "Warning: ignoring stale migration recovery state for "
                                                <> envInfo.userName
                                                <> " from "
                                                <> MigrationHandoff.handoffSourceNode handoff
                                                <> "; current source is "
                                                <> prevNode
                                            )
                                        planning Migration $ UserLifecycle.clearMigrationHandoffOnNode
                                            userLifecycleOps
                                            envInfo.userName
                                            envInfo.uid
                                            envInfo.node
                                        pure False
                                    | otherwise -> do
                                        let sourceAccountPresent =
                                                (M.lookup prevNode observedNodeUsers >>= M.lookup envInfo.userName)
                                                    == Just envInfo.uid
                                        if not sourceAccountPresent
                                            then do
                                                printProviderLine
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
                                                        printProviderLine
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
                            snap <- runMigrationBackup deployUser resolveNodeConnection envInfo prevNode backupName
                            pure (backupName, snap)
                        writeRestorePlan deployUser resolveNodeConnection envInfo prevNode snapshots
                        let snapshotPairs = map (\(name, sid) -> name <> "=" <> sid) snapshots
                        printProviderLine ("Prepared restore data for " <> envInfo.userName <> " (snapshots: " <> T.intercalate ", " snapshotPairs <> ")")

                ignoredMigrationFailures <-
                    if null migrationsToRun
                        then do
                            printProviderLine "No migration backups required"
                            pure []
                        else do
                            printProviderLine ("Environments needing migration backups: " <> T.pack (show (length migrationsToRun)))
                            forM_ migrationsToRun $ \(envInfo, prevNode) -> do
                                let backups = T.intercalate ", " envInfo.migrateBackups
                                printProviderLine ("Migration backup for " <> envInfo.userName <> " from " <> prevNode <> " -> " <> envInfo.node <> " (" <> backups <> ")")
                            if ignoreMigrationErrors
                                then do
                                    failures <- fmap catMaybes $
                                        forM migrationsToRun $ \(envInfo, prevNode) -> do
                                            res <- attempt Migration $ runExceptT (runMigration (envInfo, prevNode))
                                            case res of
                                                Right _ -> pure Nothing
                                                Left err -> do
                                                    warn ("Warning: migration failed for " <> envInfo.userName <> ": " <> err)
                                                    pure (Just envInfo.userName)
                                    when (not (null failures)) $
                                        warn
                                            ( "Warning: keeping migration source nodes after ignored failures for "
                                                <> T.intercalate ", " failures
                                            )
                                    pure failures
                                else do
                                    planning Migration $ forM_ migrationsToRun runMigration
                                    pure []

                let preparedRestores = S.fromList
                        [ envInfo.userName
                        | (envInfo, _) <- migrationsToRun
                        , envInfo.userName `notElem` ignoredMigrationFailures
                        ]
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
                        record deployment nodeName "system" "running" "pending"
                        code <- activateSystem nodeName
                        if code == ExitSuccess then record deployment nodeName "system" "succeeded" "not required"
                            else record deployment nodeName "system" "failed" "not run"
                        pure code

                    activateSystem nodeName = do
                        let target = nodeName <> ".system"
                        let targetInstallable = deployProfilePathInstallableAt generatedFlake nodeName "system"
                        signRes <-
                            if S.member nodeName localPushSet
                                then case signingKeyInfo of
                                    Just keyInfo -> attempt Activation $ signInstallable keyInfo targetInstallable target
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
                                printProviderLine ("Running nix " <> T.unwords args)
                                res <- deployCommand args
                                when (res == ExitSuccess) $
                                    printProviderLine ("System deployment succeeded for " <> nodeName)
                                pure res

                let deployEnvironment envInfo = do
                        -- The restore plan is written outside the Nix store. Even an
                        -- unchanged profile must activate to process a fresh snapshot.
                        let resume = (envInfo.node, envInfo.userName) `S.member` resumableProfiles
                                && envInfo.userName `S.notMember` preparedRestores
                        outcome@(_, code) <- if resume then pure (envInfo.userName, ExitSuccess) else do
                            record deployment envInfo.node envInfo.userName "running" "pending"
                            activateEnvironment envInfo
                        if code == ExitSuccess then record deployment envInfo.node envInfo.userName "succeeded" "pending"
                            else record deployment envInfo.node envInfo.userName "failed" "not run"
                        pure outcome
                    activateEnvironment envInfo = do
                        let envName = envInfo.userName
                        let target = envInfo.node <> "." <> envInfo.userName
                        let targetInstallable = deployProfilePathInstallableAt generatedFlake envInfo.node envInfo.userName
                        let args = deployArgs generatedFlake True False (Just (envInfo.node, envInfo.userName))
                        signRes <-
                            if S.member envInfo.node localPushSet
                                then case signingKeyInfo of
                                    Just keyInfo -> attempt Activation $ signInstallable keyInfo targetInstallable target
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
                                    printProviderLine ("Environment activation succeeded for " <> envName <> " on " <> envInfo.node)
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
                            ensureEnvironmentDns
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
                                printProviderLine
                                    ( "Waiting for trusted HTTPS for "
                                        <> envInfo.userName
                                        <> " on the destination after the DNS change"
                                    )
                                unresolved <-
                                    TlsReadiness.waitForTrustedHttpsWith
                                        (\delaySeconds -> do
                                            printProviderLine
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
                    printProviderLine "--skip-verification is enabled; skipping post-deployment verification checks"

                let confirmEnvironment env = planning Publication (Gen.finalise deployment env.node env.userName)
                    verifyDeployedEnvironment envInfo = do
                        let envName = envInfo.userName
                        verification <- if skipVerification then pure (Right ())
                            else attempt Verification $ verifyEnvironmentHealth hostenvHostname envInfo (verificationSpecFor envName)
                        recordWith Gen.AwaitFinalisation deployment envInfo.node envName "succeeded"
                            (if skipVerification then "skipped" else either (const "failed") (const "passed") verification)
                        outcome <- liftIO (enforceVerification (verificationSpecFor envName) verification)
                        accepted <- either (\reason -> warn reason >> pure False) (const (pure True)) outcome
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
                                                    attempt Activation $ UserLifecycle.writeMigrationHandoffAccepted
                                                        userLifecycleOps
                                                        envInfo.userName
                                                        envInfo.uid
                                                        envInfo.node
                                                        sourceNode
                                                case handoffResult of
                                                    Right () -> pure (envResult, True, verificationFailure)
                                                    Left reason -> do
                                                        warn ("Environment " <> envName <> " was activated on " <> envInfo.node
                                                            <> ", but its migration could not continue. " <> reason)
                                                        pure ((envName, ExitFailure 1), False, verificationFailure)
                                            Nothing ->
                                                if envName `S.member` protectedSourceUsers
                                                    then pure (envResult, True, verificationFailure)
                                                    else do
                                                        dnsResult <- attempt Activation $ reconcileDnsAfterDeployment envInfo
                                                        case dnsResult of
                                                            Right () -> do
                                                                confirmEnvironment envInfo
                                                                printProviderLine ("Environment deployment succeeded for " <> envName <> " on " <> envInfo.node)
                                                                pure (envResult, True, verificationFailure)
                                                            Left err -> do
                                                                warn
                                                                    ( "Environment "
                                                                        <> envName
                                                                        <> " was activated on "
                                                                        <> envInfo.node
                                                                        <> ", but domain setup could not finish: "
                                                                        <> err
                                                                    )
                                                                pure ((envName, ExitFailure 1), False, verificationFailure)

                case (mHandoff, mRetirement) of
                  (Just handoff, _) -> case (targetNodes, envInfosFiltered) of
                    ([nodeName], [envInfo])
                        | nodeName == handoff.destination && null (retirementsForNode nodeName) -> do
                            systemCode <- deploySystemNode nodeName
                            unless (systemCode == ExitSuccess) (failedCommand systemCode)
                            staged <- attempt Activation $ installProviderHandoff (mkSshTarget deployUser (resolveNodeConnection nodeName)) envInfo handoff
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
                    unless (lookup profile managedIdentities == Just expectedUid &&
                        maybe True (== expectedUid) (M.lookup profile sourceUsers)) $
                        stop Activation ("The service account or its numeric user ID on " <> source <> " differs from the one saved in the provider repository. Compare the account with generated/plan.json and generated/state.json before removing it.")
                    unless (targetNodes == [source] && all ((== profile) . fst) (retirementsForNode source)) $
                        stop Activation ("Hostenv cannot remove the service account on " <> source <> " while that server has a deployment on hold or another account to remove. Check the deployment output and the plan before retrying.")
                    (verified, _) <- verifyDeployedEnvironment environment
                    unless verified $
                        stop Activation ("The health checks for " <> profile <> " on " <> destination <>
                            " failed. Correct the failures reported above before Hostenv removes the old account.")
                    attempt Verification (runExceptT (webhookDnsItems hostenvHostname envs environment hosts >>= verifyWebhookDns))
                        >>= either (stop Activation) pure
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
                    printProviderLine ("Removed the provider service account " <> profile <> " on " <> source <> ".")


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
                                                                                        attempt Activation $ ensureEnvironmentDns
                                                                                            deployDnsCache
                                                                                            mCfTokenOverride
                                                                                            mCfZoneOverride
                                                                                            plan
                                                                                            envInfo
                                                                                            managedItems
                                                                                    case result of
                                                                                        Left err -> pure (Just (userName <> ": " <> err))
                                                                                        Right () -> do
                                                                                            attempt Activation (waitForAuthoritativeDnsPropagation deployDnsCache managedItems) >>= \case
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
                                                                                    printProviderLine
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
                                                                                    confirmEnvironment envInfo
                                                                            forM_
                                                                                [ envInfo
                                                                                | (sourceNode, envInfo) <- completedMigrationHandoffs
                                                                                , sourceNode == nodeName
                                                                                ]
                                                                                $ \envInfo -> do
                                                                                    printProviderLine
                                                                                        ( "Clearing completed migration recovery state for "
                                                                                            <> envInfo.userName
                                                                                            <> " after reconciling source node "
                                                                                            <> nodeName
                                                                                        )
                                                                                    planning Migration $ finishEnvironmentMove envInfo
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
                    when deploymentFailures (stop Activation "One or more deployments failed.")

-- Profile-only deployments are for existing accounts. The full deploy
-- command handles placement, system profiles and environment migrations.
deployCommand :: [Text] -> Action ExitCode
deployCommand args = do
    (code, out, err) <- attempt Activation (Sh.procStrictWithErr "nix" args Sh.empty)
    liftIO $ do
        TIO.putStr out
        hFlush stdout
        TIO.hPutStr stderr err
    case code of
        ExitSuccess -> pure ()
        ExitFailure status -> do
            -- Keep the cause in the service report without printing the build output twice.
            recordDiagnostic (localCommandFailure "Deployment failed" ("nix" : args) code out err)
            printProviderErrLine ("Command failed with exit status " <> T.pack (show status) <> ": nix " <> T.unwords args)
    pure code

runDeployProfile :: Gen.Deployment -> Text -> Maybe Text -> Maybe Text -> Bool -> Action ()
runDeployProfile deployment profile expectedNode mSigningKeyPath dryRun = do
    unless (validProfileName profile && profile /= "system") $
        stop Activation "Specify an environment profile from generated/plan.json with --environment."
    unless (all validNodeName expectedNode) $
        stop Activation "Specify a node name from generated/plan.json with --expected-node."
    readPlan <- attempt Activation $ tryIOError (BL.readFile (deployment.store FP.</> Gen.plan))
    raw <- either (stop Activation . ("Could not read generated/plan.json. Review or regenerate the provider plan. " <>) . T.pack . show) pure readPlan
    plan <- either (stop Activation . ("Could not read generated/plan.json. " <>) . T.pack) pure (A.eitherDecode' raw)
    let env = lookupObj "environments" plan >>= KM.lookup (K.fromText profile)
    environment <- case env of
        Just value -> case A.fromJSON value :: A.Result EnvInfo of
            A.Success info | validNodeName info.node && info.userName == profile -> pure info
            _ -> throwE . Review $ ("The plan entry for " <> profile <> " needs a valid node and matching account. Review generated/plan.json and regenerate the plan.")
        Nothing -> throwE . Review $ ("Environment profile " <> profile <> " is missing from generated/plan.json. Review the plan and use an existing profile name.")
    let nodeName = environment.node
    forM_ expectedNode $ \expected ->
        unless (nodeName == expected) $
            throwE . Review $ ("Environment profile " <> profile <> " is assigned to " <> nodeName <> " in generated/plan.json. Expected " <> expected <> ". Review the plan before deploying.")
    if dryRun
        then printProviderLine ("Would deploy environment profile " <> profile <> " on " <> nodeName <> ".")
        else do
            printProviderLine ("Deploying environment profile " <> profile <> " on " <> nodeName <> ".")
            deployExistingProfile deployment plan environment mSigningKeyPath

-- deploy-rs uses the legacy per-user directory when it exists and
-- otherwise the account's XDG state directory. A matching link alone
-- cannot prove that an interrupted activation script ran to completion.
resumeVerification :: Gen.Deployment -> SshTarget -> Text -> Text -> Action Bool
resumeVerification deployment remote node target
    | null deployment.store = pure False
    | otherwise = do
        (_, saved) <- planning Activation (Gen.targetResult deployment.root node target)
        case saved of
            Just previous | Gen.unfinished previous -> do
                let installable = deployProfilePathInstallableAt deployment.reference node target
                    user = if target == "system" then "root" else target
                    inspect = T.unlines
                        [ "set -eu"
                        , "profiles=${NIX_STATE_DIR:-/nix/var/nix}/profiles"
                        , "if [ \"$1\" = system ]; then path=$profiles/system"
                        , "elif [ -d \"$profiles/per-user/$1\" ]; then path=$profiles/per-user/$1/$1"
                        , "else path=${XDG_STATE_HOME:-$HOME/.local/state}/nix/profiles/$1; fi"
                        , "if [ -L \"$path\" ]; then readlink -e -- \"$path\"; else echo absent; fi"
                        ]
                    failure reason = stop Activation ("Could not check the installed profile " <> target <> " on " <> node <>
                        ". Check the last deployment and SSH access before retrying. " <> T.strip reason)
                expected <- T.strip <$> planning Activation (ProjectUpdates.nix "."
                    ["eval","--raw","--no-update-lock-file","--no-write-lock-file",T.unpack installable <> ".outPath"])
                (code, out, err) <- attempt Activation $ runRemoteOutput remote
                    ["sudo","-n","-H","-u",user,"sh","-c",inspect,"hostenv-check-profile",target]
                unless (code == ExitSuccess && not (T.null (T.strip out))) (failure err)
                let same = previous.activation == "succeeded" && T.strip out == expected
                printProviderLine ("Checked the installed profile " <> target <> " on " <> node <>
                    if same then ". The previous activation succeeded and the expected profile is installed." else ". Activation is required.")
                pure same
            _ -> pure False

deployExistingProfile :: Gen.Deployment -> KM.KeyMap A.Value -> EnvInfo -> Maybe Text -> Action ()
deployExistingProfile deployment plan environment mSigningKeyPath = do
    host <- maybe (stop Activation "generated/plan.json is missing hostenvHostname. Regenerate the plan.") pure (lookupText "hostenvHostname" plan)
    let nodeName = environment.node
        profile = environment.userName
        flakeRef = deployment.reference
        target = nodeName <> "." <> profile
        path = deployProfilePathInstallableAt flakeRef nodeName profile
        resolveNode = nodeConnectionFor plan host
        user = PlanTransition.planDeployUser plan
        useRemote = nodeUsesRemoteBuild (planNodeRemoteBuild plan) nodeName
    -- Evaluation checks the accepted plan against its Tack pins before SSH.
    evaluated <- attempt Activation $ Sh.proc "nix" ["eval", "--raw", "--no-update-lock-file", "--no-write-lock-file", path <> ".drvPath"] Sh.empty
    unless (evaluated == ExitSuccess) (stop Activation ("Could not evaluate " <> target <> " in " <> flakeRef <> ". Review the Nix error above before retrying."))

    (code, out, err) <- attempt Activation $ runRemoteOutput (mkSshTarget user (resolveNode nodeName)) ["id", "-u", "--", profile]
    unless (code == ExitSuccess) $
        stop Activation ("Could not check the account for " <> profile <> " on " <> nodeName <> ". Check SSH access and whether the account exists. " <> T.strip err)
    unless (T.strip out == T.pack (show environment.uid)) $
        throwE . Review $ "The existing account UID differs from generated/plan.json. Review the placement and run a full deployment."

    key <- if useRemote then pure Nothing else Just <$> planning Activation (ensureSigningKeyInfo host mSigningKeyPath)
    forM_ key $ \signingKey ->
        unless (signingKey.publicKey `elem` planTrustedPublicKeys plan) $
            stop Activation "The local signing key is absent from provider.nixSigning.trustedPublicKeys. Configure a trusted key before deploying."
    preflight <- attempt Activation $ runNodeDeployPreflight resolveNode user nodeName (not useRemote) ((.publicKey) <$> key)
    forM_ preflight $ \failure -> do
        warn ("Preflight check failed on " <> failure.failureNode <> ". " <> failure.failureReason)
        printRemediationBlock failure.failureRemediation
        stop Activation "Check the deployment details before retrying."
    resume <- resumeVerification deployment (mkSshTarget user (resolveNode nodeName)) nodeName profile
    unless resume $ do
        forM_ key $ \signingKey -> do
            result <- attempt Activation $ signInstallable signingKey path target
            unless (result == ExitSuccess) (failedCommand result)
        record deployment nodeName profile "running" "pending"
        code <- deployCommand ["run", flakeRef <> "#deploy-rs", "--", "--checksigs", flakeRef <> "#" <> quoteDeployTarget nodeName profile]
        unless (code == ExitSuccess) $ do
            record deployment nodeName profile "failed" "not run"
            failedCommand code
    unless (null deployment.store) $ do
        record deployment nodeName profile "succeeded" "pending"
        let settings = fromMaybe KM.empty (lookupObj "environments" plan >>= lookupObj (K.fromText profile))
        spec <- either (stop Activation) pure (Verify.parseEnvVerificationSpec settings)
        verification <- attempt Verification $ verifyEnvironmentHealth host environment spec
        record deployment nodeName profile "succeeded" (either (const "failed") (const "passed") verification)
        liftIO (enforceVerification spec verification) >>= either (stop Verification) pure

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
    { publisher :: FilePath
    , identity :: Text
    , running :: Maybe D.Service
    } deriving Show

hosted :: (Text, Text) -> Maybe D.Service -> Provider
hosted (identifier, checkout) = Provider (T.unpack checkout) ("hosted " <> identifier <> " " <> checkout)

records :: Provider -> FilePath
records provider = provider.publisher FP.</> Gen.localRoot

bindProvider :: Provider -> IO (Either Text ())
bindProvider provider = runExceptT $ do
    Gen.checkRecords provider.publisher
    let root = records provider
    existing <- lift (Dir.doesDirectoryExist root)
    if existing then Gen.requireOwner root provider.identity else Gen.register root provider.identity

captureBaseline :: Provider -> IO (Either Text ())
captureBaseline provider = fmap (void . describe) $ perform $ locked provider.publisher $ do
    authorise provider
    planning Publication (Gen.rememberBaseline (records provider))
    pure Completed

reopen :: FilePath -> IO (Either Text Gen.Status)
reopen checkout = do
    result <- ProjectUpdates.withPlanLock checkout (runExceptT (Gen.reopen checkout))
    pure (result >>= id)

restore :: Provider -> String -> Bool -> IO Report
restore provider generation confirm = perform $ locked provider.publisher $ do
    authorise provider
    ctx <- planning Authority (Gen.beginAt provider.publisher (records provider) provider.identity True provider.running Gen.Publish)
    planning Publication (Gen.restore ctx checkCandidate generation confirm)
    pure Published

authorise :: Provider -> Action ()
authorise provider = do
    planning Authority $ do
        Gen.checkRecords provider.publisher
        Gen.requireOwner (records provider) provider.identity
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

data Change = Registration Text Text Text Text (Maybe Text) A.Object | ProjectPush Text | Configuration deriving (Eq, Show)

-- Export is restricted to a disposable checkout. Publication comes later,
-- after the installation has confirmed the Git revision.
proposal :: Provider -> FilePath -> Change -> IO Report
proposal provider checkout change = perform $ locked checkout $ do
    authorise provider
    owner <- planning Authority (Gen.canonical provider.publisher)
    directory <- planning Authority (Gen.canonical checkout)
    when (directory == owner) $ stop Authority "Prepare the proposal in a separate checkout."
    managed <- liftIO $ Dir.doesDirectoryExist (directory FP.</> Gen.localRoot)
    when managed $ stop Authority "Use a disposable checkout without an installation record for the preview."
    case change of
        Registration input host url path branch projects ->
            planning Planning (ensureProjectPin checkout input host url path branch projects)
        _ -> pure ()
    ctx <- planning Planning (Gen.beginAt checkout (records provider) provider.identity True provider.running Gen.Export)
    let update = case change of
            ProjectPush input -> Just (ProjectUpdates.WebhookUpdate input)
            _ -> Nothing
    targets <- preparePlan ctx update
    plan <- readPlanAt checkout
    case change of
        Registration input _ _ _ _ _ | KM.null (D.project input plan) ->
            stop Validation ("The proposed plan has no enabled environment for " <> input <> ". Check the project configuration.")
        _ -> pure ()
    lift $ modify' $ \p -> p{targets = targets}
    pure Previewed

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
            history <- Gen.results (records provider)
            let relevant r = r.node `elem` nodes && r.target /= "system" &&
                    KM.member (K.fromText r.target) plan.environments &&
                    not (KM.member (K.fromText r.target) (D.project input plan))
            forM [(r, path) | r <- history, relevant r, Just path <- [r.confirmed]] $ \(r, path) -> do
                previous <- ProjectUpdates.readBytes (path FP.</> Gen.plan) >>= either throwE pure . D.readPlan
                pins <- Gen.parse (path FP.</> ".tack/pins.lock.json")
                pure ((r.node, r.target), D.Inputs previous pins)
        _ -> pure []
    either throwE pure (D.retryAgainst confirmed input targets requested current)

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

select :: Gen.Context -> FilePath -> Bool -> Action Gen.Deployment
select ctx temp reuse = do
    selected <- if reuse then planning Validation (Gen.acceptedRequest ctx checkCandidate) else pure Nothing
    when (isNothing selected) (void (preparePlan ctx Nothing))
    store <- planning Publication (Gen.current ctx.root) >>= maybe (stop Publication "Check the selected generation before deploying.") pure
    deployment <- planning Publication (Gen.pin temp ctx.root store)
    pure (deployment :: Gen.Deployment){Gen.sourceDirectory = ctx.checkout}

apply :: Provider -> FilePath -> D.Targets -> Maybe Text -> [(Text,Text)] -> IO Report
apply provider checkout = applyFrom provider checkout Nothing

-- The service retains the authorised targets with the request. On an
-- exact retry only that store path may be used, even at the same commit.
applyGeneration :: Provider -> FilePath -> D.Targets -> Maybe Text -> [(Text,Text)] -> IO Report
applyGeneration provider store = applyFrom provider provider.publisher (Just store)

applyFrom :: Provider -> FilePath -> Maybe FilePath -> D.Targets -> Maybe Text -> [(Text,Text)] -> IO Report
applyFrom provider checkout expected targets key copies = perform $ withTemp $ \temp -> locked checkout $ do
    authoriseSource provider checkout
    when (isNothing expected) (planning Publication (Gen.rememberBaseline (records provider)))
    lift $ modify' $ \p -> p{targets = targets}
    base <- planning Planning (Gen.beginAt checkout (records provider) provider.identity True provider.running Gen.Publish)
    let scope = case targets of
            D.OneProfile name node -> Just (Gen.Profile name (Just node))
            D.Servers nodes -> Just (Gen.Nodes nodes)
            D.WholeFleet -> Just Gen.Fleet
            D.PublishOnly -> Nothing
        ctx = base{Gen.requested = scope}
    deployment <- case expected of
        Nothing -> select ctx temp True
        Just store -> do
            let held = stop Validation ("The requested generation " <> T.pack store <>
                    " is no longer selected at this provider revision. Review the selection and the saved request before retrying.")
            unless (base.selected == Just store) held
            accepted <- planning Validation (Gen.acceptedRequest ctx checkCandidate)
            unless (accepted == Just store) held
            pinned <- planning Publication (Gen.pin temp ctx.root store)
            pure (pinned :: Gen.Deployment){Gen.sourceDirectory = checkout}
    activate deployment targets key copies

activate :: Gen.Deployment -> D.Targets -> Maybe Text -> [(Text,Text)] -> Action Outcome
activate deployment targets key copies = do
    lift $ modify' $ \p -> p{targets = targets, generation = Just deployment.store}
    let deploy node = runDeploy deployment node Nothing Nothing key False False [] [] copies False False Nothing Nothing
    case targets of
        D.PublishOnly -> pure Published
        D.OneProfile name node -> runDeployProfile deployment name (Just node) key False >> pure (Deployed targets)
        D.WholeFleet -> deploy Nothing >> pure (Deployed targets)
        D.Servers nodes -> mapM_ (deploy . Just) nodes >> pure (Deployed targets)

data Handoff = Prepare Text (Maybe Text) | Cutover Text Bool | Retire Text Text Text Text [Text]

handoff :: Provider -> FilePath -> Handoff -> IO Report
handoff provider checkout request = perform $ withTemp $ \temp -> locked checkout $ do
    authoriseSource provider checkout
    let freeze = planning Validation (Gen.handoffAt temp (records provider) checkout)
        ticket path = attempt Validation (readProviderHandoff path) >>= either (stop Validation) pure
    case request of
        Prepare path key -> do
            move <- ticket path
            deployment <- freeze
            runDeploy deployment (Just move.destination) Nothing Nothing key False False [move.profile] [] [] False False (Just move) Nothing
        Cutover path verifyOnly -> do
            move <- ticket path
            planning Verification (ExceptT (cutoverProviderHandoff checkout move Nothing Nothing verifyOnly))
        Retire revision profile source destination hosts -> do
            deployment <- freeze
            runDeploy deployment (Just source) Nothing Nothing Nothing False False [] [] [] False False Nothing
                (Just (ProviderSourceRetirement revision profile source destination hosts))
    pure Completed

runLocal :: Command -> IO Report
runLocal cmd = perform $ case cmd of
    CmdPlan dryRun updates webhookProject -> locked "." $ do
        update <- case (updates, webhookProject) of
            (Just [input], Just project) | input == project && not dryRun ->
                pure (Just (ProjectUpdates.WebhookUpdate project))
            (_, Just _) -> stop Planning "Use --webhook-project with a single matching --update-projects input and without --dry-run."
            (Just requested, Nothing) -> pure (Just (ProjectUpdates.ManualUpdate dryRun requested))
            (Nothing, Nothing) -> pure Nothing
        ctx <- planning Authority (Gen.begin (if dryRun then Gen.Preview else Gen.Publish))
        targets <- preparePlan ctx update
        lift $ modify' $ \p -> p{targets = targets}
        pure (if dryRun then Previewed else Published)
    CmdInitialise adopt -> locked "." (planning Authority (Gen.initialise adopt)) >> pure Completed
    CmdRecover archive confirm unmanaged -> locked "." (planning Planning (Recovery.recover planTransitionOps checkCandidate archive confirm unmanaged)) >> pure Completed
    CmdRepair number confirm -> locked "." (planning Publication (Gen.repair number confirm)) >> pure Completed
    CmdRestore number confirm -> locked "." $ do
        ctx <- planning Authority (Gen.begin Gen.Publish)
        planning Publication (Gen.restore ctx checkCandidate number confirm)
        pure Published
    CmdPrepare -> locked "." $ do
        ctx <- planning Authority (Gen.begin Gen.Prepare)
        void (preparePlan ctx Nothing)
        pure Previewed
    CmdRequest generation command -> runRequest generation command
    CmdMigrateTack importOnly mode -> do
        (result, messages) <- attempt Migration $ Dir.getCurrentDirectory >>= TackMigration.migrate importOnly (mode == PreviewTack)
        mapM_ printProviderErrLine messages
        migration <- either (stop Migration) pure result
        pure (Migrated migration)
    CmdCutoverProviderHandoff file mTok mZone verifyOnly -> do
        provider <- liftIO (Dir.doesFileExist "flake.nix")
        when provider $ planning Authority (Gen.installation >>= uncurry Gen.requireOwner)
        ticket <- attempt Validation (readProviderHandoff file) >>= either (stop Validation) pure
        planning Verification (ExceptT (cutoverProviderHandoff "." ticket mTok mZone verifyOnly))
        pure Completed
    CmdRetireProviderSource revision profile source destination forceRemoteBuild hosts -> do
        unless (T.length revision `elem` [40, 64] && T.all isHexDigit revision &&
            validProfileName profile && all validNodeName [source, destination]) $
            stop Validation "Copy the full commit ID, the service account name and both server names from the move notice on Projects."
        withTemp $ \temp -> do
            provider <- liftIO (Dir.doesFileExist "flake.nix")
            deployment <- if provider then locked "." (planning Validation (Gen.handoff temp)) else pure Gen.standalone
            runDeploy deployment (Just source) Nothing Nothing Nothing forceRemoteBuild False [] [] [] False False Nothing
                (Just (ProviderSourceRetirement revision profile source destination hosts))
            pure Completed

scopeTargets :: Gen.Deployment -> Gen.Scope -> Action D.Targets
scopeTargets _ Gen.Fleet = pure D.WholeFleet
scopeTargets _ (Gen.Nodes nodes) = pure (D.Servers nodes)
scopeTargets deployment (Gen.Profile name expected) = do
    raw <- planning Validation (ProjectUpdates.readBytes (deployment.store FP.</> Gen.plan))
    root <- either (stop Validation . T.pack) pure (A.eitherDecode' raw)
    node <- maybe (throwE (Review ("Environment profile " <> name <> " is missing from generated/plan.json. Review the plan and use an existing profile name."))) pure
        (lookupObj "environments" root >>= lookupObj (K.fromText name) >>= lookupText "node")
    pure (D.OneProfile name (fromMaybe node expected))

runRequest :: Maybe String -> DeploymentCommand -> Action Outcome
runRequest generation command = withTemp $ \temp -> do
    let (scope, dry, special) = case command of
            CmdDeployProfile profile expected _ preview -> (Gen.Profile profile expected, preview, False)
            CmdDeploy {node = node, dryRun = preview, prepareProviderHandoff = ticket} ->
                (maybe Gen.Fleet (Gen.Nodes . NE.singleton) node, preview, isJust ticket)
    when (isJust generation && (dry || special)) $
        stop Validation "Deploy a saved generation from the provider checkout without --dry-run or handoff options."
    provider <- liftIO $ Dir.doesFileExist "flake.nix"
    managed <- liftIO $ Dir.doesDirectoryExist Gen.localRoot
    when (managed && not provider) $
        stop Activation "Restore the provider flake.nix before deploying from this installation."
    selection <- if special && provider then Just <$> locked "." (planning Authority (Gen.handoff temp)) else if not provider
        then if isJust generation then stop Validation "Deploy a saved generation from the provider directory containing flake.nix."
            else pure (Just Gen.standalone)
        else locked "." $ do
            base <- planning Authority (Gen.begin (if dry then Gen.Preview else Gen.Publish))
            let ctx = base{Gen.requested = Just scope}
            case generation of
                Just name -> Just <$> planning Publication (Gen.accept ctx checkCandidate name >>= Gen.pin temp ctx.root)
                Nothing | dry -> preparePlan ctx Nothing >> pure Nothing
                        | otherwise -> Just <$> select ctx temp False
    case selection of
        Nothing -> pure Previewed
        Just deployment -> do
            targets <- scopeTargets deployment scope
            lift $ modify' $ \p -> p{targets = targets, generation = Just deployment.store}
            case command of
                CmdDeployProfile profile expected key preview -> runDeployProfile deployment profile expected key preview
                CmdDeploy mNode mTok mZone forceRemoteBuild skipVerification skipMigrations migrationSources copies ignoreMigrationErrors mTicket mSigningKeyPath dryRun ->
                    case mTicket of
                        Nothing ->
                            runDeploy deployment mNode mTok mZone mSigningKeyPath forceRemoteBuild skipVerification skipMigrations migrationSources copies ignoreMigrationErrors dryRun Nothing Nothing
                        Just file -> do
                            result <- attempt Validation $ readProviderHandoff file
                            case result of
                                Left err -> stop Validation err
                                Right _
                                    | skipVerification ->
                                        stop Validation "Omit --skip-verification when preparing a provider service move."
                                Right handoff
                                    | maybe True (== handoff.destination) mNode
                                    , null skipMigrations, null migrationSources, null copies, not ignoreMigrationErrors ->
                                        runDeploy deployment (Just handoff.destination) mTok mZone mSigningKeyPath forceRemoteBuild False [handoff.profile] [] [] False dryRun (Just handoff) Nothing
                                Right _ -> stop Validation "Use the new server named in the ticket for this move and omit the migration options."
            pure (if dry then Previewed else Deployed targets)

describe :: Report -> Either Text Progress
describe (Report (Held problem) details) = Left (T.unlines (problemText problem : details.diagnostics))
describe (Report _ details) = Right details

repairProfile :: Provider -> IO Report
repairProfile provider = perform $ locked provider.publisher $ do
    authorise provider
    void (planning Publication (Gen.repairProfile (records provider)))
    pure Completed

checkAuthority :: Provider -> IO (Either Text ())
checkAuthority provider = fmap (void . describe) (perform (authorise provider >> pure Completed))

-- Read the owner's accepted revision even if a fleet deployment has not
-- yet advanced its working copy.
acceptedRevision :: Provider -> IO (Either Text (Maybe Text))
acceptedRevision provider = runExceptT $ do
    selected <- Gen.current (records provider)
    Gen.providerRevision selected
