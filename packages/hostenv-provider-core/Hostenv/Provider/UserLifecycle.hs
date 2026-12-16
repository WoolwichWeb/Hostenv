{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- Runtime lifecycle for Hostenv-managed Unix users. This module owns
-- observation, quiescence/rollback, and durable migration handoff operations.
-- The CLI supplies the node transport so this module does not also become a
-- generic SSH abstraction.
module Hostenv.Provider.UserLifecycle
    ( Ops (..)
    , ObservationFailure (..)
    , HandoffReadFailure (..)
    , clearMigrationHandoffOnNode
    , managedUserIsQuiescedOnNode
    , prepareManagedUserCleanupOnNode
    , readMigrationHandoff
    , readNodeMigrationHandoffs
    , readNodeRuntimeUsers
    , readNodeUsers
    , renderHandoffReadFailure
    , rollbackManagedUserCleanupOnNode
    , writeMigrationHandoffAccepted
    , writeMigrationHandoffQuiesced
    ) where

import Control.Monad (forM, forM_, unless, when)
import Data.Aeson qualified as A
import Data.Aeson.KeyMap qualified as KM
import Data.Map.Strict qualified as M
import Data.Set qualified as S
import Data.Text (Text)
import Data.Text qualified as T
import Hostenv.Provider.EnvironmentState qualified as EnvironmentState
import Hostenv.Provider.MigrationHandoff qualified as MigrationHandoff
import System.Exit (ExitCode (..))
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT, throwE, runExceptT)
import System.IO.Error (tryIOError)

data Ops = Ops
    { runRemote :: Text -> [Text] -> IO ExitCode
    , runRemoteOutput :: Text -> [Text] -> IO (ExitCode, Text, Text)
    , runRemoteScriptOutput :: Text -> Text -> IO (ExitCode, Text, Text)
    , printLine :: Text -> IO ()
    , printErrLine :: Text -> IO ()
    }

data ObservationFailure = ObservationFailure
    { observationNode :: Text
    , observationExitStatus :: Int
    , observationReason :: Text
    }

shellEscape :: Text -> Text
shellEscape value =
    if T.null value
        then "''"
        else "'" <> T.replace "'" "'\\''" value <> "'"

readNodeUsers ::
    Ops ->
    Text ->
    IO (Either ObservationFailure (Text, M.Map Text Integer))
readNodeUsers ops nodeName = do
    (code, out, err) <- ops.runRemoteOutput nodeName ["getent", "passwd"]
    case code of
        ExitSuccess ->
            pure (Right (nodeName, EnvironmentState.parsePasswdUsers out))
        ExitFailure exitCode ->
            pure
                ( Left
                    ( ObservationFailure nodeName exitCode $
                        "could not read Unix accounts on "
                        <> nodeName
                        <> " (exit "
                        <> T.pack (show exitCode)
                        <> "): "
                        <> T.strip err
                    )
                )

readNodeRuntimeUsers ::
    Ops ->
    [(Text, Integer)] ->
    Text ->
    IO (Either ObservationFailure (Text, S.Set Text))
readNodeRuntimeUsers ops identities nodeName = do
    let probeFor (userName, uid) =
            let lingerPath = "/var/lib/systemd/linger/" <> userName
                unit = "user@" <> T.pack (show uid) <> ".service"
                runtimeDir = "/run/user/" <> T.pack (show uid)
             in T.unlines
                    [ "set +e"
                    , "unit_row=$(systemctl list-units --all --full --plain --no-legend " <> shellEscape unit <> ")"
                    , "unit_status=$?"
                    , "set -e"
                    , "if [ \"$unit_status\" -ne 0 ]; then"
                    , "  echo \"could not inspect " <> unit <> " (systemctl exit $unit_status)\" >&2"
                    , "  exit \"$unit_status\""
                    , "fi"
                    , "if [ -z \"$unit_row\" ]; then"
                    , "  unit_active=0"
                    , "else"
                    , "  read -r _unit _load unit_state _rest <<< \"$unit_row\""
                    , "  case \"$unit_state\" in"
                    , "    active|reloading|activating|deactivating) unit_active=1 ;;"
                    , "    inactive|failed) unit_active=0 ;;"
                    , "    *) echo \"unexpected systemd state for " <> unit <> ": $unit_state\" >&2; exit 92 ;;"
                    , "  esac"
                    , "fi"
                    , "if [ -e " <> shellEscape lingerPath <> " ]"
                        <> " || [ \"$unit_active\" -eq 1 ]"
                        <> " || [ -e "
                        <> shellEscape runtimeDir
                        <> " ]; then"
                    , "  printf '%s\\n' " <> shellEscape userName
                    , "fi"
                    ]
    let probeScript =
            T.unlines
                ( [ "set -euo pipefail"
                  , "# HOSTENV_RUNTIME_PROBE"
                  ]
                    ++ map probeFor identities
                )
    (code, out, err) <- ops.runRemoteScriptOutput nodeName probeScript
    case code of
        ExitSuccess ->
            pure
                ( Right
                    ( nodeName
                    , S.fromList (filter (not . T.null) (map T.strip (T.lines out)))
                    )
                )
        ExitFailure exitCode ->
            pure
                ( Left
                    ( ObservationFailure nodeName exitCode $
                        "could not inspect Hostenv runtime state on "
                        <> nodeName
                        <> " (exit "
                        <> T.pack (show exitCode)
                        <> "): "
                        <> T.strip err
                    )
                )

