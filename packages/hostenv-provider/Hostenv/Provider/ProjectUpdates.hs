module Hostenv.Provider.ProjectUpdates
    ( Ops (..)
    , UpdateRequest (..)
    , UpdateError (..)
    , withPlanLock
    , updateProjects
    ) where

import Control.Concurrent (QSem, newQSem, signalQSem, waitQSem)
import Control.Concurrent.Async (mapConcurrently)
import Control.Exception (bracket, bracket_, finally, mask_, onException)
import Control.Monad (foldM, forM, forM_, unless, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT, throwE, withExceptT)
import Data.Aeson ((.!=), (.:), (.:?))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as K
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (Parser, parseEither)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.List (sort)
import Data.Map.Strict qualified as M
import Data.Maybe (isNothing)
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
            pure (Proc.setEnv (filter ((`notElem` gitRepositoryVariables) . fst) environment) command)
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
unchangedSources file allowed before after = do
    let parse = either (\reason -> throwE ("Could not read " <> T.pack file <> ". " <> reason)) pure . lockSources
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

checkActivationPackages :: QSem -> FilePath -> KM.KeyMap A.Object -> Planning ()
checkActivationPackages slots directory environments = do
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
  where
    check (name, node) =
        withExceptT (("Could not evaluate the activation package for " <> name <> " on " <> node <> ".\n") <>) $ do
            let target = deployProfilePathInstallable node name <> ".drvPath"
            _ <- nix directory ["eval", "--raw", "--no-update-lock-file", "--no-write-lock-file", T.unpack target]
            pure ()

prepareProject :: Ops -> QSem -> FilePath -> String -> Candidate -> Text -> Planning Candidate
prepareProject ops slots directory system before project = do
    let rootLock = directory </> "flake.lock"
    let appLock = directory </> "generated/flake.lock"
    beforeRoot <- readBytes rootLock
    beforeApps <- readBytes appLock
    _ <- nix directory ["flake", "update", "--", T.unpack project]
    readBytes rootLock >>= unchangedSources "flake.lock" (S.singleton project) beforeRoot
    after <- buildCandidate directory system
    unless (before.projects == after.projects) $
        throwE "The update would change which inputs are recognised as projects."
    let unrelated = KM.filter ((/= Just project) . owner) . (.environments)
    unless (unrelated before == unrelated after) $
        throwE "The update would change the plan for another project."
    let projectEnvironments = KM.filter ((== Just project) . owner) . (.environments)
    let (_, errors) = ops.checkHealth (projectEnvironments after)
    unless (null errors) $ throwE (T.unlines errors)
    let projectApps = map K.toText . KM.keys . projectEnvironments
    let apps = sort (projectApps after)
    let projectInputs = concatMap (\name -> [name, name <> "-cf"]) (projectApps before <> apps)
    previous <- either throwE pure (lockSources beforeApps)
    let relativeParent = A.object ["type" A..= ("path" :: Text), "path" A..= (".." :: Text)]
    let checkoutParent = M.lookup "parent" previous == Just (A.object ["original" A..= relativeParent, "locked" A..= relativeParent])
    let targets = ["parent" | checkoutParent] <> apps
    flake <- buildOutput directory system "flake"
    io "Could not write the candidate deployment flake and plan" $ do
        BL.writeFile (directory </> "generated/flake.nix") flake
        BL.writeFile (directory </> "generated/plan.json") after.rawPlan
    _ <- nix directory $ case targets of
        [] -> ["flake", "lock", "./generated"]
        _ -> ["flake", "update", "--flake", "./generated", "--"] <> map T.unpack targets
    readBytes appLock >>= unchangedSources "generated/flake.lock"
        (S.fromList (["parent" | checkoutParent] <> projectInputs)) beforeApps
    checkActivationPackages slots directory (projectEnvironments after)
    state <- buildOutput directory system "state"
    io "Could not save the candidate environment reservations" $
        BL.writeFile (directory </> "generated/state.json") state
    pure after

readBytes :: FilePath -> Planning BL.ByteString
readBytes path = io ("Could not read " <> T.pack path) (BL.fromStrict <$> BS.readFile path)

planFiles :: [FilePath]
planFiles = trialFiles <> ["generated/plan.json"]

trialFiles :: [FilePath]
trialFiles = ["flake.lock", "generated/flake.nix", "generated/flake.lock", "generated/state.json"]

snapshot :: FilePath -> Planning ()
snapshot directory = do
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

data UpdateRequest = ManualUpdate Bool [Text] | WebhookUpdate Text

data UpdateError
    = UpdateFailed Text
    | WebhookProjectUnavailable Text
    | WebhookFleetDeployRequired Text

