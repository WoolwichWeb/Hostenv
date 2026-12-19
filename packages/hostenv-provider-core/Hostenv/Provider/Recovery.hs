module Hostenv.Provider.Recovery (recover) where

import Control.Monad (foldM, forM, forM_, unless, void, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT, throwE, withExceptT)
import Data.Aeson ((.:), (.:?), (.!=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as K
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (parseEither)
import Data.ByteString.Lazy qualified as BL
import Data.List (nub)
import Data.Map.Strict qualified as M
import Data.Maybe (fromMaybe, maybeToList)
import Data.Text (Text)
import Data.Text qualified as T
import Hostenv.Provider.Events qualified as E
import Data.Text.Encoding qualified as Encoding
import Hostenv.Provider.Decision qualified as D
import Hostenv.Provider.DeployVerification (NodeConnection (..), defaultNodeConnection, parseNodeConnection)
import Hostenv.Provider.Dns qualified as Dns
import Hostenv.Provider.Generation qualified as Gen
import Hostenv.Provider.MigrationHandoff (handoffSourceNode)
import Hostenv.Provider.PlanTransition qualified as Transition
import Hostenv.Provider.ProjectUpdates (Planning, io, pathIsLink, readBytes, run, PinBackend(..), initCandidate, prepareProvider, localPins)
import Hostenv.Provider.Reservations qualified as Reservations
import Hostenv.Provider.UserLifecycle qualified as Users
import System.Directory qualified as Dir
import System.Environment (lookupEnv)
import System.FilePath ((</>), takeDirectory, takeFileName)
import System.IO.Temp (withSystemTempDirectory, withTempDirectory)
import System.Posix.Files qualified as Posix

data Inventory = Inventory
    { hostname :: Text
    , deployUser :: Text
    , servers :: M.Map Text NodeConnection
    , assignments :: KM.KeyMap (Text, Text)
    , environments :: Reservations.Reservations
    } deriving Eq

readInventory :: D.Plan -> Either Text Inventory
readInventory plan = do
    environments <- Reservations.fromEnvironments plan.environments
    either (Left . T.pack) Right $ parseEither (\settings -> do
        hostname <- settings .: "hostenvHostname" >>= required "hostenvHostname"
        user <- settings .:? "deployUser" .!= "deploy" >>= required "deployUser"
        connections <- settings .:? "nodeConnections" .!= KM.empty
        when (KM.null plan.machines) (fail "Restore the server inventory, including retiring servers.")
        servers <- forM (KM.toList plan.machines) $ \(key, server) -> do
            node <- required "server name" (K.toText key)
            A.withObject ("server " <> T.unpack node) (const (pure ())) server
            connection <- parseNodeConnection hostname node (fromMaybe (A.object []) (KM.lookup key connections))
            void (required ("SSH hostname for " <> T.unpack node) connection.hostname)
            pure (node, connection)
        hostnames <- KM.traverseWithKey (\key env -> do
            host <- env .: "hostenv"
            host .: "hostname" >>= required ("hostenv.hostname for " <> K.toString key)) plan.environments
        let assignments = KM.intersectionWith (,) plan.assignments (Dns.normalizeName <$> hostnames)
        pure (Inventory hostname user (M.fromList servers) assignments environments)) plan.settings
  where
    required field value
        | T.null (T.strip value) = fail ("Missing " <> field)
        | otherwise = pure value

checkDestination :: Planning ()
checkDestination = do
    names <- io "Could not inspect the recovery checkout" (Dir.listDirectory ".")
    unless (all (`elem` [".git", Gen.state]) names) $
        throwE "Recover an archive in an empty Git checkout. Copy the latest state.json there first if it is newer than the archive."

-- A file can appear even after the last directory check. Create each
-- entry exclusively and stage the immutable tree, so concurrent edits
-- can neither be overwritten nor enter the index.
extract :: FilePath -> Planning [FilePath]
extract store = do
    checkDestination
    names <- filter (/= Gen.state) <$> io "Could not list the archive" (Dir.listDirectory store)
    when (any (`elem` [".git", Gen.localRoot]) names) $
        throwE "The archive contains local Git or installation records. Verify its source."
    io "Archive extraction stopped. Check the files already copied and retry in an empty checkout" $
        withTempDirectory "." "hostenv-restore" $ \temp -> mapM_ (copy (temp </> "file")) names
    pure names
  where
    copy temp dest = do
        let source = store </> dest
        link <- pathIsLink source
        if link then Dir.getSymbolicLinkTarget source >>= flip Dir.createFileLink dest
        else do
            directory <- Dir.doesDirectoryExist source
            if directory then do
                Dir.createDirectory dest
                entries <- Dir.listDirectory source
                mapM_ (copy temp . (dest </>)) entries
            else do
                Dir.copyFile source temp
                Dir.getPermissions temp >>= Dir.setPermissions temp . Dir.setOwnerWritable True
                Posix.createLink temp dest
                Dir.removeFile temp

-- After losing the selected store path, recovery can still use its
-- reservation backup. Check the manifest before combining it with any
-- surviving generations. Only confirmation can select the reviewed plan.
recoverySources :: E.Output -> FilePath -> Text -> Planning [FilePath]
recoverySources output root owner = do
    history <- Gen.retained root
    valid <- null <$> Gen.missingRecords (Gen.profile root)
    recorded <- if valid then Gen.current root else pure Nothing
    if valid || null history then Gen.reservationSnapshots root recorded else do
        lift (output.message ("Confirmation will select a new generation containing the reviewed plan.\n" <> Gen.recoveryOptions history))
        let required = nub (maybeToList recorded <> [g.store | g <- take 1 history])
            surviving = [g.store | g <- history, Gen.state `notElem` g.missing]
        sources <- forM required $ \store -> do
            present <- lift (Dir.doesFileExist (store </> Gen.state))
            if present then pure store else do
                location <- lift (lookupEnv "HOSTENV_PROVIDER_BACKUP")
                base <- maybe (throwE ("Recover the reservations for " <> T.pack store <>
                    " before continuing. Set HOSTENV_PROVIDER_BACKUP to the directory containing this generation's backup.")) pure location
                let directory = base </> takeFileName store
                manifest <- Gen.parse (directory </> "generation.json")
                unless (manifest == (owner,store)) $
                    throwE ("The backup at " <> T.pack directory <> " belongs to a different installation or generation. Check the backup location.")
                lift (Gen.say output ("Reading reservations from " <> directory))
                pure directory
        pure (nub (sources <> surviving))

recover :: E.Output -> Transition.Ops -> Gen.Check -> Maybe FilePath -> Bool -> [Text] -> Planning ()
recover output ops check archive confirm unmanaged = do
    (root, owner) <- Gen.installation
    original <- Gen.readInputs "."
    let source = maybe "." id archive
    forM_ archive $ \store -> do
        void (run "." "nix-store" ["--verify-path", store])
        void (Gen.entryPoint store)
        checkDestination
    let load rs file = do
            saved <- readBytes file >>= Gen.readState
            either throwE pure (Reservations.merge rs saved)
    seed <- Gen.mergeStates [raw | (file, Just raw) <- original, file == Gen.state]
    snapshots <- recoverySources output root owner
    saved <- foldM load seed [store </> Gen.state | store <- maybeToList archive <> snapshots]
    let path = source </> Gen.plan
    exists <- lift (Dir.doesFileExist path)
    tack <- lift (Dir.doesFileExist (source </> ".tack/pins.toml"))
    flake <- lift (Dir.doesFileExist (source </> "flake.nix"))
    let locks = if tack then [".tack/pins.lock.json"] else ["flake.lock", Gen.applicationLock]
        absent file = (lookup file original >>= id) == Nothing
        missing = filter absent locks
        evaluate reservations = ExceptT $ withSystemTempDirectory "hostenv-recovery" $ \directory -> runExceptT $ do
            let initial = [(p,if p == Gen.state then Just (A.encode (Reservations.toObject reservations)) else v)
                          | (p,v) <- original]
            initCandidate "." directory initial
            when (tack && not (null missing)) $ do
                void (run directory "tack" ["update"])
                void (run directory "git" ["add", "--force", "--", ".tack"])
            void $ withExceptT E.problemText (prepareProvider localPins (if tack then TackPins else NativePins) pure initial directory)
            raw <- readBytes (directory </> Gen.plan)
            resolved <- forM missing $ \file -> (file,) <$> readBytes (directory </> file)
            pure (raw,resolved)
    (candidate,resolved) <- if exists then do
        raw <- readBytes path
        pure (raw,[])
      else evaluate saved
    let forRecovery = either (throwE . ("Check the server inventory and environment details in the recovery plan. " <>)) pure
    reviewed <- forRecovery (D.readPlan candidate)
    inventory <- forRecovery (readInventory reviewed)
    let hostname = inventory.hostname
        servers = M.keys inventory.servers
        resolve node = M.findWithDefault (defaultNodeConnection hostname node) node inventory.servers
        lifecycle = ops.makeUserLifecycleOps inventory.deployUser resolve
    lift $ output.message ("Check all active and retiring servers for " <> hostname <> " on " <> owner <> ".")
    -- Force the DNS inventory check even if a copy of the old plan survives.
    initialDns <- check Nothing saved reviewed
    observations <- forM servers $ \node -> do
        lift (output.message ("Checking accounts and migrations on " <> node))
        observed <- lift (Users.readNodeUsers lifecycle node)
        (_, users) <- either (throwE . (.observationReason)) pure observed
        when (M.null users) (throwE ("No accounts were returned by " <> node <> ". Check getent passwd on that server."))
        migrations <- ExceptT (Users.readNodeMigrationHandoffs lifecycle node)
        pure (node, users, migrations)
    -- A fresh evaluation allocates provisional UIDs when the previous
    -- plan is gone. Prefer saved reservations, then observed accounts.
    -- Any conflicting observations are rejected below.
    let managedUid uid = uid >= 1002 && uid /= 65534
        managed node user uid = managedUid uid && (node <> "=" <> user) `notElem` unmanaged
        known = M.unions (Reservations.accounts saved :
            [M.filterWithKey (managed node) users | (node,users,_) <- observations])
    proposed <- if exists then pure inventory.environments
        else either throwE pure (Reservations.useKnownUids known inventory.environments)
    restored <- either throwE pure (Reservations.merge saved proposed)
    -- A provisional allocation must not become the selected generation
    -- when the account on the server already has a different UID.
    let resolveLocks = exists && flake && archive == Nothing && not (null missing)
    (finalPlan,revisions,dns) <- if proposed == inventory.environments && not resolveLocks
        then pure (candidate,resolved,initialDns)
        else do
            (raw,selected) <- evaluate restored
            actual <- forRecovery (D.readPlan raw)
            reconciled <- forRecovery (readInventory actual)
            unless (reconciled == inventory{environments = proposed}) $
                throwE "The plan changed after applying the observed UIDs and resolving the locks. Check the server assignments and reservations before repeating recovery."
            checked <- check Nothing restored actual
            pure (raw,selected,checked)
    Gen.reportRetiredRecords output dns
    forM_ (KM.toList inventory.assignments) $ \(account,(node,host)) -> do
        destination <- case M.lookup host dns.destinations of
            Nothing -> throwE ("No DNS result for " <> host <> ". Check the recovery plan and repeat recover.")
            Just [] -> pure " has no CNAME record."
            Just targets -> pure (" points to " <> T.intercalate ", " targets <> ".")
        lift (output.message ("Proposed placement for " <> K.toText account <> " on " <> node <> ". " <> host <> destination))
    forM_ locks $ \file -> case lookup file revisions of
        Just bytes -> do
            lift (Gen.say output ("Resolved revisions for " <> file))
            lift (output.message (Encoding.decodeUtf8 (BL.toStrict bytes)))
        Nothing -> do
            present <- lift (Dir.doesFileExist (source </> file))
            lift $ Gen.say output $ if present then "Restoring locked revisions from " <> source </> file
                else "Missing " <> file <> ". Restore the provider source and review plan --dry-run before deploying."
    let accounts = Reservations.accounts restored
        owners = M.fromList [(uid,user) | (user,uid) <- M.toList accounts]
    lift $ do
        output.message (Encoding.decodeUtf8 (BL.toStrict (A.encode (Reservations.toObject restored))))
        Gen.say output "\nCheck retired accounts and hostnames against your backups. Removed records cannot be discovered on a server."
    forM_ observations $ \(node, users, migrations) -> do
        forM_ (M.toList users) $ \(user, uid) -> do
            let label = node <> "=" <> user
            when (label `elem` unmanaged && (M.member user accounts || M.member uid owners)) $
                throwE ("The account marked --unmanaged " <> label <> " conflicts with a reserved name or UID. Check its ownership and state.json before confirming recovery.")
            case M.lookup user accounts of
                Just expected | expected == uid -> lift (output.message ("Matched " <> label <> " to UID " <> T.pack (show uid)))
                Just _ -> throwE ("The UID for " <> label <> " differs from the saved reservation. Compare state.json with the server.")
                Nothing | M.member uid owners -> throwE ("A reserved UID belongs to " <> label <> ". Resolve the conflict before recovery.")
                Nothing | managedUid uid && label `notElem` unmanaged ->
                    throwE ("Ownership of " <> label <> " is unresolved. Restore its reservation or confirm it is unrelated with --unmanaged " <> label <> ".")
                _ -> pure ()
        forM_ migrations $ \(uid, handoff) -> do
            let origin = handoffSourceNode handoff
                move = "The migration from " <> origin <> " to " <> node <> " for UID " <> T.pack (show uid)
            case M.lookup uid owners of
                Just user | fmap fst (KM.lookup (K.fromText user) inventory.assignments) == Just node
                          , origin /= node, M.member origin inventory.servers ->
                    unless (M.lookup user users == Just uid) $
                        throwE (move <> " requires the account " <> user <> " on " <> node <>
                            ". Check getent passwd " <> user <> " on that server and compare the UID with state.json before confirming recovery.")
                _ -> throwE (move <> " disagrees with the recovery plan. Check the source server and the environment assigned to this destination before confirming recovery.")
    when confirm $ do
        now <- Gen.readInputs "."
        unless (now == original) (throwE "The provider records changed during recovery. Check the differences before confirming again.")
        extracted <- traverse extract archive
        Gen.register root
        latest <- Gen.readInputs "."
        unless (lookup Gen.state latest == lookup Gen.state original) $
            throwE "state.json changed during recovery. Check the restored files and review the new reservations before retrying."
        let bytes = A.encode (Reservations.toObject restored)
        let create path contents = io ("Could not create " <> T.pack path <> ". Check for a file restored during recovery before retrying") $
                withTempDirectory "." "hostenv-recover" $ \temp -> do
                    let file = temp </> "record"
                    BL.writeFile file contents
                    Posix.createLink file path
        if absent Gen.state then create Gen.state bytes else Gen.write Gen.state bytes
        forM_ revisions $ \(file,contents) -> do
            io ("Could not prepare the directory for " <> T.pack file) $
                Dir.createDirectoryIfMissing True (takeDirectory file)
            create file contents
        case (archive,extracted) of
            (Just store,Just names) | not (null names) ->
                void (run "." "git" (["--work-tree=" <> store, "--literal-pathspecs", "add", "--force", "--"] <> names))
            _ -> pure ()
        void (run "." "git" (["add","--force","--",Gen.state] <> map fst revisions))
        case archive of
            Just store -> Gen.withReservations store bytes (Gen.selectGeneration root Nothing)
            Nothing -> do
                valid <- null <$> Gen.missingRecords (Gen.profile root)
                unless valid $ do
                    files <- Gen.readInputs "."
                    Gen.importPlan root files finalPlan bytes
        lift (Gen.say output "Recovered state.json. Review the restored locks and run plan before deploying.")
    unless confirm (lift (Gen.say output "Review these assignments and the locked revisions, then repeat recover with --confirm."))