prepareManagedUserCleanupOnNode ::
    Ops ->
    M.Map Text Text ->
    M.Map Text Integer ->
    S.Set Text ->
    KM.KeyMap A.Value ->
    Text ->
    (Text -> Integer -> ExceptT Text IO ()) ->
    IO (Either Text ([(Text, Integer)], [Text]))
prepareManagedUserCleanupOnNode ops desiredNodes observedUsers runtimeUsers state nodeName onCleaned = do
    let uidMismatches =
            EnvironmentState.managedUserUidMismatches
                observedUsers
                state
    let uidOwnerConflicts =
            EnvironmentState.managedReservedUidConflicts
                observedUsers
                state
    let retiredUsers =
            EnvironmentState.managedUsersToRetire
                nodeName
                desiredNodes
                observedUsers
                runtimeUsers
                state
    if not (null uidMismatches) || not (null uidOwnerConflicts)
        then
            pure
                ( Left
                    ( "Hostenv account UID mismatch on "
                        <> nodeName
                        <> ": "
                        <> T.intercalate
                            ", "
                            [ userName
                                <> " observed="
                                <> T.pack (show observedUid)
                                <> " expected="
                                <> T.pack (show expectedUid)
                            | (userName, expectedUid, observedUid) <- uidMismatches
                            ]
                        <> ( if null uidOwnerConflicts
                                then ""
                                else
                                    "; reserved UID conflict(s): "
                                        <> T.intercalate
                                            ", "
                                            [ userName
                                                <> " expected UID "
                                                <> T.pack (show expectedUid)
                                                <> " is owned by "
                                                <> owner
                                            | (userName, expectedUid, owner) <- uidOwnerConflicts
                                            ]
                           )
                        <> ".\n\nRestore the expected account UIDs before deploying."
                    )
                )
        else runExceptT $ do
            cleanupResults <-
                forM retiredUsers $ \(userName, uid) -> do
                    let lingerPath = "/var/lib/systemd/linger/" <> userName
                    let unit = "user@" <> T.pack (show uid) <> ".service"
                    let runtimeDir = "/run/user/" <> T.pack (show uid)
                    let cleanupCmd =
                            "set -euo pipefail; "
                                <> "if getent passwd "
                                <> shellEscape userName
                                <> " >/dev/null; then "
                                <> "sudo loginctl disable-linger "
                                <> shellEscape userName
                                <> " || sudo rm -f "
                                <> shellEscape lingerPath
                                <> "; else sudo rm -f "
                                <> shellEscape lingerPath
                                <> "; fi; "
                                <> "set +e; unit_row=$(systemctl list-units --all --full --plain --no-legend "
                                <> shellEscape unit
                                <> "); unit_status=$?; set -e; "
                                <> "if [ \"$unit_status\" -ne 0 ]; then echo \"could not inspect "
                                <> unit
                                <> " (systemctl exit $unit_status)\" >&2; exit \"$unit_status\"; fi; "
                                <> "stop_status=0; "
                                <> "if [ -n \"$unit_row\" ]; then "
                                <> "read -r _unit _load unit_state _rest <<< \"$unit_row\"; "
                                <> "case \"$unit_state\" in "
                                <> "active|reloading|activating|deactivating) sudo systemctl stop "
                                <> shellEscape unit
                                <> " || stop_status=$? ;; "
                                <> "inactive|failed) ;; "
                                <> "*) echo \"unexpected systemd state for "
                                <> unit
                                <> ": $unit_state\" >&2; exit 92 ;; "
                                <> "esac; fi; "
                                <> "set +e; unit_row=$(systemctl list-units --all --full --plain --no-legend "
                                <> shellEscape unit
                                <> "); unit_status=$?; set -e; "
                                <> "if [ \"$unit_status\" -ne 0 ]; then echo \"could not verify "
                                <> unit
                                <> " after clean-up (systemctl exit $unit_status)\" >&2; exit \"$unit_status\"; fi; "
                                <> "if [ -n \"$unit_row\" ]; then "
                                <> "read -r _unit _load unit_state _rest <<< \"$unit_row\"; "
                                <> "case \"$unit_state\" in "
                                <> "inactive|failed) ;; "
                                <> "active|reloading|activating|deactivating) echo \""
                                <> unit
                                <> " is still active after clean-up ($unit_state; stop exit $stop_status)\" >&2; exit 90 ;; "
                                <> "*) echo \"unexpected systemd state for "
                                <> unit
                                <> " after clean-up: $unit_state\" >&2; exit 92 ;; "
                                <> "esac; fi; "
                                <> "if [ -e "
                                <> shellEscape lingerPath
                                <> " ]; then echo \"lingering is still enabled for "
                                <> userName
                                <> " after clean-up\" >&2; exit 91; fi; "
                                <> "if ! getent passwd "
                                <> shellEscape userName
                                <> " >/dev/null; then "
                                <> "runtime_unit=user-runtime-dir@"
                                <> T.pack (show uid)
                                <> ".service; "
                                <> "sudo systemctl stop \"$runtime_unit\" >/dev/null 2>&1 || true; "
                                <> "if [ -e "
                                <> shellEscape runtimeDir
                                <> " ]; then echo \"runtime directory remains after clean-up: "
                                <> runtimeDir
                                <> "\" >&2; exit 93; fi; "
                                <> "fi"
                    lift $ ops.printLine ("Preparing to retire Hostenv account " <> userName <> " from " <> nodeName)
                    (code, cleanupOut, cleanupErr) <- lift $ ops.runRemoteOutput nodeName ["bash", "-lc", cleanupCmd]
                    when (code /= ExitSuccess) $ do
                        let detail =
                                T.strip $
                                    if T.null (T.strip cleanupErr)
                                        then cleanupOut
                                        else cleanupErr
                        lift $ ops.printErrLine
                            ( "Could not clean up "
                                <> userName
                                <> " on "
                                <> nodeName
                                <> if T.null detail then "" else ": " <> detail
                            )
                    when (code == ExitSuccess) (onCleaned userName uid)
                    pure ((userName, uid), code)
            let cleanedUsers = [user | (user, code) <- cleanupResults, code == ExitSuccess]
            let failures = [userName | ((userName, _), code) <- cleanupResults, code /= ExitSuccess]
            unless (null failures) $ do
                let rollbackUsers =
                        filter
                            (\(userName, _) -> M.notMember userName desiredNodes)
                            (map fst cleanupResults)
                lift $ rollbackManagedUserCleanupOnNode ops nodeName rollbackUsers
            pure (cleanedUsers, failures)

