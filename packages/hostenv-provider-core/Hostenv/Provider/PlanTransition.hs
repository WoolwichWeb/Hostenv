{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- Validation for transitions between provider plans. This module owns the
-- safeguards around node removal, managed-user state, pending migration
-- handoffs, and the DNS fallback used when plan history is unavailable.
module Hostenv.Provider.PlanTransition
    ( Ops (..)
    , planConnectionNodes
    , planDeployUser
    , planSystemTargetNodes
    , validatePlanTransition
    ) where

import Control.Monad (forM, forM_, unless, when)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except (ExceptT, throwE)
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as K
import Data.Aeson.KeyMap qualified as KM
import Data.List ((\\))
import Data.Map.Strict qualified as M
import Data.Maybe (fromMaybe, isNothing, mapMaybe)
import Data.Set qualified as S
import Data.Text (Text)
import Data.Text qualified as T
import Hostenv.Provider.DeployVerification (NodeConnection, nodeConnectionFor)
import Hostenv.Provider.Dns qualified as Dns
import Hostenv.Provider.EnvironmentState qualified as EnvironmentState
import Hostenv.Provider.MigrationHandoff qualified as MigrationHandoff
import Hostenv.Provider.Reservations qualified as Reservations
import Hostenv.Provider.UserLifecycle qualified as UserLifecycle
import Hostenv.Provider.Decision qualified as D

data Ops = Ops
    { makeUserLifecycleOps :: Text -> (Text -> NodeConnection) -> UserLifecycle.Ops
    }

lookupText :: K.Key -> KM.KeyMap A.Value -> Maybe Text
lookupText key object =
    case KM.lookup key object of
        Just (A.String value) -> Just value
        _ -> Nothing

lookupObj :: K.Key -> KM.KeyMap A.Value -> Maybe (KM.KeyMap A.Value)
lookupObj key object =
    case KM.lookup key object of
        Just (A.Object value) -> Just value
        _ -> Nothing

queryPlanSafetyCnames :: Text -> IO (Either Text [Text])
queryPlanSafetyCnames name = do
    result <- Dns.queryRecursiveRecord 2 name "CNAME"
    pure $
        case result of
            Left err -> Left (Dns.renderLookupFailure err)
            Right answers -> Right answers

planDeployUser :: KM.KeyMap A.Value -> Text
planDeployUser plan =
    fromMaybe "deploy" (lookupText (K.fromString "deployUser") plan)

planSystemTargetNodes :: KM.KeyMap A.Value -> Maybe Text -> [Text]
planSystemTargetNodes plan mNode =
    let nodeNames =
            maybe
                []
                (map K.toText . KM.keys)
                (lookupObj (K.fromString "nodes") plan)
     in case mNode of
            Nothing -> nodeNames
            Just nodeName -> filter (== nodeName) nodeNames

planConnectionNodes :: KM.KeyMap A.Value -> [Text]
planConnectionNodes plan =
    maybe
        []
        (map K.toText . KM.keys)
        (lookupObj (K.fromString "nodeConnections") plan)

planNodeStatus :: KM.KeyMap A.Value -> Text -> Text
planNodeStatus plan nodeName =
    fromMaybe "active" $ do
        statuses <- lookupObj (K.fromString "nodeStatus") plan
        lookupText (K.fromText nodeName) statuses

serverNames :: D.Plan -> [Text]
serverNames plan = map K.toText (KM.keys plan.machines)

planEnvironmentHostnames :: D.Plan -> [Text]
planEnvironmentHostnames plan =
    mapMaybe (\env -> lookupObj "hostenv" env >>= lookupText "hostname") (KM.elems plan.environments)

requireHostname :: Text -> KM.KeyMap A.Value -> ExceptT Text IO Text
requireHostname source plan =
    maybe (throwE ("Check hostenvHostname in " <> source <> ". It must be a string.")) pure (lookupText "hostenvHostname" plan)

validatePlanDnsSafety :: Maybe D.Plan -> D.Plan -> ExceptT Text IO ()
validatePlanDnsSafety previousPlan newPlan = do
    hostenvHostname <- requireHostname "the generated plan" newPlan.settings
    let inventory = S.fromList (map Dns.normalizeName (serverNames newPlan))
        hostnames = S.toList . S.fromList $
            planEnvironmentHostnames newPlan ++ maybe [] planEnvironmentHostnames previousPlan

    lookupResults <-
        forM hostnames $ \hostname -> do
            result <- liftIO $ queryPlanSafetyCnames hostname
            pure (hostname, result)

    let lookupFailures =
            [ hostname <> ": " <> err
            | (hostname, Left err) <- lookupResults
            ]
    unless (null lookupFailures) $
        throwE
            ( "Cannot generate the provider plan because DNS could not be checked: "
                <> T.intercalate "; " lookupFailures
            )

    let domain = Dns.normalizeName hostenvHostname
    let suffix = "." <> domain
    let violations =
            [ (hostname, nodeName)
            | (hostname, Right cnames) <- lookupResults
            , cname <- cnames
            , let normalizedTarget = Dns.normalizeName cname
            , Just nodeName <- [T.stripSuffix suffix normalizedTarget]
            , not (T.null nodeName)
            , not (S.member nodeName inventory)
            ]

    unless (null violations) $
        throwE
            ( "Cannot remove provider nodes while Hostenv DNS still points to them: "
                <> ( T.intercalate
                        ", "
                        [ hostname <> " -> " <> nodeName
                        | (hostname, nodeName) <- violations
                        ]
                    )
                <> ".\n\nRestore the node to provider.nodeSystems, move or retire the environment, then run plan again before changing DNS."
            )

validatePendingMigrationHandoffs ::
    Ops ->
    KM.KeyMap A.Value ->
    [Text] ->
    ExceptT Text IO ()
validatePendingMigrationHandoffs ops plan inventoryNodes = do
    hostenvHostname <- requireHostname "the generated plan" plan
    let deployUser = planDeployUser plan
    let resolveConnection = nodeConnectionFor plan hostenvHostname
    let lifecycleOps = ops.makeUserLifecycleOps deployUser resolveConnection
    handoffResults <-
        liftIO $ forM inventoryNodes $
            UserLifecycle.readNodeMigrationHandoffs lifecycleOps
    let handoffErrors = [err | Left err <- handoffResults]
    unless (null handoffErrors) $
        throwE
            ( "Cannot generate the provider plan because migration recovery state could not be checked: "
                <> T.intercalate "; " handoffErrors
            )
    let pendingRemovedSources =
            [ (destinationNode, uid, MigrationHandoff.handoffSourceNode handoff)
            | (destinationNode, Right handoffs) <- zip inventoryNodes handoffResults
            , (uid, handoff) <- handoffs
            , MigrationHandoff.handoffSourceNode handoff `notElem` inventoryNodes
            ]
    unless (null pendingRemovedSources) $
        throwE
            ( "Cannot remove provider nodes while migration clean-up still refers to them: "
                <> ( T.intercalate
                        ", "
                        [ "uid "
                            <> T.pack (show uid)
                            <> " on "
                            <> destinationNode
                            <> " -> "
                            <> sourceNode
                        | (destinationNode, uid, sourceNode) <- pendingRemovedSources
                        ]
                    )
                <> ".\n\nKeep each source node in provider.nodeSystems until deploy removes its old account and finishes migration clean-up."
            )

validatePlanTransition :: Ops -> Maybe D.Plan -> Reservations.Reservations -> D.Plan -> ExceptT Text IO ()
validatePlanTransition ops previousPlan reservations newPlan = do
    let newNodes = serverNames newPlan
        removedNodes = maybe [] (\old -> serverNames old \\ newNodes) previousPlan

    let validateRemovedNode nodeName status lifecycleOps managedIdentityState = do
            unless (status == "retiring") $
                throwE
                    ( "Cannot remove provider node "
                        <> nodeName
                        <> " directly.\n\nSet provider.nodeStatus."
                        <> nodeName
                        <> " = \"retiring\", move or retire its environments, deploy until clean-up is complete, then run plan again."
                    )

            observedResult <- liftIO $ UserLifecycle.readNodeUsers lifecycleOps nodeName
            observedUsers <-
                case observedResult of
                    Left err ->
                        throwE
                            ( "Cannot remove retiring node "
                                <> nodeName
                                <> " because Hostenv could not confirm that it is clean: "
                                <> err.observationReason
                            )
                    Right (_, users) -> pure users

            let identities = EnvironmentState.managedIdentities managedIdentityState
            runtimeResult <-
                liftIO $ UserLifecycle.readNodeRuntimeUsers
                    lifecycleOps
                    identities
                    nodeName
            runtimeUsers <-
                case runtimeResult of
                    Left err ->
                        throwE
                            ( "Cannot remove retiring node "
                                <> nodeName
                                <> " because Hostenv could not check its user runtime state: "
                                <> err.observationReason
                            )
                    Right (_, users) -> pure users

            let managedUsers =
                    EnvironmentState.managedUsersToRetire
                        nodeName
                        M.empty
                        observedUsers
                        runtimeUsers
                        managedIdentityState
            let uidMismatches =
                    EnvironmentState.managedUserUidMismatches
                        observedUsers
                        managedIdentityState
            let uidOwnerConflicts =
                    EnvironmentState.managedReservedUidConflicts
                        observedUsers
                        managedIdentityState
            unless (null managedUsers && null uidMismatches && null uidOwnerConflicts) $
                throwE
                    ( "Cannot remove retiring node "
                        <> nodeName
                        <> " because it still contains Hostenv accounts or runtime state: "
                        <> ( T.intercalate
                                ", "
                                ( map fst managedUsers
                                    ++ [ userName <> " (UID mismatch)" | (userName, _, _) <- uidMismatches ]
                                    ++ [ userName <> " (reserved UID " <> T.pack (show expectedUid) <> " owned by " <> owner <> ")"
                                       | (userName, expectedUid, owner) <- uidOwnerConflicts
                                       ]
                                )
                            )
                        <> ".\n\nRun deploy until migrations and retirements have cleaned the node, then run plan again."
                    )

    case previousPlan of
        Just oldPlan -> do
            let removedSet = S.fromList removedNodes
            let removedAssignments =
                    [ (K.toText name, nodeName)
                    | (name, nodeName) <- KM.toList oldPlan.assignments
                    , S.member nodeName removedSet
                    ]

            unless (null removedAssignments) $
                throwE
                    ( "Cannot remove provider nodes that still have assigned environments: "
                        <> ( T.intercalate
                                ", "
                                [ envName <> "@" <> nodeName
                                | (envName, nodeName) <- removedAssignments
                                ]
                            )
                        <> ".\n\nKeep each source node in provider.nodeSystems, move its environments, mark it retiring, deploy until clean-up is complete, then remove it in a later plan."
                    )

            unless (null removedNodes) $ do
                let managedIdentityState = KM.union (Reservations.toObject reservations) (A.Object <$> oldPlan.environments)
                let deployUser = planDeployUser oldPlan.settings
                oldHostname <- requireHostname "the selected plan" oldPlan.settings
                let resolveOldConnection = nodeConnectionFor oldPlan.settings oldHostname
                let lifecycleOps = ops.makeUserLifecycleOps deployUser resolveOldConnection
                forM_ removedNodes $ \nodeName ->
                    validateRemovedNode
                        nodeName
                        (planNodeStatus oldPlan.settings nodeName)
                        lifecycleOps
                        managedIdentityState
        Nothing -> pure ()

    -- A new fleet may have DNS records before any server accepts SSH.
    when (not (null removedNodes)) $
        validatePendingMigrationHandoffs ops newPlan.settings newNodes

    when (isNothing previousPlan || not (null removedNodes)) $
        validatePlanDnsSafety previousPlan newPlan
