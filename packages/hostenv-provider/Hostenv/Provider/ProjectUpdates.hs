module Hostenv.Provider.ProjectUpdates
    ( Ops (..)
    , PinBackend (..)
    , UpdateRequest (..)
    , UpdateError (..)
    , withPlanLock
    , readPinBackend
    , planTack
    , updateProjects
    ) where

import Control.Concurrent (QSem, newQSem, signalQSem, waitQSem)
import Control.Concurrent.Async (mapConcurrently)
import Control.Exception (bracket, bracket_, finally, mask_, onException)
import Control.Monad (foldM, forM, forM_, unless, void, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT, throwE, withExceptT)
import Data.Aeson ((.!=), (.:), (.:?))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as K
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (parseEither)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.List (sort)
import Data.Map.Strict qualified as M
import Data.Maybe (isNothing, isJust)
import Data.Scientific (floatingOrInteger)
import Data.Set qualified as S
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error (lenientDecode)
import Hostenv.Provider.SigningTarget (deployProfilePathInstallable)
import System.Directory qualified as Dir
import System.Environment (getEnvironment)
import System.Exit (ExitCode (..))
import System.FilePath ((</>), splitFileName, takeDirectory)
import System.IO (SeekMode (AbsoluteSeek), hClose, openBinaryTempFile)
import System.IO.Error (isDoesNotExistError, tryIOError)
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.IO qualified as Posix
import System.Process.Typed qualified as Proc
import Text.Read (readMaybe)
import Toml qualified

data Ops = Ops
    { checkHealth :: KM.KeyMap A.Object -> ([Text], [Text])
    , validatePlan :: BL.ByteString -> IO (Either Text ())
    , formatPlan :: BL.ByteString -> IO BL.ByteString
    , previewFile :: Text -> BL.ByteString -> IO ()
    , report :: Text -> IO ()
    , reportError :: Text -> IO ()
    }

type Planning = ExceptT Text IO

-- Both plan modes publish to the same checkout. The OS releases this lock
-- when the process exits, including after an interrupted plan.
withPlanLock :: IO a -> IO (Either Text a)
withPlanLock action = do
    (code, out, _) <- Proc.readProcess (Proc.proc "git" ["rev-parse", "--git-path", "hostenv-plan.lock"])
    case (code, T.strip (decodeOutput out)) of
        (ExitSuccess, path) | not (T.null path) -> do
            opened <- tryIOError (Posix.openFd (T.unpack path) Posix.WriteOnly Posix.defaultFileFlags{Posix.creat = Just 0o600})
            case opened of
                Left err -> pure (lockError err)
                Right fd -> bracket (pure fd) Posix.closeFd $ \lock -> do
                    result <- tryIOError (Posix.setLock lock (Posix.WriteLock, AbsoluteSeek, 0, 0))
                    either (pure . lockError) (const (Right <$> action)) result
        _ -> Right <$> action
  where
    lockError err = Left ("Could not lock the provider checkout for planning. Check for another plan process and retry. " <> T.pack (show err))

decodeOutput :: BL.ByteString -> Text
decodeOutput = TE.decodeUtf8With lenientDecode . BL.toStrict

run :: FilePath -> String -> [String] -> Planning Text
run directory program args = do
    let command = Proc.setWorkingDir directory (Proc.setStdin (Proc.byteStringInput BL.empty) (Proc.proc program args))
    -- Git hooks can export paths to the live repository and index.
    process <- if directory == "."
        then pure command
        else do
            environment <- lift getEnvironment
            let clean = filter ((`notElem` gitRepositoryVariables) . fst) environment
            let scoped = if program == "tack"
                    then ("TACK_DIR", directory </> ".tack") : filter ((/= "TACK_DIR") . fst) clean
                    else clean
            pure (Proc.setEnv scoped command)
    (code, out, err) <- io ("Could not run " <> T.pack program) $
        Proc.readProcess process
    case code of
        ExitSuccess -> pure (decodeOutput out)
        ExitFailure status -> throwE $
            T.pack (unwords (program : args)) <> " exited with status " <> T.pack (show status) <> ".\n"
                <> T.strip (decodeOutput out <> "\n" <> decodeOutput err)
  where
    gitRepositoryVariables =
        [ "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_PREFIX"
        , "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES"
        ]

io :: Text -> IO a -> Planning a
io context action = ExceptT $ either (Left . ((context <> ". ") <>) . T.pack . show) Right <$> tryIOError action

nix :: FilePath -> [String] -> Planning Text
nix directory = run directory "nix" . (["--extra-experimental-features", "nix-command flakes"] ++)