rollbackManagedUserCleanupOnNode ::
    Ops ->
    Text ->
    [(Text, Integer)] ->
    IO ()
rollbackManagedUserCleanupOnNode ops nodeName users =
    forM_ users $ \(userName, uid) -> do
        let unit = "user@" <> T.pack (show uid) <> ".service"
        let rollbackCmd =
                "if getent passwd "
                    <> shellEscape userName
                    <> " >/dev/null; then "
                    <> "sudo loginctl enable-linger "
                    <> shellEscape userName
                    <> " >/dev/null 2>&1 || true; "
                    <> "sudo systemctl start "
                    <> shellEscape unit
                    <> " >/dev/null 2>&1 || true; "
                    <> "fi"
        ops.printLine ("Restoring Hostenv services after the system deployment failed: " <> userName <> " on " <> nodeName)
        _ <- ops.runRemote nodeName ["bash", "-lc", rollbackCmd]
        pure ()

managedUserIsQuiescedOnNode ::
    Ops ->
    Text ->
    Integer ->
    Text ->
    ExceptT Text IO Bool
managedUserIsQuiescedOnNode ops userName uid nodeName = do
    let unit = "user@" <> T.pack (show uid) <> ".service"
    let probeScript =
            T.unlines
                [ "set -euo pipefail"
                , "# HOSTENV_USER_MANAGER_PROBE " <> userName
                , "set +e"
                , "unit_row=$(systemctl list-units --all --full --plain --no-legend " <> shellEscape unit <> ")"
                , "unit_status=$?"
                , "set -e"
                , "if [ \"$unit_status\" -ne 0 ]; then"
                , "  echo \"could not inspect " <> unit <> " (systemctl exit $unit_status)\" >&2"
                , "  exit \"$unit_status\""
                , "fi"
                , "if [ -z \"$unit_row\" ]; then"
                , "  printf 'quiesced\\n'"
                , "else"
                , "  read -r _unit _load unit_state _rest <<< \"$unit_row\""
                , "  case \"$unit_state\" in"
                , "    inactive|failed) printf 'quiesced\\n' ;;"
                , "    active|reloading|activating|deactivating) printf 'active\\n' ;;"
                , "    *) echo \"unexpected systemd state for " <> unit <> ": $unit_state\" >&2; exit 92 ;;"
                , "  esac"
                , "fi"
                ]
    (code, out, err) <- lift $ ops.runRemoteScriptOutput nodeName probeScript
    case code of
        ExitFailure exitCode ->
            throwE . T.pack $
                ( "could not inspect Hostenv services for "
                    <> T.unpack userName
                    <> " on "
                    <> T.unpack nodeName
                    <> " (exit "
                    <> show exitCode
                    <> "): "
                    <> T.unpack (T.strip err)
                )
        ExitSuccess ->
            case T.strip out of
                "quiesced" -> pure True
                "active" -> pure False
                other ->
                    throwE . T.pack $
                        ( "Unexpected Hostenv service-state result for "
                            <> T.unpack userName
                            <> " on "
                            <> T.unpack nodeName
                            <> ": "
                            <> T.unpack other
                        )