updateProjects :: Ops -> UpdateRequest -> IO (Either UpdateError [Text])
updateProjects ops request =
    withSystemTempDirectory "hostenv-project-updates" $ \directory -> runExceptT $ do
        original <- checked $ do
            forM_ ("generated" : planFiles) $ \path -> do
                symlink <- io ("Could not inspect " <> T.pack path) (pathIsLink path)
                when symlink $ throwE ("Use a regular file or directory for " <> T.pack path <> " before updating projects.")
            forM planFiles $ \path -> do
                exists <- io ("Could not inspect " <> T.pack path) (Dir.doesFileExist path)
                content <- if exists then Just <$> readBytes path else pure Nothing
                pure (path, content)
        checked $ do
            when (any (\path -> isNothing (lookup path original >>= id)) trialFiles) $
                throwE "Prepare a plan with the current project revisions before running plan --update-projects. The provider lock and generated state and lock files are needed to retain previous revisions."
            snapshot directory
            io "Could not copy the current plan into the planning directory" $ do
                Dir.createDirectoryIfMissing True (directory </> "generated")
                forM_ original $ \(name, content) ->
                    forM_ content (BL.writeFile (directory </> name))
            -- Keep the checkout root in the scratch Git index for the generated flake's relative parent.
            _ <- run directory "git" ["init", "--quiet"]
            _ <- run directory "git" ["add", "--force", "--", "."]
            pure ()

        forM_ webhookProject $ \input -> do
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
        checked $ do
            io "Could not prepare the baseline deployment plan" $
                BL.writeFile (directory </> "generated/plan.json") baseline.rawPlan
            _ <- run directory "git" ["add", "--force", "--", "generated/plan.json"]
            pure ()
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
                pretty <- lift (ops.formatPlan final.rawPlan)
                pure (final, pretty)
            targets <- case webhookProject of
                Just input -> either throwE pure (webhookTargets input (lookup "generated/plan.json" original >>= id) final)
                Nothing -> pure []
            checked (ExceptT (ops.validatePlan pretty))
            checked $ if dryRun
                then do
                    forM_ ["flake.lock", "generated/flake.lock"] $ \path -> do
                        bytes <- readBytes (directory </> path)
                        lift (ops.previewFile (T.pack path) bytes)
                    lift $ do
                        ops.previewFile "generated/plan.json" pretty
                        ops.report ("Dry run: project updates ready for " <> T.intercalate ", " (S.toList saved) <> ". No files changed.")
                else do
                    trial <- traverse (readBytes . (directory </>)) trialFiles
                    publish original (zip planFiles (trial <> [pretty]))
                    lift (ops.report ("Prepared project updates for " <> T.intercalate ", " (S.toList saved) <> "."))
            pure targets
        unless (null rejected) $
            throwE (UpdateFailed ("Kept the previous revisions for " <> T.intercalate ", " (reverse rejected)
                <> ". See 'Update project revisions' in docs/provider-reference.md."))
        pure targets
  where
    checked :: Planning a -> ExceptT UpdateError IO a
    checked = withExceptT UpdateFailed

    (dryRun, requested, webhookProject) = case request of
        ManualUpdate preview inputs -> (preview, inputs, Nothing)
        WebhookUpdate input -> (False, [input], Just input)

    tryProject slots directory system (previous, rejected) project = do
        backups <- traverse (readBytes . (directory </>)) planFiles
        outcome <- lift (runExceptT (prepareProject ops slots directory system previous project))
        case outcome of
            Right next -> pure (next, rejected)
            Left reason -> do
                io "Could not restore the previous candidate files" $
                    sequence_ (zipWith (BL.writeFile . (directory </>)) planFiles backups)
                lift (ops.reportError ("Could not prepare update for " <> project <> ". " <> reason))
                pure (previous, project : rejected)

webhookTargets :: Text -> Maybe BL.ByteString -> Candidate -> Either UpdateError [Text]
webhookTargets input previous candidate = do
    previousBytes <- maybe (Left (UpdateFailed "Restore generated/plan.json or run plan before processing a webhook.")) Right previous
    previousEnvironments <- either (Left . UpdateFailed . ("Could not read the saved provider plan. " <>) . T.pack) Right $
        A.eitherDecode' previousBytes >>= parseEither (A.withObject "provider plan" (\plan -> plan .: "environments" :: Parser A.Object))
    let removed = sort (KM.keys (KM.difference previousEnvironments candidate.environments))
    unless (null removed) $
        Left (WebhookFleetDeployRequired ("The updated plan removes environments " <> T.intercalate ", " (map K.toText removed)
            <> ". Follow 'Handle an environment removal from a webhook' in docs/provider-reference.md."))
    nodes <- either (\err -> Left (UpdateFailed ("Could not read deployment nodes for " <> input <> ". " <> T.pack err))) Right $
        parseEither (traverse (.: "node")) (filter ((== Just input) . owner) (KM.elems candidate.environments))
    if null nodes
        then Left (WebhookProjectUnavailable ("Provider input " <> input <> " has no enabled environments to deploy. Check the project configuration before sending another webhook."))
        else Right (S.toList (S.fromList nodes))

publish :: [(FilePath, Maybe BL.ByteString)] -> [(FilePath, BL.ByteString)] -> Planning ()
publish original files = do
    forM_ original $ \(path, before) -> do
        exists <- io ("Could not inspect " <> T.pack path) (Dir.doesFileExist path)
        current <- if exists then Just <$> readBytes path else pure Nothing
        unless (current == before) $
            throwE (T.pack path <> " changed while trying project updates. Review the changes and retry.")
    let changed = filter (\(path, bytes) -> lookup path original /= Just (Just bytes)) files
    ExceptT $ mask_ $ do
        let restore = forM_ changed $ \(path, _) -> case lookup path original of
                Just (Just bytes) -> replaceFile path bytes
                _ -> do
                    exists <- Dir.doesFileExist path
                    when exists (Dir.removeFile path)
        result <- runExceptT (do
            forM_ changed $ \(path, bytes) -> io ("Could not publish " <> T.pack path) (replaceFile path bytes)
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
