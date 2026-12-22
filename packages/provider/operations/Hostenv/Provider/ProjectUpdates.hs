module Hostenv.Provider.ProjectUpdates
    ( Ops (..), UpdatePins, localPins
    , PinBackend (..)
    , UpdateRequest (..)
    , UpdateResult (..)
    , withPlanLock
    , readPinBackend, readTackProjects
    , planProvider, prepareProvider, initCandidate, withCandidate
    , Planning, run, nix, io, readBytes, readCheckoutFiles, replaceFile, writePublishedFile
    , pathIsLink, tackArtifacts, artifactChanges, snapshot
    , updateProjects
    ) where

import Control.Concurrent (QSem, newQSem, signalQSem, waitQSem)
import Control.Concurrent.Async (mapConcurrently)
import Control.Exception (bracket, bracket_, finally)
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
import Data.Maybe (isNothing)
import Data.Scientific (floatingOrInteger)
import Data.Set qualified as S
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error (lenientDecode)
import Hostenv.Provider.Decision qualified as D
import Hostenv.Provider.Events qualified as E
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

-- During planning the candidate inventory may include new environments.
-- Pass their actual providerInput values to the hosted permission check.
type UpdatePins = FilePath -> A.Object -> [Text] -> Updating ()

-- Retain source failures through candidate generation. A worker can then
-- wait for permission, request a correction or retry a temporary outage.
type Updating = ExceptT E.Problem IO

checked :: Planning a -> Updating a
checked = withExceptT (E.Failure E.Validation)

localPins :: UpdatePins
localPins directory _ names = checked $ void $ run directory "tack" (["update","--"] <> map T.unpack names)

data Ops = Ops
    { checkout :: FilePath
    , updatePins :: UpdatePins
    , checkHealth :: KM.KeyMap A.Object -> ([Text], [Text])
    , startingFiles :: [(FilePath, Maybe BL.ByteString)]
    , finish :: FilePath -> [FilePath] -> Planning ()
    , formatPlan :: BL.ByteString -> Planning BL.ByteString
    , report :: Text -> IO ()
    , reportError :: Text -> IO ()
    }

type Planning = ExceptT Text IO

-- Both plan modes publish to the same checkout. The OS releases this lock
-- when the process exits, including after an interrupted plan.
withPlanLock :: FilePath -> IO a -> IO (Either Text a)
withPlanLock checkout action = do
    (code, out, err) <- Proc.readProcess (Proc.proc "git" ["-C", checkout, "rev-parse", "--path-format=absolute", "--git-common-dir"])
    case (code, T.strip (decodeOutput out)) of
        (ExitSuccess, path) | not (T.null path) -> do
            opened <- tryIOError (Posix.openFd (T.unpack path </> "hostenv-plan.lock") Posix.WriteOnly Posix.defaultFileFlags{Posix.creat = Just 0o600})
            case opened of
                Left failure -> pure (lockError failure)
                Right fd -> bracket (pure fd) Posix.closeFd $ \lock -> do
                    result <- tryIOError (Posix.setLock lock (Posix.WriteLock, AbsoluteSeek, 0, 0))
                    either (pure . lockError) (const (Right <$> action)) result
        _ -> pure (Left ("Could not locate the planning lock. Run this command from the provider Git checkout. " <> decodeOutput err))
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

relativeParent :: BL.ByteString -> Bool
relativeParent bytes =
    let path = A.object ["type" A..= ("path" :: Text), "path" A..= (".." :: Text)]
        parent = A.object ["original" A..= path, "locked" A..= path]
    in (M.lookup "parent" <$> lockSources bytes) == Right (Just parent)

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

