{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedRecordDot #-}
import Control.Monad.Trans.Except
import Control.Monad.Trans.Class (lift)
import System.Directory (doesFileExist)
import System.Posix.Process (executeFile)
import Hostenv.Provider.Publisher qualified as P
import Hostenv.Provider.Client qualified as C
import Hostenv.Provider.Protocol.V1 qualified as V
import Hostenv.Provider.ProjectUpdates (Planning, io)
import Control.Exception qualified as E
import Data.Aeson qualified as A
import Data.ByteString.Lazy.Char8 qualified as BLC
import Data.List.NonEmpty qualified as NE
import Data.Text.IO qualified as TIO
import Hostenv.Provider.Decision qualified as D
import Hostenv.Provider.Migration.Import (MigrationResult(..))
import System.IO (stdin, stderr, stdout, hIsTerminalDevice, hIsEOF, hFlush, hSetEncoding, utf8)
import Control.Applicative ((<|>))
import Data.Text (Text)
import Data.Map.Strict qualified as M
import Hostenv.Provider.Generation qualified as Gen
import Hostenv.Provider.Request qualified as R
import Control.Monad (foldM, forM_, when)
import Data.Text qualified as T
import Hostenv.Provider.Events
import Hostenv.Provider.Operation
import Options.Applicative qualified as OA
import System.Exit (ExitCode(..), exitWith)

data Command
    = CmdPlan {planPreview :: Bool, projectUpdates :: Maybe [Text], webhookProject :: Maybe Text}
    | CmdStatus (Maybe Text)
    | CmdServe
    | CmdInitialise Bool
    | CmdRecover (Maybe FilePath) Bool [Text]
    | CmdPrepare
    | CmdRequest (Maybe String) DeploymentCommand
    | CmdRestore String RestoreMode
    | CmdRepair (Maybe Integer) Bool
    | CmdMigrateTack Bool TackMigrationMode
    | CmdCutoverProviderHandoff Text (Maybe Text) (Maybe Text) Bool
    | CmdRetireProviderSource Text Text Text Text Bool [Text]

data RestoreMode = Ask | Compare | Confirm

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

parseMigrationSource :: Text -> Maybe (Text, Text)
parseMigrationSource raw =
    let (envName, rest) = T.breakOn "=" raw
        nodeName = T.drop 1 rest
     in if T.null envName || T.null rest || T.null nodeName
            then Nothing
            else Just (envName, nodeName)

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
            ( OA.command "status" (OA.info (CmdStatus <$> OA.optional (OA.strOption (OA.long "request" <> OA.metavar "ID" <> OA.help "Follow a hosted request"))) (OA.progDesc "Show the publisher, generations and deployment results"))
                <> OA.command "serve" (OA.info (pure CmdServe) (OA.progDesc "Open a private browser session for this checkout"))
                <> OA.command "initialise" (OA.info (pure (CmdInitialise False)) (OA.progDesc "Create empty reservations for a new provider"))
                <> OA.command "adopt" (OA.info (pure (CmdInitialise True)) (OA.progDesc "Confirm this installation controls an existing provider"))
                <> OA.command "recover" (OA.info recoveryParser (OA.progDesc "Check restored reservations against the fleet before saving them"))
                <> OA.command "repair" (OA.info repairParser (OA.progDesc "Repair verified profile links and list any missing generations"))
                <> OA.command "restore" (OA.info restoreParser (OA.progDesc "Compare an earlier configuration with the selected generation"))
                <> OA.command "update" (OA.info (CmdPlan <$> dryRunOpt <*> (Just <$> OA.many (T.pack <$> OA.strArgument (OA.metavar "INPUT"))) <*> webhookProjectOpt) (OA.progDesc "Update project revisions without deploying"))
                <> OA.command "migrate-tack" (OA.info migrateTackParser (OA.progDesc "Convert this provider checkout to Tack"))
                <> OA.command "deploy" (OA.info deployParser (OA.progDesc "Deploy the fleet, one node or one existing environment"))
                <> OA.command "cutover-provider-handoff" (OA.info cutoverParser (OA.progDesc "Point the webhook hostnames at the new server"))
                <> OA.command "retire-provider-source" (OA.info retirementParser (OA.progDesc "Remove the old provider service account after a move"))
            )
  where
    recoveryParser =
        CmdRecover
            <$> OA.optional (OA.strOption (OA.long "archive" <> OA.metavar "STORE-PATH" <> OA.help "Recover a copied Nix generation into an empty Git checkout"))
            <*> OA.switch (OA.long "confirm" <> OA.help "Save the reviewed reservations and restore any archived source")
            <*> OA.many (OA.strOption (OA.long "unmanaged" <> OA.metavar "NODE=ACCOUNT" <> OA.help "Identify an unrelated Unix account after checking its owner"))
    repairParser =
        CmdRepair
            <$> OA.optional (OA.option OA.auto (OA.long "remove" <> OA.metavar "NUMBER" <> OA.help "Review an obsolete broken link for removal"))
            <*> OA.switch (OA.long "confirm" <> OA.help "Remove the reviewed link")
    restoreParser =
        CmdRestore
            <$> OA.strArgument (OA.metavar "NUMBER" <> OA.help "Number from a retained provider-plan-N-link")
            <*> (OA.flag' Compare (OA.long "dry-run" <> OA.help "Show the differences without changing the selection")
                 <|> OA.flag' Confirm (OA.long "confirm" <> OA.help "Select the earlier configuration with the current reservations without prompting")
                 <|> pure Ask)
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
    OA.flag' (CmdPlan False Nothing Nothing) (OA.long "publish-only" <> OA.help "Publish the local plan and reservations without activating servers")
    <|> OA.flag' CmdPrepare (OA.long "prepare-only" <> OA.help "Save the provider generation for review without publishing or deploying")
    <|> (CmdRequest <$> OA.optional (OA.strOption (OA.long "generation" <> OA.metavar "ID" <> OA.help "Use a prepared or selected generation for this deployment")) <*> deployOptions)

deployOptions :: OA.Parser DeploymentCommand
deployOptions =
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

webhookProjectOpt :: OA.Parser (Maybe Text)
webhookProjectOpt =
    OA.optional (T.pack <$> OA.strOption (OA.long "webhook-project" <> OA.internal))

cliOpts :: OA.ParserInfo CLI
cliOpts =
    OA.info
        (cliParser OA.<**> OA.helper)
        ( OA.fullDesc
            <> OA.header "Hostenv provider CLI"
        )


requestFor :: Command -> Either Text R.Operation
requestFor command = case command of
    CmdStatus{} -> Left "Use status to inspect deployment results."
    CmdServe -> Left "Use serve to start the browser session."
    CmdPlan preview updates webhook -> do
        change <- case (updates, webhook) of
            (Just [input], Just project) | input == project && not preview -> Right (R.ProjectDelivery project)
            (_, Just _) -> Left "Use --webhook-project with a single matching update input and without --dry-run."
            (Just inputs, Nothing) -> Right (R.UpdateProjects inputs)
            (Nothing, Nothing) -> Right R.CurrentInputs
        pure (R.Plan (R.PlanRequest (intent preview) change))
    CmdInitialise adopt -> pure (if adopt then R.Adopt else R.Initialise)
    CmdPrepare -> pure R.PrepareGeneration
    CmdRecover path confirm unmanaged -> pure (R.Recover path confirm unmanaged)
    CmdRestore number mode -> pure (R.CompareOrRestore number (approveRestore number mode))
    CmdRepair number confirm -> pure (R.Repair number confirm)
    CmdMigrateTack only mode -> pure (R.ImportTack only (intent (mode == PreviewTack)))
    CmdCutoverProviderHandoff ticket token zone check ->
        pure (R.Cutover ticket (R.DeploymentAccess token zone Nothing) check)
    CmdRetireProviderSource revision profile source destination remote hosts ->
        pure (R.RetireSource revision profile source destination (build remote) hosts)
    CmdRequest saved deployment -> do
        let execute preview access request = case (saved,preview) of
                (Just _,True) -> Left "Deploy a saved generation without --dry-run."
                (_,True) -> pure (R.PreviewDeployment access request)
                (_,False) -> pure (R.Deploy (maybe R.WorkingTree R.SavedGeneration saved) access request)
        case deployment of
            CmdDeployProfile name server key preview ->
                execute preview (R.defaultAccess{R.signingKey = key}) (R.deployment (Gen.Profile name server))
            CmdDeploy server token zone remote skip excluded overrides copies ignore ticket key preview -> do
                sources <- traverse sourceFor overrides
                choices <- foldM addChoice M.empty (sources <> [(name,R.SkipMigration) | name <- excluded])
                let access = R.DeploymentAccess token zone key
                    scope = maybe Gen.Fleet (Gen.Nodes . NE.singleton) server
                    request = (R.deployment scope)
                        { R.buildMode = build remote
                        , R.verification = if skip then R.SkipChecks else R.RunChecks
                        , R.migrationChoices = choices
                        , R.onMigrationFailure = if ignore then R.ContinueOnFailure else R.StopOnFailure
                        , R.cancelledMoves = map (uncurry R.CancelledMove) copies
                        }
                case ticket of
                    Nothing -> execute preview access request
                    Just path -> do
                        when skip (Left "Omit --skip-verification when preparing a provider service move.")
                        when (saved /= Nothing || not (M.null choices && null copies) || ignore) $
                            Left "Prepare a provider service move without --generation or migration options."
                        pure (R.PrepareMove path server access (build remote) (intent preview))
  where
    intent preview = if preview then R.Preview else R.Execute
    build remote = if remote then R.ForceRemoteBuild else R.ConfiguredBuild
    sourceFor raw = case parseMigrationSource raw of
        Just (name,node) | validProfileName name && validNodeName node -> pure (name,R.FromServer node)
        _ -> Left ("Invalid --migration-source value '" <> raw <> "'. Expected ENV=NODE.")
    addChoice choices (name,choice)
        | not (validProfileName name) = Left ("Check the environment name in the migration options for " <> name <> ".")
        | M.member name choices = Left ("Choose just one migration option for " <> name <> ". Use --migration-source once or --skip-migrations.")
        | otherwise = pure (M.insert name choice choices)

main :: IO ()
main = runCommand `E.catches`
    [ E.Handler (E.throwIO :: ExitCode -> IO ())
    , E.Handler (E.throwIO :: E.SomeAsyncException -> IO ())
    , E.Handler $ \err -> do
        TIO.hPutStrLn stderr ("hostenv: " <> commandFailure err)
        exitWith (ExitFailure 1)
    ]

approveRestore :: String -> RestoreMode -> IO Bool
approveRestore _ Compare = pure False
approveRestore _ Confirm = pure True
approveRestore number Ask = do
    interactive <- (&&) <$> hIsTerminalDevice stdin <*> hIsTerminalDevice stdout
    if not interactive then do
        TIO.hPutStrLn stderr "Preview only. Use --confirm to select the earlier configuration with the reservations current when that command runs."
        pure False
    else do
        putStr ("Select generation " <> number <> "’s configuration with the reservations shown above? This will not deploy it. [y/N] ")
        hFlush stdout
        end <- hIsEOF stdin
        answer <- if end then pure "" else T.toLower . T.strip <$> TIO.getLine
        let yes = answer `elem` ["y","yes"]
        when (not yes) (putStrLn "Restore cancelled.")
        pure yes

terminal :: Output
terminal = Output line (TIO.hPutStrLn stderr) display
  where
    line text = TIO.putStrLn text >> hFlush stdout
    name (Target server profile) = server <> "." <> profile
    display event = do
        case event of
            RetiredDnsRecord host destination -> TIO.hPutStrLn stderr (retiredDnsWarning host destination)
            DeploymentPlanned store _ _ -> line ("Deploying generation " <> T.takeWhileEnd (/= '/') (T.pack store) <> " at " <> T.pack store)
            ProfileInspected (Target server profile) path ->
                line ("Checked the installed profile " <> profile <> " on " <> server <> maybe ". No profile is installed." ((". Found " <>) . T.pack) path)
            Activated target -> line ("Activated " <> name target <> ".")
            VerificationFinished target result -> line $ case result of
                ChecksPassed -> "Verification passed for " <> name target <> "."
                ChecksFailed reason -> "Verification failed for " <> name target <> ". " <> reason
                ChecksSkipped -> "Skipped verification for " <> name target <> "."
                NoChecksRequired -> "No checks configured for " <> name target <> "."
            TargetFailed target problem -> TIO.hPutStrLn stderr (name target <> ". " <> problemText problem)
            TargetConfirmed target -> line ("Confirmed " <> name target <> ".")
            _ -> pure ()
        pure (Right ())

runCommand :: IO ()
runCommand = do
    mapM_ (flip hSetEncoding utf8) [stdout, stderr]
    CLI command <- OA.execParser cliOpts
    outcome <- runExceptT (dispatch command)
    either (\why -> TIO.hPutStrLn stderr why >> exitWith (ExitFailure 1)) pure outcome

dispatch :: Command -> Planning ()
dispatch CmdServe = do
    publisher <- P.publisherAt "."
    when (publisher == P.Hosted) $ do
        dest <- P.destination
        lift (TIO.putStrLn (C.destinationName dest))
        interactive <- lift (hIsTerminalDevice stdin)
        _ <- C.credential dest interactive
        pure ()
    io "Could not open the private session. Run the packaged CLI with nix run .#provider-cli -- serve"
        (executeFile "hostenv-provider-service" True ["--local"] Nothing)
dispatch command = do
    managed <- lift (doesFileExist "flake.nix")
    publisher <- case command of
        CmdRequest{} | managed -> P.publisherAt "."
        CmdPrepare -> P.publisherAt "."
        CmdPlan{} -> P.publisherAt "."
        CmdStatus{} -> P.publisherAt "."
        _ -> pure P.Local
    case publisher of
        P.Local -> case command of
            CmdStatus Nothing -> do
                rev <- C.localRevision
                view <- P.snapshot "." "local" rev True
                lift (printView view >> suggest)
            CmdStatus _ -> throwE "This checkout selects local deployment. Check status without --request to inspect installed profiles."
            _ -> lift $ do
                local command
                case command of
                    CmdRequest _ CmdDeploy{dryRun=False} | managed -> suggest
                    _ -> pure ()
        P.Hosted -> do
            dest <- P.destination
            rev <- C.localRevision
            lift (TIO.putStrLn ("Publisher service. " <> C.destinationName dest <> "  Workstation " <> rev))
            key <- lift C.randomId
            interactive <- lift (hIsTerminalDevice stdin)
            let run op = C.remote dest interactive (V.Request key op) display
                display reply = case reply of
                    V.View _ view -> printView view
                    V.Progress _ msg -> TIO.putStrLn msg
                    V.Finished True msg -> TIO.putStrLn msg
                    V.Finished False msg -> TIO.hPutStrLn stderr msg >> exitWith (ExitFailure 1)
                    _ -> pure ()
            case command of
                CmdStatus Nothing -> run V.Status
                CmdStatus (Just identifier) -> run (V.Follow identifier 0)
                _ -> do
                    task <- either throwE pure (requestFor command >>= hostedTask)
                    lift (TIO.putStrLn ("Request " <> key) >> hFlush stdout)
                    withExceptT (<> ("\nCheck hostenv status --request " <> key <> " before submitting again.")) (run (V.Submit rev task))

hostedTask :: R.Operation -> Either Text V.Task
hostedTask R.PrepareGeneration = Right V.Prepare
hostedTask (R.Plan (R.PlanRequest intent (R.UpdateProjects names))) = Right (V.Update (intent == R.Preview) names)
hostedTask (R.Deploy source access request) =
    V.Deploy (case source of R.WorkingTree -> Nothing; R.SavedGeneration name -> Just (T.pack name)) <$> publicTarget access request
hostedTask (R.PreviewDeployment access request) = V.Preview <$> publicTarget access request
hostedTask _ = Left "Use deploy, deploy --prepare-only or update with the service publisher."

publicTarget :: R.DeploymentAccess -> R.DeploymentRequest -> Either Text V.Target
publicTarget (R.DeploymentAccess Nothing Nothing Nothing) request
    | request == R.deployment request.scope = case request.scope of
        Gen.Fleet -> Right V.Fleet
        Gen.Nodes (name NE.:| []) -> Right (V.Server name)
        Gen.Profile name node -> Right (V.Environment name node)
        _ -> Left "Choose one server or the whole fleet."
publicTarget _ _ = Left "The service supplies deployment access and checks. Remove local credentials and build, verification or migration overrides."

printView :: V.Snapshot -> IO ()
printView view = do
    TIO.putStrLn ("Publisher " <> view.publisher <> "  Revision " <> if T.null view.revision then "unavailable" else view.revision)
    forM_ view.checkoutRevision (TIO.putStrLn . ("Managed checkout " <>))
    TIO.putStrLn ("Selected generation " <> maybe "none" id view.selected)
    mapM_ (TIO.putStrLn . ("Prepared generation " <>)) view.prepared
    mapM_ TIO.putStrLn (view.projects <> view.servers <> view.deployments)

suggest :: IO ()
suggest = runExceptT P.destination >>= \case
    Right dest -> do
        ok <- C.ready dest
        when ok $ TIO.putStrLn ("The worker is ready for " <> C.destinationName dest <>
            ". To use it, set provider.deployment.publisher = \"service\"; and publish the change on the provider branch.")
    _ -> pure ()

local :: Command -> IO ()
local command = do
    Report result progress <- case requestFor command of
        Left reason -> do
            TIO.hPutStrLn stderr reason
            exitWith (ExitFailure 1)
        Right request -> runLocalWith terminal request
    case (command, result) of
        (_, Held problem) -> do
            TIO.hPutStrLn stderr (problemText problem)
            exitWith $ ExitFailure $ case problem of
                Unavailable _ -> 2
                Review _ -> 3
                Cancelled _ -> 4
                _ -> 1
        (CmdPlan _ _ (Just _), Published) ->
            -- Preserve the original private command's JSON output.
            BLC.putStrLn $ A.encode $ case progress.targets of
                D.Servers nodes -> NE.toList nodes
                D.OneProfile _ node -> [node]
                _ -> []
        (CmdMigrateTack importOnly mode, Migrated migration)
            | mode == ApplyTackJson -> BLC.putStrLn (A.encode migration.migrationWarnings)
            | otherwise -> do
                mapM_ (TIO.hPutStrLn stderr . ("Warning. " <>)) migration.migrationWarnings
                case migration.migrationDiff of
                    Just patch -> TIO.putStr patch
                    Nothing -> do
                        putStrLn $
                            if importOnly then "Imported dependency declarations into .tack/pins.toml."
                            else "Imported the dependency declarations and updated flake.nix to use Tack."
                        putStrLn "Review the changes and run tack update. See docs/provider-service-reference.md#migrate-manually."
        _ -> pure ()
