{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- hostenv-provider CLI: plan | deploy

import Control.Concurrent (threadDelay)
import Control.Exception (ErrorCall(..), IOException, SomeException, displayException, finally, try)
import Control.Exception qualified as E
import Control.Monad (forM, forM_, unless, void, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT, throwE)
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
import Data.List ((\\), partition)
import Data.Map.Strict qualified as M
import Data.Maybe (catMaybes, fromMaybe, isNothing, listToMaybe, mapMaybe)
import Data.Set qualified as S
import Data.String (fromString)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Conversions (convertText)
import Data.Text.Encoding qualified as TE
import Data.Text.IO qualified as TIO
import Distribution.Compat.Prelude qualified as Sh
import Hostenv.Provider.DeployGuidance (FlakeKeyStatus (..), localTrustSetupLines, remoteNodeTrustLines)
import Hostenv.Provider.DeployPreflight qualified as Preflight
import Hostenv.Provider.DeployVerification (NodeConnection (..), nodeConnectionFor)
import Hostenv.Provider.DeployVerification qualified as Verify
import Hostenv.Provider.EnvironmentState qualified as EnvironmentState
import Hostenv.Provider.Migration.Import qualified as TackMigration
import Hostenv.Provider.MigrationHandoff qualified as MigrationHandoff
import Hostenv.Provider.PlanTransition qualified as PlanTransition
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
import Options.Applicative qualified as OA
import System.Directory qualified as Dir
import System.Environment qualified as Env
import System.Exit (ExitCode (..), exitFailure)
import System.FilePath qualified as FP
import System.IO.Error (ioeGetErrorString, ioeGetFileName, tryIOError)
import System.IO (hClose, hFlush, openBinaryTempFile, openTempFile, stderr, stdout)
import System.Process (readProcessWithExitCode)
import System.Posix.Files (fileMode, fileOwner, getSymbolicLinkStatus, isRegularFile)
import System.Posix.User (getEffectiveUserID)
import Turtle (FilePath, (<|>))
import Turtle qualified as Sh
import Prelude hiding (FilePath)

-- -------- CLI --------
data Command
    = CmdPlan {dryRun :: Bool, projectUpdates :: Maybe [Text], webhookProject :: Maybe Text}
    | CmdMigrateTack Bool TackMigrationMode
    | CmdDeploy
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
    | CmdCutoverProviderHandoff Text (Maybe Text) (Maybe Text) Bool
    | CmdRetireProviderSource Text Text Text Text Bool [Text]

data TackMigrationMode = PreviewTack | ApplyTack | ApplyTackJson
    deriving (Eq)

data CLI = CLI {cliCmd :: Command}

nodeOpt :: OA.Parser (Maybe Text)
nodeOpt =
    OA.optional . fmap T.pack $
        OA.strOption
            ( OA.long "node"
                <> OA.short 'n'
                <> OA.metavar "NODE"
                <> OA.help "Deploy only to this node"
            )

tokenOpt :: OA.Parser (Maybe Text)
tokenOpt = OA.optional . fmap T.pack $ OA.strOption (OA.long "cf-token" <> OA.metavar "TOKEN" <> OA.help "Cloudflare API token (overrides CF_API_TOKEN)")

zoneOpt :: OA.Parser (Maybe Text)
zoneOpt = OA.optional . fmap T.pack $ OA.strOption (OA.long "cf-zone" <> OA.metavar "ZONE" <> OA.help "Cloudflare zone ID (overrides CF_ZONE_ID)")

dryRunOpt :: OA.Parser Bool
dryRunOpt =
    OA.switch
        ( OA.long "dry-run"
            <> OA.help "Preview changes without changing generated files or remote systems"
        )

skipMigrationsOpt :: OA.Parser [Text]
skipMigrationsOpt =
    OA.many . fmap T.pack $
        OA.strOption
            ( OA.long "skip-migrations"
                <> OA.metavar "ENV"
                <> OA.help "Skip migration for an environment (may be repeated)"
            )

signingKeyFileOpt :: OA.Parser (Maybe Text)
signingKeyFileOpt =
    OA.optional . fmap T.pack $
        OA.strOption
            ( OA.long "signing-key-file"
                <> OA.metavar "PATH"
                <> OA.help "Path to the Nix secret signing key (defaults to HOSTENV_SIGNING_KEY_FILE or secrets/signing/secret.key)"
            )

remoteBuildOpt :: OA.Parser Bool
remoteBuildOpt =
    OA.switch
        ( OA.long "remote-build"
            <> OA.help "Build all deployment targets on their remote nodes"
        )

skipVerificationOpt :: OA.Parser Bool
skipVerificationOpt =
    OA.switch
        ( OA.long "skip-verification"
            <> OA.help "Skip post-deployment verification checks"
        )

ignoreMigrationErrorsOpt :: OA.Parser Bool
ignoreMigrationErrorsOpt =
    OA.switch
        ( OA.long "ignore-migration-errors"
            <> OA.help "Continue after migration errors; destination data may be stale"
        )

migrationSourceOpt :: OA.Parser [Text]
migrationSourceOpt =
    OA.many . fmap T.pack $
        OA.strOption
            ( OA.long "migration-source"
                <> OA.metavar "ENV=NODE"
                <> OA.help "Set the migration source node for an environment (may be repeated)"
            )

cliParser :: OA.Parser CLI
cliParser =
    CLI
        <$> OA.hsubparser
            ( OA.command "plan" (OA.info (CmdPlan <$> dryRunOpt <*> updateProjectsOpt <*> webhookProjectOpt) (OA.progDesc "Generate the provider plan, state, and deployment flake"))
                <> OA.command "migrate-tack" (OA.info migrateTackParser (OA.progDesc "Convert this provider checkout to Tack"))
                <> OA.command "deploy" (OA.info deployParser (OA.progDesc "Deploy the fleet, one node or one existing environment"))
                <> OA.command "cutover-provider-handoff" (OA.info cutoverParser (OA.progDesc "Point the webhook hostnames at the new server"))
                <> OA.command "retire-provider-source" (OA.info retirementParser (OA.progDesc "Remove the old provider service account after a move"))
            )
  where
    cutoverParser =
        CmdCutoverProviderHandoff
            <$> (T.pack <$> OA.strOption (OA.long "ticket" <> OA.metavar "FILE"))
            <*> tokenOpt <*> zoneOpt
            <*> OA.switch (OA.long "verify-only" <> OA.help "Check the current webhook targets without changing DNS")
    retirementParser =
        CmdRetireProviderSource <$> argument "REVISION" <*> argument "PROFILE" <*> argument "SOURCE" <*> argument "DESTINATION" <*> remoteBuildOpt
            <*> OA.some (T.pack <$> OA.strOption (OA.long "webhook-host" <> OA.metavar "HOST"))
    argument name = T.pack <$> OA.strArgument (OA.metavar name)

migrateTackParser :: OA.Parser Command
migrateTackParser =
    CmdMigrateTack
        <$> OA.switch (OA.long "import-only" <> OA.help "Import the pins so you can convert a custom flake.nix yourself")
        <*> ( OA.flag' PreviewTack (OA.long "dry-run" <> OA.help "Show a diff without changing this checkout")
                <|> OA.flag' ApplyTackJson (OA.long "json" <> OA.internal)
                <|> pure ApplyTack
            )

deployParser :: OA.Parser Command
deployParser =
    ( (CmdDeployProfile <$> environmentOpt <*> OA.optional expectedNodeOpt)
        <|> (CmdDeploy <$> nodeOpt <*> tokenOpt <*> zoneOpt <*> remoteBuildOpt <*> skipVerificationOpt <*> skipMigrationsOpt <*> migrationSourceOpt <*> OA.many cancelledCopyOpt <*> ignoreMigrationErrorsOpt
                <*> OA.optional (T.pack <$> OA.strOption (OA.long "prepare-provider-handoff" <> OA.metavar "TICKET" <> OA.internal)))
    )
        <*> signingKeyFileOpt
        <*> dryRunOpt
  where
    cancelledCopyOpt = OA.option (OA.eitherReader parseCopy) (OA.long "cancelled-handoff" <> OA.internal)
    parseCopy raw = case parseMigrationSource (T.pack raw) of
        Just pair@(profile, node) | validProfileName profile && validNodeName node -> Right pair
        _ -> Left "Use --cancelled-handoff PROFILE=NODE with the service account and cancelled destination from the move notice."
    expectedNodeOpt =
        T.pack <$> OA.strOption
            (OA.long "expected-node" <> OA.metavar "NODE" <> OA.help "With --environment, require the profile to be assigned to this node")

environmentOpt :: OA.Parser Text
environmentOpt =
    T.pack <$> OA.strOption
        (OA.long "environment" <> OA.metavar "PROFILE" <> OA.help "Deploy this existing environment profile on its assigned node")

updateProjectsOpt :: OA.Parser (Maybe [Text])
updateProjectsOpt =
    OA.optional $
        OA.flag' () (OA.long "update-projects" <> OA.help "Try each project update separately. Optionally list provider input names.")
            *> OA.many (T.pack <$> OA.strArgument (OA.metavar "INPUT..."))

webhookProjectOpt :: OA.Parser (Maybe Text)
webhookProjectOpt =
    OA.optional (T.pack <$> OA.strOption (OA.long "webhook-project" <> OA.internal))

cliOpts :: OA.ParserInfo CLI
cliOpts =
    OA.info
        (cliParser OA.<**> OA.helper)
        ( OA.fullDesc
            <> OA.header "hostenv-provider"
        )

-- -------- Shared helpers --------
tryAny :: IO a -> IO (Either SomeException a)
tryAny = try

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

prettyJson :: BL.ByteString -> IO BL.ByteString
prettyJson raw = do
    (code, out, err) <- readProcessWithExitCode "jq" ["-S", "."] (T.unpack (TE.decodeUtf8 (BL.toStrict raw)))
    case code of
        ExitSuccess -> pure (BL.fromStrict (TE.encodeUtf8 (T.pack out)))
        ExitFailure c ->
            error ("jq failed while formatting JSON (exit " <> show c <> "): " <> err)

withSameDirectoryTempFile :: Text -> BL.ByteString -> (String -> IO a) -> IO a
withSameDirectoryTempFile destination content action = do
    let destinationPath = T.unpack destination
    let directory = FP.takeDirectory destinationPath
    let template = "." <> FP.takeFileName destinationPath <> ".tmp-"
    Dir.createDirectoryIfMissing True directory
    (tmpPath, handle) <- openBinaryTempFile directory template
    let cleanup = do
            _ <- tryAny (hClose handle)
            _ <- tryAny (Dir.removeFile tmpPath)
            pure ()
    (do
        BL.hPut handle content
        hClose handle
        action tmpPath
      )
        `finally` cleanup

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

printUnifiedDiff :: Text -> BL.ByteString -> BL.ByteString -> IO Bool
printUnifiedDiff path oldContent newContent =
    withTempBytesFile "hostenv-provider-old-XXXXXX.json" oldContent $ \oldPath ->
        withTempBytesFile "hostenv-provider-new-XXXXXX.json" newContent $ \newPath -> do
            let oldLabel = T.unpack (path <> " (current)")
            let newLabel = T.unpack (path <> " (proposed)")
            (code, out, err) <- readProcessWithExitCode "diff" ["-u", "--label", oldLabel, "--label", newLabel, oldPath, newPath] ""
            case code of
                ExitSuccess -> pure False
                ExitFailure 1 -> do
                    BLC.putStr (BLC.pack out)
                    pure True
                ExitFailure c -> do
                    printProviderErrLine ("Warning: could not render diff for " <> path <> " (exit " <> T.pack (show c) <> ")")
                    when (not (null err)) $
                        printProviderErrLine ("diff error output: " <> T.pack err)
                    pure True

printDiffAgainstFile :: Text -> BL.ByteString -> IO Bool
printDiffAgainstFile path proposedPretty = do
    pathExists <- Dir.doesFileExist (T.unpack path)
    if not pathExists
        then do
            printProviderLine ("Dry run: " <> path <> " does not exist; generated content would be:")
            BLC.putStr proposedPretty
            pure True
        else do
            currentRaw <- BL.readFile (T.unpack path)
            currentPrettyResult <- tryAny (prettyJson currentRaw)
            case currentPrettyResult of
                Right currentPretty ->
                    if currentPretty == proposedPretty
                        then do
                            printProviderLine ("Dry run: no changes for " <> path)
                            pure False
                        else printUnifiedDiff path currentPretty proposedPretty
                Left _ -> do
                    printProviderLine
                        ( "Dry run: current "
                            <> path
                            <> " is not valid JSON; showing raw current content against the proposed plan"
                        )
                    printUnifiedDiff path currentRaw proposedPretty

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

checkCandidateHealthChecks :: BL.ByteString -> IO ()
checkCandidateHealthChecks planRaw =
    case A.eitherDecode' planRaw >>= parseEither (A.withObject "provider plan" (.: "environments")) of
        Left reason -> do
            printProviderErrLine ("Could not read environments in the generated plan. " <> T.pack reason)
            Sh.exitWith (ExitFailure 1)
        Right environments -> do
            let (warnings, errors) = healthDiagnostics environments
            mapM_ printProviderErrLine (warnings <> errors)
            unless (null errors) $ do
                printProviderErrLine "Plan rejected before publishing generated files. See 'Fix a rejected health check' in docs/provider-reference.md."
                Sh.exitWith (ExitFailure 1)

validateCandidate :: Text -> Text -> BL.ByteString -> IO (Either Text ())
validateCandidate plan state candidate = do
    result <- tryIOError (PlanTransition.validatePlanTransition planTransitionOps plan state candidate)
    pure (either (Left . fileFailure) id result)

projectUpdateOps :: ProjectUpdates.Ops
projectUpdateOps =
    ProjectUpdates.Ops
        { checkHealth = healthDiagnostics
        , validatePlan = validateCandidate "generated/plan.json" "generated/state.json"
        , formatPlan = prettyJson
        , previewFile = \path candidate -> do
            _ <- printDiffAgainstFile path candidate
            pure ()
        , report = printProviderLine
        , reportError = printProviderErrLine
        }

runPlan :: Bool -> IO (Either ProjectUpdates.UpdateError [Text])
runPlan dryRun = do
    let dest = "generated" :: Text
    let planDest = dest <> "/plan.json"
    let stateDest = dest <> "/state.json"
    let flakeDest = dest <> "/flake.nix"

    unless dryRun $ do
        previousPlanExists <- Dir.doesFileExist (T.unpack planDest)
        stateExists <- Sh.testfile (fromString (T.unpack stateDest))
        when (previousPlanExists && not stateExists) $ do
            printProviderErrLine (stateDest <> " is missing while " <> planDest <> " already exists. Restore " <> stateDest <> " from version control before running plan.")
            Sh.exitWith (ExitFailure 1)

    system <- nixEvalRaw ["eval", "--impure", "--raw", "--expr", "builtins.currentSystem"]
    let planAttrBase = ".#lib.provider.planPaths." <> T.strip system
    planSource <- nixBuildPath (planAttrBase <> ".plan")

    planRaw <- BL.readFile (T.unpack planSource)
    checkCandidateHealthChecks planRaw
    planPretty <- prettyJson planRaw
    validateCandidate planDest stateDest planPretty >>= either (profileDeployFailure 1) pure
    if dryRun
        then do
            _ <- printDiffAgainstFile planDest planPretty
            printProviderLine "Dry run: generated/plan.json was not modified"
            pure (Right [])
        else
            withSameDirectoryTempFile planDest planPretty $ \candidatePlanPath -> do
                stateSource <- nixBuildPath (planAttrBase <> ".state")
                flakeSource <- nixBuildPath (planAttrBase <> ".flake")

                stateRaw <- BL.readFile (T.unpack stateSource)
                BL.writeFile (T.unpack stateDest) stateRaw

                flakeRaw <- BL.readFile (T.unpack flakeSource)
                BL.writeFile (T.unpack flakeDest) flakeRaw

                -- Publish the validated plan last. candidatePlanPath lives in
                -- generated/, so POSIX rename replaces plan.json atomically.
                Dir.renameFile candidatePlanPath (T.unpack planDest)

                runExceptT $ do
                    publish "git" ["add", dest]
                        "Git could not stage the generated files. Hostenv did not run the lock file update."
                    publish "nix" (nixCommonArgs ++ ["flake", "update", "--flake", "./" <> dest])
                        "Nix could not update generated/flake.lock. Git already staged the generated files. The lock file may have changed since then."
                    publish "git" ["add", dest]
                        "Git could not stage the generated files after Nix updated generated/flake.lock. The index may still contain the previous lock file."
                    lift $ BLC.putStrLn ("✅ Infrastructure configuration written to " <> BLC.pack (T.unpack dest))
                    pure []
  where
    publish command args stage = do
        result <- lift $ tryIOError (Sh.proc command args Sh.empty)
        let failed detail = throwE $ ProjectUpdates.UpdateFailed $
                stage <> " " <> detail <>
                " Hostenv wrote generated/plan.json, generated/state.json and generated/flake.nix." <>
                " Before retrying, run 'git status --short -- generated', 'git diff -- generated' and 'git diff --cached -- generated' to review the working tree and index."
        case result of
            Left err -> failed (command <> " failed (" <> T.pack (ioeGetErrorString err) <> ").")
            Right (ExitFailure code) -> failed (command <> " exited with status " <> T.pack (show code) <> ".")
            Right ExitSuccess -> pure ()

    nixCommonArgs :: [Text]
    nixCommonArgs = ["--extra-experimental-features", "nix-command flakes"]

    nixEvalRaw :: [Text] -> IO Text
    nixEvalRaw args = T.strip <$> Sh.strict (Sh.inproc "nix" (nixCommonArgs ++ args) Sh.empty)

    nixBuildPath :: Text -> IO Text
    nixBuildPath attr =
        T.strip <$> Sh.strict (Sh.inproc "nix" (nixCommonArgs ++ ["build", "--no-link", "--print-out-paths", attr]) Sh.empty)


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

runRemoteScriptStrict :: SshTarget -> Text -> IO Text
runRemoteScriptStrict target script = do
    let runner =
            "tmp=$(mktemp /tmp/hostenv-provider-XXXXXX.sh); "
                <> "cat > \"$tmp\"; "
                <> "bash \"$tmp\"; "
                <> "status=$?; "
                <> "rm -f \"$tmp\"; "
                <> "exit $status"
    let sshArgs = ["-o", "BatchMode=yes"] ++ target.targetSshOpts ++ [target.targetUserHost, runner]
    (code, out, err) <- readProcessWithExitCode "ssh" (map T.unpack sshArgs) (T.unpack script)
    case code of
        ExitSuccess -> pure (T.pack out)
        ExitFailure c ->
            error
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

runRemoteStrict :: SshTarget -> [Text] -> IO Text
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
        { makeUserLifecycleOps = mkUserLifecycleOps
        , printLine = printProviderErrLine
        }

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

convertSecretToPublic :: Text -> IO Text
convertSecretToPublic secret = do
    (code, out, err) <- readProcessWithExitCode "nix" ["key", "convert-secret-to-public"] (T.unpack secret <> "\n")
    case code of
        ExitSuccess ->
            let pub = T.strip (T.pack out)
             in if T.null pub
                    then error "Could not derive the public signing key because Nix returned no output"
                    else pure pub
        ExitFailure _ ->
            error (T.unpack (localCommandFailure "Could not derive the public signing key" ["nix", "key", "convert-secret-to-public"] code (T.pack out) (T.pack err)))

chmodPath :: Text -> Text -> IO ()
chmodPath mode path = do
    (code, out, err) <- readProcessWithExitCode "chmod" [T.unpack mode, T.unpack path] ""
    case code of
        ExitSuccess -> pure ()
        ExitFailure _ ->
            error (T.unpack (localCommandFailure "Could not set file permissions" ["chmod", mode, path] code (T.pack out) (T.pack err)))

ensureSigningKeyInfo :: Text -> Maybe Text -> IO SigningKeyInfo
ensureSigningKeyInfo hostenvHostname mKeyPath = do
    keyPath <- resolveSigningKeyPath mKeyPath
    let keyPathS = T.unpack keyPath
    let keyDirS = FP.takeDirectory keyPathS
    let pubPathS = keyDirS FP.</> "public.key"
    let pubPath = T.pack pubPathS
    keyExists <- Dir.doesFileExist keyPathS
    if keyExists
        then do
            secret <- T.strip . T.pack <$> readFile keyPathS
            when (T.null secret) $
                error ("Signing key exists but is empty: " <> keyPathS)
            pub <- convertSecretToPublic secret
            Dir.createDirectoryIfMissing True keyDirS
            sidecarRes <- try (writeFile pubPathS (T.unpack pub <> "\n") >> chmodPath "0644" pubPath) :: IO (Either SomeException ())
            case sidecarRes of
                Left err ->
                    printProviderErrLine ("Warning: could not update the public key file at " <> pubPath <> ": " <> commandFailure err)
                Right _ -> pure ()
            pure
                SigningKeyInfo
                    { secretKeyPath = keyPath
                    , publicKeyPath = pubPath
                    , publicKey = pub
                    , wasGenerated = False
                    }
        else do
            Dir.createDirectoryIfMissing True keyDirS
            when (keyDirS /= "." && keyDirS /= "") $
                chmodPath "0700" (T.pack keyDirS)
            let keyName = signingKeyNameFor hostenvHostname
            let generateArgs = ["key", "generate-secret", "--key-name", keyName]
            (genCode, genOut, genErr) <- readProcessWithExitCode "nix" (map T.unpack generateArgs) ""
            case genCode of
                ExitFailure _ ->
                    error (T.unpack (localCommandFailure "Could not generate the signing key" ("nix" : generateArgs) genCode (T.pack genOut) (T.pack genErr)))
                ExitSuccess -> do
                    let secret = T.strip (T.pack genOut)
                    when (T.null secret) $
                        error "Generated signing key is empty"
                    writeFile keyPathS (T.unpack secret <> "\n")
                    chmodPath "0600" keyPath
                    pub <- convertSecretToPublic secret
                    writeFile pubPathS (T.unpack pub <> "\n")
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

printProviderLine :: Text -> IO ()
printProviderLine line =
    BLC.putStrLn (BLC.pack (T.unpack line))

printProviderErrLine :: Text -> IO ()
printProviderErrLine line =
    BLC.hPutStrLn stderr (BLC.pack (T.unpack line))

sentenceCase :: Text -> Text
sentenceCase value =
    case T.uncons value of
        Nothing -> value
        Just (first, rest) -> T.cons (toUpper first) rest

printProviderLines :: [Text] -> IO ()
printProviderLines =
    mapM_ printProviderErrLine

printRemediationBlock :: [Text] -> IO ()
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

runMigrationBackup :: Text -> (Text -> NodeConnection) -> EnvInfo -> Text -> Text -> IO Text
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
                            else error ("Migration backup unit " <> T.unpack (unitFor backupName) <> " was not found, and fallback unit " <> T.unpack (unitFor baseName) <> " was also missing.")
                    Nothing -> error ("Migration backup unit was not found: " <> T.unpack (unitFor backupName))
    effectiveName <- chooseBackupName
    let unit = unitFor effectiveName
    let startCmd =
            "set -euo pipefail; "
                <> userBusPrefix
                <> "systemctl --user start --wait "
                <> unit
    startExit <- runRemote sourceTarget (sudoArgs startCmd)
    case startExit of
        ExitSuccess -> pure ()
        ExitFailure code -> error ("Migration backup failed for " <> T.unpack envInfo.userName <> ":" <> T.unpack backupName <> " (exit " <> show code <> ")")

    let wrapperPath = "~/.local/bin/restic-" <> effectiveName
    let wrapperCheckCmd = "test -x " <> wrapperPath
    wrapperExit <- runRemote sourceTarget (sudoArgs wrapperCheckCmd)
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
                        Nothing -> error ("Could not find a snapshot ID for " <> T.unpack envInfo.userName <> ":" <> T.unpack backupName <> " (tagged or untagged).")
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
                Nothing -> error ("Could not find a snapshot ID in the journal for " <> T.unpack envInfo.userName <> ":" <> T.unpack backupName <> ".")

clearRestorePlan :: Text -> (Text -> NodeConnection) -> EnvInfo -> IO ()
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

writeRestorePlan :: Text -> (Text -> NodeConnection) -> EnvInfo -> Text -> [(Text, Text)] -> IO ()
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
    dirExit <-
        runRemote
            deployTarget
            [ "bash"
            , "-lc"
            , dirCmd
            ]
    case dirExit of
        ExitSuccess -> pure ()
        ExitFailure code -> error ("Could not create the restore directory on " <> T.unpack deployTarget.targetUserHost <> " (exit " <> show code <> ").")

    fileExit <- runRemote deployTarget ["bash", "-lc", "sudo install -m 0600 /dev/null " <> restorePath <> " && sudo chown " <> ownerSpec <> ":" <> groupSpec <> " " <> restorePath]
    case fileExit of
        ExitSuccess -> pure ()
        ExitFailure code -> error ("Could not create the restore-plan file on " <> T.unpack deployTarget.targetUserHost <> " (exit " <> show code <> ").")

    let payloadText = TE.decodeUtf8 (BL.toStrict (A.encode payload))
    let payloadTag = pickTag "HOSTENV_JSON" payloadText
    let writeCmd =
            T.unlines
                [ "sudo tee " <> shellEscape restorePath <> " >/dev/null <<'" <> payloadTag <> "'"
                , payloadText
                , payloadTag
                ]
    writeExit <- runRemote deployTarget ["bash", "-lc", writeCmd]
    case writeExit of
        ExitSuccess -> pure ()
        ExitFailure code -> error ("Could not write the restore plan for " <> T.unpack envInfo.userName <> " (exit " <> show code <> ").")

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

checkReviewedHandoffCheckout :: Text -> IO (Either Text ())
checkReviewedHandoffCheckout revision = runExceptT $ do
    headCommit <- inspect ["rev-parse", "HEAD"]
    unless (T.strip headCommit == revision) (throwE mismatch)
    void (inspect ["ls-files", "--error-unmatch", "--", "generated/plan.json", "generated/state.json"])
    void (inspect ["diff", "--quiet", "HEAD", "--", "."])
  where
    mismatch = "Run from a checkout of provider commit " <> revision <> " with generated/plan.json and generated/state.json from that commit."
    inspect args = do
        let failure detail = throwE ("Could not inspect provider commit " <> revision <> " with git " <>
                T.unwords (map T.pack args) <> ". Check the checkout and its permissions. " <> detail)
        result <- lift (tryIOError (readProcessWithExitCode "git" args ""))
        case result of
            Left err -> failure (T.pack (displayException err))
            Right (ExitSuccess, out, _) -> pure (T.pack out)
            Right (ExitFailure 1, _, _) | "diff" : _ <- args -> throwE mismatch
            Right (ExitFailure code, _, err) -> failure ("Exit status " <> T.pack (show code) <> ". " <> T.strip (T.pack err))

verifyEnvironmentHealth :: Text -> EnvInfo -> Verify.EnvVerificationSpec -> IO Bool
verifyEnvironmentHealth namespace environment verificationSpec
    | not verificationSpec.evEnable || null verificationSpec.evChecks = pure True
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
                if verificationSpec.evEnforce
                    then do
                        printProviderErrLine (sentenceCase message)
                        pure False
                    else do
                        printProviderErrLine ("Warning: " <> message)
                        pure True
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
                    then pure True
                    else
                        if verificationSpec.evEnforce
                            then pure False
                            else do
                                printProviderErrLine ("Warning: verification failures ignored for " <> envName <> " (deploymentVerification.enforce=false)")
                                pure True

cutoverProviderHandoff :: ProviderHandoffPreparation -> Maybe Text -> Maybe Text -> Bool -> IO (Either Text ())
cutoverProviderHandoff handoff tokenOverride zoneOverride verifyOnly = runExceptT $ do
    ExceptT (checkReviewedHandoffCheckout handoff.revision)
    raw <- lift (BL.readFile "generated/plan.json")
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
        passed <- lift (verifyEnvironmentHealth namespace environment verification)
        unless passed $
            throwE ("The health checks for " <> handoff.profile <> " on " <> handoff.destination <>
                " failed before DNS cutover. Correct the failures reported above before retrying the move.")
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

runDeploy :: Maybe Text -> Maybe Text -> Maybe Text -> Maybe Text -> Bool -> Bool -> [Text] -> [Text] -> [(Text, Text)] -> Bool -> Bool -> Maybe ProviderHandoffPreparation -> Maybe ProviderSourceRetirement -> IO ()
runDeploy mNode mCfTokenOverride mCfZoneOverride mSigningKeyPath forceRemoteBuild skipVerification skipMigrations migrationSourceSpecs copies ignoreMigrationErrors dryRun mHandoff mRetirement = do
    let planPath = "generated/plan.json"
    let statePath = "generated/state.json"
    planExists <- Sh.testfile (fromString (T.unpack planPath))
    when (not planExists) $ do
        BLC.hPutStrLn stderr "generated/plan.json was not found. Run 'nix run .#hostenv-provider -- plan' before deploying."
        Sh.exit (ExitFailure 1)

    raw <- BL.readFile (T.unpack planPath)
    case A.eitherDecode' raw of
        Left err -> profileDeployFailure 1 ("Could not parse generated/plan.json. Review the file and run plan again. " <> T.pack err)
        Right (plan :: KM.KeyMap A.Value) -> do
            -- Check the accepted Tack pins before starting migration or DNS work.
            when (KM.member "_tackLock" plan) $
                Sh.procs "nix"
                    [ "eval", "--no-update-lock-file", "--no-write-lock-file", "--raw"
                    , "generated/.#deploy.nodes", "--apply", "nodes: builtins.seq nodes \"\""
                    ] Sh.empty
            hostenvHostname <- case lookupText "hostenvHostname" plan of
                Nothing -> profileDeployFailure 1 "Check hostenvHostname in generated/plan.json. It must be a string. Correct the provider configuration and run plan again."
                Just hostname -> pure hostname
            let resolveNodeConnection = nodeConnectionFor plan hostenvHostname
            let envs = fromMaybe KM.empty (lookupObj (K.fromString "environments") plan)
            migrationSources <-
                forM migrationSourceSpecs $ \raw ->
                    case parseMigrationSource raw of
                        Just parsed -> pure parsed
                        Nothing -> profileDeployFailure 1 ("Invalid --migration-source value '" <> raw <> "'. Expected ENV=NODE.")
            let duplicateOverrides = duplicateValues (map fst migrationSources)
            unless (null duplicateOverrides) $
                profileDeployFailure 1 ("Specify --migration-source only once per environment. Duplicate entries for " <> T.intercalate ", " duplicateOverrides <> ".")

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
                    printProviderErrLine . sentenceCase
                printProviderErrLine "Cannot deploy because generated/plan.json is incomplete or invalid"
                Sh.exitWith (ExitFailure 1)

            let envRows = [row | Right row <- envRowsParsed]
            let desiredNodesByUser = M.fromList [(envInfo.userName, envInfo.node) | (envInfo, _) <- envRows]
            forM_ mRetirement $ \(ProviderSourceRetirement revision profile source destination _) -> do
                reviewed <- checkReviewedHandoffCheckout revision
                either (profileDeployFailure 1) pure reviewed
                unless (M.lookup profile desiredNodesByUser == Just destination && source /= destination) $
                    profileDeployFailure 1 "The plan does not match the servers recorded for this move. Check the provider service's server assignment in generated/plan.json."

            -- Filter environments to node requested by the user.
            let selectedRows =
                    case (mHandoff, mRetirement, mNode) of
                        (_, Just _, _) -> []
                        (Just handoff, _, _) -> filter (\(e, _) -> e.node == handoff.destination && e.userName == handoff.profile) envRows
                        (Nothing, Nothing, Nothing) -> envRows
                        (Nothing, Nothing, Just n) -> filter (\(e, _) -> e.node == n) envRows
            forM_ mHandoff $ \handoff -> do
                unless (length selectedRows == 1) $ do
                    printProviderErrLine ("Assign " <> handoff.profile <> " to " <> handoff.destination <> " in the deployment plan before preparing the move.")
                    Sh.exitWith (ExitFailure 1)
                reviewed <- checkReviewedHandoffCheckout handoff.revision
                either (\err -> printProviderErrLine err >> Sh.exitWith (ExitFailure 1)) pure reviewed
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
                    printProviderErrLine ("Warning: Health check for " <> envInfo.userName <> " on " <> envInfo.node <> ". " <> warning)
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
                    printProviderErrLine (action <> "the system and application deployments on " <> envInfo.node
                        <> " because " <> envInfo.userName <> " has invalid health check settings in generated/plan.json.")
                    forM_ errors printProviderErrLine
                    printProviderErrLine ("Correct environments.<name>." <> field <> " in the project's .hostenv/hostenv.nix, replacing <name> with the environment name.")
                printProviderErrLine "For a Git-backed project, publish the fix and run 'nix flake update INPUT' from the provider directory, using the project's input name. Then run 'nix run .#hostenv-provider -- plan' from the provider directory."
                forM_ mRetirement $ \_ ->
                    profileDeployFailure 1 "Hostenv could not run the provider service's health checks. Correct the deploymentVerification settings before removing the old account."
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
                printProviderErrLine ("Warning: --skip-migrations did not match: " <> T.intercalate ", " skipMisses)
            forM_ sourceHits $ \(envName, sourceNode) ->
                printProviderLine ("Migration source set: " <> envName <> " -> " <> sourceNode)
            when (not (null sourceMisses)) $
                printProviderErrLine ("Warning: --migration-source did not match: " <> T.intercalate ", " sourceMisses)
            when ignoreMigrationErrors $
                printProviderErrLine "Warning: migration errors will be ignored; destination data may be stale"

            -- System profiles come from plan.nodes, not plan.environments.
            -- A node may intentionally have no current environments while it
            -- receives one final system deployment to retire lingering users.
            let selectedNodes = PlanTransition.planSystemTargetNodes plan mNode
            let candidateNodes = filter (`S.notMember` initiallyDeferredNodes) selectedNodes
            stateResult <- tryIOError (BS.readFile (T.unpack statePath))
            let stateFailure reason = profileDeployFailure 1 $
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
            let deployGuard res args = when (res /= ExitSuccess) $ printProviderErrLine ("Command failed: nix " <> T.unwords args)
            let runEnvironmentDeploy envInfo args = do
                    printProviderLine ("Running nix " <> T.unwords args)
                    printProviderLine
                        ( "Deploying environment "
                            <> fromMaybe envInfo.userName envInfo.environmentName
                            <> " on " <> envInfo.node
                            <> " (repository: " <> fromMaybe "unknown" envInfo.repository
                            <> ", configured Git ref: " <> fromMaybe "unknown" envInfo.gitRef <> ")"
                        )
                    hFlush stdout
                    res <- Sh.proc "nix" args Sh.empty
                    deployGuard res args
                    pure res

            when dryRun $ do
                printProviderLine "Dry run: skipping migrations, signing, and deployment preflight checks"
                let dryArgs = deployArgs "generated/." False True
                systemDeployRes <-
                    forM selectedNodes $ \nodeName -> do
                        let args = dryArgs (Just (nodeName, "system"))
                        printProviderLine ("Running nix " <> T.unwords args)
                        res <- Sh.proc "nix" args Sh.empty
                        deployGuard res args
                        pure (nodeName, res)

                envDeployRes <- forM (toNamed envInfosSelected) $ \(envName, envInfo) -> do
                    let args = dryArgs (Just (envInfo.node, envInfo.userName))
                    let systemStatus = case filter ((==) envInfo.node . fst) systemDeployRes of
                            [] -> Left "node not in system deployment list"
                            (_, ExitSuccess) : [] -> Right ExitSuccess
                            (_, code) : [] -> Left ("system deployment failed for node " <> envInfo.node <> " (exit " <> T.pack (show code) <> ")")
                            _moreThanOneNode -> Left "multiple matching nodes found in system deployment list"

                    case systemStatus of
                        Left err -> printProviderErrLine err >> pure (envName, ExitFailure 1)
                        Right ExitSuccess -> do
                            res <- runEnvironmentDeploy envInfo args
                            pure (envName, res)

                let systemDeploymentFailures = any (\(_, code) -> code /= ExitSuccess) systemDeployRes
                let environmentDeploymentFailures = any (\(_, code) -> code /= ExitSuccess) envDeployRes
                let failures = systemDeploymentFailures || environmentDeploymentFailures
                when failures $ printProviderErrLine "Dry-run deployment finished with errors"
                Sh.exitWith $ if failures then ExitFailure 1 else ExitSuccess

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
                    result <- readHandoff envInfo
                    case result of
                        Left reason -> do
                            printProviderErrLine reason
                            Sh.exitWith (ExitFailure 1)
                        Right handoff -> pure handoff

            let lifecycleEnvInfos =
                    filter
                        (\envInfo -> envInfo.userName `notElem` skipMigrations)
                        candidateEnvironments
            let observationNodes =
                    S.toList . S.fromList $
                        candidateNodes
                            ++ if null lifecycleEnvInfos then [] else discoveryNodes
            let stopOnObservationErrors :: [Either UserLifecycle.ObservationFailure a] -> IO ()
                stopOnObservationErrors results =
                    case [err | Left err <- results, err.observationNode `S.notMember` sshOnlyOverrides] of
                        [] -> pure ()
                        errors -> do
                            forM_ errors $ \failure -> do
                                printProviderErrLine (sentenceCase failure.observationReason)
                                if failure.observationExitStatus == 255
                                    then printRemediationBlock [Preflight.sshAccessRemediation deployUser]
                                    else do
                                        let nodeName = failure.observationNode
                                        -- Reading os-release directly also works on targets without Bash.
                                        osFailure <- checkNodeOs nodeName
                                        case osFailure of
                                            Just problem -> do
                                                printProviderErrLine (nodeOsFailureLine problem)
                                                printRemediationBlock problem.failureRemediation
                                            Nothing -> printRemediationBlock ["Check the reported command error on " <> nodeName <> ", then run deploy again."]
                            Sh.exitWith (ExitFailure 1)
            observedResults <-
                forM observationNodes $
                    UserLifecycle.readNodeUsers userLifecycleOps
            stopOnObservationErrors observedResults
            -- A cancelled destination may still have the same account and
            -- runtime as the live service. Never restore its stale backups.
            let abandoned user node = (user, node) `elem` copies && M.lookup user desiredNodesByUser /= Just node
            let observedNodeUsers =
                    M.fromList [row | Right row <- observedResults]

            let managedIdentities = EnvironmentState.managedIdentities state
            runtimeResults <-
                forM (M.keys observedNodeUsers) $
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
                forM_ requiredUidErrors printProviderErrLine
                printProviderErrLine "Deployment stopped because Hostenv account UIDs do not match generated/state.json. Restore the expected UIDs before deploying."
                Sh.exitWith (ExitFailure 1)

            -- A handoff can survive a crash after the source system has already
            -- removed the old account. Remember markers whose source is still
            -- part of this deployment and has no account or runtime left. The
            -- marker is cleared only after that source system deploy succeeds,
            -- so a failed reconciliation remains recoverable.
            handoffRows <- forM lifecycleEnvInfos $ \envInfo -> (envInfo,) <$> readHandoff envInfo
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
                                            cnameResult <- Dns.queryRecursiveRecord 1 envInfo.hostname "CNAME"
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
                                printProviderErrLine ("Deferring the system and application deployments on " <> envInfo.node
                                    <> " because " <> envInfo.userName <> " needs to finish its move from deferred source " <> sourceNode <> ".")
                            forM_ blockedSources $ \(sourceNode, userName, destinationNode) ->
                                printProviderErrLine ("Deferring the system and application deployments on " <> sourceNode
                                    <> " to keep " <> userName <> " in place while its destination " <> destinationNode <> " is deferred.")
                            deferDependentNodes (deferred `S.union` newlyBlocked)
            forM_ deferredMigrations $ \(envInfo, _, reason) ->
                printProviderErrLine ("Deferring the system and application deployments on " <> envInfo.node <> ". " <> reason)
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
                    printProviderErrLine ("Deferred move for " <> envInfo.userName <> ". " <> reason)
            let migrationFatalErrors =
                    [ err
                    | (envInfo, _, err) <- unresolvedMigrations
                    , canDeploy envInfo.node
                    ]
            unless (null migrationFatalErrors) $ do
                forM_ migrationFatalErrors (printProviderErrLine . sentenceCase)
                Sh.exitWith (ExitFailure 1)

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
                            printProviderErrLine
                                ( "Cannot complete migration "
                                    <> userName
                                    <> " with --node "
                                    <> selectedNode
                                    <> ": source "
                                    <> sourceNode
                                    <> " also needs to be finalised; run an unfiltered deploy"
                                )
                        -- The provider service treats this status as requiring operator action.
                        Sh.exitWith (ExitFailure 3)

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
                        keyInfo <- ensureSigningKeyInfo hostenvHostname mSigningKeyPath
                        when keyInfo.wasGenerated $ do
                            printProviderLine ("Generated signing key at " <> keyInfo.secretKeyPath)
                            printProviderLine ("Wrote corresponding public key to " <> keyInfo.publicKeyPath)
                        pure (Just keyInfo)

            flakeKeyStatus <- forM signingKeyInfo (detectFlakeKeyStatus . (.publicKey))

            forM_ signingKeyInfo $ \keyInfo -> do
                let keyStatus = fromMaybe (FlakeKeyUnknown "signing key flake status unavailable") flakeKeyStatus
                when (null trustedPublicKeys) $ do
                    printProviderErrLine "Cannot deploy: provider.nixSigning.trustedPublicKeys is empty in generated/plan.json"
                    printProviderLines (localTrustSetupLines keyStatus keyInfo.publicKey)
                    Sh.exitWith (ExitFailure 1)
                when (keyInfo.publicKey `notElem` trustedPublicKeys) $ do
                    printProviderErrLine "Cannot deploy: the local signing key is not listed in provider.nixSigning.trustedPublicKeys"
                    printProviderErrLine ("Signing key public value: " <> keyInfo.publicKey)
                    printProviderLines (localTrustSetupLines keyStatus keyInfo.publicKey)
                    printProviderErrLine "Alternatively, pass --signing-key-file with a key already listed in trustedPublicKeys."
                    Sh.exitWith (ExitFailure 1)

            when forceRemoteBuild $
                printProviderLine "--remote-build is enabled; local signing trust checks are not required"
            forM_ targetNodes $ \nodeName ->
                when (not forceRemoteBuild && not (S.member nodeName localPushSet)) $
                    printProviderLine ("Node " <> nodeName <> " builds remotely; skipping the local signing trust check")

            preflightFailures <- fmap catMaybes $
                forM targetNodes $ \nodeName -> do
                    let requiresTrustedKey = S.member nodeName localPushSet
                    runNodeDeployPreflight
                        resolveNodeConnection
                        deployUser
                        nodeName
                        requiresTrustedKey
                        ((.publicKey) <$> signingKeyInfo)

            when (not (null preflightFailures)) $ do
                forM_ preflightFailures $ \failure -> do
                    printProviderErrLine ("Preflight check failed on node " <> failure.failureNode <> ": " <> failure.failureReason)
                    let remediationLines =
                            if failure.failureReason == Preflight.signingKeyNotTrustedReason
                                then case (signingKeyInfo, flakeKeyStatus) of
                                    (Just keyInfo, Just keyStatus) -> remoteNodeTrustLines keyStatus keyInfo.publicKey
                                    (Just keyInfo, Nothing) -> remoteNodeTrustLines (FlakeKeyUnknown "signing key flake status unavailable") keyInfo.publicKey
                                    _ -> failure.failureRemediation
                                else failure.failureRemediation
                    printProviderErrLine ("To fix " <> failure.failureNode <> ":")
                    printRemediationBlock remediationLines
                printProviderErrLine "Deployment stopped because one or more preflight checks failed"
                Sh.exitWith (ExitFailure 1)

            let skippedEnvInfos =
                    filter (\envInfo -> envInfo.userName `elem` skipHits) envInfosFiltered
            forM_ skippedEnvInfos $
                clearRestorePlan deployUser resolveNodeConnection

            deployDnsCache <- Dns.newLookupCache
            preflightDnsObservation <- Dns.newObservationCache
            dnsStateRows <-
                forM envInfosFiltered $ \envInfo -> do
                    let items = environmentDnsItems hostenvHostname envs envInfo
                    let managedItems = filter (isHostenvManagedDnsItem hostenvHostname) items
                    -- Preflight is informational and happens before deployment.
                    -- A failed observation is not evidence that DNS is wrong,
                    -- but it is also not "ready": carry it forward so the
                    -- reconciliation step can either repair it via Cloudflare or
                    -- return the typed lookup failure.
                    dnsChecks <- checkDnsItems deployDnsCache preflightDnsObservation managedItems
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
                                    printProviderErrLine
                                        ( "Warning: ignoring stale migration recovery state for "
                                            <> envInfo.userName
                                            <> " from "
                                            <> MigrationHandoff.handoffSourceNode handoff
                                            <> "; current source is "
                                            <> prevNode
                                        )
                                    UserLifecycle.clearMigrationHandoffOnNode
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
                                                UserLifecycle.managedUserIsQuiescedOnNode
                                                    userLifecycleOps
                                                    envInfo.userName
                                                    envInfo.uid
                                                    prevNode
                                            if sourceQuiesced
                                                then do
                                                    when (MigrationHandoff.handoffPhase handoff == MigrationHandoff.HandoffAccepted) $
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
                                                        printProviderErrLine
                                                            ( "Warning: migration recovery state says the source is stopped for "
                                                                <> envInfo.userName
                                                                <> " from "
                                                                <> prevNode
                                                                <> ", but the source is running; taking a new migration backup"
                                                            )
                                                        UserLifecycle.clearMigrationHandoffOnNode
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
                                        res <- try (runMigration (envInfo, prevNode)) :: IO (Either SomeException ())
                                        case res of
                                            Right _ -> pure Nothing
                                            Left err -> do
                                                printProviderErrLine ("Warning: migration failed for " <> envInfo.userName <> ": " <> commandFailure err)
                                                pure (Just envInfo.userName)
                                when (not (null failures)) $
                                    printProviderErrLine
                                        ( "Warning: keeping migration source nodes after ignored failures for "
                                            <> T.intercalate ", " failures
                                        )
                                pure failures
                            else do
                                forM_ migrationsToRun runMigration
                                pure []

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
                    UserLifecycle.rollbackManagedUserCleanupOnNode
                        userLifecycleOps
                        nodeName
                        rollbackUsers

            let generatedFlake = "generated/."

            let deploySystemNode nodeName = do
                    let target = nodeName <> ".system"
                    let targetInstallable = deployProfilePathInstallableAt generatedFlake nodeName "system"
                    signRes <-
                        if S.member nodeName localPushSet
                            then case signingKeyInfo of
                                Just keyInfo -> signInstallable keyInfo targetInstallable target
                                Nothing -> do
                                    printProviderErrLine ("Signing configuration is missing for node " <> nodeName)
                                    pure (ExitFailure 1)
                            else pure ExitSuccess
                    if signRes /= ExitSuccess
                        then do
                            printProviderErrLine ("Could not sign deployment target " <> target)
                            pure signRes
                        else do
                            let args = deployArgs generatedFlake True False (Just (nodeName, "system"))
                            printProviderLine ("Running nix " <> T.unwords args)
                            res <- Sh.proc "nix" args Sh.empty
                            deployGuard res args
                            when (res == ExitSuccess) $
                                printProviderLine ("System deployment succeeded for " <> nodeName)
                            pure res

            let deployEnvironment envInfo = do
                    let envName = envInfo.userName
                    let target = envInfo.node <> "." <> envInfo.userName
                    let targetInstallable = deployProfilePathInstallableAt generatedFlake envInfo.node envInfo.userName
                    let args = deployArgs generatedFlake True False (Just (envInfo.node, envInfo.userName))
                    signRes <-
                        if S.member envInfo.node localPushSet
                            then case signingKeyInfo of
                                Just keyInfo -> signInstallable keyInfo targetInstallable target
                                Nothing -> do
                                    printProviderErrLine ("Signing configuration is missing for node " <> envInfo.node)
                                    pure (ExitFailure 1)
                            else pure ExitSuccess
                    if signRes /= ExitSuccess
                        then do
                            printProviderErrLine ("Could not sign deployment target " <> target)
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

            let verifyDeployedEnvironment envInfo = do
                    let envName = envInfo.userName
                    accepted <- if skipVerification then pure True
                        else verifyEnvironmentHealth hostenvHostname envInfo (verificationSpecFor envName)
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
                                                UserLifecycle.writeMigrationHandoffAccepted
                                                    userLifecycleOps
                                                    envInfo.userName
                                                    envInfo.uid
                                                    envInfo.node
                                                    sourceNode
                                            case handoffResult of
                                                Right () -> pure (envResult, True, verificationFailure)
                                                Left reason -> do
                                                    printProviderErrLine ("Environment " <> envName <> " was activated on " <> envInfo.node
                                                        <> ", but its migration could not continue. " <> reason)
                                                    pure ((envName, ExitFailure 1), False, verificationFailure)
                                        Nothing ->
                                            if envName `S.member` protectedSourceUsers
                                                then pure (envResult, True, verificationFailure)
                                                else do
                                                    dnsResult <- reconcileDnsAfterDeployment envInfo
                                                    case dnsResult of
                                                        Right () -> do
                                                            printProviderLine ("Environment deployment succeeded for " <> envName <> " on " <> envInfo.node)
                                                            pure (envResult, True, verificationFailure)
                                                        Left err -> do
                                                            printProviderErrLine
                                                                ( "Environment "
                                                                    <> envName
                                                                    <> " was activated on "
                                                                    <> envInfo.node
                                                                    <> ", but domain setup could not finish: "
                                                                    <> err
                                                                )
                                                            pure ((envName, ExitFailure 1), False, verificationFailure)

            forM_ mHandoff $ \handoff -> case (targetNodes, envInfosFiltered) of
                ([nodeName], [envInfo])
                    | nodeName == handoff.destination && null (retirementsForNode nodeName) -> do
                        systemCode <- deploySystemNode nodeName
                        unless (systemCode == ExitSuccess) (Sh.exitWith systemCode)
                        staged <- installProviderHandoff (mkSshTarget deployUser (resolveNodeConnection nodeName)) envInfo handoff
                        case staged of
                            Left err -> printProviderErrLine err >> Sh.exitWith (ExitFailure 1)
                            Right () -> do
                                (_, code) <- deployEnvironment envInfo
                                Sh.exitWith code
                _ -> do
                    printProviderErrLine ("Hostenv cannot prepare " <> handoff.profile <> " on " <> handoff.destination <>
                        " while that server has a deployment on hold or accounts to remove. Check the deployment output for the cause before trying the move again.")
                    Sh.exitWith (ExitFailure 1)

            forM_ mRetirement $ \(ProviderSourceRetirement _ profile source destination hosts) -> do
                environment <- maybe (profileDeployFailure 1 "Restore the provider service environment in generated/plan.json before removing the old account.") pure $
                    listToMaybe [entry | (entry, _) <- envRows, entry.userName == profile]
                let sourceUsers = M.findWithDefault M.empty source observedNodeUsers
                    sourceRuntime = M.findWithDefault S.empty source observedNodeRuntimeUsers
                    expectedUid = environment.uid
                unless (lookup profile managedIdentities == Just expectedUid &&
                    maybe True (== expectedUid) (M.lookup profile sourceUsers)) $
                    profileDeployFailure 1 ("The service account or its numeric user ID on " <> source <> " differs from the one saved in the provider repository. Compare the account with generated/plan.json and generated/state.json before removing it.")
                unless (targetNodes == [source] && all ((== profile) . fst) (retirementsForNode source)) $
                    profileDeployFailure 1 ("Hostenv cannot remove the service account on " <> source <> " while that server has a deployment on hold or another account to remove. Check the deployment output and the plan before retrying.")
                (verified, _) <- verifyDeployedEnvironment environment
                unless verified $
                    profileDeployFailure 1 ("The health checks for " <> profile <> " on " <> destination <>
                        " failed. Correct the failures reported above before Hostenv removes the old account.")
                runExceptT (webhookDnsItems hostenvHostname envs environment hosts >>= verifyWebhookDns)
                    >>= either (profileDeployFailure 1) pure
                cleaned <- UserLifecycle.prepareManagedUserCleanupOnNode
                    userLifecycleOps
                    desiredNodesByUser
                    sourceUsers
                    sourceRuntime
                    state
                    source
                    (\_ _ -> pure ())
                (cleanedUsers, cleanupFailures) <- either (profileDeployFailure 1) pure cleaned
                unless (null cleanupFailures) $
                    profileDeployFailure 1 ("Could not stop the provider service on " <> source <> ". Check the service log on that server before trying to remove the account again.")
                systemCode <- deploySystemNode source
                when (systemCode /= ExitSuccess) $ do
                    UserLifecycle.rollbackManagedUserCleanupOnNode userLifecycleOps source cleanedUsers
                    Sh.exitWith systemCode
                observation <- UserLifecycle.readNodeUsers userLifecycleOps source
                (_, users) <- either (profileDeployFailure 1 . (.observationReason)) pure observation
                when (M.member profile users) $
                    profileDeployFailure 1 ("The provider service account still exists on " <> source <> ". Check the system deployment on that server before trying to remove the account again.")
                printProviderLine ("Removed the provider service account " <> profile <> " on " <> source <> ".")
                Sh.exitWith ExitSuccess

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
                                                                    error
                                                                        ( "Migration source mismatch for "
                                                                            <> T.unpack userName
                                                                            <> ": Hostenv is cleaning "
                                                                            <> T.unpack nodeName
                                                                            <> ", but the recorded source is "
                                                                            <> T.unpack sourceNode
                                                                            <> ".\n\nKeep both nodes in provider.nodeSystems and rerun an unfiltered deploy."
                                                                        )
                                                                Nothing ->
                                                                    error
                                                                        ( "Missing migration source for "
                                                                            <> T.unpack userName
                                                                            <> " while cleaning "
                                                                            <> T.unpack nodeName
                                                                            <> ".\n\nKeep both nodes in provider.nodeSystems and rerun an unfiltered deploy."
                                                                        )
                                        prepared <-
                                            UserLifecycle.prepareManagedUserCleanupOnNode
                                                userLifecycleOps
                                                desiredNodesByUser
                                                (M.findWithDefault M.empty nodeName observedNodeUsers)
                                                (M.findWithDefault S.empty nodeName observedNodeRuntimeUsers)
                                                state
                                                nodeName
                                                onCleaned
                                        case prepared of
                                            Left err -> do
                                                printProviderErrLine (sentenceCase err)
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
                                                                                ensureEnvironmentDns
                                                                                    deployDnsCache
                                                                                    mCfTokenOverride
                                                                                    mCfZoneOverride
                                                                                    plan
                                                                                    envInfo
                                                                                    managedItems
                                                                            case result of
                                                                                Left err -> pure (Just (userName <> ": " <> err))
                                                                                Right () -> do
                                                                                    waitForAuthoritativeDnsPropagation deployDnsCache managedItems >>= \case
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
                                                                                                    httpsResult <- retryCertificateOrders envInfo >>= \case
                                                                                                        Left err -> pure (Left err)
                                                                                                        Right () -> waitForTrustedHttps envInfo
                                                                                                    pure $
                                                                                                        case httpsResult of
                                                                                                            Right () -> Nothing
                                                                                                            Left err -> Just (userName <> ": " <> err)
                                                        if not (null dnsFailures)
                                                            then do
                                                                forM_ dnsFailures $ \err ->
                                                                    printProviderErrLine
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
                                                                        forM_ (M.lookup userName envInfoByUser) finishEnvironmentMove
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
                                                                            finishEnvironmentMove envInfo
                                                                nodeEnvResults <-
                                                                    if systemCode == ExitSuccess
                                                                        then forM (envsForNode nodeName) deployEnvironmentAndVerify
                                                                        else do
                                                                            forM_ (envsForNode nodeName) $ \envInfo ->
                                                                                printProviderErrLine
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
                                                        printProviderErrLine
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
                printProviderErrLine
                    ( "Warning: deferred source clean-up on "
                        <> nodeName
                        <> " to preserve migration sources: "
                        <> T.intercalate ", " protected
                    )
            forM_ unsafePending $ \(nodeName, blocked) ->
                printProviderErrLine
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
            when deploymentFailures $ printProviderErrLine "Deployment finished with errors"
            when verificationFailures $
                printProviderErrLine ("Deployment verification failed for: " <> T.intercalate ", " verificationFatalFailures)
            let failures = deploymentFailures || verificationFailures
            -- Exit 4 keeps the deployment queued until the operator clears the copy.
            unless (null cancelledDestinations) $ do
                forM_ cancelledDestinations $ \(node, user) ->
                    printProviderErrLine
                        ( "Deployment incomplete. Skipped " <> node <> " because a cancelled move left a copy of "
                            <> user <> " there. Other servers may already have been updated. "
                            <> "Follow docs/provider-service-reference.md#recover-a-provider-service-handoff to remove the abandoned copy, then select Retry deployment on Projects."
                        )
                Sh.exitWith (ExitFailure 4)
            Sh.exitWith $ if failures then ExitFailure 1 else ExitSuccess

-- Profile-only deployments are for existing accounts. The full deploy
-- command handles placement, system profiles and environment migrations.
runDeployProfile :: Text -> Maybe Text -> Maybe Text -> Bool -> IO ()
runDeployProfile profile expectedNode mSigningKeyPath dryRun = do
    unless (validProfileName profile && profile /= "system") $
        profileDeployFailure 1 "Specify an environment profile from generated/plan.json with --environment."
    unless (all validNodeName expectedNode) $
        profileDeployFailure 1 "Specify a node name from generated/plan.json with --expected-node."
    readPlan <- tryIOError (BL.readFile "generated/plan.json")
    raw <- either (profileDeployFailure 1 . ("Could not read generated/plan.json. Review or regenerate the provider plan. " <>) . T.pack . show) pure readPlan
    plan <- either (profileDeployFailure 1 . ("Could not read generated/plan.json. " <>) . T.pack) pure (A.eitherDecode' raw)
    let env = lookupObj "environments" plan >>= KM.lookup (K.fromText profile)
    environment <- case env of
        Just value -> case A.fromJSON value :: A.Result EnvInfo of
            A.Success info | validNodeName info.node && info.userName == profile -> pure info
            _ -> profileDeployFailure 3 ("The plan entry for " <> profile <> " needs a valid node and matching account. Review generated/plan.json and regenerate the plan.")
        Nothing -> profileDeployFailure 3 ("Environment profile " <> profile <> " is missing from generated/plan.json. Review the plan and use an existing profile name.")
    let nodeName = environment.node
    forM_ expectedNode $ \expected ->
        unless (nodeName == expected) $
            profileDeployFailure 3 ("Environment profile " <> profile <> " is assigned to " <> nodeName <> " in generated/plan.json. Expected " <> expected <> ". Review the plan before deploying.")
    if dryRun
        then printProviderLine ("Would deploy environment profile " <> profile <> " on " <> nodeName <> ".")
        else do
            printProviderLine ("Deploying environment profile " <> profile <> " on " <> nodeName <> ".")
            deployExistingProfile plan environment mSigningKeyPath

deployExistingProfile :: KM.KeyMap A.Value -> EnvInfo -> Maybe Text -> IO ()
deployExistingProfile plan environment mSigningKeyPath = do
    host <- maybe (profileDeployFailure 1 "generated/plan.json is missing hostenvHostname. Regenerate the plan.") pure (lookupText "hostenvHostname" plan)
    let nodeName = environment.node
        profile = environment.userName
        flakeRef = "generated/."
        target = nodeName <> "." <> profile
        path = deployProfilePathInstallableAt flakeRef nodeName profile
        resolveNode = nodeConnectionFor plan host
        user = PlanTransition.planDeployUser plan
        useRemote = nodeUsesRemoteBuild (planNodeRemoteBuild plan) nodeName
    -- Evaluation checks the accepted plan against its Tack pins before SSH.
    Sh.procs "nix" ["eval", "--raw", "--no-update-lock-file", "--no-write-lock-file", path <> ".drvPath"] Sh.empty

    (code, out, err) <- runRemoteOutput (mkSshTarget user (resolveNode nodeName)) ["id", "-u", "--", profile]
    unless (code == ExitSuccess) $
        profileDeployFailure 1 ("Could not check the account for " <> profile <> " on " <> nodeName <> ". Check SSH access and whether the account exists. " <> T.strip err)
    unless (T.strip out == T.pack (show environment.uid)) $
        profileDeployFailure 3 "The existing account UID differs from generated/plan.json. Review the placement and run a full deployment."

    key <- if useRemote then pure Nothing else Just <$> ensureSigningKeyInfo host mSigningKeyPath
    forM_ key $ \signingKey ->
        unless (signingKey.publicKey `elem` planTrustedPublicKeys plan) $
            profileDeployFailure 1 "The local signing key is absent from provider.nixSigning.trustedPublicKeys. Configure a trusted key before deploying."
    preflight <- runNodeDeployPreflight resolveNode user nodeName (not useRemote) ((.publicKey) <$> key)
    forM_ preflight $ \failure -> do
        printProviderErrLine ("Preflight check failed on " <> failure.failureNode <> ". " <> failure.failureReason)
        printRemediationBlock failure.failureRemediation
        Sh.exitWith (ExitFailure 1)
    forM_ key $ \signingKey -> do
        result <- signInstallable signingKey path target
        unless (result == ExitSuccess) (Sh.exitWith result)
    Sh.procs "nix" ["run", flakeRef <> "#deploy-rs", "--", "--checksigs", flakeRef <> "#" <> quoteDeployTarget nodeName profile] Sh.empty

profileDeployFailure :: Int -> Text -> IO a
profileDeployFailure status reason = printProviderErrLine reason >> Sh.exitWith (ExitFailure status)

quoteDeployTarget :: Text -> Text -> Text
quoteDeployTarget node profile = quoteDeployToken node <> "." <> quoteDeployToken profile
  where
    quoteDeployToken token =
        "\"" <> T.replace "\"" "\\\"" token <> "\""

runTackMigration :: Bool -> TackMigrationMode -> IO ()
runTackMigration importOnly mode = do
    outcome <- tryIOError $ Dir.getCurrentDirectory >>= TackMigration.migrate importOnly (mode == PreviewTack)
    case outcome of
        Left err -> failed (T.pack (show err))
        Right (result, messages) -> do
            mapM_ (TIO.hPutStrLn stderr) messages
            case result of
                Left reason -> failed reason
                Right migration
                    | mode == ApplyTackJson -> BLC.putStrLn (A.encode migration.migrationWarnings)
                    | otherwise -> do
                        forM_ migration.migrationWarnings (TIO.hPutStrLn stderr . ("Warning. " <>))
                        case migration.migrationDiff of
                            Just patch -> TIO.putStr patch
                            Nothing -> do
                                putStrLn $
                                    if importOnly then "Imported dependency declarations into .tack/pins.toml."
                                    else "Imported the dependency declarations and updated flake.nix to use Tack."
                                putStrLn "Review the changes and run tack update. See docs/provider-service-reference.md#migrate-manually."
  where
    failed reason = do
        TIO.hPutStrLn stderr ("Could not migrate the provider to Tack. " <> reason)
        exitFailure

-- -------- Main --------
fileFailure :: IOException -> Text
fileFailure err =
    "Could not complete the operation" <> maybe "" ((" on " <>) . T.pack) (ioeGetFileName err)
        <> " (" <> T.pack (ioeGetErrorString err) <> "). Check the path and your permissions before retrying."

-- Keep the command's diagnostic, without GHC's call site or the argument
-- list (which can include an authorisation header).
commandFailure :: SomeException -> Text
commandFailure exception
    | Just err <- E.fromException exception = fileFailure err
    | Just (Sh.ProcFailed command _ (ExitFailure code)) <- E.fromException exception =
        command <> " exited with status " <> T.pack (show code) <> ". Check the command output above before retrying."
    | Just (ErrorCall reason) <- E.fromException exception = T.pack reason
    | otherwise = "An unexpected error interrupted the command. Check the preceding output and the deployment state before retrying. Report the failure if it persists."

main :: IO ()
main = runCommand `E.catches`
    [ E.Handler (E.throwIO :: ExitCode -> IO ())
    , E.Handler (E.throwIO :: E.SomeAsyncException -> IO ())
    , E.Handler (profileDeployFailure 1 . ("hostenv-provider: " <>) . commandFailure)
    ]

runCommand :: IO ()
runCommand = do
    CLI cmd <- OA.execParser cliOpts
    case cmd of
        CmdPlan dryRun updates webhookProject -> do
            update <- case (updates, webhookProject) of
                (Just [input], Just project) | input == project && not dryRun ->
                    pure (Just (ProjectUpdates.WebhookUpdate project))
                (_, Just _) -> planFailure 1 "Use --webhook-project with a single matching --update-projects input and without --dry-run."
                (Just requested, Nothing) -> pure (Just (ProjectUpdates.ManualUpdate dryRun requested))
                (Nothing, Nothing) -> pure Nothing
            result <- ProjectUpdates.withPlanLock $ do
                configured <- ProjectUpdates.readPinBackend
                case (configured, update) of
                    (Left reason, _) -> pure (Left reason)
                    (Right backend, Just request) -> ProjectUpdates.updateProjects backend projectUpdateOps request
                    (Right ProjectUpdates.TackPins, Nothing) -> ProjectUpdates.planTack dryRun projectUpdateOps
                    (Right ProjectUpdates.NativePins, Nothing) -> runPlan dryRun
            case result of
                Left reason -> planFailure 1 reason
                Right (Left (ProjectUpdates.UpdateFailed reason)) -> planFailure 1 reason
                Right (Left (ProjectUpdates.WebhookProjectUnavailable reason)) -> planFailure 2 reason
                Right (Right targets) -> forM_ webhookProject $ \_ -> BLC.putStrLn (A.encode targets)
        CmdMigrateTack importOnly mode -> runTackMigration importOnly mode
        CmdDeployProfile profile expectedNode mSigningKeyPath dryRun -> runDeployProfile profile expectedNode mSigningKeyPath dryRun
        CmdCutoverProviderHandoff file mTok mZone verifyOnly -> do
            ticket <- readProviderHandoff file >>= either (planFailure 1) pure
            cutoverProviderHandoff ticket mTok mZone verifyOnly >>= either (planFailure 1) pure
        CmdRetireProviderSource revision profile source destination forceRemoteBuild hosts -> do
            unless (T.length revision `elem` [40, 64] && T.all isHexDigit revision &&
                validProfileName profile && all validNodeName [source, destination]) $
                planFailure 1 "Copy the full commit ID, the service account name and both server names from the move notice on Projects."
            runDeploy (Just source) Nothing Nothing Nothing forceRemoteBuild False [] [] [] False False Nothing
                (Just (ProviderSourceRetirement revision profile source destination hosts))
        CmdDeploy mNode mTok mZone forceRemoteBuild skipVerification skipMigrations migrationSources copies ignoreMigrationErrors mTicket mSigningKeyPath dryRun ->
            case mTicket of
                Nothing ->
                    runDeploy mNode mTok mZone mSigningKeyPath forceRemoteBuild skipVerification skipMigrations migrationSources copies ignoreMigrationErrors dryRun Nothing Nothing
                Just file -> do
                    result <- readProviderHandoff file
                    case result of
                        Left err -> planFailure 1 err
                        Right _
                            | skipVerification ->
                                planFailure 1 "Omit --skip-verification when preparing a provider service move."
                        Right handoff
                            | maybe True (== handoff.destination) mNode
                            , null skipMigrations, null migrationSources, null copies, not ignoreMigrationErrors ->
                                runDeploy (Just handoff.destination) mTok mZone mSigningKeyPath forceRemoteBuild False [handoff.profile] [] [] False dryRun (Just handoff) Nothing
                        Right _ -> planFailure 1 "Use the new server named in the ticket for this move and omit the migration options."
  where
    planFailure status reason = printProviderErrLine reason >> Sh.exitWith (ExitFailure status)