buildOutput :: FilePath -> String -> String -> Planning BL.ByteString
buildOutput directory system output = do
    path <- nix directory
        [ "build", "--no-update-lock-file", "--no-write-lock-file", "--no-link", "--print-out-paths"
        , ".#lib.provider.planPaths." <> system <> "." <> output
        ]
    readBytes (T.unpack (T.strip path))

data Candidate = Candidate
    { plan :: A.Object
    , rawPlan :: BL.ByteString
    , projects :: S.Set Text
    , environments :: KM.KeyMap A.Object
    }

buildCandidate :: FilePath -> String -> Planning Candidate
buildCandidate directory system = do
    raw <- buildOutput directory system "plan"
    plan <- either (throwE . ("Could not read the candidate plan. " <>) . T.pack) pure (A.eitherDecode' raw)
    (projects, environments) <- either
        (throwE . ("Could not read the project inventory in the candidate plan. Update the provider's Hostenv input and retry. " <>) . T.pack)
        pure (parseEither (\o -> (,) <$> o .: "projectInputs" <*> o .: "environments") plan)
    pure (Candidate plan raw (S.fromList projects) environments)

-- Compare the source each top-level input resolves to. Nix may rename lock
-- nodes when updating an input, so node names are not a reliable comparison.
lockSources :: BL.ByteString -> Either Text (M.Map Text A.Value)
lockSources bytes = either (Left . T.pack) Right $ do
    lock <- A.eitherDecode' bytes
    parseEither (A.withObject "flake lock" $ \o -> do
        root <- o .: "root"
        nodes <- o .: "nodes"
        let node key = maybe (fail ("Missing lock node " <> T.unpack key)) pure (KM.lookup (K.fromText key) nodes)
        rootNode <- node root
        inputs <- rootNode .:? "inputs" .!= KM.empty
        fmap M.fromList $ forM (KM.toList inputs) $ \(key, input) -> do
            source <- case input of
                A.String ref -> do
                    entry <- node ref
                    pure (A.Object (KM.filterWithKey (\key _ -> key == "original" || key == "locked") entry))
                follows -> pure follows
            pure (K.toText key, source)) lock

unchangedSources :: FilePath -> S.Set Text -> BL.ByteString -> BL.ByteString -> Planning ()
unchangedSources = compareSources lockSources

compareSources :: (BL.ByteString -> Either Text (M.Map Text A.Value)) -> FilePath -> S.Set Text -> BL.ByteString -> BL.ByteString -> Planning ()
compareSources readSources file allowed before after = do
    let parse = either (\reason -> throwE ("Could not read " <> T.pack file <> ". " <> reason)) pure . readSources
    old <- parse before
    new <- parse after
    forM_ (M.keys (old `M.union` new)) $ \name ->
        unless (S.member name allowed || M.lookup name old == M.lookup name new) $
            throwE ("The update would change unrelated input " <> name <> " in " <> T.pack file <> ".")

owner :: A.Object -> Maybe Text
owner env = case KM.lookup "providerInput" env of
    Just (A.String name) -> Just name
    _ -> Nothing

activationEvaluationLimit :: Ops -> FilePath -> IO Int
activationEvaluationLimit ops directory = do
    configured <- maxJobs []
    when (configured == Just 1) $ do
        automatic <- maxJobs ["--option", "max-jobs", "auto"]
        forM_ automatic $ \cpus ->
            when (cpus >= 8) $
                ops.report ("Nix max-jobs is 1, so Hostenv checks one environment at a time during project updates. "
                    <> "Nix detects " <> T.pack (show cpus) <> " CPUs. Increase max-jobs in your Nix configuration "
                    <> "to allow more evaluations and local builds in parallel. "
                    <> "See 'Checking several environments at once' in docs/provider-reference.md.")
    pure $ case configured of
        Just jobs | jobs > 0 -> jobs
        _ -> 4
  where
    maxJobs :: [String] -> IO (Maybe Int)
    maxJobs options = do
        result <- runExceptT (nix directory (options <> ["config", "show", "max-jobs"]))
        pure (either (const Nothing) (readMaybe . T.unpack . T.strip) result)

activationPaths :: QSem -> FilePath -> KM.KeyMap A.Object -> Planning [Text]
activationPaths slots directory environments = do
    targets <- forM (KM.toAscList environments) $ \(key, env) -> do
        let name = K.toText key
        node <- either
            (\reason -> throwE ("Could not read the deployment node for " <> name <> ". " <> T.pack reason))
            pure (parseEither (.: "node") env)
        pure (name, node)
    -- Each profile takes a separate Nix process. Bound parallel evaluations
    -- so large projects do not start one process per environment at once.
    results <- lift $ mapConcurrently
        (bracket_ (waitQSem slots) (signalQSem slots) . runExceptT . check)
        targets
    let errors = [reason | Left reason <- results]
    unless (null errors) $ throwE (T.intercalate "\n" errors)
    pure [path | Right path <- results]
  where
    check (name, node) =
        withExceptT (("Could not evaluate the activation package for " <> name <> " on " <> node <> ".\n") <>) $ do
            let target = deployProfilePathInstallable node name <> ".drvPath"
            nix directory ["eval", "--raw", "--no-update-lock-file", "--no-write-lock-file", T.unpack target]

prepareProject :: PinBackend -> Ops -> QSem -> FilePath -> String -> Candidate -> Text -> Planning Candidate
prepareProject backend ops slots directory system before project = do
    let unrelated = KM.filter ((/= Just project) . owner) . (.environments)
    previousPaths <- case backend of
        NativePins -> pure []
        TackPins -> do
            previous <- tackPlanBytes directory ops before
            writeCandidate directory system previous
            activationPaths slots directory (unrelated before)
    updatePin backend directory project
    after <- buildCandidate directory system
    unless (before.projects == after.projects) $
        throwE "The update would change which inputs are recognised as projects."
    unless (unrelated before == unrelated after) $
        throwE "The update would change the plan for another project."
    let projectEnvironments = KM.filter ((== Just project) . owner) . (.environments)
        (_, errors) = ops.checkHealth (projectEnvironments after)
        projectApps = map K.toText . KM.keys . projectEnvironments
        apps = sort (projectApps after)
        changedApps = projectApps before <> apps
    unless (null errors) $ throwE (T.unlines errors)
    case backend of
        NativePins -> do
            let appLock = directory </> "generated/flake.lock"
            beforeApps <- readBytes appLock
            previous <- either throwE pure (lockSources beforeApps)
            let relativeParent = A.object ["type" A..= ("path" :: Text), "path" A..= (".." :: Text)]
                checkoutParent = M.lookup "parent" previous == Just (A.object ["original" A..= relativeParent, "locked" A..= relativeParent])
                targets = ["parent" | checkoutParent] <> apps
                allowed = concatMap (\name -> [name, name <> "-cf"]) changedApps
            writeCandidate directory system after.rawPlan
            _ <- nix directory $ case targets of
                [] -> ["flake", "lock", "./generated"]
                _ -> ["flake", "update", "--flake", "./generated", "--"] <> map T.unpack targets
            readBytes appLock >>= unchangedSources "generated/flake.lock"
                (S.fromList (["parent" | checkoutParent] <> allowed)) beforeApps
        TackPins -> do
            beforeApps <- readBytes (directory </> tackLock)
            syncTackDeployment directory system apps
            readBytes (directory </> tackLock) >>= compareSources tackSources tackLock
                (tackChangedNames (map environmentPin changedApps)) beforeApps
            candidate <- tackPlanBytes directory ops after
            writeCandidate directory system candidate
            currentPaths <- activationPaths slots directory (unrelated after)
            unless (currentPaths == previousPaths) $
                throwE "The update would change an unrelated environment's activation package. Review shared Tack follows before updating projects."
    void (activationPaths slots directory (projectEnvironments after))
    state <- buildOutput directory system "state"
    io "Could not save the candidate environment reservations" $
        BL.writeFile (directory </> "generated/state.json") state
    pure after

readBytes :: FilePath -> Planning BL.ByteString
readBytes path = io ("Could not read " <> T.pack path) (BL.fromStrict <$> BS.readFile path)

writeCandidate :: FilePath -> String -> BL.ByteString -> Planning ()
writeCandidate directory system plan = do
    flake <- buildOutput directory system "flake"
    io "Could not write the candidate deployment flake and plan" $ do
        BL.writeFile (directory </> "generated/flake.nix") flake
        BL.writeFile (directory </> "generated/plan.json") plan
    _ <- run directory "git" ["add", "--force", "--", "generated/flake.nix", "generated/plan.json"]
    pure ()

environmentPin :: Text -> Text
environmentPin name = "env-" <> name

syncTackDeployment :: FilePath -> String -> [Text] -> Planning ()
syncTackDeployment directory system apps = do
    let path = directory </> tackManifest
        start = "# Begin Hostenv environment pins"
        end = "# End Hostenv environment pins"
    before <- decodeOutput <$> readBytes path
    let (prefix, managed) = T.breakOn (start <> "\n") before
        (_, suffix) = T.breakOn (end <> "\n") managed
    when (not (T.null managed) && T.null suffix) $
        throwE "The Hostenv environment pins in .tack/pins.toml are incomplete. Restore the manifest before planning."
    declarations <- nix directory
        [ "eval", "--json", "--no-update-lock-file", "--no-write-lock-file"
        , ".#lib.provider.tackPinDeclarations." <> system
        ]
    pins <- either throwE pure (renderEnvironmentPins (BL.fromStrict (TE.encodeUtf8 declarations)))
    let section = if T.null pins then "" else
            start <> "\n" <> T.stripEnd pins <> "\n" <> end <> "\n"
        updated = if T.null managed
            then before <> (if T.null section then "" else "\n" <> section)
            else prefix <> section <> T.drop (T.length end + 1) suffix
    when (before /= updated) $ do
        _ <- either (throwE . ("Could not add environment pins to .tack/pins.toml. " <>) . T.pack) pure (Toml.parse updated)
        io "Could not prepare the environment pins" (BS.writeFile path (TE.encodeUtf8 updated))
    unless (null apps) $ do
        _ <- run directory "tack" (["update", "--"] <> map (T.unpack . environmentPin) apps)
        pure ()
    after <- decodeOutput <$> readBytes path
    unless (after == updated) $
        throwE "Tack changed pins.toml during the update. Review the pin declarations before planning."
    _ <- run directory "git" ["add", "--all", "--", ".tack"]
    pure ()

renderEnvironmentPins :: BL.ByteString -> Either Text Text
renderEnvironmentPins bytes = do
    pins <- either (Left . ("Could not read the planned Tack environment pins. " <>) . T.pack) Right (A.eitherDecode' bytes)
    table <- tomlTable pins
    pure $ if KM.null pins then "" else
        T.unlines $ filter (/= "[inputs]") $ T.lines $ T.pack $ show $
            Toml.prettyToml (Toml.MkTable (M.singleton "inputs" ((), Toml.Table' () table)))
  where
    tomlTable values = Toml.MkTable . M.fromList <$> traverse field (KM.toList values)
    field (key, value) = (K.toText key,) . ((),) <$> tomlValue value
    tomlValue = \case
        A.String value -> Right (Toml.Text' () value)
        A.Bool value -> Right (Toml.Bool' () value)
        A.Number value -> Right (either (Toml.Double' ()) (Toml.Integer' ()) (floatingOrInteger value))
        A.Array values -> Toml.List' () <$> traverse tomlValue (foldr (:) [] values)
        A.Object values -> Toml.Table' () <$> tomlTable values
        A.Null -> Left "A generated Tack environment pin contains a null setting."

tackPlanBytes :: FilePath -> Ops -> Candidate -> Planning BL.ByteString
tackPlanBytes directory ops candidate = do
    lockHash <- T.strip <$> nix directory ["hash", "file", "--type", "sha256", "--base16", tackLock]
    manifestHash <- T.strip <$> nix directory ["hash", "file", "--type", "sha256", "--base16", tackManifest]
    let plan = KM.insert "_tackLock" (A.String lockHash) $
            KM.insert "_tackManifest" (A.String manifestHash) candidate.plan
    lift (ops.formatPlan (A.encode plan))


tackManifest, tackLock :: FilePath
tackManifest = ".tack/pins.toml"
tackLock = ".tack/pins.lock.json"

tackSources :: BL.ByteString -> Either Text (M.Map Text A.Value)
tackSources bytes = do
    lock <- either (Left . T.pack) Right (A.eitherDecode' bytes)
    case M.lookup "$declared" lock of
        Just (A.Object urls) -> Right $
            M.delete "$declared" lock <> M.fromList [("$declared/" <> K.toText name, url) | (name, url) <- KM.toList urls]
        _ -> Right lock

tackChangedNames :: [Text] -> S.Set Text
tackChangedNames = S.fromList . concatMap (\name -> [name, "$declared/" <> name])

updatePin :: PinBackend -> FilePath -> Text -> Planning ()
updatePin NativePins directory project = do
    let lock = directory </> "flake.lock"
    before <- readBytes lock
    _ <- nix directory ["flake", "update", "--", T.unpack project]
    readBytes lock >>= unchangedSources "flake.lock" (S.singleton project) before
updatePin TackPins directory project = do
    let lock = directory </> tackLock
    let manifest = directory </> tackManifest
    before <- readBytes lock
    declarations <- readBytes manifest
    _ <- run directory "tack" ["update", "--", T.unpack project]
    after <- readBytes lock
    compareSources tackSources tackLock (tackChangedNames [project]) before after
    currentDeclarations <- readBytes manifest
    unless (declarations == currentDeclarations) $
        throwE "Tack changed pins.toml during the update. Review the proposed pin changes and run Tack manually before planning."

snapshot :: [FilePath] -> FilePath -> Planning ()
snapshot planFiles directory = do
    paths <- run "." "git" ["ls-files", "-z", "--cached", "--deduplicate"]
    let tracked = filter (\path -> not (null path) && path `notElem` planFiles) (map T.unpack (T.splitOn "\0" paths))
    forM_ tracked $ \path -> do
        let destination = directory </> path
        io ("Could not copy " <> T.pack path <> " into the planning directory") $ do
            link <- pathIsLink path
            regular <- Dir.doesFileExist path
            when (link || regular) $ do
                Dir.createDirectoryIfMissing True (takeDirectory destination)
                if link
                    then Dir.getSymbolicLinkTarget path >>= flip Dir.createFileLink destination
                    else Dir.copyFile path destination

pathIsLink :: FilePath -> IO Bool
pathIsLink path = do
    result <- tryIOError (Dir.pathIsSymbolicLink path)
    case result of
        Left err | isDoesNotExistError err -> pure False
        Left err -> ioError err
        Right link -> pure link

readCheckoutFiles :: [FilePath] -> [FilePath] -> Planning [(FilePath, Maybe BL.ByteString)]
readCheckoutFiles directories paths = do
    forM_ (directories <> paths) $ \path -> do
        symlink <- io ("Could not inspect " <> T.pack path) (pathIsLink path)
        when symlink $ throwE ("Use a regular file or directory for " <> T.pack path <> " before planning.")
    forM paths $ \path -> do
        exists <- io ("Could not inspect " <> T.pack path) (Dir.doesFileExist path)
        content <- if exists then Just <$> readBytes path else pure Nothing
        pure (path, content)

tackArtifacts :: FilePath -> Planning [(FilePath, Maybe BL.ByteString)]
tackArtifacts directory = do
    paths <- run directory "git" ["ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", ".tack/patches", ".tack/diffs"]
    forM (filter (not . T.null) (T.splitOn "\0" paths)) $ \name -> do
        let path = T.unpack name
            file = directory </> path
        link <- io ("Could not inspect " <> name) (pathIsLink file)
        when link $ throwE ("Use a regular file for the Tack artifact " <> name <> ".")
        exists <- io ("Could not inspect " <> name) (Dir.doesFileExist file)
        content <- if exists then Just <$> readBytes file else pure Nothing
        pure (path, content)

artifactChanges :: [(FilePath, Maybe BL.ByteString)] -> [(FilePath, Maybe BL.ByteString)] -> [(FilePath, Maybe BL.ByteString)]
artifactChanges before after =
    [ (path, content) | (path, content) <- after, lookup path before /= Just content ]
    <> [(path, Nothing) | (path, Just _) <- before, lookup path after == Nothing]

writePublishedFile :: FilePath -> Maybe BL.ByteString -> IO ()
writePublishedFile path content = case content of
    Nothing -> do
        exists <- Dir.doesFileExist path
        when exists (Dir.removeFile path)
    Just bytes -> do
        Dir.createDirectoryIfMissing True (takeDirectory path)
        replaceFile path bytes


initCandidate :: FilePath -> [(FilePath, Maybe BL.ByteString)] -> Planning ()
initCandidate directory original = do
    snapshot (map fst original) directory
    io "Could not copy the current plan into the planning directory" $ do
        Dir.createDirectoryIfMissing True (directory </> "generated")
        forM_ original $ \(name, content) ->
            forM_ content $ \bytes -> do
                Dir.createDirectoryIfMissing True (takeDirectory (directory </> name))
                BL.writeFile (directory </> name) bytes
    _ <- run directory "git" ["init", "--quiet"]
    _ <- run directory "git" ["add", "--force", "--", "."]
    pure ()

planTack :: Bool -> Ops -> IO (Either UpdateError [Text])
planTack dryRun ops = fmap (either (Left . UpdateFailed) Right) $
    withSystemTempDirectory "hostenv-tack-plan" $ \directory -> runExceptT $ do
        let oldLock = "generated/flake.lock"
            files = [tackManifest, tackLock, "generated/flake.nix", "generated/state.json", "generated/plan.json"]
        original <- readCheckoutFiles ["generated", ".tack"] (files <> [oldLock])
        when (isJust (lookup "generated/plan.json" original >>= id) && isNothing (lookup "generated/state.json" original >>= id)) $
            throwE "Restore generated/state.json from version control before planning."
        artifacts <- tackArtifacts "."
        initCandidate directory (original <> artifacts)
        system <- T.unpack . T.strip <$> nix directory ["eval", "--impure", "--raw", "--expr", "builtins.currentSystem"]
        candidate <- buildCandidate directory system
        let (warnings, errors) = ops.checkHealth candidate.environments
        lift (mapM_ ops.reportError warnings)
        unless (null errors) $ throwE (T.unlines errors)
        syncTackDeployment directory system (map K.toText (KM.keys candidate.environments))
        plan <- tackPlanBytes directory ops candidate
        ExceptT (ops.validatePlan plan)
        if dryRun
            then do
                forM_ [tackManifest, tackLock] $ \path ->
                    readBytes (directory </> path) >>= lift . ops.previewFile (T.pack path)
                lift (ops.previewFile "generated/plan.json" plan)
            else do
                writeCandidate directory system plan
                state <- buildOutput directory system "state"
                io "Could not write the candidate environment reservations" $
                    BL.writeFile (directory </> "generated/state.json") state
                candidateFiles <- traverse (readBytes . (directory </>)) files
                io "Could not prepare the deployment directory" (Dir.createDirectoryIfMissing True "generated")
                candidateArtifacts <- tackArtifacts directory
                publish (original <> artifacts) (zip files (map Just candidateFiles) <>
                    [(oldLock, Nothing) | isJust (lookup oldLock original >>= id)] <>
                    artifactChanges artifacts candidateArtifacts)
        pure []

data UpdateRequest = ManualUpdate Bool [Text] | WebhookUpdate Text

data PinBackend = NativePins | TackPins

readPinBackend :: IO (Either UpdateError PinBackend)
readPinBackend = runExceptT $ withExceptT UpdateFailed $ do
    backend <- T.strip <$> withExceptT
        ("Could not read lib.provider.pinBackend. Check that flake.nix uses the Hostenv provider module or mkTackProvider. See 'Planning and deployment' in docs/provider-reference.md.\n" <>)
        (nix "." ["eval", "--raw", "--no-write-lock-file", ".#lib.provider.pinBackend"])
    case backend of
        "native" -> pure NativePins
        "tack" -> pure TackPins
        _ -> throwE ("Unknown provider pin backend '" <> backend <> "'. Check lib.provider.pinBackend in the provider flake. Use 'native' for flake inputs or 'tack' for Tack pins.")

data UpdateError
    = UpdateFailed Text
    | WebhookProjectUnavailable Text

updateProjects :: PinBackend -> Ops -> UpdateRequest -> IO (Either UpdateError [Text])
updateProjects backend ops request =
    withSystemTempDirectory "hostenv-project-updates" $ \directory -> runExceptT $ do
        original <- checked (readCheckoutFiles (["generated"] ++ tackDirectories) planFiles)
        artifacts <- checked $ case backend of
            NativePins -> pure []
            TackPins -> tackArtifacts "."
        checked $ do
            when (any (\path -> isNothing (lookup path original >>= id)) trialFiles) $
                throwE "Prepare a plan with the current project revisions before running plan --update-projects. The project pins and generated state and lock files are needed to retain previous revisions."
            initCandidate directory (original <> artifacts)

        forM_ webhookProject $ \input -> case backend of
            TackPins -> do
                metadata <- checked (nix directory ["eval", "--json", "--no-update-lock-file", ".#lib.provider.tackProjects"])
                projects <- either (throwE . UpdateFailed . ("Could not read the provider's Tack project group. " <>) . T.pack) pure $
                    A.eitherDecodeStrict' (TE.encodeUtf8 metadata)
                unless (KM.member (K.fromText input) (projects :: A.Object)) $
                    throwE (WebhookProjectUnavailable ("Project " <> input <> " is missing from the Tack projects group. Restore the pin before sending another webhook."))
            NativePins -> do
                -- An edited flake can have a stale lock. Ask Nix for the current
                -- input names without saving a new lock, even if no projects remain.
                metadata <- checked (nix directory ["flake", "metadata", "--json", "--no-write-lock-file", "."])
                locks <- either (throwE . UpdateFailed . ("Could not read provider flake metadata. " <>) . T.pack) pure $
                    A.eitherDecodeStrict' (TE.encodeUtf8 metadata) >>= parseEither (A.withObject "flake metadata" (.: "locks"))
                inputs <- either (throwE . UpdateFailed . ("Could not read the provider input list. " <>)) pure $
                    lockSources (A.encode (A.Object locks))
                unless (M.member input inputs) $
                    throwE (WebhookProjectUnavailable ("Provider input " <> input <> " is missing from flake.nix. Restore the input before sending another webhook."))

        system <- checked $ T.unpack . T.strip <$> nix directory ["eval", "--impure", "--raw", "--expr", "builtins.currentSystem"]
        baseline <- checked (buildCandidate directory system)
        case backend of
            NativePins -> checked $ do
                io "Could not prepare the baseline deployment plan" $
                    BL.writeFile (directory </> "generated/plan.json") baseline.rawPlan
                _ <- run directory "git" ["add", "--force", "--", "generated/plan.json"]
                pure ()
            TackPins -> pure ()
        let selected = if null requested then baseline.projects else S.fromList requested
        let unknown = selected S.\\ baseline.projects
        unless (S.null unknown) $
            throwE $ case webhookProject of
                Nothing -> UpdateFailed ("Unknown provider project input: " <> T.intercalate ", " (S.toList unknown) <> ".")
                Just input -> WebhookProjectUnavailable ("Provider input " <> input <> " is not a Hostenv project. Check its flake before sending another webhook.")
        slots <- lift (activationEvaluationLimit ops directory >>= newQSem)
        (accepted, rejected) <- checked (foldM (tryProject slots directory system) (baseline, []) (S.toList selected))
        let saved = selected S.\\ S.fromList rejected
        targets <- if S.null saved then pure [] else do
            (final, pretty) <- checked $ do
                final <- buildCandidate directory system
                finalFlake <- buildOutput directory system "flake"
                preparedFlake <- readBytes (directory </> "generated/flake.nix")
                unless (accepted.plan == final.plan && finalFlake == preparedFlake) $
                    throwE "The combined plan changed after saving environment reservations. Review the provider configuration and retry."
                let (warnings, errors) = ops.checkHealth final.environments
                lift (mapM_ ops.reportError warnings)
                unless (null errors) $
                    throwE (T.unlines errors <> "The combined plan was rejected before saving updates. See 'Fix a rejected health check' in docs/provider-reference.md.")
                pretty <- case backend of
                    NativePins -> lift (ops.formatPlan final.rawPlan)
                    TackPins -> tackPlanBytes directory ops final
                pure (final, pretty)
            targets <- case webhookProject of
                Just input -> either throwE pure (webhookTargets input (lookup "generated/plan.json" original >>= id) final)
                Nothing -> pure []
            checked (ExceptT (ops.validatePlan pretty))
            checked $ if dryRun
                then do
                    forM_ (rootLocks ++ nativeAppLock) $ \path -> do
                        bytes <- readBytes (directory </> path)
                        lift (ops.previewFile (T.pack path) bytes)
                    lift $ do
                        ops.previewFile "generated/plan.json" pretty
                        ops.report ("Dry run: project updates ready for " <> T.intercalate ", " (S.toList saved) <> ". No files changed.")
                else do
                    files <- case backend of
                        NativePins -> pure publishFiles
                        TackPins -> do
                            manifest <- readBytes (directory </> tackManifest)
                            if lookup tackManifest original == Just (Just manifest)
                                then pure publishFiles
                                else do
                                    staged <- run "." "git" ["show", ":" <> tackManifest]
                                    unless (lookup tackManifest original == Just (Just (BL.fromStrict (TE.encodeUtf8 staged)))) $
                                        throwE "Stage or revert your changes to .tack/pins.toml before accepting updated environment declarations."
                                    pure (tackManifest : publishFiles)
                    trial <- traverse (readBytes . (directory </>)) files
                    changedArtifacts <- case backend of
                        NativePins -> pure []
                        TackPins -> artifactChanges artifacts <$> tackArtifacts directory
                    publish (original <> artifacts) $
                        zip files (map Just trial) <> changedArtifacts <> [("generated/plan.json", Just pretty)]
                    lift (ops.report ("Prepared project updates for " <> T.intercalate ", " (S.toList saved) <> "."))
            pure targets
        unless (null rejected) $
            throwE (UpdateFailed ("Kept the previous revisions for " <> T.intercalate ", " (reverse rejected)
                <> ". See 'Update project revisions' in docs/provider-reference.md."))
        pure targets
  where
    checked :: Planning a -> ExceptT UpdateError IO a
    checked = withExceptT UpdateFailed

    tackDirectories = case backend of
        NativePins -> []
        TackPins -> [".tack"]
    rootLocks = case backend of
        NativePins -> ["flake.lock"]
        TackPins -> [tackLock]
    nativeAppLock = case backend of
        NativePins -> ["generated/flake.lock"]
        TackPins -> []
    publishFiles = rootLocks <> nativeAppLock <> ["generated/flake.nix", "generated/state.json"]
    trialFiles = case backend of
        NativePins -> publishFiles
        TackPins -> tackManifest : publishFiles
    planFiles = trialFiles <> ["generated/plan.json"]

    (dryRun, requested, webhookProject) = case request of
        ManualUpdate preview inputs -> (preview, inputs, Nothing)
        WebhookUpdate input -> (False, [input], Just input)

    tryProject slots directory system (previous, rejected) project = do
        backups <- traverse (readBytes . (directory </>)) planFiles
        artifacts <- case backend of
            NativePins -> pure []
            TackPins -> tackArtifacts directory
        outcome <- lift (runExceptT (prepareProject backend ops slots directory system previous project))
        case outcome of
            Right next -> pure (next, rejected)
            Left reason -> do
                io "Could not restore the previous candidate files" $
                    sequence_ (zipWith (BL.writeFile . (directory </>)) planFiles backups)
                case backend of
                    NativePins -> pure ()
                    TackPins -> do
                        current <- tackArtifacts directory
                        io "Could not restore the previous Tack artifacts" $
                            forM_ (artifactChanges current artifacts) $ \(path, content) ->
                                writePublishedFile (directory </> path) content
                        _ <- run directory "git" ["add", "--all", "--", ".tack"]
                        pure ()
                lift (ops.reportError ("Could not prepare update for " <> project <> ". " <> reason))
                pure (previous, project : rejected)

webhookTargets :: Text -> Maybe BL.ByteString -> Candidate -> Either UpdateError [Text]
webhookTargets input previous candidate = do
    previousBytes <- maybe (Left (UpdateFailed "Restore generated/plan.json or run plan before processing a webhook.")) Right previous
    previousEnvironments <- either (Left . UpdateFailed . ("Could not read the saved provider plan. " <>) . T.pack) Right $
        A.eitherDecode' previousBytes >>= parseEither (A.withObject "provider plan" (\plan -> plan .: "environments"))
    let project = KM.filter ((== Just input) . owner)
    let otherProjects = KM.filter ((/= Just input) . owner)
    unless (otherProjects previousEnvironments == otherProjects candidate.environments) $
        Left (UpdateFailed ("The update for " <> input <> " changes another project's environments. Review the provider plan before deploying."))
    let placements = parseEither (traverse (.: "node") . project)
    before <- either (Left . UpdateFailed . T.pack) Right (placements previousEnvironments)
    after <- either (Left . UpdateFailed . T.pack) Right (placements candidate.environments)
    let movedOrRemoved = any (\(name, node) -> KM.lookup name after /= Just node) (KM.toList before)
    -- An empty node list tells the service to deploy the fleet.
    if movedOrRemoved
        then Right []
        else if KM.null after
            then Left (WebhookProjectUnavailable ("Provider input " <> input <> " has no enabled environments to deploy. Check the project configuration before sending another webhook."))
            else Right (S.toList (S.fromList (KM.elems after)))

publish :: [(FilePath, Maybe BL.ByteString)] -> [(FilePath, Maybe BL.ByteString)] -> Planning ()
publish original files = do
    let recorded = original <> [(path, Nothing) | (path, _) <- files, lookup path original == Nothing]
    forM_ recorded $ \(path, before) -> do
        exists <- io ("Could not inspect " <> T.pack path) (Dir.doesFileExist path)
        current <- if exists then Just <$> readBytes path else pure Nothing
        unless (current == before) $
            throwE (T.pack path <> " changed while trying project updates. Review the changes and retry.")
    let changed = filter (\(path, bytes) -> lookup path original /= Just bytes) files
    ExceptT $ mask_ $ do
        let restore = forM_ changed $ \(path, _) ->
                writePublishedFile path (lookup path original >>= id)
        result <- runExceptT (do
            forM_ changed $ \(path, bytes) ->
                io ("Could not publish " <> T.pack path) (writePublishedFile path bytes)
            -- The validated plan may use lock changes that were already in the checkout.
            _ <- run "." "git" (["add", "--"] <> map fst files)
            pure ()) `onException` restore
        case result of
            Right () -> pure (Right ())
            Left reason -> do
                rollback <- tryIOError restore
                pure $ Left $ reason <> case rollback of
                    Right () -> "\nRestored the previous plan and lock files."
                    Left err -> "\nCould not restore every plan and lock file. Check git status before retrying. " <> T.pack (show err)

replaceFile :: FilePath -> BL.ByteString -> IO ()
replaceFile path bytes = do
    let (directory, name) = splitFileName path
    (temp, handle) <- openBinaryTempFile directory ("." <> name <> ".tmp-")
    let cleanup = do
            _ <- tryIOError (hClose handle)
            _ <- tryIOError (Dir.removeFile temp)
            pure ()
    (do
        BL.hPut handle bytes
        hClose handle
        exists <- Dir.doesFileExist path
        when exists (Dir.copyPermissions path temp)
        Dir.renameFile temp path
      ) `finally` cleanup