prepareProject :: PinBackend -> Ops -> QSem -> FilePath -> String -> Candidate -> Text -> Updating Candidate
prepareProject backend ops slots directory system before project = do
    let unrelated = KM.filter ((/= Just project) . owner) . (.environments)
    previousPaths <- checked $ case backend of
        NativePins -> pure []
        TackPins -> do
            previous <- tackPlanBytes directory ops.formatPlan before
            writeCandidate directory system previous
            activationPaths slots directory (unrelated before)
    updatePin ops.updatePins backend directory project
    after <- checked (buildCandidate directory system)
    unless (before.projects == after.projects) $
        throwE $ E.Failure E.Validation "The update would change which inputs are recognised as projects."
    unless (unrelated before == unrelated after) $
        throwE $ E.Failure E.Validation "The update would change the plan for another project."
    let projectEnvironments = KM.filter ((== Just project) . owner) . (.environments)
        (_, errors) = ops.checkHealth (projectEnvironments after)
        projectApps = map K.toText . KM.keys . projectEnvironments
        apps = sort (projectApps after)
        changedApps = projectApps before <> apps
    unless (null errors) $ throwE (E.Failure E.Validation (T.unlines errors))
    case backend of
        NativePins -> checked $ do
            let appLock = directory </> "generated/flake.lock"
            beforeApps <- readBytes appLock
            let checkoutParent = relativeParent beforeApps
                targets = ["parent" | checkoutParent] <> apps
                allowed = concatMap (\name -> [name, name <> "-cf"]) changedApps
            writeCandidate directory system after.rawPlan
            _ <- nix directory $ case targets of
                [] -> ["flake", "lock", "./generated"]
                _ -> ["flake", "update", "--flake", "./generated", "--"] <> map T.unpack targets
            readBytes appLock >>= unchangedSources "generated/flake.lock"
                (S.fromList (["parent" | checkoutParent] <> allowed)) beforeApps
        TackPins -> do
            beforeApps <- checked (readBytes (directory </> tackLock))
            syncTackDeployment ops.updatePins after.plan directory system apps
            checked $ readBytes (directory </> tackLock) >>= compareSources tackSources tackLock
                (tackChangedNames (map environmentPin changedApps)) beforeApps
            candidate <- checked (tackPlanBytes directory ops.formatPlan after)
            checked (writeCandidate directory system candidate)
            currentPaths <- checked (activationPaths slots directory (unrelated after))
            unless (currentPaths == previousPaths) $
                throwE $ E.Failure E.Validation "The update would change an unrelated environment's activation package. Review shared Tack follows before updating projects."
    checked $ void (activationPaths slots directory (projectEnvironments after))
    state <- checked $ buildOutput directory system "state"
    checked $ io "Could not save the candidate environment reservations" $
        BL.writeFile (directory </> "state.json") state
    pure after

readBytes :: FilePath -> Planning BL.ByteString
readBytes path = io ("Could not read " <> T.pack path) (BL.fromStrict <$> BS.readFile path)

writeCandidate :: FilePath -> String -> BL.ByteString -> Planning ()
writeCandidate directory system plan = do
    flake <- buildOutput directory system "flake"
    io "Could not write the candidate deployment flake and plan" $ do
        BL.writeFile (directory </> "generated/flake.nix") flake
        BL.writeFile (directory </> "generated/plan.json") plan
    _ <- withExceptT ("Git could not stage the candidate plan. Check the temporary directory and Git permissions before retrying.\n" <>) $
        run directory "git" ["add", "--force", "--", "generated/flake.nix", "generated/plan.json"]
    pure ()

environmentPin :: Text -> Text
environmentPin name = "env-" <> name

syncTackDeployment :: UpdatePins -> A.Object -> FilePath -> String -> [Text] -> Updating ()
syncTackDeployment update plan directory system apps = do
    updated <- checked (prepareEnvironmentPins directory system)
    unless (null apps) $ update directory plan (map environmentPin apps)
    checked $ do
        after <- decodeOutput <$> readBytes (directory </> tackManifest)
        unless (after == updated) $
            throwE "Tack changed pins.toml during the update. Review the pin declarations before planning."
        void (run directory "git" ["add", "--all", "--", ".tack"])

