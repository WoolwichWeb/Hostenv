{-# LANGUAGE RecordWildCards #-}
{-# LANGUAGE DeriveGeneric #-}

module Hostenv.Provider.Generation where

import Control.Monad (foldM, forM, forM_, unless, void, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT(..), catchE, runExceptT, throwE, withExceptT)
import Data.Aeson ((.:), (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as K
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (parseEither)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.List (nub)
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.IO qualified as TIO
import GHC.Generics (Generic)
import Numeric (showHex)
import Hostenv.Provider.Decision qualified as D
import Data.List.NonEmpty qualified as NE
import Hostenv.Provider.ProjectUpdates (Planning, run, nix, io, readBytes, readCheckoutFiles, writePublishedFile, pathIsLink, snapshot, tackArtifacts, artifactChanges)
import Hostenv.Provider.Reservations qualified as Reservations
import System.Directory qualified as Dir
import System.FilePath ((</>), takeDirectory, takeFileName)
import System.IO (stderr, withBinaryFile, IOMode(ReadMode))
import System.IO.Temp (withSystemTempDirectory)

type Files = [(FilePath, Maybe BL.ByteString)]

data Mode = Publish | Preview | Export deriving Eq
data Scope = Fleet | Nodes (NE.NonEmpty Text) | Profile Text (Maybe Text) deriving (Eq, Show, Generic)
instance A.FromJSON Scope
instance A.ToJSON Scope

data Context = Context
    { root :: FilePath
    , checkout :: FilePath
    , hosted :: Bool
    , service :: Maybe D.Service
    , selected :: Maybe FilePath
    , original :: Files
    , starting :: Files
    , reservations :: Reservations.Reservations
    , revision :: Text
    , requested :: Maybe Scope
    , mode :: Mode
    }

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

current :: FilePath -> Planning (Maybe FilePath)
current root = do
    let link = profile root
    exists <- lift (pathIsLink link)
    if exists then do
        store <- canonical link
        available <- lift (Dir.doesFileExist (store </> plan))
        unless available (throwE ("The selected generation is missing at " <> T.pack store <> ". Restore the selected store path from your backup."))
        pure (Just store)
    else do
        recorded <- lift (Dir.doesFileExist (root </> "selected.json"))
        when recorded (throwE "The provider-plan link is missing. Restore the selected generation from your backup.")
        pure Nothing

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
    selected <- current root
    files <- readCheckoutFiles ["generated"] [state, legacyState, plan]
    let reservations = [raw | (path, Just raw) <- files, path /= plan]
    if adopt then do
        when (null reservations) (throwE "Restore the latest reservations from state.json or generated/state.json before adopting an existing fleet.")
        mapM_ readState reservations
    else do
        started <- lift (Dir.doesDirectoryExist root)
        when (started || isJust selected || any (isJust . snd) files) $
            throwE "Provider records already exist. Check the plan and reservations before running hostenv-provider adopt."
    register root owner
    unless adopt $ do
        write state "{}\n"
        void (run "." "git" ["add", "--", state])

readInputs :: FilePath -> Planning Files
readInputs checkout = do
    files <- readCheckoutFiles (map (checkout </>) ["generated", ".tack", ".tack/patches", ".tack/diffs"]) (map (checkout </>) records)
    artifacts <- tackArtifacts checkout
    pure (zip records (map snd files) <> artifacts)

headRevision :: FilePath -> Planning Text
headRevision checkout = T.unlines . take 2 . T.lines <$> run checkout "git" ["--no-optional-locks", "status", "--porcelain=v2", "--branch", "-uno"]

begin :: Mode -> Planning Context
begin mode = do
    (root, owner) <- installation
    beginAt "." root owner False Nothing mode

beginAt :: FilePath -> FilePath -> Text -> Bool -> Maybe D.Service -> Mode -> Planning Context
beginAt source root owner hosted service mode = do
    checkout <- if source == "." then pure "." else canonical source
    selected <- current root
    original <- readInputs checkout
    revision <- headRevision checkout
    let content path = lookup path original >>= id
        previous = content state
        legacy = content legacyState
    when (isNothing previous && isJust selected && (not hosted || isNothing legacy)) $
        throwE "state.json is missing beside an existing profile. Restore the latest reservations before planning."
    raw <- maybe (throwE "No reservations found. Run hostenv-provider initialise for a new fleet or restore the latest state.json for an existing one.") pure
        (case previous of Just value -> Just value; Nothing -> legacy)
    when hosted $ forM_ (content plan) $ either throwE (const (pure ())) . D.readPlan
    unless (mode `elem` [Preview, Export]) $ do
        registered <- lift (Dir.doesFileExist (root </> "installation.json"))
        if registered then requireOwner root owner
        else throwE "This checkout does not control deployment. Confirm the publishing installation and run hostenv-provider adopt to import a verified provider."
    pending <- lift (Dir.doesFileExist (root </> "publication.json"))
    incoming <- readState raw
    saved <- lift (Dir.doesFileExist (root </> "reservations.json"))
    baseline <- if hosted && isNothing selected then do
        ownerFiles <- readInputs (takeDirectory root)
        let ownerState = [takeDirectory root </> file | (file, Just _) <- ownerFiles, file `elem` [state, legacyState]]
        pure (take 1 ownerState)
        else pure []
    let sources = baseline <> [store </> legacyState | Just store <- [selected]] <> [root </> "reservations.json" | saved]
    reservations <- foldM (\rs path -> do
        old <- readBytes path >>= readState
        either throwE pure (Reservations.merge old rs)) incoming sources
    when pending $ do
        journal <- parse (root </> "publication.json")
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
    let stateBytes = if incoming == reservations then raw else A.encode (Reservations.toObject reservations)
    starting <- forM original $ \(path, value) -> do
        let useSelected = (path == plan && not (hosted && mode == Publish)) || (path == applicationLock && not pending && not hosted)
        value' <- case selected of
            _ | path `elem` [state, legacyState] -> pure (Just stateBytes)
            Just store | useSelected -> do
                exists <- lift (Dir.doesFileExist (store </> path))
                if exists then Just <$> readBytes (store </> path) else pure value
            _ -> pure value
        pure (path, value')
    let requested = Nothing
    pure Context{..}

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

type Check = FilePath -> FilePath -> BL.ByteString -> Planning ()

validate :: Check -> Context -> FilePath -> Planning ()
validate check ctx store = do
    reference <- entryPoint store
    candidate <- readBytes (store </> plan)
    let previous = maybe (takeDirectory ctx.root </> plan) (</> plan) ctx.selected
    check previous (store </> legacyState) candidate
    verifyPlacements ctx.root candidate
    nodes <- nix "." ["eval", "--no-update-lock-file", "--no-write-lock-file", "--json", T.unpack reference <> "#deploy.nodes", "--apply", "builtins.attrNames"]
    available <- either (throwE . T.pack) pure (A.eitherDecodeStrict' (TE.encodeUtf8 nodes) :: Either String [Text])
    let requireNode node = unless (node `elem` available) $
            throwE ("Server " <> node <> " is missing from the saved deployment. Review deploy.nodes before publishing.")
    forM_ ctx.requested $ \case
        Fleet -> lift (TIO.putStrLn ("Deployment targets " <> T.intercalate ", " available))
        Nodes names -> mapM_ requireNode names
        Profile name expected -> do
            envs <- parse (store </> plan) >>= either (throwE . T.pack) pure . parseEither (.: "environments")
            let details = do
                    A.Object env <- KM.lookup (K.fromText name) envs
                    A.String node <- KM.lookup "node" env
                    A.Object host <- KM.lookup "hostenv" env
                    A.String user <- KM.lookup "userName" host
                    pure (node, user)
            case details of
                Just (node,user) | user == name && name /= "system" && all (== node) expected -> do
                    requireNode node
                    lift (TIO.putStrLn ("Deployment target " <> name <> " on " <> node))
                _ -> throwE ("Check the account and expected server for " <> name <> " in the proposed plan before deploying.")
    proposed <- either throwE pure (D.readPlan candidate)
    exists <- lift (Dir.doesFileExist previous)
    when exists $ do
        raw <- readBytes previous
        when (ctx.hosted || isJust ctx.selected || isJust ctx.requested || isJust (A.decode' raw :: Maybe A.Object)) $ do
            accepted <- either throwE pure (D.readPlan raw)
            when (ctx.mode /= Export) $
                either throwE pure (D.placement ctx.service accepted proposed >>= D.requireStationary)
            forM_ ctx.requested $ \scope -> do
                let permission = case scope of
                        Fleet -> D.WholeFleet
                        Nodes names -> D.Servers names
                        Profile name _ -> D.OneProfile name (fromMaybe "" (KM.lookup (K.fromText name) proposed.assignments))
                either throwE pure (D.checkScope permission accepted proposed)
                when (permission /= D.WholeFleet) (checkApplied ctx permission proposed)

-- Planning can advance several times before deployment. Compare the
-- proposal with the system last applied on each server, using the initial
-- plan for servers whose first system deployment has yet to run.
checkApplied :: Context -> D.Targets -> D.Plan -> Planning ()
checkApplied ctx permission proposed = do
    history <- results ctx.root
    let systems = [(r.node, path) | r <- history, r.target == "system", Just path <- [r.confirmed]]
        initial = ctx.root </> "initial-plan.json"
        check node baseline = do
            let own = KM.filter (== node) baseline.assignments
                local = baseline{D.assignments = own}
            when (D.needsFleet local proposed) $
                either throwE pure (D.checkScope permission local proposed)
            case permission of
                D.OneProfile _ expected | node == expected -> either throwE pure (D.checkScope permission local proposed)
                _ -> pure ()
    forM_ systems $ \(node, path) -> do
        applied <- readBytes (path </> plan) >>= either throwE pure . D.readPlan
        check node applied
    exists <- lift (Dir.doesFileExist initial)
    when exists $ do
        first <- readBytes initial >>= either throwE pure . D.readPlan
        forM_ (KM.keys first.machines) $ \key -> do
            let node = K.toText key
            when (isNothing (lookup node systems)) (check node first)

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
    write (directory </> "generated/entry-point.json") (A.encode ("generated" :: Text))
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
    store <- T.unpack . T.strip <$> nix "." ["store", "add-path", "--name", "hostenv-provider", directory]
    ExceptT $ withSystemTempDirectory "hostenv-validation" $ \temp -> runExceptT $ do
        protect (temp </> "candidate") store
        validate check ctx store
        when (ctx.mode /= Publish && ctx.mode /= Export) $ do
            forM_ paths $ \path -> do
                let old = fromMaybe "" (lookup path ctx.original >>= id)
                exists <- lift (Dir.doesFileExist (store </> path))
                new <- if exists then readBytes (store </> path) else pure ""
                when (old /= new) (diff (T.pack path) old new)
        case ctx.mode of
            Preview -> pure ()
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

publish :: Context -> FilePath -> [FilePath] -> D.Targets -> Planning ()
publish ctx store paths targets = do
    unchanged ctx
    inputs <- fileHashes ctx.checkout ctx.original
    let journal = ctx.root </> "publication.json"
        exporting = ctx.mode == Export
        step done next action = do
            unless exporting $ write journal $ A.encode $ A.object
                ["inputs" .= inputs, "previous" .= ctx.selected, "candidate" .= store, "completed" .= done, "next" .= (next :: Text)]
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
                when (path == state && not exporting) $
                    forM_ value (write (ctx.root </> "reservations.json"))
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
    unless exporting $ do
        protect (ctx.root </> "publishing") store
        let initial = ctx.root </> "initial-plan.json"
        exists <- lift (Dir.doesFileExist initial)
        unless exists $ do
            baseline <- case ctx.selected of
                Just selected -> readBytes (selected </> plan)
                Nothing -> case lookup plan ctx.original >>= id of
                    Just bytes | Right _ <- D.readPlan bytes -> pure bytes
                    _ -> readBytes (store </> plan)
            write initial baseline
    -- Hosted deployments consume a commit already published by the
    -- worker. Only the disposable proposal checkout may stage changes.
    done <- if ctx.hosted && not exporting then do
        step ([] :: [FilePath]) "saving published reservations" $
            readBytes (store </> state) >>= write (ctx.root </> "reservations.json")
        pure [state]
      else do
        saved <- save [] ordered
        step saved "staging provider records" $
            withExceptT ("Git could not stage the saved files. Review git status --short, git diff and git diff --cached before retrying.\n" <>) $
                void (run ctx.checkout "git" (["add", "--force", "--"] <> stage))
        pure saved
    unless exporting $ do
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
        step done "switching the profile" $ void (run "." "nix-env" ["--profile", profile ctx.root, "--set", store])
        step done "recording the selected generation" $ write (ctx.root </> "selected.json") (A.encode (store, targets))
        io "The profile switched. Check the publication journal before retrying" $
            Dir.removeFile journal >> Dir.removeFile (ctx.root </> "publishing")
        name <- lift (Dir.getSymbolicLinkTarget (profile ctx.root))
        lift $ putStrLn ("Published " <> name <> " at " <> store)

-- A project retry at the already accepted provider commit must use the
-- same generation, including the placement accepted after a handoff.
acceptedRequest :: Context -> Check -> Planning (Maybe FilePath)
acceptedRequest ctx check = case ctx.selected of
    Nothing -> pure Nothing
    Just store -> do
        let file = store </> "generated/provider-revision"
        saved <- lift (Dir.doesFileExist file)
        interrupted <- lift (Dir.doesFileExist (ctx.root </> "publication.json"))
        if interrupted || not saved then pure Nothing else do
            revision <- T.strip . TE.decodeUtf8 . BL.toStrict <$> readBytes file
            currentRevision <- T.strip <$> run ctx.checkout "git" ["rev-parse", "HEAD"]
            if currentRevision /= revision then pure Nothing else do
                dirty <- run ctx.checkout "git" ["status","--porcelain=v1","-uno"]
                unless (T.null dirty) $
                    throwE "The managed checkout has local edits. Review git status before retrying this delivery."
                validate check ctx store
                unchanged ctx
                pure (Just store)

data Result = Result
    { node :: Text, target :: Text, generation :: FilePath
    , activation :: Text, verification :: Text, confirmed :: Maybe FilePath
    , assignments :: [Text]
    } deriving Generic
instance A.FromJSON Result
instance A.ToJSON Result

results :: FilePath -> Planning [Result]
results root = do
    let directory = root </> "results"
    exists <- lift (Dir.doesDirectoryExist directory)
    if not exists then pure [] else do
        names <- io "Could not list deployment results" (Dir.listDirectory directory)
        traverse (parse . (directory </>)) [n | n <- names, ".json" `T.isSuffixOf` T.pack n]

verifyPlacements :: FilePath -> BL.ByteString -> Planning ()
verifyPlacements root candidate = do
    inventory <- either (throwE . T.pack) pure $
        A.eitherDecode' candidate >>= parseEither (A.withObject "plan" (A..:? "nodes"))
    previous <- results root
    forM_ previous $ \r -> do
        let removed = maybe True (not . KM.member (K.fromText r.node)) (inventory :: Maybe A.Object)
            unfinished = r.confirmed /= Just r.generation || r.activation /= "succeeded" || r.verification `elem` ["failed","pending"]
        when (removed && (unfinished || (r.target == "system" && not (null r.assignments)))) $
            throwE ("Cannot remove " <> r.node <> ". Check the outstanding deployment of " <> r.target <>
                " and deploy the retiring server without its previous accounts before removing it.")

-- Record the start before invoking deploy-rs. An interruption must not
-- replace the last confirmed generation with an unverified one.
record :: Deployment -> Text -> Text -> Text -> Text -> Planning ()
record deployment node target activation verification = unless (null deployment.store) $ do
    let file = deployment.root </> "results" </> T.unpack (node <> "." <> target) <> ".json"
        valid name = not (T.null name) && not (T.any (`elem` ("/\\\0" :: String)) name)
    unless (valid node && valid target) (throwE "Check the node and profile names before recording a deployment.")
    exists <- lift (Dir.doesFileExist file)
    previous <- if exists then Just <$> (parse file :: Planning Result) else pure Nothing
    envs <- parse (deployment.store </> plan) >>= either (throwE . T.pack) pure . parseEither (.: "environments")
    let assignments = [K.toText name | (name,A.Object env) <- KM.toList envs, KM.lookup "node" env == Just (A.String node)]
        confirmed = if activation == "succeeded" && verification `elem` ["passed","not required"]
            then Just deployment.store else previous >>= (\r -> r.confirmed)
    write file (A.encode (Result node target deployment.store activation verification confirmed assignments))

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
