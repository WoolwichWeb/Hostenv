{-# LANGUAGE OverloadedRecordDot #-}
import Control.Exception qualified as E
import Data.Aeson qualified as A
import Data.ByteString.Lazy.Char8 qualified as BLC
import Data.List.NonEmpty qualified as NE
import Data.Text.IO qualified as TIO
import Hostenv.Provider.Decision qualified as D
import Hostenv.Provider.Migration.Import (MigrationResult(..))
import System.IO (stderr, stdout, hSetEncoding, utf8)
import Control.Applicative ((<|>))
import Data.Text (Text)
import Data.Text qualified as T
import Hostenv.Provider.Operation
import Options.Applicative qualified as OA
import System.Exit (ExitCode(..), exitWith)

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
                <> OA.command "initialise" (OA.info (pure (CmdInitialise False)) (OA.progDesc "Create empty reservations for a new provider"))
                <> OA.command "adopt" (OA.info (pure (CmdInitialise True)) (OA.progDesc "Confirm this installation controls an existing provider"))
                <> OA.command "recover" (OA.info recoveryParser (OA.progDesc "Check restored reservations against the fleet before saving them"))
                <> OA.command "repair" (OA.info repairParser (OA.progDesc "Repair verified profile links and list any missing generations"))
                <> OA.command "restore" (OA.info restoreParser (OA.progDesc "Compare an earlier configuration with the selected generation"))
                <> OA.command "update" (OA.info (CmdPlan <$> dryRunOpt <*> (Just <$> OA.many (T.pack <$> OA.strArgument (OA.metavar "INPUT"))) <*> pure Nothing) (OA.progDesc "Update project revisions without deploying"))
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
            <*> OA.switch (OA.long "confirm" <> OA.help "Publish the earlier configuration with current reservations")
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
    OA.flag' CmdPrepare (OA.long "prepare-only" <> OA.help "Save the provider generation for review without publishing or deploying")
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


main :: IO ()
main = runCommand `E.catches`
    [ E.Handler (E.throwIO :: ExitCode -> IO ())
    , E.Handler (E.throwIO :: E.SomeAsyncException -> IO ())
    , E.Handler $ \err -> do
        TIO.hPutStrLn stderr ("hostenv-provider: " <> commandFailure err)
        exitWith (ExitFailure 1)
    ]

runCommand :: IO ()
runCommand = do
    mapM_ (flip hSetEncoding utf8) [stdout, stderr]
    CLI command <- OA.execParser cliOpts
    Report result progress <- runLocal command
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