prepareEnvironmentPins :: FilePath -> String -> Planning Text
prepareEnvironmentPins directory system = do
    let path = directory </> tackManifest
        start = "# Begin Hostenv environment pins"
        end = "# End Hostenv environment pins"
    before <- decodeOutput <$> readBytes path
    let (prefix, managed) = T.breakOn (start <> "\n") before
        (old, suffix) = T.breakOn (end <> "\n") managed
    when (not (T.null managed) && T.null suffix) $
        throwE "The Hostenv environment pins in .tack/pins.toml are incomplete. Restore the manifest before planning."
    declarations <- nix directory
        [ "eval", "--json", "--no-update-lock-file", "--no-write-lock-file"
        , ".#lib.provider.tackPinDeclarations." <> system
        ]
    entries <- either (throwE . ("Could not read the planned Tack environment pins. " <>) . T.pack) pure
        (A.eitherDecodeStrict' (TE.encodeUtf8 declarations))
    pins <- either throwE pure (renderEnvironmentPins entries)
    let section = if T.null pins then "" else
            start <> "\n" <> T.stripEnd pins <> "\n" <> end <> "\n"
        updated = if T.null managed
            then before <> (if T.null section then "" else "\n" <> section)
            else prefix <> section <> T.drop (T.length end + 1) suffix
    when (before /= updated) $ do
        _ <- either (throwE . ("Could not add environment pins to .tack/pins.toml. " <>) . T.pack) pure (Toml.parse updated)
        removeRetiredPins directory old entries
        io "Could not prepare the environment pins" (BS.writeFile path (TE.encodeUtf8 updated))
    pure updated

-- A project can retire its last environment. Calling 'tack update'
-- without a name would refresh every unrelated repository. Remove only
-- entries that belonged to the previous generated section.
removeRetiredPins :: FilePath -> Text -> A.Object -> Planning ()
removeRetiredPins directory old entries = do
    Toml.MkTable previous <- either (throwE . ("Could not read the previous environment pins. " <>) . T.pack) pure (Toml.parse old)
    let names = case M.lookup "inputs" previous of
            Just (_, Toml.Table' _ (Toml.MkTable inputs)) -> M.keys inputs
            _ -> []
        removed = [n | n <- names, "env-" `T.isPrefixOf` n, not (KM.member (K.fromText n) entries)]
    unless (null removed) $ do
        remaining <- run directory "jq"
            [ "-e", "--argjson", "removed", T.unpack (decodeOutput (A.encode removed))
            , "reduce $removed[] as $name (. ; del(.[$name], .[\"$declared\"][$name]))", tackLock
            ]
        io "Could not remove retired environments from .tack/pins.lock.json" $
            BS.writeFile (directory </> tackLock) (TE.encodeUtf8 remaining)

renderEnvironmentPins :: A.Object -> Either Text Text
renderEnvironmentPins pins = do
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

tackPlanBytes :: FilePath -> (BL.ByteString -> Planning BL.ByteString) -> Candidate -> Planning BL.ByteString
tackPlanBytes directory formatPlan candidate = do
    lockHash <- T.strip <$> nix directory ["hash", "file", "--type", "sha256", "--base16", tackLock]
    manifestHash <- T.strip <$> nix directory ["hash", "file", "--type", "sha256", "--base16", tackManifest]
    let plan = KM.insert "_tackLock" (A.String lockHash) $
            KM.insert "_tackManifest" (A.String manifestHash) candidate.plan
    formatPlan (A.encode plan)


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

updatePin :: UpdatePins -> PinBackend -> FilePath -> Text -> Updating ()
updatePin _ NativePins directory project = checked $ do
    let lock = directory </> "flake.lock"
    before <- readBytes lock
    _ <- nix directory ["flake", "update", "--", T.unpack project]
    readBytes lock >>= unchangedSources "flake.lock" (S.singleton project) before
updatePin update TackPins directory project = do
    let lock = directory </> tackLock
    let manifest = directory </> tackManifest
    before <- checked (readBytes lock)
    declarations <- checked (readBytes manifest)
    update directory KM.empty [project]
    checked $ do
        after <- readBytes lock
        compareSources tackSources tackLock (tackChangedNames [project]) before after
        currentDeclarations <- readBytes manifest
        unless (declarations == currentDeclarations) $
            throwE "Tack changed pins.toml during the update. Review the proposed pin changes and run Tack manually before planning."

checkParents :: FilePath -> Planning ()
checkParents file = do
    let parent = takeDirectory file
    when (parent /= "." && parent /= file) $ do
        link <- io ("Could not inspect " <> T.pack parent) (pathIsLink parent)
        when link (throwE ("Replace the symlink at " <> T.pack parent <> " with a directory before planning."))
        checkParents parent

snapshot :: FilePath -> [FilePath] -> FilePath -> Planning ()
snapshot checkout planFiles directory = do
    -- Recursive ls-files silently omits uninitialised submodules. Check the
    -- Git links independently before enumerating the files to copy.
    entries <- run checkout "git" ["ls-files", "--stage", "-z"]
    when (any (T.isPrefixOf "160000 ") (T.splitOn "\0" entries)) $ do
        status <- run checkout "git" ["submodule", "status", "--recursive"]
        let incomplete = filter (not . T.isPrefixOf " ") (T.lines status)
        unless (null incomplete) $
            throwE ("Check these provider submodules against their pinned revisions. Save any local work before running git submodule update --init --recursive.\n" <> T.unlines incomplete)
    paths <- run checkout "git" ["ls-files", "-z", "--cached", "--recurse-submodules"]
    let tracked = filter (\path -> not (null path) && path `notElem` planFiles) (map T.unpack (T.splitOn "\0" paths))
    forM_ tracked $ \path -> do
        when (".hostenv-provider/" `T.isPrefixOf` T.pack path || path == ".hostenv-provider") $
            throwE "Remove .hostenv-provider from the Git index. It contains local installation records."
        let source = checkout </> path
        checkParents source
        let destination = directory </> path
        io ("Could not copy " <> T.pack path <> " into the planning directory") $ do
            link <- pathIsLink source
            regular <- Dir.doesFileExist source
            folder <- Dir.doesDirectoryExist source
            when (folder && not link) $
                ioError (userError ("Initialise the provider submodule at " <> path <> " before planning."))
            when (link || regular) $ do
                Dir.createDirectoryIfMissing True (takeDirectory destination)
                if link
                    then Dir.getSymbolicLinkTarget source >>= flip Dir.createFileLink destination
                    else Dir.copyFile source destination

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
        checkParents path
        symlink <- io ("Could not inspect " <> T.pack path) (pathIsLink path)
        when symlink $ throwE ("Use a regular file or directory for " <> T.pack path <> " before planning.")
    forM paths $ \path -> do
        exists <- io ("Could not inspect " <> T.pack path) (Dir.doesFileExist path)
        content <- if exists then Just <$> readBytes path else pure Nothing
        pure (path, content)

tackArtifacts :: FilePath -> Planning [(FilePath, Maybe BL.ByteString)]
tackArtifacts directory = do
    let untracked = if directory == "." then [] else ["--others", "--exclude-standard"]
    paths <- run directory "git" (["ls-files", "-z", "--cached"] <> untracked <> ["--", ".tack/patches", ".tack/diffs"])
    forM (filter (not . T.null) (T.splitOn "\0" paths)) $ \name -> do
        let path = T.unpack name
            file = directory </> path
        checkParents file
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


initCandidate :: FilePath -> FilePath -> [(FilePath, Maybe BL.ByteString)] -> Planning ()
initCandidate checkout directory original = do
    snapshot checkout (map fst original) directory
    io "Could not copy the current plan into the planning directory" $ do
        Dir.createDirectoryIfMissing True (directory </> "generated")
        forM_ original $ \(name, content) ->
            forM_ content $ \bytes -> do
                Dir.createDirectoryIfMissing True (takeDirectory (directory </> name))
                BL.writeFile (directory </> name) bytes
    _ <- run directory "git" ["init", "--quiet"]
    _ <- run directory "git" ["add", "--force", "--", "."]
    pure ()

-- Nix normally omits Git submodules. Evaluate the same tracked files,
-- including pinned submodule contents, for planning and read-only checks.
withCandidate :: FilePath -> [(FilePath, Maybe BL.ByteString)] -> (FilePath -> Updating a) -> Updating a
withCandidate checkout original action = ExceptT $
    withSystemTempDirectory "hostenv-plan" $ \directory -> runExceptT $ do
        checked (initCandidate checkout directory original)
        action directory

planProvider :: PinBackend -> Ops -> IO (Either E.Problem D.Targets)
planProvider backend ops =
    runExceptT $ withCandidate ops.checkout ops.startingFiles $ \directory -> do
        paths <- prepareProvider ops.updatePins backend ops.formatPlan ops.startingFiles directory
        checked (ops.finish directory paths)
        pure D.PublishOnly

-- Recovery evaluates the same flake and locks as ordinary planning,
-- keeping them in the temporary checkout until the operator confirms.
prepareProvider :: UpdatePins -> PinBackend -> (BL.ByteString -> Planning BL.ByteString) ->
    [(FilePath, Maybe BL.ByteString)] -> FilePath -> Updating [FilePath]
prepareProvider update backend formatPlan startingFiles directory = do
    system <- checked $ T.unpack . T.strip <$> nix directory ["eval", "--impure", "--raw", "--expr", "builtins.currentSystem"]
    let generated = ["generated/flake.nix", "state.json", "generated/plan.json"]
        applicationLock = "generated/flake.lock"
    checked $ case backend of
        NativePins -> do
            _ <- nix directory ["flake", "lock"]
            _ <- run directory "git" ["add", "--force", "flake.lock"]
            pure ()
        TackPins -> pure ()
    raw <- checked (buildOutput directory system "plan")
    plan <- case backend of
        NativePins -> checked (formatPlan raw)
        TackPins -> do
            candidate <- checked (buildCandidate directory system)
            locked <- checked $ readBytes (directory </> tackLock) >>= either throwE pure . tackSources
            let new = filter (\name -> M.notMember (environmentPin name) locked) (map K.toText (KM.keys candidate.environments))
            syncTackDeployment update candidate.plan directory system new
            checked (tackPlanBytes directory formatPlan candidate)
    checked (writeCandidate directory system plan)
    state <- checked $ buildOutput directory system "state"
    checked $ io "Could not save the candidate environment reservations" $
        BL.writeFile (directory </> "state.json") state
    locks <- checked $ case backend of
        NativePins -> do
            -- A plain lock preserves the transitive inputs of path:..
            -- even when the root flake.lock has advanced.
            let refresh = maybe False relativeParent (lookup applicationLock startingFiles >>= id)
            _ <- withExceptT ("Nix could not update generated/flake.lock in the candidate checkout. Check the flake inputs before retrying.\n" <>) $
                nix directory (if refresh then ["flake","update","--flake","./generated","--","parent"]
                               else ["flake","lock","./generated"])
            pure ["flake.lock", applicationLock]
        TackPins -> do
            let path = directory </> applicationLock
            exists <- lift (Dir.doesFileExist path)
            when exists (lift (Dir.removeFile path))
            pure ([tackManifest, tackLock] <> [applicationLock | exists])
    pure (locks <> generated)

data UpdateRequest = ManualUpdate Bool [Text] | WebhookUpdate Text

data PinBackend = NativePins | TackPins

readPinBackend :: FilePath -> IO (Either E.Problem PinBackend)
readPinBackend checkout = runExceptT $ checked $ do
    backend <- T.strip <$> withExceptT
        ("Could not read lib.provider.pinBackend. Check that flake.nix uses the Hostenv provider module or mkTackProvider. See 'Planning and deployment' in docs/provider-reference.md.\n" <>)
        (nix checkout ["eval", "--raw", "--no-write-lock-file", ".#lib.provider.pinBackend"])
    case backend of
        "native" -> pure NativePins
        "tack" -> pure TackPins
        _ -> throwE ("Unknown provider pin backend '" <> backend <> "'. Check lib.provider.pinBackend in the provider flake. Use 'native' for flake inputs or 'tack' for Tack pins.")

readTackProjects :: FilePath -> Planning A.Object
readTackProjects directory = do
    metadata <- nix directory ["eval", "--json", "--no-update-lock-file", "--no-write-lock-file", ".#lib.provider.tackProjects"]
    either (throwE . ("Could not read the provider's Tack project group. " <>) . T.pack) pure $
        A.eitherDecodeStrict' (TE.encodeUtf8 metadata)

data UpdateResult = UpdateResult
    { targets :: D.Targets, acceptedProjects :: [Text], rejectedProjects :: [Text] }

updateProjects :: PinBackend -> Ops -> UpdateRequest -> IO (Either E.Problem UpdateResult)
updateProjects backend ops request = runExceptT $ do
    let original = ops.startingFiles
    checked $ when (any (\path -> isNothing (lookup path original >>= id)) trialFiles) $
        throwE "Prepare a plan with the current project revisions before running update. The project pins and generated state and lock files are needed to retain previous revisions."
    withCandidate ops.checkout original $ \directory -> do
        forM_ webhookProject $ \input -> case backend of
            TackPins -> do
                projects <- checked (readTackProjects directory)
                unless (KM.member (K.fromText input) projects) $
                    throwE (E.Unavailable ("Project " <> input <> " is missing from the Tack projects group. Restore the pin before sending another webhook."))
            NativePins -> do
                -- An edited flake can have a stale lock. Ask Nix for the current
                -- input names without saving a new lock, even if no projects remain.
                metadata <- checked (nix directory ["flake", "metadata", "--json", "--no-write-lock-file", "."])
                locks <- either (throwE . E.Failure E.Validation . ("Could not read provider flake metadata. " <>) . T.pack) pure $
                    A.eitherDecodeStrict' (TE.encodeUtf8 metadata) >>= parseEither (A.withObject "flake metadata" (.: "locks"))
                inputs <- either (throwE . E.Failure E.Validation . ("Could not read the provider input list. " <>)) pure $
                    lockSources (A.encode (A.Object locks))
                unless (M.member input inputs) $
                    throwE (E.Unavailable ("Provider input " <> input <> " is missing from flake.nix. Restore the input before sending another webhook."))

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
                Nothing -> E.Failure E.Validation ("Unknown provider project input: " <> T.intercalate ", " (S.toList unknown) <> ".")
                Just input -> E.Unavailable ("Provider input " <> input <> " is not a Hostenv project. Check its flake before sending another webhook.")
        slots <- lift (activationEvaluationLimit ops directory >>= newQSem)
        (accepted, rejected) <- foldM (tryProject slots directory system) (baseline, []) (S.toList selected)
        let saved = selected S.\\ S.fromList rejected
        targets <- if S.null saved then pure D.PublishOnly else do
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
                    NativePins -> ops.formatPlan final.rawPlan
                    TackPins -> tackPlanBytes directory ops.formatPlan final
                pure (final, pretty)
            targets <- case webhookProject of
                Just input -> either throwE pure (webhookTargets input (lookup "generated/plan.json" original >>= id) final)
                Nothing -> pure D.PublishOnly
            checked $ do
                io "Could not write the combined plan" (BL.writeFile (directory </> "generated/plan.json") pretty)
                let files = case backend of
                        NativePins -> publishFiles
                        TackPins -> tackManifest : publishFiles
                ops.finish directory (files <> ["generated/plan.json"])
                let summary = T.intercalate ", " (S.toList saved)
                lift $ ops.report $ if dryRun
                    then "Dry run: project updates ready for " <> summary <> ". No files changed."
                    else "Prepared project updates for " <> summary <> "."
            pure targets
        pure (UpdateResult targets (S.toList saved) (reverse rejected))
  where
    rootLocks = case backend of
        NativePins -> ["flake.lock"]
        TackPins -> [tackLock]
    nativeAppLock = case backend of
        NativePins -> ["generated/flake.lock"]
        TackPins -> []
    publishFiles = rootLocks <> nativeAppLock <> ["generated/flake.nix", "state.json"]
    trialFiles = case backend of
        NativePins -> publishFiles
        TackPins -> tackManifest : publishFiles
    planFiles = trialFiles <> ["generated/plan.json"]

    (dryRun, requested, webhookProject) = case request of
        ManualUpdate preview inputs -> (preview, inputs, Nothing)
        WebhookUpdate input -> (False, [input], Just input)

    tryProject slots directory system (previous, rejected) project = do
        backups <- checked $ traverse (readBytes . (directory </>)) planFiles
        artifacts <- checked $ case backend of
            NativePins -> pure []
            TackPins -> tackArtifacts directory
        outcome <- lift (runExceptT (prepareProject backend ops slots directory system previous project))
        case outcome of
            Right next -> pure (next, rejected)
            Left reason -> do
                checked $ io "Could not restore the previous candidate files" $
                    sequence_ (zipWith (BL.writeFile . (directory </>)) planFiles backups)
                checked $ case backend of
                    NativePins -> pure ()
                    TackPins -> do
                        current <- tackArtifacts directory
                        io "Could not restore the previous Tack artifacts" $
                            forM_ (artifactChanges current artifacts) $ \(path, content) ->
                                writePublishedFile (directory </> path) content
                        _ <- run directory "git" ["add", "--all", "--", ".tack"]
                        pure ()
                forM_ webhookProject $ \_ -> throwE $ case reason of
                    E.Failure step why -> E.Failure step ("Kept the previous revisions for " <> project <> ". " <> why)
                    other -> other
                lift (ops.reportError ("Could not prepare update for " <> project <> ". " <> E.problemText reason))
                pure (previous, project : rejected)

webhookTargets :: Text -> Maybe BL.ByteString -> Candidate -> Either E.Problem D.Targets
webhookTargets input previous candidate = do
    saved <- maybe (Left (E.Failure E.Validation "Restore generated/plan.json or run hostenv deploy --publish-only before processing a webhook.")) Right previous
    before <- either (Left . E.Failure E.Validation) Right (D.readPlan saved)
    after <- either (Left . E.Failure E.Validation) Right (D.readPlan candidate.rawPlan)
    let unavailable = KM.null (D.project input after) && KM.null (D.project input before)
    either (Left . if unavailable then E.Unavailable else E.Failure E.Validation) Right (D.projectTargets input before after)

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