data HandoffReadFailure = HandoffReadFailure
    { handoffReadReason :: Text
    , handoffReadAdvice :: Text
    }

renderHandoffReadFailure :: HandoffReadFailure -> Text
renderHandoffReadFailure failure =
    failure.handoffReadReason <> " " <> failure.handoffReadAdvice
        <> " Keep both nodes in provider.nodeSystems. See 'Recovery and exceptional deploy options' in docs/provider-reference.md."

readMigrationHandoff ::
    Ops ->
    Text ->
    Integer ->
    Text ->
    IO (Either HandoffReadFailure (Maybe MigrationHandoff.MigrationHandoff))
readMigrationHandoff ops userName uid destinationNode = do
    attempt <- tryIOError $ ops.runRemoteScriptOutput destinationNode (MigrationHandoff.readCommand uid)
    pure $ case attempt of
        Left err -> Left (readFailure (T.pack (show err)))
        Right (ExitFailure code, _, err)
            | code == MigrationHandoff.missingReadExitCode -> Right Nothing
            | otherwise ->
                Left (readFailure ("The command exited with status " <> T.pack (show code) <> ". " <> T.strip err))
        Right (ExitSuccess, raw, _) ->
            case MigrationHandoff.parseMigrationHandoff raw of
                Left reason -> Left (invalidFile reason)
                Right Nothing -> Left (invalidFile "The file contains only whitespace")
                Right (Just handoff) -> Right (Just handoff)
  where
    context =
        "Could not read migration recovery state for " <> userName <> " on " <> destinationNode
            <> " at " <> MigrationHandoff.markerPath uid <> ". "
    readFailure reason =
        HandoffReadFailure (context <> reason)
            "Check SSH and sudo access to the node and check that the recovery file is readable."
    invalidFile reason =
        HandoffReadFailure (context <> reason <> ".")
            "Check the file against your migration records before retrying."

readNodeMigrationHandoffs ::
    Ops ->
    Text ->
    IO (Either Text [(Integer, MigrationHandoff.MigrationHandoff)])
