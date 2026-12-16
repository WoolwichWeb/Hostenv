{-# LANGUAGE RecordWildCards #-}
{-# LANGUAGE DeriveGeneric #-}

module Hostenv.Provider.Generation where

import Control.Monad (filterM, foldM, forM, forM_, unless, void, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT(..), catchE, runExceptT, throwE, withExceptT)
import Data.Aeson ((.:), (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as K
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (parseEither)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.List (nub, sortOn)
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Set qualified as S
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.IO qualified as TIO
import GHC.Generics (Generic)
import Numeric (showHex)
import Text.Read (readMaybe)
import Hostenv.Provider.Decision qualified as D
import Data.List.NonEmpty qualified as NE
import Hostenv.Provider.ProjectUpdates (Planning, run, nix, io, readBytes, readCheckoutFiles, writePublishedFile, pathIsLink, snapshot, tackArtifacts, artifactChanges)
import Hostenv.Provider.Reservations qualified as Reservations
import System.Directory qualified as Dir
import System.Environment (lookupEnv)
import System.Exit (ExitCode(..))
import System.Process.Typed qualified as Proc
import System.FilePath ((</>), isAbsolute, takeDirectory, takeFileName, splitDirectories)
import System.IO (stderr, withBinaryFile, IOMode(ReadMode))
import System.IO.Temp (withSystemTempDirectory)

type Files = [(FilePath, Maybe BL.ByteString)]

data Mode = Publish | Preview | Prepare | Export deriving Eq
data Scope = Fleet | Nodes (NE.NonEmpty Text) | Profile Text (Maybe Text) deriving (Eq, Show, Generic)
instance A.FromJSON Scope
instance A.ToJSON Scope

data Context = Context
    { root :: FilePath
    , checkout :: FilePath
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
    }

-- Only the checks for first publication are temporary. The store name
-- identifies the generation before and after publication.
data Preparation = Preparation
    { owner :: Text, selected :: Maybe FilePath, revision :: Text
    , hashes :: [(FilePath, Maybe Text)], files :: [FilePath]
    , store :: FilePath
    } deriving Generic
instance A.FromJSON Preparation
instance A.ToJSON Preparation

prepared :: FilePath -> FilePath -> FilePath
prepared root store = root </> "prepared" </> takeFileName store

data Deployment = Deployment {root :: FilePath, store :: FilePath, reference :: Text, sourceDirectory :: FilePath}

localRoot, plan, legacyState, applicationLock, state :: FilePath
localRoot = ".hostenv-provider"
plan = "generated/plan.json"
legacyState = "generated/state.json"
applicationLock = "generated/flake.lock"
state = "state.json"

records :: [FilePath]
records = [state, "flake.lock", ".tack/pins.toml", ".tack/pins.lock.json", applicationLock, legacyState, "generated/flake.nix", plan]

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
    [state, plan, legacyState, "generated/entry-point.json"]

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
        (recorded, _) <- readSelection root
        history <- retained root
        when (isJust recorded || not (null history)) $
            throwE ("The provider-plan link is missing. Check the selection with hostenv-provider repair.\n" <> recoveryOptions history)
        pure Nothing

-- Only fetch the exact recorded path from a cache chosen by the operator.
restorePath :: FilePath -> Planning ()
restorePath store = do
    cache <- lift (lookupEnv "HOSTENV_PROVIDER_ARCHIVE")
    present <- lift (Dir.doesPathExist store)
    unless present $ forM_ cache $ \source -> do
        unless (isAbsolute store && T.isSuffixOf "-hostenv-provider" (T.pack store)) $
            throwE ("Check the recorded store path " <> T.pack store <> " before restoring from the archive.")
        void (nix "." ["copy", "--from", source, store])
        verifyGeneration store
        lift (TIO.hPutStrLn stderr ("Restored and verified " <> T.pack store <> " from the archive."))

verifyGeneration :: FilePath -> Planning ()
verifyGeneration store = do
    unless (isAbsolute store) (throwE "Check the recorded generation. Expected an absolute Nix store path.")
    void (run "." "nix-store" ["--verify-path", store])
    void (entryPoint store)
    void (storedPlan store)
    void (readBytes (store </> state) >>= readState)
    void (readBytes (store </> legacyState) >>= readState)

-- Recreate only a missing link. A journal can mean the switch succeeded
-- but its reply was lost, in which case selected.json may still name the
-- previous generation.
repairSelection :: FilePath -> [Retained] -> FilePath -> Planning ()
repairSelection root history store = do
    let top = profile root
        select args = void (run "." "nix-env" (["--profile", top] <> args))
    linked <- io "Could not inspect provider-plan" (pathIsLink top)
    target <- if linked then Just <$> io "Could not read provider-plan" (Dir.getSymbolicLinkTarget top) else pure Nothing
    restorePath store
    verifyGeneration store
    case [g | g <- history, g.store == store] of
        [g] -> select ["--switch-generation", show g.number]
        [] | Just name <- target, isJust (generationNumber name), all ((/= root </> name) . (.link)) history ->
            protect (root </> name) store
        [] | null history && not linked -> select ["--set", store]
        _ -> throwE ("Cannot determine which link selected " <> T.pack store <> ".\n" <> recoveryOptions history)
    actual <- current root
    unless (actual == Just store) (throwE "The repaired profile differs from the recorded selection. Check provider-plan before continuing.")
    lift (TIO.hPutStrLn stderr ("Repaired provider-plan at " <> T.pack store <> "."))

-- Called by authorised writers under the planning lock. Check outstanding
-- requests before offering to remove any link, including a request with no
-- attempt yet.
repairProfile :: FilePath -> Planning [Retained]
repairProfile root = do
    history <- retained root
    (recorded, requests) <- readSelection root
    pending <- lift (Dir.doesFileExist (root </> "publication.json"))
    let broken = [g | g <- history, not (null g.missing)]
    forM_ broken $ \g -> do
        restorePath g.store `catchE` \err -> do
            -- An archive may omit an obsolete generation. A failed
            -- verification of a copied path must stop the repair.
            copied <- lift (Dir.doesPathExist g.store)
            if copied then throwE err else lift (TIO.hPutStrLn stderr err)
        restored <- null <$> missingRecords g.store
        when restored $ do
            -- Collection can remove the indirect GC root while the link
            -- is dangling. Copying the path back does not register it.
            target <- io "Could not recheck the restored link" (Dir.getSymbolicLinkTarget g.link)
            unless (target == g.store) (throwE ("Check " <> T.pack g.link <> ". It changed during recovery."))
            protect g.link g.store
    present <- lift (Dir.doesPathExist (profile root))
    unless present $ forM_ recorded $ \store -> do
        when pending $
            throwE ("The profile is missing during a publication. Compare the paths in publication.json with the retained generations before restoring the selection.\n" <> recoveryOptions history)
        withExceptT (<> ("\n" <> recoveryOptions history)) (repairSelection root history store)
    checked <- if null broken && present then pure history else retained root
    void (latestSnapshot checked)
    selected <- current root
    when (not pending && selected /= recorded) $
        throwE ("The selected profile differs from selected.json. Check both paths before recovery.\n" <> recoveryOptions checked)
    let damaged = [g | g <- checked, not (null g.missing)]
    unless (null damaged) $ do
        attempts <- results root
        let needed path = any (\(_,_,s) -> path == s) requests ||
                any (\r -> r.generation == path || r.confirmed == Just path) attempts
        forM_ damaged $ \g -> do
            when (needed g.store) $
                throwE (unavailable g <> " A publication or deployment may still need this generation.\n" <> recoveryOptions checked)
            lift (TIO.hPutStrLn stderr (unavailable g))
    pure (if pending then [] else damaged)

repairLocal :: FilePath -> Planning [Retained]
repairLocal root = do
    obsolete <- repairProfile root
    forM_ obsolete $ \g ->
        lift (TIO.hPutStrLn stderr ("To review removal of the obsolete link, run hostenv-provider repair --remove " <> T.pack (show g.number) <> "."))
    pure obsolete

repair :: Maybe Integer -> Bool -> Planning ()
repair remove confirm = do
    (root, owner) <- installation
    requireOwner root owner
    case remove of
        Nothing -> void (repairLocal root)
        Just number -> do
            obsolete <- repairProfile root
            unless (any ((== number) . (.number)) obsolete) $
                throwE "Only a broken, unused generation link can be removed. Run hostenv-provider repair to check the profile."
            if confirm then do
                void (run "." "nix-env" ["--profile",profile root,"--delete-generations",show number])
                lift (putStrLn ("Removed the obsolete link for generation " <> show number <> "."))
            else lift (putStrLn ("To remove this link, run hostenv-provider repair --remove " <> show number <> " --confirm."))

installation :: Planning (FilePath, Text)
installation = do
    publisher <- canonical "."
    let root = publisher </> localRoot
    checkRecords publisher
    path <- localIdentity publisher
    exists <- lift (Dir.doesFileExist path)
    identity <- if exists then parse path else pure "unregistered"
    pure (root, identity <> " " <> T.pack publisher)

checkRecords :: FilePath -> Planning ()
checkRecords publisher = do
    link <- lift (pathIsLink (publisher </> localRoot))
    when link (throwE "Replace the .hostenv-provider symlink with this installation's local records.")
    tracked <- run publisher "git" ["ls-files", "--", localRoot]
    unless (T.null tracked) (throwE "Remove .hostenv-provider from the Git index. It contains local installation records.")

-- A copy of the checkout, even at the same path on another machine,
-- does not include this installation's record.
localIdentity :: FilePath -> Planning FilePath
localIdentity checkout = do
    directory <- lift (Dir.getXdgDirectory Dir.XdgState "hostenv-provider")
    pure (directory </> "checkouts" </> dropWhile (== '/') checkout </> "identity.json")

requireOwner :: FilePath -> Text -> Planning ()
requireOwner root owner = do
    existing <- parse (root </> "installation.json")
    unless (existing == owner && not ("unregistered " `T.isPrefixOf` owner)) $
        throwE ("This provider is managed by " <> existing <> ". Use that installation to publish or deploy.")

register :: FilePath -> Text -> Planning ()
register root owner = do
    exists <- lift (Dir.doesFileExist (root </> "installation.json"))
    if exists then requireOwner root owner else do
        ignore <- T.unpack . T.strip <$> run (takeDirectory root) "git" ["rev-parse", "--path-format=absolute", "--git-path", "info/exclude"]
        io "Could not exclude local provider records from Git" $ do
            Dir.createDirectoryIfMissing True (takeDirectory ignore)
            appendFile ignore "\n.hostenv-provider/\n"
        registered <- if "unregistered " `T.isPrefixOf` owner then do
            let checkout = takeDirectory root
            path <- localIdentity checkout
            random <- io "Could not create the local installation ID" $
                withBinaryFile "/dev/urandom" ReadMode (flip BS.hGet 16)
            let identifier = "local " <> T.concat [T.justifyRight 2 '0' (T.pack (showHex n "")) | n <- BS.unpack random]
            write path (A.encode identifier)
            pure (identifier <> " " <> T.pack checkout)
          else pure owner
        write (root </> "installation.json") (A.encode registered)
        lift (TIO.putStrLn ("Publishing installation " <> registered))

initialise :: Bool -> Planning ()
initialise adopt = do
    (root, owner) <- installation
    registered <- lift (Dir.doesFileExist (root </> "installation.json"))
    when (adopt && registered) (requireOwner root owner >> void (repairLocal root))
    selected <- current root
    files <- readInputs "."
    if adopt then do
        when (not registered && isJust selected) (requireOwner root owner)
        resumeSwitch root selected
        pending <- lift (Dir.doesFileExist (root </> "publication.json"))
        if isJust selected || pending then void (ledger root selected files) else do
            bytes <- importReservations files
            forM_ (lookup plan files >>= id) $ either throwE (const (pure ())) . D.readPlan
            let updated = [(p, if p == state then Just bytes else value) | (p,value) <- files]
            ensureInputs "." files
            unless (updated == files) (write state bytes)
            void (run "." "git" ["add", "--force", "--", state])
            register root owner
            ensureInputs "." updated
            forM_ (lookup plan files >>= id) $ \raw -> importPlan root updated raw bytes
    else do
        started <- lift (Dir.doesDirectoryExist root)
        when (started || isJust selected || any (\p -> isJust (lookup p files >>= id)) [state,legacyState,plan]) $
            throwE "Provider records already exist. Use adopt for a verified checkout or recover if records are missing."
        register root owner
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
    let saved = [raw | (path, Just raw) <- files, path == state || path == legacyState]
    case saved of
        [] -> throwE "Restore the latest state.json or run recover to review server observations before adopting an existing fleet."
        first:_ -> do
            original <- readState first
            imported <- mergeStates saved
            pure (if imported == original then first else A.encode (Reservations.toObject imported))

ensureInputs :: FilePath -> Files -> Planning ()
ensureInputs checkout expected = do
    actual <- readInputs checkout
    unless (expected == actual) $
        throwE "Provider records changed during import. Review state.json, the plan and the locks before retrying."

-- Save the publishing checkout before a worker fast-forwards it or
-- applies a revision from a separate worktree. Leave its Git index alone.
rememberBaseline :: FilePath -> Planning ()
rememberBaseline root = do
    selected <- current root
    resumeSwitch root selected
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
        write (directory </> legacyState) bytes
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

-- Check the latest retained publication even when the operator selected
-- an older plan. A completed write can also precede the profile switch.
reservationSnapshots :: FilePath -> Maybe FilePath -> Planning [FilePath]
reservationSnapshots root selected = do
    latest <- retained root >>= latestSnapshot
    let journal = root </> "publication.json"
    pending <- lift (Dir.doesFileExist journal)
    written <- if not pending then pure [] else do
        raw <- parse journal
        (candidate,completed,next) <- either (throwE . T.pack) pure $ parseEither (\j ->
            (,,) <$> j .: "candidate" <*> j A..:? "completed" A..!= [] <*> j .: "next") raw
        -- A crash can follow the atomic replacement but precede the
        -- next journal entry. Treat an uncertain write as reserved.
        pure [candidate | next == state || state `elem` completed]
    pure (nub ([path | Just path <- [selected]] <> latest <> written))

ledger :: FilePath -> Maybe FilePath -> Files -> Planning Reservations.Reservations
ledger root selected files = do
    raw <- maybe (throwE "state.json is missing. Run hostenv-provider initialise for a new fleet or recover the latest reservations for an existing one.") pure
        (lookup state files >>= id)
    reservations <- readState raw
    snapshots <- reservationSnapshots root selected
    forM_ snapshots $ \store -> do
        known <- readBytes (store </> state) >>= readState
        either (throwE . (("Compared with " <> T.pack store <> ". ") <>)) pure
            (Reservations.requireRetained known reservations)
    pure reservations

begin :: Mode -> Planning Context
begin mode = do
    (root, owner) <- installation
    beginAt "." root owner False Nothing mode

beginAt :: FilePath -> FilePath -> Text -> Bool -> Maybe D.Service -> Mode -> Planning Context
beginAt source root owner hosted service mode = do
    checkout <- if source == "." then pure "." else canonical source
    original <- readInputs checkout
    revision <- headRevision checkout
    let content path = lookup path original >>= id
    when hosted $ forM_ (content plan) $ either throwE (const (pure ())) . D.readPlan
    unless (mode `elem` [Preview, Export]) $ do
        registered <- lift (Dir.doesFileExist (root </> "installation.json"))
        if registered then requireOwner root owner
        else throwE "This checkout does not control deployment. Confirm the publishing installation and run hostenv-provider adopt to import a verified provider, or recover missing records."
        unless hosted (void (repairLocal root))
    selected <- current root
    -- A worker imports the old plan before the first upgrade. Its Git
    -- checkout can still contain only the legacy reservations until the
    -- first provider revision with the root file has been published.
    firstExport <- if mode == Export then isNothing <$> providerRevision selected else pure False
    let importing = firstExport || (isNothing selected && mode == Preview && isNothing (content state))
    inputs <- if importing && isJust (content legacyState) then do
        bytes <- importReservations original
        pure ((state,Just bytes) : original)
      else pure original
    reservations <- ledger root selected inputs
    when (hosted && checkout /= takeDirectory root) $ do
        publishing <- readInputs (takeDirectory root)
        forM_ [r | (p, Just r) <- publishing, p == state || (isNothing selected && p == legacyState)] $ \raw -> do
            previous <- readState raw
            either throwE pure (Reservations.requireRetained previous reservations)
    when (mode == Publish) (resumeSwitch root selected)
    pending <- lift (Dir.doesFileExist (root </> "publication.json"))
    when pending $ do
        journal <- parse (root </> "publication.json")
        stage <- either (throwE . T.pack) pure $ parseEither (.: "next") journal
        when (stage == ("restoring the profile" :: Text)) $
            throwE "A restore was interrupted. Run hostenv-provider plan to check the actual selection before preparing another generation."
        (candidate, inputs, completed, next) <- either (throwE . T.pack) pure $ parseEither (\j ->
            (,,,) <$> j .: "candidate" <*> j .: "inputs" <*> j .: "completed" <*> j .: "next") journal
        now <- fileHashes checkout original
        lift $ TIO.hPutStrLn stderr ("Interrupted publication at " <> next <> ". Completed writes " <>
            T.intercalate ", " completed <> ". Compare the checkout with " <> T.pack candidate <> " before deploying.")
        forM_ [state, "flake.lock", applicationLock, ".tack/pins.lock.json", ".tack/pins.toml"] $ \path -> do
            let matches dir = do
                    exists <- lift (Dir.doesFileExist (dir </> path))
                    expected <- if exists then Just <$> readBytes (dir </> path) else pure Nothing
                    pure (content path == expected)
            originalMatch <- maybe (pure True) matches selected
            proposedMatch <- matches candidate
            let changed = ["the starting checkout" | lookup path inputs /= lookup path now] <>
                    ["the selected generation" | not originalMatch] <> ["the interrupted proposal" | not proposedMatch]
            unless (null changed) $ lift $ TIO.hPutStrLn stderr
                (T.pack path <> " differs from " <> T.intercalate ", " changed <> ". Review the file with git diff HEAD and compare the saved copies.")
    let stateBytes = fromMaybe (A.encode (Reservations.toObject reservations)) (lookup state inputs >>= id)
    starting <- forM original $ \(path, value) -> do
        let useSelected = path == plan && not (hosted && mode == Publish)
        value' <- case selected of
            _ | path `elem` [state, legacyState] -> pure (Just stateBytes)
            Just store | useSelected -> do
                exists <- lift (Dir.doesFileExist (store </> path))
                if exists then Just <$> readBytes (store </> path) else pure value
            _ -> pure value
        pure (path, value')
    let requested = Nothing
    pure Context{..}

-- Only a native deployment inherits the selected application's pins.
-- During migration the incoming backend supplies its own locks.
nativeInputs :: Context -> Planning Files
nativeInputs ctx = do
    pending <- lift (Dir.doesFileExist (ctx.root </> "publication.json"))
    case ctx.selected of
        Just store | not pending && not ctx.hosted -> do
            let file = store </> applicationLock
            exists <- lift (Dir.doesFileExist file)
            if not exists then pure ctx.starting else do
                bytes <- readBytes file
                pure [(p, if p == applicationLock then Just bytes else v) | (p,v) <- ctx.starting]
        _ -> pure ctx.starting

protect :: FilePath -> FilePath -> Planning ()
protect link store = do
    exists <- lift (Dir.doesDirectoryExist store)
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

type Check = Maybe D.Plan -> Reservations.Reservations -> D.Plan -> Planning ()

storedPlan :: FilePath -> Planning D.Plan
storedPlan store = readBytes (store </> plan) >>= either throwE pure . D.readPlan

validate :: Check -> Context -> FilePath -> Planning ()
validate check ctx store = do
    reference <- entryPoint store
    proposed <- storedPlan store
    previous <- traverse storedPlan ctx.selected
    -- A restored generation can predate accounts on a retiring server.
    -- Keep identities from both records for the check without changing either.
    snapshotState <- readBytes (store </> legacyState) >>= readState
    reservations <- either throwE pure (Reservations.merge ctx.reservations snapshotState)
    check previous reservations proposed
    verifyPlacements ctx proposed
    nodes <- nix "." ["eval", "--no-update-lock-file", "--no-write-lock-file", "--json", T.unpack reference <> "#deploy.nodes", "--apply", "builtins.attrNames"]
    available <- either (throwE . T.pack) pure (A.eitherDecodeStrict' (TE.encodeUtf8 nodes) :: Either String [Text])
    let requireNode node = unless (node `elem` available) $
            throwE ("Server " <> node <> " is missing from the saved deployment. Review deploy.nodes before publishing.")
    forM_ ctx.requested $ \case
        Fleet -> lift (TIO.putStrLn ("Deployment targets " <> T.intercalate ", " available))
        Nodes names -> mapM_ requireNode names
        Profile name expected -> do
            let details = do
                    env <- KM.lookup (K.fromText name) proposed.environments
                    node <- KM.lookup (K.fromText name) proposed.assignments
                    A.Object host <- KM.lookup "hostenv" env
                    A.String user <- KM.lookup "userName" host
                    pure (node, user)
            case details of
                Just (node,user) | user == name && name /= "system" && all (== node) expected -> do
                    requireNode node
                    lift (TIO.putStrLn ("Deployment target " <> name <> " on " <> node))
                _ -> throwE ("Check the account and expected server for " <> name <> " in the proposed plan before deploying.")
    forM_ previous $ \accepted ->
        when (ctx.mode /= Export) $
            either throwE pure (D.placement ctx.service accepted proposed >>= D.requireStationary)
    forM_ ctx.requested $ \scope -> do
        let permission = case scope of
                Fleet -> D.WholeFleet
                Nodes names -> D.Servers names
                Profile name _ -> D.OneProfile name (fromMaybe "" (KM.lookup (K.fromText name) proposed.assignments))
        forM_ previous $ \accepted -> either throwE pure (D.checkScope permission accepted proposed)
        when (permission /= D.WholeFleet) (checkApplied ctx permission proposed)

-- Planning can advance several times before the next system deployment.
-- Each server may have last applied a different generation.
checkApplied :: Context -> D.Targets -> D.Plan -> Planning ()
checkApplied ctx permission proposed = do
    history <- results ctx.root
    forM_ history $ \result -> when (result.target == "system") $
        forM_ result.confirmed $ \path -> do
            applied <- storedPlan path
            let local = applied{D.assignments = KM.filter (== result.node) applied.assignments}
                check = either throwE pure (D.checkScope permission local proposed)
            case permission of
                D.OneProfile _ expected | result.node == expected -> check
                _ -> when (D.needsFleet local proposed) check

-- The store paths contain the complete tracked trees, including submodule
-- contents. Git compares additions, symlinks and executable bits as well.
compareGenerations :: FilePath -> FilePath -> Planning ()
compareGenerations before after = do
    (status, patch, errors) <- io "Could not compare the provider generations" $
        Proc.readProcess (Proc.proc "git" ["diff", "--no-index", "--no-ext-diff", "--no-textconv",
            "--no-color", "--no-renames", "--", before, after])
    case status of
        ExitSuccess -> pure ()
        ExitFailure 1 | BL.null errors -> lift (BL.putStr patch)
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

finish :: Context -> Check -> (Text -> BL.ByteString -> BL.ByteString -> Planning ()) -> FilePath -> [FilePath] -> D.Targets -> Planning ()
finish ctx check diff directory files targets = do
    let generated = directory </> legacyState
    raw <- readBytes generated
    incoming <- readState raw
    reservations <- either throwE pure (Reservations.merge ctx.reservations incoming)
    let bytes = if reservations == incoming then raw else A.encode (Reservations.toObject reservations)
    write generated bytes
    write (directory </> state) bytes
    when (ctx.hosted && ctx.mode == Publish) $ do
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
        when (ctx.mode /= Publish && ctx.mode /= Export) $ do
            forM_ ctx.selected $ \accepted -> do
                lift (putStrLn ("Changes from the selected generation at " <> accepted))
                compareGenerations accepted store
            lift (putStrLn "Changes to working files")
            forM_ paths $ \path -> do
                let old = fromMaybe "" (lookup path ctx.original >>= id)
                exists <- lift (Dir.doesFileExist (store </> path))
                new <- if exists then readBytes (store </> path) else pure ""
                when (old /= new) (diff (T.pack path) old new)
        case ctx.mode of
            Preview -> pure ()
            Prepare -> do
                hashes <- fileHashes ctx.checkout ctx.original
                unchanged ctx
                let directory = prepared ctx.root store
                io "Could not create the preparation directory" (Dir.createDirectoryIfMissing True directory)
                protect (directory </> "source") store
                write (directory </> "inputs.json") (A.encode (Preparation ctx.owner ctx.selected ctx.revision hashes paths store))
                lift $ putStrLn ("Prepared " <> takeFileName store <> " at " <> store)
            _ -> publish ctx store paths targets

unchanged :: Context -> Planning ()
unchanged ctx = do
    now <- readInputs ctx.checkout
    let changed = map fst (artifactChanges ctx.original now)
    unless (null changed) (throwE ("These files changed during planning. Review the changes and retry. " <> T.intercalate ", " (map T.pack changed)))
    selected <- current ctx.root
    revision <- headRevision ctx.checkout
    unless (selected == ctx.selected && revision == ctx.revision) $
        throwE "The selected plan or provider branch changed during planning. Prepare a new plan."

-- A target's requested generation can differ from the current selection.
-- Keep one entry per target. A server deployment also covers the clean-up
-- of any previous profiles which are no longer assigned to that server.
type RequestedTarget = (Text, Text, FilePath)

requestTargets :: FilePath -> Maybe Scope -> Planning [RequestedTarget]
requestTargets _ Nothing = pure []
requestTargets store (Just scope) = do
    proposal <- readBytes (store </> plan) >>= either throwE pure . D.readPlan
    let targets nodes = [(node,"system",store) | node <- nodes] <>
            [(node,K.toText user,store) | (user,node) <- KM.toList proposal.assignments, node `elem` nodes]
    pure $ case scope of
        Fleet -> targets (map K.toText (KM.keys proposal.machines))
        Nodes names -> targets (NE.toList names)
        Profile name _ -> [(node,name,store) | Just node <- [KM.lookup (K.fromText name) proposal.assignments]]

readSelection :: FilePath -> Planning (Maybe FilePath, [RequestedTarget])
readSelection root = do
    let path = root </> "selected.json"
    exists <- lift (Dir.doesFileExist path)
    if exists then parse path >>= decodeSelection else pure (Nothing, [])

decodeSelection :: A.Value -> Planning (Maybe FilePath, [RequestedTarget])
decodeSelection raw = do
    case raw of
        A.Object obj -> do
            (store,scope,targets) <- either (throwE . T.pack) pure $ parseEither (\o ->
                (,,) <$> o .: "generation" <*> o A..:? "request" <*> o A..:? "targets") obj
            -- Earlier selections recorded only the scope of the last request.
            (store,) <$> maybe (maybe (pure []) (\s -> requestTargets s scope) store) pure targets
        _ -> do
            (store, _) <- either (throwE . T.pack) pure (parseEither A.parseJSON raw :: Either String (FilePath, D.Targets))
            pure (Just store, [])

saveSelection :: FilePath -> FilePath -> Maybe Scope -> Maybe Text -> Planning ()
saveSelection root store scope checkoutBase = do
    let path = root </> "selected.json"
    (_, previous) <- readSelection root
    requested <- requestTargets store scope
    let covered (node, name, _) = case scope of
            Nothing -> False
            Just Fleet -> True
            Just (Nodes nodes) -> node `elem` nodes
            Just (Profile _ _) -> (node,name,store) `elem` requested
        targets = requested <> filter (not . covered) previous
    write path (A.encode (A.object ["generation" .= store, "request" .= scope, "targets" .= targets, "checkoutBase" .= checkoutBase]))

finishSwitch :: FilePath -> FilePath -> Maybe Scope -> Planning ()
finishSwitch root store request = do
    journal <- parse (root </> "publication.json")
    base <- either (throwE . T.pack) pure $ parseEither (A..:? "checkoutBase") journal
    saveSelection root store request base
    io "The profile switched. Check the publication journal before retrying" $ do
        let link = root </> "publishing"
        exists <- pathIsLink link
        when exists (Dir.removeFile link)
        when (isJust request) $ do
            let directory = prepared root store
            saved <- Dir.doesDirectoryExist directory
            when saved (Dir.removePathForcibly directory)
        Dir.removeFile (root </> "publication.json")

-- The profile is the commit point. A journal from before the switch is
-- only evidence of partial file writes, never permission to switch now.
resumeSwitch :: FilePath -> Maybe FilePath -> Planning ()
resumeSwitch root selected = do
    let journal = root </> "publication.json"
    interrupted <- lift (Dir.doesFileExist journal)
    when interrupted $ do
        raw <- parse journal
        (candidate,next,request) <- either (throwE . T.pack) pure $ parseEither (\j ->
            (,,) <$> j .: "candidate" <*> j .: "next" <*> j A..:? "request") raw
        when (next == "restoring the profile") $ do
            previous <- either (throwE . T.pack) pure (parseEither (.: "previous") raw)
            if selected == Just candidate
                then finishSwitch root candidate Nothing
                else if selected == previous
                    then io "Could not clear the uncompleted restore" (Dir.removeFile journal)
                    else throwE "The profile changed during restoration. Check the retained generations and recover the selection before continuing."
            lift (putStrLn ("Checked the interrupted restore. Selected generation " <> show selected))
        when (next `elem` ["switching the profile" :: Text, "recording the selected generation"] && selected == Just candidate) $ do
            finishSwitch root candidate request
            lift (putStrLn ("Recovered the selection at " <> candidate <> ". Check deployment results before retrying."))

publish :: Context -> FilePath -> [FilePath] -> D.Targets -> Planning ()
publish ctx store paths targets = do
    unchanged ctx
    inputs <- fileHashes ctx.checkout ctx.original
    let managed = takeDirectory ctx.root
    checkoutBase <- if ctx.hosted && ctx.checkout /= managed && ctx.mode == Publish
        then Just . T.strip <$> run managed "git" ["rev-parse","HEAD"]
        else pure Nothing
    let journal = ctx.root </> "publication.json"
        exporting = ctx.mode == Export
        step done next action = do
            unless exporting $ write journal $ A.encode $ A.object
                ["checkoutBase" .= checkoutBase, "inputs" .= inputs, "previous" .= ctx.selected, "targets" .= targets, "request" .= ctx.requested, "candidate" .= store, "completed" .= done, "next" .= (next :: Text)]
            when (not exporting && next == T.pack state) (protect (ctx.root </> "publishing") store)
            action `catchE` \reason -> do
                selected <- current ctx.root
                throwE ("Publication stopped at " <> next <> ". Completed writes " <> T.pack (show done)
                    <> ". Selected generation " <> T.pack (show selected) <> ". Check git status and the publication record before retrying.\n" <> reason)
        ordered = state : filter (/= state) paths
        save done [] = pure (reverse done)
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
    when (ctx.hosted && not exporting) (protect (ctx.root </> "publishing") store)
    -- Hosted deployments consume a commit already published by the
    -- worker. Only the disposable proposal checkout may stage changes.
    done <- if ctx.hosted && not exporting then pure [state]
      else do
        saved <- save [] ordered
        step saved "staging provider records" $
            withExceptT ("Git could not stage the saved files. Review git status --short, git diff and git diff --cached before retrying.\n" <>) $
                void (run ctx.checkout "git" (["add", "--force", "--"] <> stage))
        pure saved
    unless exporting $ do
        backup <- lift (lookupEnv "HOSTENV_PROVIDER_BACKUP")
        forM_ backup $ \destination -> step done "backing up state.json and dependency locks" $ do
            let archive = destination </> takeFileName store
            forM_ ordered $ \path -> do
                exists <- lift (Dir.doesFileExist (store </> path))
                when exists (readBytes (store </> path) >>= write (archive </> path))
            write (archive </> "generation.json") (A.encode (ctx.owner, store))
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
            unless (ctx.selected == selected && ctx.revision == revision) $
                throwE "The selection or provider branch changed. Check the journal and prepare a fresh plan."
        unless (ctx.selected == Just store) $
            step done "switching the profile" $ void (run "." "nix-env" ["--profile", profile ctx.root, "--set", store])
        step done "recording the selected generation" $ finishSwitch ctx.root store ctx.requested
        name <- lift (Dir.getSymbolicLinkTarget (profile ctx.root))
        lift $ putStrLn ("Published " <> name <> " at " <> store)

-- Scope belongs to this deployment. A further server can use the same
-- generation while it remains selected, without republishing its files.
useSelected :: Context -> Check -> FilePath -> Planning ()
useSelected ctx check store = do
    validate check ctx store
    unchanged ctx
    when (isJust ctx.requested) (saveSelection ctx.root store ctx.requested Nothing)

accept :: Context -> Check -> String -> Planning FilePath
accept ctx check name = do
    unless (takeFileName name == name && "-hostenv-provider" `T.isSuffixOf` T.pack name) $
        throwE "Use the generation identifier printed by deploy --prepare-only."
    let directory = prepared ctx.root name
        inputs = directory </> "inputs.json"
    exists <- lift (Dir.doesFileExist inputs)
    if exists then do
        saved <- parse inputs :: Planning Preparation
        hashes <- fileHashes ctx.checkout ctx.original
        let changed = [T.pack p | p <- nub (map fst (hashes <> saved.hashes)), lookup p hashes /= lookup p saved.hashes]
            expired = ["publishing installation" | saved.owner /= ctx.owner] <>
                ["selected generation" | saved.selected /= ctx.selected] <>
                ["provider branch or revision" | saved.revision /= ctx.revision] <> changed
        unless (null expired) $
            throwE ("This generation has expired. Check the changes to " <> T.intercalate ", " expired <>
                " and prepare a new generation with deploy --prepare-only.")
        actual <- canonical (directory </> "source")
        unless (actual == saved.store && takeFileName actual == name) $
            throwE "The saved path differs from the prepared generation. Run deploy --prepare-only again."
        unless (all (\path -> path `elem` records || any (`T.isPrefixOf` T.pack path) [".tack/patches/", ".tack/diffs/"]) saved.files &&
            all (notElem ".." . splitDirectories) saved.files) $
            throwE "The saved generation lists unexpected provider files. Run deploy --prepare-only again."
        proposed <- readBytes (actual </> state) >>= readState
        either throwE pure (Reservations.requireRetained ctx.reservations proposed)
        validate check ctx actual
        publish ctx actual saved.files D.PublishOnly
        pure actual
    else case ctx.selected of
        Just store | takeFileName store == name -> useSelected ctx check store >> pure store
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
        interrupted <- lift (Dir.doesFileExist (ctx.root </> "publication.json"))
        if interrupted || isNothing saved then pure Nothing else do
            currentRevision <- T.strip <$> run ctx.checkout "git" ["rev-parse", "HEAD"]
            if Just currentRevision /= saved then pure Nothing else do
                dirty <- run ctx.checkout "git" ["status","--porcelain=v1","-uno"]
                unless (T.null dirty) $
                    throwE "The managed checkout has local edits. Review git status before retrying this delivery."
                useSelected ctx check store
                pure (Just store)

data Result = Result
    { node :: Text, target :: Text, generation :: FilePath
    , activation :: Text, verification :: Text, confirmed :: Maybe FilePath
    , assignments :: [Text]
    , awaitingFinalisation :: Maybe Bool
    } deriving Generic
instance A.FromJSON Result
instance A.ToJSON Result

results :: FilePath -> Planning [Result]
results root = matchingResults root (const True)

matchingResults :: FilePath -> (Text -> Bool) -> Planning [Result]
matchingResults root matches = do
    let directory = root </> "results"
    exists <- lift (Dir.doesDirectoryExist directory)
    if not exists then pure [] else do
        names <- io "Could not list deployment results" (Dir.listDirectory directory)
        traverse (parse . (directory </>)) [n | n <- names, ".json" `T.isSuffixOf` T.pack n, matches (T.pack n)]

unfinished :: Result -> Bool
unfinished r = r.awaitingFinalisation == Just True || r.confirmed /= Just r.generation || r.activation /= "succeeded" ||
    r.verification `notElem` ["passed","not required"]

data Status = Status
    { selected :: Maybe FilePath
    , acceptedPlan :: Maybe A.Object
    , providerCommit :: Maybe Text
    , reservations :: A.Object
    , attempts :: [Result]
    , outstanding :: [(Text, Text)]
    } deriving Generic
instance A.ToJSON Status

-- Reopen the records under the same lock as publication. A switch can
-- finish before the first target receives an activation attempt.
reopen :: FilePath -> Planning Status
reopen checkout = do
    dir <- canonical checkout
    checkRecords dir
    let root = dir </> localRoot
    selected <- current root
    files <- readInputs dir
    resumeSwitch root selected
    providerCommit <- providerRevision selected
    acceptedPlan <- traverse (parse . (</> plan)) selected
    attempts <- results root
    outstanding <- outstandingTargets root selected attempts
    inputs <- case (selected, providerCommit) of
        (Just store, Just revision) | not (null outstanding) -> do
            selection <- parse (root </> "selected.json") :: Planning A.Value
            base <- case selection of
                A.Object obj -> either (throwE . T.pack) pure (parseEither (A..:? "checkoutBase") obj)
                _ -> pure Nothing
            headCommit <- T.strip <$> run dir "git" ["rev-parse","HEAD"]
            if base /= Just headCommit || headCommit == revision then pure files else do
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

-- A profile switch can commit a request before its first result is written.
-- Status and server retirement must account for the same unfinished work.
outstandingTargets :: FilePath -> Maybe FilePath -> [Result] -> Planning [(Text, Text)]
outstandingTargets root selected attempts = do
    (generation, requested) <- readSelection root
    unless (generation == selected) $
        throwE "The selected profile differs from selected.json. Check the publication journal before deploying."
    let done = S.fromList [(r.node,r.target,r.generation) | r <- attempts, not (unfinished r)]
        pending = [(node,name) | target@(node,name,_) <- requested, S.notMember target done]
    pure $ nub ([(r.node, r.target) | r <- attempts, unfinished r] <> pending)

verifyPlacements :: Context -> D.Plan -> Planning ()
verifyPlacements ctx proposed = do
    previous <- results ctx.root
    outstanding <- outstandingTargets ctx.root ctx.selected previous
    let assigned = [(r.node, r.target) | r <- previous, r.target == "system", not (null r.assignments)]
    forM_ (outstanding <> assigned) $ \(node, target) ->
        unless (KM.member (K.fromText node) proposed.machines) $
            throwE ("Cannot remove " <> node <> ". Check the outstanding deployment of " <> target <>
                " and deploy the retiring server without its previous accounts before removing it.")

targetResult :: FilePath -> Text -> Text -> Planning (FilePath, Maybe Result)
targetResult root node target = do
    let file = root </> "results" </> T.unpack (node <> "." <> target) <> ".json"
        valid name = not (T.null name) && not (T.any (`elem` ("/\\\0" :: String)) name)
    unless (valid node && valid target) (throwE "Check the node and profile names before reading the deployment result.")
    exists <- lift (Dir.doesFileExist file)
    previous <- if exists then Just <$> (parse file :: Planning Result) else pure Nothing
    forM_ previous $ \r -> unless (r.node == node && r.target == target) $
        throwE ("The deployment result in " <> T.pack file <> " names a different target. Check the server and profile before retrying.")
    pure (file, previous)

-- Record the start before invoking deploy-rs. An interruption must not
-- replace the last confirmed generation with an unverified one.
data Completion = AwaitFinalisation | Complete deriving Eq

record :: Completion -> Deployment -> Text -> Text -> Text -> Text -> Planning ()
record completion deployment node target activation verification = unless (null deployment.store) $ do
    (file, previous) <- targetResult deployment.root node target
    envs <- parse (deployment.store </> plan) >>= either (throwE . T.pack) pure . parseEither (.: "environments")
    let assignments = [K.toText name | (name,A.Object env) <- KM.toList envs, KM.lookup "node" env == Just (A.String node)]
        confirmed = if completion == Complete && activation == "succeeded" && verification `elem` ["passed","not required"]
            then Just deployment.store else previous >>= (\r -> r.confirmed)
    write file (A.encode (Result node target deployment.store activation verification confirmed assignments (Just (completion == AwaitFinalisation))))
    -- Successful system activation follows account clean-up. Keep old
    -- results for audit without treating a removed profile as pending.
    when (target == "system" && confirmed == Just deployment.store && activation == "succeeded") $ do
        previous <- matchingResults deployment.root ((node <> ".") `T.isPrefixOf`)
        forM_ previous $ \r -> when (r.node == node && r.target /= "system" && r.target `notElem` assignments) $ do
            let name = T.unpack (node <> "." <> r.target) <> ".json"
                archive = deployment.root </> "retired" </> takeFileName r.generation
            io "Could not archive the result for a retired profile" $ do
                Dir.createDirectoryIfMissing True archive
                Dir.renameFile (deployment.root </> "results" </> name) (archive </> name)

-- Complete the same attempt only after its DNS and migration work succeeds.
finalise :: Deployment -> Text -> Text -> Planning ()
finalise deployment node target = unless (null deployment.store) $ do
    (file, saved) <- targetResult deployment.root node target
    case saved of
        Just r | r.generation == deployment.store && r.awaitingFinalisation == Just True -> do
            let confirmed = if r.verification == "passed" then Just r.generation else r.confirmed
            write file (A.encode r{confirmed = confirmed, awaitingFinalisation = Just False})
        _ -> throwE ("Check the deployment of " <> node <> "." <> target <> ". Its result changed before confirmation.")

pin :: FilePath -> FilePath -> FilePath -> Planning Deployment
pin temp root store = do
    protect (temp </> "deployment") store
    reference <- entryPoint store
    lift $ putStrLn ("Deploying generation " <> takeFileName store <> " at " <> store)
    pure (Deployment root store reference ".")

-- The source owns a move until cutover. Freeze the ticket's existing
-- checkout separately so provisioning cannot switch the live profile.
handoff :: FilePath -> Planning Deployment
handoff temp = do
    (root, owner) <- installation
    requireOwner root owner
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
standalone = Deployment "" "" "generated/." "."

-- Import and restoration change the selection without requesting activation.
selectGeneration :: FilePath -> Maybe FilePath -> FilePath -> Planning ()
selectGeneration root previous store = do
    write (root </> "publication.json") $ A.encode $ A.object
        ["previous" .= previous, "candidate" .= store, "next" .= ("restoring the profile" :: Text)]
    (do
        void (run "." "nix-env" ["--profile",profile root,"--set",store])
        observed <- current root
        unless (observed == Just store) (throwE "The selected store path differs from the requested generation.")
        finishSwitch root store Nothing
        ) `catchE` \problem -> throwE ("The profile may have switched. Check readlink -f .hostenv-provider/provider-plan against "
            <> T.pack store <> " before retrying.\n" <> problem)

restore :: Context -> Check -> String -> Bool -> Planning ()
restore ctx check generation confirm = do
    unless (not (null generation) && all (`elem` ['0'..'9']) generation) $
        throwE "Use the number from a retained provider-plan-N-link."
    let link = ctx.root </> ("provider-plan-" <> generation <> "-link")
        journal = ctx.root </> "publication.json"
    pending <- lift (Dir.doesFileExist journal)
    when pending (throwE "Resolve the interrupted publication before restoring a generation. Check git status and the publication record.")
    exists <- io "Could not inspect the retained generation" (pathIsLink link)
    unless exists $ throwE ("No retained generation " <> T.pack generation <>
        ". Check the provider-plan-N-link entries or recover the generation from its archive.")
    store <- canonical link
    forM_ ["flake.nix",plan,state,legacyState,"generated/entry-point.json","generated/flake.nix"] $ \file -> do
        present <- lift (Dir.doesFileExist (store </> file))
        unless present $ throwE ("Retained generation " <> T.pack generation <> " is missing " <> T.pack file <>
            ". Restore the store path from its archive before comparing plans.")
    currentStore <- maybe (throwE "Recover the current generation before restoring a previous one.") pure ctx.selected
    void (entryPoint store)
    bytes <- maybe (throwE "Recover state.json before restoring a generation.") pure (lookup state ctx.original >>= id)
    forM_ [state,legacyState] $ \file -> do
        earlier <- readBytes (store </> file) >>= readState
        either throwE pure (Reservations.requireRetained earlier ctx.reservations)
    lift (putStrLn "Reservations carried forward from the current checkout")
    compareGenerations (store </> state) (ctx.checkout </> state)
    withReservations store bytes $ \candidate -> do
        lift (putStrLn "Changes from the selected generation")
        compareGenerations currentStore candidate
        validate check ctx candidate
        unless confirm (throwE "Review the differences. Repeat restore with --confirm to publish the earlier configuration with current reservations.")
        unchanged ctx
        unless (currentStore == candidate) $
            selectGeneration ctx.root (Just currentStore) candidate
        number <- io "Check the selected provider-plan link after restoration" (Dir.getSymbolicLinkTarget (profile ctx.root))
        lift (putStrLn ("Selected " <> number <> " at " <> candidate <> ". To deploy it, use deploy --generation " <> takeFileName candidate <> "."))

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
        forM_ [state, legacyState] $ \path -> write (directory </> path) bytes
        withGeneration directory action
