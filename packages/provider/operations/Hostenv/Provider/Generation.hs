{-# LANGUAGE RecordWildCards #-}
{-# LANGUAGE DeriveGeneric #-}

module Hostenv.Provider.Generation (module Hostenv.Provider.Generation, Scope(..)) where

import Control.Monad (filterM, foldM, forM, forM_, unless, void, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT(..), catchE, runExceptT, throwE, withExceptT)
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as K
import Data.Aeson.KeyMap qualified as KM
import Data.Map.Strict qualified as M
import Data.ByteString.Lazy qualified as BL
import Data.List (nub, sort, sortOn)
import Data.Maybe (fromMaybe, isJust, isNothing)
import Hostenv.Provider.Events qualified as E
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.IO qualified as TIO
import GHC.Generics (Generic)
import Text.Read (readMaybe)
import Hostenv.Provider.Decision (Scope(..))
import Hostenv.Provider.Decision qualified as D
import Data.List.NonEmpty qualified as NE
import Hostenv.Provider.PlanTransition qualified as Transition
import Hostenv.Provider.ProjectUpdates (Planning, run, nix, io, readBytes, readCheckoutFiles, writePublishedFile, pathIsLink, snapshot, tackArtifacts, artifactChanges)
import Hostenv.Provider.Reservations qualified as Reservations
import System.Directory qualified as Dir
import System.Environment (lookupEnv)
import System.Exit (ExitCode(..))
import System.Process.Typed qualified as Proc
import System.FilePath ((</>), isAbsolute, takeDirectory, takeFileName, splitDirectories)
import System.IO.Temp (withSystemTempDirectory)

say :: E.Output -> String -> IO ()
say output = output.message . T.pack

type Files = [(FilePath, Maybe BL.ByteString)]

data Mode = Publish | Preview | Prepare | Export deriving Eq
data Context = Context
    { root :: FilePath
    , checkout :: FilePath
    , output :: E.Output
    , history :: E.History
    , hosted :: Bool
    , service :: Maybe D.Service
    , owner :: Text
    , selected :: Maybe FilePath
    , original :: Files
    , starting :: Files
    , reservations :: Reservations.Reservations
    , revision :: Text
    , requested :: Maybe Scope
    , mode :: Mode
    , registerReview :: Maybe (Preparation -> Planning Text)
    }

-- Only the checks for first publication are temporary. The store name
-- identifies the generation before and after publication.
data Preparation = Preparation
    { selected :: Maybe FilePath, revision :: Text
    , hashes :: [(FilePath, Maybe Text)], files :: [FilePath]
    , store :: FilePath
    } deriving (Eq, Show, Generic)
instance A.FromJSON Preparation where
    parseJSON value = do
        saved <- A.genericParseJSON A.defaultOptions value
        let name = takeFileName saved.store
            allowed path = path `elem` records || (notElem ".." (splitDirectories path) &&
                any (`T.isPrefixOf` T.pack path) [".tack/patches/", ".tack/diffs/"])
        unless (isAbsolute saved.store && D.validGenerationName (T.pack name)) $
            fail "Check the store path in the saved preparation or run deploy --prepare-only again."
        unless (all allowed saved.files) $
            fail ("The saved generation " <> name <> " lists unexpected provider files. Run deploy --prepare-only again.")
        pure saved
instance A.ToJSON Preparation

prepared :: FilePath -> FilePath -> FilePath
prepared root store = root </> "prepared" </> takeFileName store

data Deployment = Deployment
    { root :: FilePath, store :: FilePath, reference :: Text, sourceDirectory :: FilePath
    , currentReservations :: Maybe Reservations.Reservations
    }

localRoot, plan, applicationLock, state :: FilePath
localRoot = ".hostenv-provider"
plan = "generated/plan.json"
applicationLock = "generated/flake.lock"
state = "state.json"

records :: [FilePath]
records = [state, "flake.lock", ".tack/pins.toml", ".tack/pins.lock.json", applicationLock, "generated/flake.nix", plan]

profile :: FilePath -> FilePath
profile dir = dir </> "provider-plan"

write :: FilePath -> BL.ByteString -> Planning ()
write path bytes = io ("Could not replace " <> T.pack path) (writePublishedFile path (Just bytes))

parse :: A.FromJSON a => FilePath -> Planning a
parse path = readBytes path >>= either (throwE . (("Could not read " <> T.pack path <> ". ") <>) . T.pack) pure . A.eitherDecode'

readState :: BL.ByteString -> Planning Reservations.Reservations
readState = either (throwE . ("Check state.json. " <>)) pure . Reservations.decode

canonical :: FilePath -> Planning FilePath
canonical path = io ("Could not resolve " <> T.pack path) (Dir.canonicalizePath path)

-- Nix numbers publications in order. Selecting an older number does not
-- undo allocations in later generations.
data Retained = Retained
    { number :: Integer, link :: FilePath, store :: FilePath, missing :: [FilePath] }

generationNumber :: FilePath -> Maybe Integer
generationNumber name = do
    digits <- T.stripPrefix "provider-plan-" (T.pack name) >>= T.stripSuffix "-link"
    n <- readMaybe (T.unpack digits)
    if n > 0 && digits == T.pack (show n) then Just n else Nothing

retained :: FilePath -> Planning [Retained]
retained root = do
    exists <- lift (Dir.doesDirectoryExist root)
    names <- if exists then io "Could not list retained provider generations" (Dir.listDirectory root) else pure []
    let links = [(n,root </> name) | name <- names, Just n <- [generationNumber name]]
    forM (reverse (sortOn fst links)) $ \(number,link) -> do
        store <- io ("Check the Nix generation link " <> T.pack link) (Dir.getSymbolicLinkTarget link)
        unless (isAbsolute store) (throwE ("Expected a Nix store path at " <> T.pack link <> ". Check the link against your archive."))
        missing <- missingRecords store
        pure Retained{..}

missingRecords :: FilePath -> Planning [FilePath]
missingRecords store = filterM (fmap not . lift . Dir.doesFileExist . (store </>))
    [state, plan, "generated/entry-point.json"]

unavailable :: Retained -> Text
unavailable g = T.pack (takeFileName g.link) <> " points to " <> T.pack g.store <>
    " which is missing " <> T.intercalate ", " (map T.pack g.missing) <> "."

recoveryOptions :: [Retained] -> Text
recoveryOptions history = T.unlines $
    [ "Restore the exact path from your trusted Nix cache using HOSTENV_PROVIDER_ARCHIVE."
    , "If the selected generation is lost, review its reservation backup and server inventory with recover before confirming a replacement. See docs/provider-reference.md#recover-a-provider."
    ] <>
    ["Available generation " <> T.pack (show g.number) <> " at " <> T.pack g.store | g <- history, null g.missing]

latestSnapshot :: [Retained] -> Planning [FilePath]
latestSnapshot [] = pure []
latestSnapshot history@(g:_)
    | null g.missing = pure [g.store]
    | otherwise = throwE (unavailable g <> " The newest generation may contain additional reservations. Allocation has stopped.\n" <> recoveryOptions history)

-- The profile is also read between publication steps. Never repair links
-- here, as a switch may have succeeded before its reply was lost.
current :: FilePath -> Planning (Maybe FilePath)
current root = do
    let link = profile root
    exists <- io "Could not inspect the selected profile" (pathIsLink link)
    if exists then do
        store <- canonical link
        missing <- missingRecords store
        unless (null missing) $ do
            history <- retained root
            throwE ("The selected generation at " <> T.pack store <> " is missing " <>
                T.intercalate ", " (map T.pack missing) <> ".\n" <> recoveryOptions history)
        pure (Just store)
    else do
        occupied <- lift (Dir.doesPathExist link)
        when occupied (throwE "Check .hostenv-provider/provider-plan. Move the file or directory aside before repairing the missing Nix profile link.")
        history <- retained root
        case history of
            [] -> pure Nothing
            newest:_ -> throwE $ "The provider-plan link is missing. " <>
                if null newest.missing
                then "Compare generation " <> T.pack (show newest.number) <> " at " <> T.pack newest.store <>
                    " with the last publication. To restore the link, run hostenv repair in the affected checkout." <>
                    " If the service uses this checkout, stop it first. See docs/provider-reference.md#recover-a-provider."
                else unavailable newest <> "\n" <> recoveryOptions history

-- Only fetch the exact recorded path from a cache chosen by the operator.
restorePath :: E.Output -> FilePath -> Planning ()
restorePath output store = do
    cache <- lift (lookupEnv "HOSTENV_PROVIDER_ARCHIVE")
    present <- lift (Dir.doesPathExist store)
    unless present $ forM_ cache $ \source -> do
        unless (isAbsolute store && T.isSuffixOf "-hostenv-provider" (T.pack store)) $
            throwE ("Check the recorded store path " <> T.pack store <> " before restoring from the archive.")
        void (nix "." ["copy", "--from", source, store])
        verifyGeneration store
        lift (output.diagnostic ("Restored and verified " <> T.pack store <> " from the archive."))

verifyGeneration :: FilePath -> Planning ()
verifyGeneration store = do
    unless (isAbsolute store) (throwE "Check the recorded generation. Expected an absolute Nix store path.")
    void (run "." "nix-store" ["--verify-path", store])
    void (entryPoint store)
    void (storedPlan store)
    void (readBytes (store </> state) >>= readState)

-- Hostenv publishes a new generation for every restore. If the top
-- link alone disappears, the newest numbered link identifies the plan.
repairSelection :: E.Output -> FilePath -> Retained -> Planning ()
repairSelection output root generation = do
    let store = generation.store
    verifyGeneration store
    void (run "." "nix-env" ["--profile", profile root, "--switch-generation", show generation.number])
    actual <- current root
    unless (actual == Just store) (throwE "The repaired profile differs from the recorded selection. Check provider-plan before continuing.")
    lift (output.diagnostic ("Repaired provider-plan at " <> T.pack store <> "."))

-- Called by authorised writers under the planning lock. Check outstanding
-- requests before offering to remove any link, including a request with no
-- attempt yet.
repairProfile :: E.Output -> E.History -> FilePath -> Planning [Retained]
repairProfile output evidence root = do
    history <- retained root
    let broken = [g | g <- history, not (null g.missing)]
    forM_ broken $ \g -> do
        restorePath output g.store `catchE` \err -> do
            -- An archive may omit an obsolete generation. A failed
            -- verification of a copied path must stop the repair.
            copied <- lift (Dir.doesPathExist g.store)
            if copied then throwE err else lift (output.diagnostic err)
        restored <- null <$> missingRecords g.store
        when restored $ do
            -- Collection can remove the indirect GC root while the link
            -- is dangling. Copying the path back does not register it.
            target <- io "Could not recheck the restored link" (Dir.getSymbolicLinkTarget g.link)
            unless (target == g.store) (throwE ("Check " <> T.pack g.link <> ". It changed during recovery."))
            protect g.link g.store
    checked <- if null broken then pure history else retained root
    void (latestSnapshot checked)
    linked <- lift (pathIsLink (profile root))
    occupied <- lift (Dir.doesPathExist (profile root))
    unless (linked || occupied) $ forM_ (take 1 checked) $ \generation -> do
        withExceptT (<> ("\n" <> recoveryOptions checked)) (repairSelection output root generation)
    void (current root)
    let damaged = [g | g <- checked, not (null g.missing)]
    unless (null damaged) $ do
        let needed path = any (\r -> r.generation == path || r.confirmed == Just path) evidence.latest
                || maybe False (\(store,_,_) -> store == path) evidence.planned
        forM_ damaged $ \g -> do
            when (needed g.store) $
                throwE (unavailable g <> " A publication or deployment may still need this generation.\n" <> recoveryOptions checked)
            lift (output.diagnostic (unavailable g))
    pure damaged

repairLocal :: E.Output -> FilePath -> Planning [Retained]
repairLocal output root = do
    obsolete <- repairProfile output E.emptyHistory root
    forM_ obsolete $ \g ->
        lift (output.diagnostic ("To review removal of the obsolete link, run hostenv repair --remove " <> T.pack (show g.number) <> "."))
    pure obsolete

repair :: E.Output -> Maybe Integer -> Bool -> Planning ()
repair output remove confirm = do
    (root, _) <- installation
    case remove of
        Nothing -> void (repairLocal output root)
        Just number -> do
            obsolete <- repairProfile output E.emptyHistory root
            unless (any ((== number) . (.number)) obsolete) $
                throwE "Only a broken, unused generation link can be removed. Run hostenv repair to check the profile."
            if confirm then do
                void (run "." "nix-env" ["--profile",profile root,"--delete-generations",show number])
                lift (say output ("Removed the obsolete link for generation " <> show number <> "."))
            else lift (say output ("To remove this link, run hostenv repair --remove " <> show number <> " --confirm."))

installation :: Planning (FilePath, Text)
installation = do
    publisher <- canonical "."
    let root = publisher </> localRoot
    checkRecords publisher
    pure (root, T.pack publisher)

checkRecords :: FilePath -> Planning ()
checkRecords publisher = do
    link <- lift (pathIsLink (publisher </> localRoot))
    when link (throwE "Use a directory for .hostenv-provider so the profile stays in this checkout.")
    tracked <- run publisher "git" ["ls-files", "--", localRoot]
    unless (T.null tracked) (throwE "Remove .hostenv-provider from the Git index. It contains the local Nix profile.")

register :: FilePath -> Planning ()
register root = do
    ignore <- T.unpack . T.strip <$> run (takeDirectory root) "git" ["rev-parse", "--path-format=absolute", "--git-path", "info/exclude"]
    io "Could not exclude the provider profile from Git" $ do
        Dir.createDirectoryIfMissing True root
        Dir.createDirectoryIfMissing True (takeDirectory ignore)
        exists <- Dir.doesFileExist ignore
        entries <- if exists then T.lines <$> TIO.readFile ignore else pure []
        unless (".hostenv-provider/" `elem` entries) (appendFile ignore "\n.hostenv-provider/\n")

initialise :: E.Output -> Bool -> Planning ()
initialise output adopt = do
    (root, _) <- installation
    when adopt (void (repairLocal output root))
    selected <- current root
    files <- readInputs "."
    if adopt then do
        if isJust selected then void (ledger root selected files) else do
            bytes <- importReservations files
            ensureInputs "." files
            void (run "." "git" ["add", "--force", "--", state])
            register root
            ensureInputs "." files
            forM_ (lookup plan files >>= id) $ \raw -> importPlan root files raw bytes
    else do
        started <- lift (Dir.doesDirectoryExist root)
        when (started || isJust selected || any (\p -> isJust (lookup p files >>= id)) [state,plan]) $
            throwE "Provider records already exist. Use adopt for a verified checkout or recover if records are missing."
        register root
        write state "{}\n"
        void (run "." "git" ["add", "--", state])

mergeStates :: [BL.ByteString] -> Planning Reservations.Reservations
mergeStates values = do
    empty <- readState "{}"
    foldM (\previous raw -> do
        incoming <- readState raw
        either throwE pure (Reservations.merge previous incoming)) empty values

importReservations :: Files -> Planning BL.ByteString
importReservations files = do
    raw <- maybe (throwE "Restore state.json or run recover to review server observations before adopting an existing fleet.") pure
        (lookup state files >>= id)
    reservations <- readState raw
    forM_ (lookup plan files >>= id) $ \bytes -> do
        previous <- either throwE pure (D.readPlan bytes)
        let failed reason = throwE ("Cannot import generated/plan.json. Compare the account names and UIDs with state.json from the last deployment.\n" <> reason)
        either failed pure (Reservations.checkPlanAccounts reservations previous.environments)
    pure raw

ensureInputs :: FilePath -> Files -> Planning ()
ensureInputs checkout expected = do
    actual <- readInputs checkout
    unless (expected == actual) $
        throwE "Provider records changed during import. Review state.json, the plan and the locks before retrying."

-- Save the publishing checkout before a worker fast-forwards it or
-- applies a revision from a separate worktree. Leave its Git index alone.
rememberBaseline :: E.Output -> FilePath -> Planning ()
rememberBaseline _ root = do
    selected <- current root
    when (isNothing selected) $ do
        files <- readInputs (takeDirectory root)
        forM_ (lookup plan files >>= id) $ \raw -> do
            bytes <- importReservations files
            importPlan root files raw bytes

-- Import the reviewed plan directly. Evaluating the incoming configuration
-- here could already have removed one of its servers.
importPlan :: FilePath -> Files -> BL.ByteString -> BL.ByteString -> Planning ()
importPlan root files raw bytes = do
    void (either throwE pure (D.readPlan raw))
    let checkout = takeDirectory root
    ExceptT $ withSystemTempDirectory "hostenv-import" $ \directory -> runExceptT $ do
        snapshot checkout (map fst files) directory
        forM_ files $ \(path,value) -> forM_ value (write (directory </> path))
        write (directory </> plan) raw
        write (directory </> state) bytes
        withGeneration directory $ \store -> do
            ensureInputs checkout files
            selectGeneration root Nothing store

readInputs :: FilePath -> Planning Files
readInputs checkout = do
    files <- readCheckoutFiles (map (checkout </>) ["generated", ".tack", ".tack/patches", ".tack/diffs"]) (map (checkout </>) records)
    artifacts <- tackArtifacts checkout
    pure (zip records (map snd files) <> artifacts)

headRevision :: FilePath -> Planning Text
headRevision checkout = T.unlines . take 2 . T.lines <$> run checkout "git" ["--no-optional-locks", "status", "--porcelain=v2", "--branch", "-uno"]

-- An older selection must still respect newer reservations.
reservationSnapshots :: FilePath -> Maybe FilePath -> Planning [FilePath]
reservationSnapshots root selected = do
    latest <- retained root >>= latestSnapshot
    pure (nub ([path | Just path <- [selected]] <> latest))

ledger :: FilePath -> Maybe FilePath -> Files -> Planning Reservations.Reservations
ledger root selected files = do
    raw <- maybe (throwE "state.json is missing. Run hostenv initialise for a new fleet or recover the latest reservations for an existing one.") pure
        (lookup state files >>= id)
    reservations <- readState raw
    snapshots <- reservationSnapshots root selected
    forM_ snapshots $ \store -> do
        known <- readBytes (store </> state) >>= readState
        either (throwE . (("Compared with " <> T.pack store <> ". ") <>)) pure
            (Reservations.requireRetained known reservations)
    pure reservations

begin :: E.Output -> Mode -> Planning Context
begin output mode = do
    (root, owner) <- installation
    beginAt output E.emptyHistory "." root owner False Nothing mode

beginAt :: E.Output -> E.History -> FilePath -> FilePath -> Text -> Bool -> Maybe D.Service -> Mode -> Planning Context
beginAt output evidence source root owner hosted service mode = do
    checkout <- if source == "." then pure "." else canonical source
    original <- readInputs checkout
    revision <- headRevision checkout
    let content path = lookup path original >>= id
    when hosted $ forM_ (content plan) $ either throwE (const (pure ())) . D.readPlan
    unless (mode `elem` [Preview, Export]) $ do
        unless hosted $ do
            void (repairLocal output root)
            when (isJust (content state)) $ do
                register root
                -- Record the same starting selection for preparation and acceptance.
                rememberBaseline output root
    selected <- current root
    let history = E.reconcile selected evidence
    reservations <- ledger root selected original
    when (hosted && checkout /= takeDirectory root) $ do
        publishing <- readInputs (takeDirectory root)
        forM_ [r | (p, Just r) <- publishing, p == state] $ \raw -> do
            previous <- readState raw
            either throwE pure (Reservations.requireRetained previous reservations)
    starting <- forM original $ \(path, value) -> do
        let useSelected = path == plan && not (hosted && mode `elem` [Publish, Prepare])
        value' <- case selected of
            Just store | useSelected -> do
                exists <- lift (Dir.doesFileExist (store </> path))
                if exists then Just <$> readBytes (store </> path) else pure value
            _ -> pure value
        pure (path, value')
    let requested = Nothing
        registerReview = Nothing
    pure Context{..}

-- Only a native deployment inherits the selected application's pins.
-- During migration the incoming backend supplies its own locks.
nativeInputs :: Context -> Planning Files
nativeInputs ctx = do
    case ctx.selected of
        Just store | not ctx.hosted -> do
            let file = store </> applicationLock
            exists <- lift (Dir.doesFileExist file)
            if not exists then pure ctx.starting else do
                bytes <- readBytes file
                pure [(p, if p == applicationLock then Just bytes else v) | (p,v) <- ctx.starting]
        _ -> pure ctx.starting

protect :: FilePath -> FilePath -> Planning ()
protect link store = do
    exists <- lift (Dir.doesPathExist store)
    unless exists (throwE ("Generation " <> T.pack store <> " was pruned. Restore that store path from the archive before retrying."))
    withExceptT (("Could not protect generation " <> T.pack store <> " from garbage collection.\n") <>) $
        void (run "." "nix-store" ["--realise", store, "--add-root", link])
    actual <- canonical link
    unless (store == actual) (throwE ("The garbage collection root does not point to " <> T.pack store <> ". Check the selected generation."))

entryPoint :: FilePath -> Planning Text
entryPoint store = do
    entry <- parse (store </> "generated/entry-point.json")
    unless (entry == ("generated" :: Text)) $
        throwE ("Unknown deployment entry point in " <> T.pack store <> ". Use the CLI that published this generation.")
    pure ("path:" <> T.pack store <> "?dir=" <> entry)

type Check = Maybe D.Plan -> Reservations.Reservations -> D.Plan -> Planning Transition.DnsObservations

reportRetiredRecords :: E.Output -> Transition.DnsObservations -> Planning ()
reportRetiredRecords output dns =
    forM_ dns.retiredRecords $ \(host, destination) ->
        lift (output.receive (E.RetiredDnsRecord host destination)) >>= \case
            Left (E.Failure _ reason) -> throwE ("Could not record the DNS warning for " <> host <> ". " <> reason)
            Left problem -> throwE ("Could not record the DNS warning for " <> host <> ". " <> T.pack (show problem))
            Right () -> pure ()

storedPlan :: FilePath -> Planning D.Plan
storedPlan store = readBytes (store </> plan) >>= either throwE pure . D.readPlan

validate :: Check -> Context -> FilePath -> Planning ()
validate check ctx store = do
    reference <- entryPoint store
    proposed <- storedPlan store
    -- Before the first selection the managed checkout still describes
    -- the fleet. Preview, preparation and acceptance share that baseline.
    previous <- case ctx.selected of
        Nothing | ctx.hosted || (ctx.mode == Preview && isJust ctx.requested) -> do
            let managed = takeDirectory ctx.root
            exists <- lift (Dir.doesFileExist (managed </> plan))
            if exists then Just <$> storedPlan managed else pure Nothing
        selected -> traverse storedPlan selected
    -- A restored generation can predate accounts on a retiring server.
    -- Keep identities from both records for the check without changing either.
    snapshotState <- readBytes (store </> state) >>= readState
    reservations <- either throwE pure (Reservations.merge ctx.reservations snapshotState)
    check previous reservations proposed >>= reportRetiredRecords ctx.output
    verifyPlacements ctx proposed
    nodes <- nix "." ["eval", "--no-update-lock-file", "--no-write-lock-file", "--json", T.unpack reference <> "#deploy.nodes", "--apply", "builtins.attrNames"]
    available <- either (throwE . T.pack) pure (A.eitherDecodeStrict' (TE.encodeUtf8 nodes) :: Either String [Text])
    let requireNode node = unless (node `elem` available) $
            throwE ("Server " <> node <> " is missing from the saved deployment. Review deploy.nodes before publishing.")
    requested <- forM ctx.requested (either throwE pure . D.resolveScope proposed.environments)
    forM_ requested $ \targets -> do
        mapM_ requireNode (D.nodes targets)
        lift $ ctx.output.message $ case targets of
            D.OneProfile name node -> "Deployment target " <> name <> " on " <> node
            D.Servers names -> "Deployment targets " <> T.intercalate ", " (NE.toList names)
            _ -> "Deployment targets " <> T.intercalate ", " available
    forM_ previous $ \accepted ->
        when (ctx.mode /= Export) $ do
            placement <- either throwE pure (D.placement ctx.service accepted proposed)
            case placement of
                D.Move source destination | ctx.mode `elem` [Preview, Prepare] ->
                    lift (ctx.output.message ("Deployment will move the provider service from " <> source <> " to " <> destination <> "."))
                _ -> either throwE pure (D.requireStationary placement)
    forM_ requested $ \permission -> do
        forM_ previous $ \accepted -> either throwE pure (D.checkScope permission accepted proposed)
        when (permission /= D.WholeFleet) (checkApplied ctx permission proposed)

-- Planning can advance several times before the next system deployment.
-- Each server may have last applied a different generation.
checkApplied :: Context -> D.Targets -> D.Plan -> Planning ()
checkApplied ctx permission proposed = do
    forM_ ctx.history.latest $ \result -> when (result.target == "system") $
        forM_ result.confirmed $ \path -> do
            applied <- storedPlan path
            let local = applied{D.assignments = KM.filter (== result.node) applied.assignments}
                check = either throwE pure (D.checkScope permission local proposed)
            case permission of
                D.OneProfile _ expected | result.node == expected -> check
                _ -> when (D.needsFleet local proposed) check

-- The store paths contain the complete tracked trees, including submodule
-- contents. Git compares additions, symlinks and executable bits as well.
compareGenerations :: E.Output -> FilePath -> FilePath -> Planning ()
compareGenerations output before after = do
    (status, patch, errors) <- io "Could not compare the provider generations" $
        Proc.readProcess (Proc.proc "git" ["diff", "--no-index", "--no-ext-diff", "--no-textconv",
            "--no-color", "--no-renames", "--", before, after])
    case status of
        ExitSuccess -> pure ()
        ExitFailure 1 | BL.null errors -> lift (output.message (TE.decodeUtf8 (BL.toStrict patch)))
        _ -> throwE ("Could not compare " <> T.pack before <> " and " <> T.pack after <>
            ". Check both store paths before retrying. Git returned " <> T.pack (show status) <>
            ". " <> T.pack (show errors))

withGeneration :: FilePath -> (FilePath -> Planning a) -> Planning a
withGeneration directory action = do
    write (directory </> "generated/entry-point.json") (A.encode ("generated" :: Text))
    store <- T.unpack . T.strip <$> nix "." ["store", "add-path", "--name", "hostenv-provider", directory]
    ExceptT $ withSystemTempDirectory "hostenv-validation" $ \temp -> runExceptT $ do
        protect (temp </> "candidate") store
        action store

fileHashes :: FilePath -> Files -> Planning [(FilePath, Maybe Text)]
fileHashes checkout = traverse (\(path, value) -> (path,) <$> traverse (const (T.strip <$> run checkout "git" ["hash-object", "--no-filters", "--", path])) value)

data CheckedGeneration = CheckedGeneration FilePath [FilePath] Reservations.Reservations

-- Keep the candidate rooted until the caller has saved, selected or transferred it.
withCheckedGeneration :: Context -> Check -> (CheckedGeneration -> Planning a) -> FilePath -> [FilePath] -> Planning a
withCheckedGeneration ctx check use directory files = do
    raw <- readBytes (directory </> state)
    incoming <- readState raw
    reservations <- either throwE pure (Reservations.merge ctx.reservations incoming)
    let bytes = if reservations == incoming then raw else A.encode (Reservations.toObject reservations)
    write (directory </> state) bytes
    let deploymentPreview = ctx.mode == Preview && isJust ctx.requested
    when (ctx.hosted && (ctx.mode `elem` [Publish, Prepare] || deploymentPreview)) $ do
        saved <- maybe (throwE "Publish generated/plan.json before deploying the provider branch.") pure (lookup plan ctx.original >>= id)
        let readPlan = either throwE pure . D.readPlan
        expected <- readPlan saved
        evaluated <- readBytes (directory </> plan) >>= readPlan
        unless (expected == evaluated) $
            throwE "The evaluated plan differs from generated/plan.json. Check the provider revision and publish the regenerated plan before deploying."
        commit <- run ctx.checkout "git" ["rev-parse", "HEAD"]
        write (directory </> "generated/provider-revision") (BL.fromStrict (TE.encodeUtf8 commit))
        unless (reservations == ctx.reservations) $
            throwE "The provider branch lacks reservations required for this deployment. Plan and publish state.json and the locks before retrying."
        forM_ [file | file <- files, file `elem` ["flake.lock", applicationLock, ".tack/pins.toml", ".tack/pins.lock.json"]] $ \file -> do
            exists <- lift (Dir.doesFileExist (directory </> file))
            proposed <- if exists then Just <$> readBytes (directory </> file) else pure Nothing
            unless (proposed == (lookup file ctx.original >>= id)) $
                throwE ("Review and publish the updated " <> T.pack file <> " on the provider branch before deploying.")
    artifacts <- tackArtifacts directory
    let before = filter (\(path, _) -> path `notElem` records) ctx.original
        paths = nub (state : files <> map fst (artifactChanges before artifacts))
    io "Could not remove temporary Git metadata" (Dir.removePathForcibly (directory </> ".git"))
    withGeneration directory $ \store -> do
        validate check ctx store
        use (CheckedGeneration store paths reservations)

finish :: Context -> (FilePath -> Reservations.Reservations -> Planning ()) ->
    (Text -> BL.ByteString -> BL.ByteString -> Planning ()) -> CheckedGeneration -> Planning ()
finish ctx inspect diff (CheckedGeneration store paths reservations) = do
    let output = ctx.output
    when (ctx.mode /= Publish && ctx.mode /= Export) $ do
        forM_ ctx.selected $ \accepted -> do
            lift (say output ("Changes from the selected generation at " <> accepted))
            compareGenerations output accepted store
        lift (say output "Changes to working files")
        forM_ paths $ \path -> do
            let old = fromMaybe "" (lookup path ctx.original >>= id)
            exists <- lift (Dir.doesFileExist (store </> path))
            new <- if exists then readBytes (store </> path) else pure ""
            when (old /= new) (diff (T.pack path) old new)
    case ctx.mode of
        Preview -> inspect store reservations
        Prepare -> do
            inspect store reservations
            hashes <- fileHashes ctx.checkout ctx.original
            unchanged ctx
            let review = Preparation ctx.selected ctx.revision hashes paths store
            void (savePreparation ctx.root review)
            name <- case ctx.registerReview of
                Nothing -> pure (T.pack (takeFileName store))
                Just register -> register review
            case ctx.requested of
                Nothing -> lift $ say output ("Prepared " <> T.unpack name <> " at " <> store)
                Just _ -> lift (output.receive (E.GenerationPrepared name)) >>=
                    either (throwE . E.problemText) pure
        _ -> publish ctx store paths

unchanged :: Context -> Planning ()
unchanged ctx = do
    now <- readInputs ctx.checkout
    let changed = map fst (artifactChanges ctx.original now)
    unless (null changed) (throwE ("These files changed during planning. Review the changes and retry. " <> T.intercalate ", " (map T.pack changed)))
    selected <- current ctx.root
    revision <- headRevision ctx.checkout
    unless (selected == ctx.selected && revision == ctx.revision) $
        throwE "The selected plan or provider branch changed during planning. Prepare a new plan."

deploymentIntent :: FilePath -> FilePath -> FilePath -> Scope -> Planning E.ProgressEvent
deploymentIntent root checkout store scope = do
    let managed = takeDirectory root
    base <- if checkout == "." || checkout == managed then pure Nothing
        else Just . T.strip <$> run managed "git" ["rev-parse","HEAD"]
    proposal <- storedPlan store
    permission <- either throwE pure (D.resolveScope proposal.environments scope)
    pure (E.DeploymentPlanned store base (D.deploymentTargets proposal permission))

-- The selected generation protects allocations before the checkout receives
-- them. Nothing is deployed until the checkout and the index are ready.
publish :: Context -> FilePath -> [FilePath] -> Planning ()
publish ctx store paths = do
    let output = ctx.output
        exporting = ctx.mode == Export
        ordered = state : filter (/= state) paths
        step done next action = action `catchE` \reason -> do
            selected <- current ctx.root
            throwE ("Publication stopped at " <> next <> ". Completed writes " <> T.pack (show (reverse done))
                <> ". Selected generation " <> T.pack (show selected)
                <> ". Check git status and compare the files with the selected generation before retrying. See docs/provider-reference.md#a-plan-or-deployment-failed.\n" <> reason)
        save done [] = pure done
        save done (path:rest) = do
            let file = store </> path
            exists <- lift (Dir.doesFileExist file)
            value <- if exists then Just <$> readBytes file else pure Nothing
            step done (T.pack path) $ do
                now <- readCheckoutFiles (map (ctx.checkout </>) ["generated", ".tack"]) [ctx.checkout </> path]
                unless ((lookup (ctx.checkout </> path) now >>= id) == (lookup path ctx.original >>= id)) $
                    throwE ("Review the concurrent edit to " <> T.pack path <> " before planning again.")
                io ("Could not save " <> T.pack path) (writePublishedFile (ctx.checkout </> path) value)
            save (path:done) rest
    let manifest = ".tack/pins.toml"
    stage <- if manifest `elem` ordered then do
        bytes <- readBytes (store </> manifest)
        if lookup manifest ctx.original == Just (Just bytes)
            then pure (filter (/= manifest) ordered)
            else do
                staged <- run ctx.checkout "git" ["show", ":" <> manifest]
                unless (lookup manifest ctx.original == Just (Just (BL.fromStrict (TE.encodeUtf8 staged)))) $
                    throwE "Review the unstaged changes to .tack/pins.toml before updating the environment declarations."
                pure ordered
        else pure ordered
    unchanged ctx
    unless exporting $ do
        backup <- lift (lookupEnv "HOSTENV_PROVIDER_BACKUP")
        forM_ backup $ \destination -> step ([] :: [FilePath]) "backing up state.json and dependency locks" $ do
            let archive = destination </> takeFileName store
            forM_ ordered $ \path -> do
                exists <- lift (Dir.doesFileExist (store </> path))
                when exists (readBytes (store </> path) >>= write (archive </> path))
            write (archive </> "generation.json") (A.encode (ctx.owner, store))
        unchanged ctx
        when ctx.hosted $ forM_ ctx.requested $ \scope -> do
            intent <- deploymentIntent ctx.root ctx.checkout store scope
            lift (output.receive intent) >>= \case
                Left (E.Failure _ reason) -> throwE ("Could not record the intended deployment. " <> reason)
                Left problem -> throwE ("Could not record the intended deployment. " <> T.pack (show problem))
                Right () -> pure ()
        selectGeneration ctx.root ctx.selected store
    -- A service deployment consumes files already committed on the provider
    -- branch. Only a separate worktree may stage a proposed commit.
    unless (ctx.hosted && not exporting) $ do
        saved <- save [] ordered
        step saved "staging provider records" $
            withExceptT ("Git could not stage the saved files. Review git status --short, git diff and git diff --cached before retrying.\n" <>) $
                void (run ctx.checkout "git" (["add", "--force", "--"] <> stage))
    unless exporting $ do
        let done = if ctx.hosted then [] else reverse ordered
        step done "checking the saved records" $ do
            now <- readInputs ctx.checkout
            forM_ now $ \(path, value) -> do
                let file = store </> path
                exists <- lift (Dir.doesFileExist file)
                expected <- if path `elem` ordered && not ctx.hosted
                    then if exists then Just <$> readBytes file else pure Nothing
                    else pure (lookup path ctx.original >>= id)
                unless (value == expected) (throwE ("Review the concurrent change to " <> T.pack path <> " before publishing."))
            selected <- current ctx.root
            revision <- headRevision ctx.checkout
            unless (Just store == selected && ctx.revision == revision) $
                throwE "The selection or provider branch changed. Compare the selected generation with the checkout before retrying."
        releasePreparation ctx.root store
        name <- lift (Dir.getSymbolicLinkTarget (profile ctx.root))
        lift $ say output ("Published " <> name <> " at " <> store)

-- Scope belongs to this deployment. A further server can use the same
-- generation while it remains selected, without republishing its files.
useSelected :: Context -> Check -> FilePath -> Planning ()
useSelected ctx check store = do
    validate check ctx store
    unchanged ctx

preparationNames :: FilePath -> Planning [FilePath]
preparationNames root = do
    let directory = root </> "prepared"
    exists <- lift (Dir.doesDirectoryExist directory)
    if exists then sort <$> io "List prepared provider generations" (Dir.listDirectory directory) else pure []

-- The same source may be prepared against a different starting selection.
-- Root the review separately so the deployment identifier stays the same.
inputsName :: String
inputsName = "hostenv-provider-inputs.json"

savePreparation :: FilePath -> Preparation -> Planning FilePath
savePreparation root saved =
    ExceptT $ withSystemTempDirectory "hostenv-preparation" $ \temp -> runExceptT $ do
        let file = temp </> inputsName
        write file (A.encode saved)
        inputs <- T.unpack . T.strip <$> nix "." ["store", "add-path", "--name", inputsName, file]
        linkPreparation protect root saved.store inputs
        -- A previous release wrote the record in the checkout. Only remove
        -- it once both store objects have their own garbage collection roots.
        let old = prepared root saved.store </> "inputs.json"
        exists <- lift (Dir.doesFileExist old)
        when exists $ io ("Remove the old preparation record " <> T.pack old) (Dir.removeFile old)
        pure inputs

linkPreparation :: (FilePath -> FilePath -> Planning ()) -> FilePath -> FilePath -> FilePath -> Planning ()
linkPreparation addRoot root store inputs = do
    let directory = prepared root store
    existing <- lift (Dir.doesDirectoryExist directory)
    io "Create the preparation directory" (Dir.createDirectoryIfMissing True directory)
    let link = do
            addRoot (directory </> "source") store
            addRoot (directory </> "inputs") inputs
    link `catchE` \failure -> do
        unless existing $
            io (failure <> "\nCould not remove the incomplete preparation at " <> T.pack directory)
                (Dir.removePathForcibly directory)
        throwE failure

readStoredInputs :: FilePath -> FilePath -> Planning Preparation
readStoredInputs store inputs = do
    unless (isAbsolute inputs && takeDirectory inputs == takeDirectory store &&
            T.pack ("-" <> inputsName) `T.isSuffixOf` T.pack (takeFileName inputs)) $
        throwE ("Check the inputs link for " <> T.pack store <> ". It must point to the saved preparation in the Nix store.")
    redirected <- io ("Check the saved inputs at " <> T.pack inputs) (pathIsLink inputs)
    when redirected $
        throwE ("The stored inputs at " <> T.pack inputs <> " are a symbolic link. Run deploy --prepare-only and review the new generation.")
    withExceptT (("Could not verify the preparation at " <> T.pack inputs <>
            ". Restore this store path or prepare and review the generation again.\n") <>) $
        void (run "." "nix-store" ["--verify-path", inputs])
    parse inputs

data PreparationLocation = InCheckout | InStore FilePath

-- Status can inspect an expired review and must not change an older checkout.
-- Before deploying or copying an older review, freeze its original inputs.
readPreparation :: FilePath -> String -> Planning (Maybe (PreparationLocation, Preparation))
readPreparation root name = do
    unless (D.validGenerationName (T.pack name)) $
        throwE "Use the generation identifier printed by deploy --prepare-only."
    let directory = prepared root name
        link = directory </> "inputs"
        old = directory </> "inputs.json"
    exists <- lift (Dir.doesDirectoryExist directory)
    if not exists then pure Nothing else do
        store <- canonical (directory </> "source")
        linked <- io "Check the preparation link" (pathIsLink link)
        (inputs,saved) <- if linked then do
            path <- io "Read the preparation link" (Dir.getSymbolicLinkTarget link)
            (InStore path,) <$> readStoredInputs store path
          else do
            occupied <- lift (Dir.doesPathExist link)
            legacy <- lift (Dir.doesFileExist old)
            redirected <- io "Check the old preparation record" (pathIsLink old)
            unless (legacy && not occupied && not redirected) $
                throwE ("Restore the inputs link for prepared generation " <> T.pack name <>
                    " or prepare and review the generation again with deploy --prepare-only.")
            (InCheckout,) <$> parse old
        unless (store == saved.store && takeFileName store == name) $
            throwE ("The saved path differs from the prepared generation " <> T.pack name <>
                ". Check the source and inputs links or prepare the generation again.")
        pure (Just (inputs,saved))

storedPreparation :: FilePath -> String -> Planning (Maybe (FilePath, Preparation))
storedPreparation root name = do
    review <- readPreparation root name
    forM review $ \(location,saved) -> do
        path <- case location of
            InCheckout -> savePreparation root saved
            InStore inputs -> pure inputs
        pure (path,saved)

-- A move must recheck a saved review without selecting it on the source.
checkedPreparation :: Context -> Check -> String -> Planning (Maybe Preparation)
checkedPreparation ctx check name = do
    preparation <- storedPreparation ctx.root name
    forM preparation $ \(_,saved) -> do
        hashes <- fileHashes ctx.checkout ctx.original
        let changed = [T.pack p | p <- nub (map fst (hashes <> saved.hashes)), lookup p hashes /= lookup p saved.hashes]
            expired = ["selected generation" | saved.selected /= ctx.selected] <>
                ["provider branch or revision" | saved.revision /= ctx.revision] <> changed
        unless (null expired) $
            throwE ("This generation has expired. Check the changes to " <> T.intercalate ", " expired <>
                " and prepare a new generation with deploy --prepare-only.")
        proposed <- readBytes (saved.store </> state) >>= readState
        either throwE pure (Reservations.requireRetained ctx.reservations proposed)
        validate check ctx saved.store
        pure saved

accept :: Context -> Check -> String -> Planning FilePath
accept ctx check name = checkedPreparation ctx check name >>= \case
    Just saved -> do
        publish ctx saved.store saved.files
        pure saved.store
    Nothing -> case ctx.selected of
        Just store | takeFileName store == name -> do
            when ctx.hosted $ do
                revision <- T.strip <$> run ctx.checkout "git" ["rev-parse","HEAD"]
                source <- providerRevision ctx.selected
                unless (source == Just revision) $
                    throwE ("The selected generation was prepared at another provider revision. Review " <> revision <> " and prepare a new generation.")
            useSelected ctx check store
            pure store
        _ -> throwE ("Generation " <> T.pack name <> " is neither prepared nor selected. Check the selected path or run deploy --prepare-only.")

-- An imported checkout has a comparison plan before the worker has
-- published a revision of its own.
providerRevision :: Maybe FilePath -> Planning (Maybe Text)
providerRevision Nothing = pure Nothing
providerRevision (Just store) = do
    let file = store </> "generated/provider-revision"
    saved <- lift (Dir.doesFileExist file)
    if saved then Just . T.strip . TE.decodeUtf8 . BL.toStrict <$> readBytes file else pure Nothing

-- A project retry at the already accepted provider commit must use the
-- same generation, including the placement accepted after a handoff.
acceptedRequest :: Context -> Check -> Planning (Maybe FilePath)
acceptedRequest ctx check = case ctx.selected of
    Nothing -> pure Nothing
    Just store -> do
        saved <- providerRevision ctx.selected
        if isNothing saved then pure Nothing else do
            currentRevision <- T.strip <$> run ctx.checkout "git" ["rev-parse", "HEAD"]
            if Just currentRevision /= saved then pure Nothing else do
                dirty <- run ctx.checkout "git" ["status","--porcelain=v1","-uno"]
                unless (T.null dirty) $
                    throwE "The managed checkout has local edits. Review git status before retrying this delivery."
                useSelected ctx check store
                pure (Just store)

data Status = Status
    { selected :: Maybe FilePath
    , acceptedPlan :: Maybe A.Object
    , providerCommit :: Maybe Text
    , reservations :: A.Object
    , attempts :: [E.Result]
    , outstanding :: [(Text, Text)]
    } deriving Generic
instance A.ToJSON Status

-- Reopen the records under the same lock as publication. A switch can
-- finish before the first target receives an activation attempt.
reopen :: E.History -> FilePath -> Planning Status
reopen evidence checkout = do
    dir <- canonical checkout
    checkRecords dir
    let root = dir </> localRoot
    selected <- current root
    files <- readInputs dir
    providerCommit <- providerRevision selected
    acceptedPlan <- traverse (parse . (</> plan)) selected
    let history = E.reconcile selected evidence
        attempts = M.elems history.latest
        outstanding = nub ([(r.node,r.target) | r <- attempts, r.pending] <> [(n,t) | E.Target n t <- history.requests])
    inputs <- case (selected, providerCommit, history.checkoutBase) of
        (Just store, Just revision, Just (deployed,base)) | store == deployed -> do
            headCommit <- T.strip <$> run dir "git" ["rev-parse","HEAD"]
            if base /= headCommit || headCommit == revision then pure files else do
                -- The worker keeps the managed checkout at the starting
                -- commit while it deploys from a confirmed Git worktree.
                -- Only a clean, unchanged base can use that revision.
                void (run dir "git" ["merge-base","--is-ancestor",T.unpack headCommit,T.unpack revision])
                changes <- run dir "git" ["status","--porcelain","--",state]
                unless (T.null changes) $
                    throwE "The managed state.json changed during deployment. Compare it with the confirmed provider revision before retrying."
                committed <- run dir "git" ["show", T.unpack revision <> ":./state.json"]
                let bytes = BL.fromStrict (TE.encodeUtf8 committed)
                reservations <- readState bytes
                saved <- readBytes (store </> state) >>= readState
                unless (reservations == saved) $
                    throwE "The accepted provider revision and generation disagree on state.json. Check the deployment before retrying."
                pure ((state,Just bytes):files)
        _ -> pure files
    reservations <- Reservations.toObject <$> ledger root selected inputs
    pure Status{..}

verifyPlacements :: Context -> D.Plan -> Planning ()
verifyPlacements ctx proposed = do
    let previous = M.elems ctx.history.latest
        outstanding = [(r.node,r.target) | r <- previous, r.pending]
        assigned = [(r.node, r.target) | r <- previous, r.target == "system", not (null r.assignments)]
    forM_ (outstanding <> assigned <> [(n,t) | E.Target n t <- ctx.history.requests]) $ \(node, target) ->
        unless (KM.member (K.fromText node) proposed.machines) $
            throwE ("Cannot remove " <> node <> ". Check the outstanding deployment of " <> target <>
                " and deploy the retiring server without its previous accounts before removing it.")

pin :: FilePath -> FilePath -> FilePath -> Planning Deployment
pin temp root store = do
    protect (temp </> "deployment") store
    reference <- entryPoint store
    pure (Deployment root store reference "." Nothing)

-- Keep the reservations checked under the checkout lock. The checkout
-- may change again while the servers are being inspected.
pinGeneration :: FilePath -> Context -> FilePath -> Planning Deployment
pinGeneration temp ctx store = do
    deployment <- pin temp ctx.root store
    pure deployment{sourceDirectory = ctx.checkout, currentReservations = Just ctx.reservations}

-- The source owns a move until cutover. Freeze the ticket's existing
-- checkout separately so provisioning cannot switch the live profile.
handoff :: FilePath -> Planning Deployment
handoff temp = do
    (root, _) <- installation
    handoffAt temp root "."

handoffAt :: FilePath -> FilePath -> FilePath -> Planning Deployment
handoffAt temp root checkout = do
    let directory = temp </> "source"
    snapshot checkout [] directory
    write (directory </> "generated/entry-point.json") (A.encode ("generated" :: Text))
    store <- T.unpack . T.strip <$> nix "." ["store", "add-path", "--name", "hostenv-provider", directory]
    deployment <- pin temp root store
    pure (deployment :: Deployment){sourceDirectory = checkout}

-- A standalone generated deployment directory is still usable by the
-- legacy deployment runner. Publishing checkouts always use the profile.
standalone :: Deployment
standalone = Deployment "" "" "generated/." "." Nothing

-- Import and restoration change the selection without requesting activation.
releasePreparation :: FilePath -> FilePath -> Planning ()
releasePreparation root store = do
    let directory = prepared root store
    saved <- lift (Dir.doesDirectoryExist directory)
    when saved $ io "The plan is selected. Could not remove its preparation files" (Dir.removePathForcibly directory)

selectGeneration :: FilePath -> Maybe FilePath -> FilePath -> Planning ()
selectGeneration root previous store = do
    (do
        unless (previous == Just store) $
            void (run "." "nix-env" ["--profile",profile root,"--set",store])
        observed <- current root
        unless (observed == Just store) (throwE "The selected store path differs from the requested generation.")
        ) `catchE` \problem -> throwE ("The profile may have switched. Check readlink -f .hostenv-provider/provider-plan against "
            <> T.pack store <> " and compare state.json before retrying.\n" <> problem)

restore :: Context -> Check -> String -> IO Bool -> Planning Bool
restore ctx check generation confirm = do
    let output = ctx.output
    unless (not (null generation) && all (`elem` ['0'..'9']) generation) $
        throwE "Use the number from a retained provider-plan-N-link."
    let link = ctx.root </> ("provider-plan-" <> generation <> "-link")
    exists <- io "Could not inspect the retained generation" (pathIsLink link)
    unless exists $ throwE ("No retained generation " <> T.pack generation <>
        ". Check the provider-plan-N-link entries or recover the generation from its archive.")
    store <- canonical link
    forM_ ["flake.nix",plan,state,"generated/entry-point.json","generated/flake.nix"] $ \file -> do
        present <- lift (Dir.doesFileExist (store </> file))
        unless present $ throwE ("Retained generation " <> T.pack generation <> " is missing " <> T.pack file <>
            ". Restore the store path from its archive before comparing plans.")
    currentStore <- maybe (throwE "Recover the current generation before restoring a previous one.") pure ctx.selected
    void (entryPoint store)
    bytes <- maybe (throwE "Recover state.json before restoring a generation.") pure (lookup state ctx.original >>= id)
    earlier <- readBytes (store </> state) >>= readState
    either throwE pure (Reservations.requireRetained earlier ctx.reservations)
    lift (say output "Reservations carried forward from the current checkout")
    compareGenerations output (store </> state) (ctx.checkout </> state)
    withReservations store bytes $ \candidate -> do
        lift (say output "Changes from the selected generation")
        compareGenerations output currentStore candidate
        validate check ctx candidate
        approved <- io "Could not read the answer to the restore prompt" confirm
        when approved $ do
            unchanged ctx
            reviewed <- canonical link
            unless (reviewed == store) (throwE "The retained generation changed. Run restore again and review the differences.")
            unless (currentStore == candidate) $
                selectGeneration ctx.root (Just currentStore) candidate
            releasePreparation ctx.root candidate
            number <- io "Check the selected provider-plan link after restoration" (Dir.getSymbolicLinkTarget (profile ctx.root))
            lift (say output ("Selected " <> number <> " at " <> candidate <> ". To deploy it, use deploy --generation " <> takeFileName candidate <> "."))
        pure approved

-- The checkout may contain a different revision or uncommitted edits.
-- Copy the retained tree, including submodules and executable bits.
withReservations :: FilePath -> BL.ByteString -> (FilePath -> Planning a) -> Planning a
withReservations store bytes action = ExceptT $
    withSystemTempDirectory "hostenv-restore" $ \directory -> runExceptT $ do
        let copy path = do
                let from = store </> path
                    to = directory </> path
                link <- pathIsLink from
                folder <- Dir.doesDirectoryExist from
                if link then Dir.getSymbolicLinkTarget from >>= flip Dir.createFileLink to
                else if folder then do
                    Dir.createDirectory to
                    Dir.listDirectory from >>= mapM_ (copy . (path </>))
                else Dir.copyFile from to
        symlink <- io "Could not inspect the saved deployment directory" (pathIsLink (store </> "generated"))
        when symlink (throwE "The archived generated directory is a symbolic link. Check the source of the archive.")
        io "Could not copy the retained generation" (Dir.listDirectory store >>= mapM_ copy)
        write (directory </> state) bytes
        withGeneration directory action