readNodeMigrationHandoffs ops nodeName = runExceptT $ do
    let failed detail = throwE ("Could not inspect migration recovery state on " <> nodeName <>
            ". Check SSH and sudo access and the migration files. " <> detail)
    listing <- lift $ tryIOError $ ops.runRemoteOutput nodeName MigrationHandoff.listArgs
    uids <- case listing of
        Left err -> failed (T.pack (show err))
        Right (ExitFailure code, _, err) -> failed ("The command exited with status " <> T.pack (show code) <> ". " <> T.strip err)
        Right (ExitSuccess, out, _) -> either failed pure (MigrationHandoff.parseHandoffListing out)
    forM uids $ \uid -> do
        let label = "UID " <> T.pack (show uid)
        result <- lift (readMigrationHandoff ops label uid nodeName)
        case result of
            Left err -> throwE (renderHandoffReadFailure err)
            Right Nothing -> failed ("The file for " <> label <> " disappeared during inspection. Check for a concurrent deployment and retry.")
            Right (Just handoff) -> pure (uid, handoff)

writeMigrationHandoff ::
    Ops ->
    Text ->
    Integer ->
    Text ->
    Text ->
    MigrationHandoff.MigrationHandoffPhase ->
    ExceptT Text IO ()
writeMigrationHandoff ops userName uid destinationNode sourceNode phase = do
    let handoff = MigrationHandoff.MigrationHandoff sourceNode phase
    let phaseDescription =
            case phase of
                MigrationHandoff.HandoffAccepted -> "destination accepted"
                MigrationHandoff.HandoffQuiesced -> "source stopped"
    let failure reason = throwE ("Could not save migration progress for " <> userName <> " on " <>
            destinationNode <> " (" <> phaseDescription <> "). " <> reason <>
            " Check the migration record on " <> destinationNode <> " before retrying.")
    result <- lift $ tryIOError $ ops.runRemoteOutput destinationNode
        ["bash", "-lc", MigrationHandoff.writeAtomicCommand uid handoff]
    (code, _, err) <- either (failure . T.pack . show) pure result
    case code of
        ExitSuccess ->
            lift $ ops.printLine
                ( "Saved migration progress for "
                    <> userName
                    <> " from "
                    <> sourceNode
                    <> " ("
                    <> phaseDescription
                    <> ")"
                )
        ExitFailure status -> failure ("SSH exited with status " <> T.pack (show status) <> ". " <> T.strip err)

writeMigrationHandoffAccepted ::
    Ops ->
    Text ->
    Integer ->
    Text ->
    Text ->
    IO (Either Text ())
writeMigrationHandoffAccepted ops userName uid destinationNode sourceNode = do
    existing <- readMigrationHandoff ops userName uid destinationNode
    case existing of
        Left err -> pure (Left (renderHandoffReadFailure err))
        Right (Just handoff)
            | MigrationHandoff.handoffSourceNode handoff == sourceNode
            , MigrationHandoff.handoffPhase handoff == MigrationHandoff.HandoffQuiesced ->
                pure (Right ())
        Right _ ->
            runExceptT $
                writeMigrationHandoff
                    ops
                    userName
                    uid
                    destinationNode
                    sourceNode
                    MigrationHandoff.HandoffAccepted

writeMigrationHandoffQuiesced ::
    Ops ->
    Text ->
    Integer ->
    Text ->
    Text ->
    ExceptT Text IO ()
writeMigrationHandoffQuiesced ops userName uid destinationNode sourceNode =
    writeMigrationHandoff
        ops
        userName
        uid
        destinationNode
        sourceNode
        MigrationHandoff.HandoffQuiesced

clearMigrationHandoffOnNode ::
    Ops ->
    Text ->
    Integer ->
    Text ->
    ExceptT Text IO ()
clearMigrationHandoffOnNode ops userName uid nodeName = do
    result <-
        lift $ ops.runRemote
            nodeName
            [ "bash"
            , "-lc"
            , MigrationHandoff.clearCommand uid
            ]
    case result of
        ExitSuccess -> pure ()
        ExitFailure code ->
            throwE . T.pack $
                ( "could not clear migration recovery state for "
                    <> T.unpack userName
                    <> " on "
                    <> T.unpack nodeName
                    <> " (exit "
                    <> show code
                    <> ")"
                )
