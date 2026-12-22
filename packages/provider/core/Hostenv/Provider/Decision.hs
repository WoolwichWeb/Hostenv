{-# LANGUAGE DeriveGeneric #-}
module Hostenv.Provider.Decision where

import Control.Monad (forM_, unless, when)
import Data.Aeson qualified as A
import Data.Aeson ((.:))
import Data.Aeson.Key qualified as K
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (parseEither)
import Data.ByteString.Lazy qualified as BL
import Data.List (nub, sort)
import Data.List.NonEmpty (NonEmpty(..))
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict qualified as M
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Generics (Generic)
import Hostenv.Provider.Progress qualified as E
import Hostenv.Provider.Reservations (validProfileName)

-- A queued request always says what it may activate. An unknown tag or
-- an empty server selection cannot turn into a fleet request.
data Targets = PublishOnly | WholeFleet | Servers (NonEmpty Text) | OneProfile Text Text
    deriving (Eq, Show, Generic)
instance A.ToJSON Targets
instance A.FromJSON Targets where
    parseJSON value = do
        targets <- A.genericParseJSON A.defaultOptions{A.rejectUnknownFields = True} value
        either (fail . T.unpack) pure (checkedTargets targets)

-- A profile request can leave the server open until we read the plan.
-- A saved deployment always records the server it was authorised to use.
data Scope = Fleet | Nodes (NonEmpty Text) | Profile Text (Maybe Text) deriving (Eq, Show, Generic)
instance A.ToJSON Scope
instance A.FromJSON Scope where
    parseJSON value = do
        scope <- A.genericParseJSON A.defaultOptions{A.rejectUnknownFields = True} value
        either (fail . T.unpack) pure (checkScopeNames scope)
        pure scope

requestedScope :: Targets -> Maybe Scope
requestedScope PublishOnly = Nothing
requestedScope WholeFleet = Just Fleet
requestedScope (Servers names) = Just (Nodes names)
requestedScope (OneProfile name node) = Just (Profile name (Just node))

validNodeName :: Text -> Bool
validNodeName = all validProfileName . T.splitOn "."

validGenerationName :: Text -> Bool
validGenerationName name = validProfileName name && "-hostenv-provider" `T.isSuffixOf` name

checkScopeNames :: Scope -> Either Text ()
checkScopeNames scope = case scope of
    Fleet -> pure ()
    Nodes names -> mapM_ server names
    Profile name expected -> do
        unless (validProfileName name && name /= "system") $
            Left ("Check the environment profile name " <> name <> " before deploying.")
        mapM_ server expected
  where
    server node = unless (validNodeName node) $
        Left ("Check the server name " <> node <> " before deploying.")

checkedTargets :: Targets -> Either Text Targets
checkedTargets targets = targets <$ mapM_ checkScopeNames (requestedScope targets)

data Service = Service {profile :: Text, url :: Text, branch :: Text} deriving (Eq, Show)
data Placement = Unchanged | Move Text Text deriving (Eq, Show)

data Plan = Plan
    { machines :: A.Object
    , environments :: KM.KeyMap A.Object
    , assignments :: KM.KeyMap Text
    , settings :: A.Object
    } deriving (Eq, Show)

readPlan :: BL.ByteString -> Either Text Plan
readPlan raw = either (Left . ("Could not read generated/plan.json. Regenerate the provider plan. " <>) . T.pack) Right $
    A.eitherDecode' raw >>= parseEither (\o -> do
        machines <- o .: "nodes"
        environments <- o .: "environments"
        assignments <- traverse (.: "node") environments
        forM_ (KM.toList assignments) $ \(name, node) ->
            unless (KM.member (K.fromText node) machines) (fail ("Missing server for " <> K.toString name))
        let settings = foldr KM.delete o ["nodes","environments","projectInputs","_tackLock","_tackManifest"]
        pure (Plan machines environments assignments settings))

field :: K.Key -> A.Object -> Maybe Text
field key o = case KM.lookup key o of
    Just (A.String value) -> Just value
    _ -> Nothing

resolveScope :: KM.KeyMap A.Object -> Scope -> Either Text Targets
resolveScope _ Fleet = Right WholeFleet
resolveScope _ scope@(Nodes names) = Servers names <$ checkScopeNames scope
resolveScope environments (Profile name expected) =
    fst <$> resolveProfile name expected (KM.lookup (K.fromText name) environments)

-- A standalone deployment only needs the chosen environment. Keep its
-- checked settings for activation and health checks.
resolveProfile :: Text -> Maybe Text -> Maybe A.Object -> Either Text (Targets, A.Object)
resolveProfile name expected definition = do
    checkScopeNames (Profile name expected)
    env <- maybe (Left ("Environment profile " <> name <>
        " is missing from generated/plan.json. Review the plan and use an existing profile name.")) Right definition
    let user = case KM.lookup "hostenv" env of
            Just (A.Object host) -> field "userName" host
            _ -> Nothing
    case field "node" env of
        Just node | validNodeName node && user == Just name -> do
            forM_ expected $ \server -> unless (node == server) $
                Left ("Environment profile " <> name <> " is assigned to " <> node <>
                    " in generated/plan.json. The expected server is " <> server <> ". Review the plan before deploying.")
            pure (OneProfile name node, env)
        _ -> Left ("The plan entry for " <> name <>
            " needs a valid node and matching account. Review generated/plan.json and regenerate the plan.")

deploymentTargets :: Plan -> Targets -> [E.Target]
deploymentTargets plan scope = case scope of
    PublishOnly -> []
    WholeFleet -> onServers (map K.toText (KM.keys plan.machines))
    Servers names -> onServers (NE.toList names)
    OneProfile name node -> [E.Target node name]
  where
    onServers names = [E.Target node "system" | node <- names] <>
        [E.Target node (K.toText name) | (name,node) <- KM.toList plan.assignments, node `elem` names]

placement :: Maybe Service -> Plan -> Plan -> Either Text Placement
placement Nothing _ _ = Right Unchanged
placement (Just service) before after = do
    let name = service.profile
        key = K.fromText name
        external reason = Left ("This change " <> reason <> " " <> name <>
            ". Stop the worker and deploy from the authorised external installation. See docs/provider-service-reference.md#disable-the-service-and-keep-its-environment.")
    source <- maybe (Left ("Restore the running service " <> name <> " in the accepted plan before deploying.")) Right (KM.lookup key before.assignments)
    destination <- maybe (external "removes the environment") Right (KM.lookup key after.assignments)
    case repository service after of
        Nothing -> external "disables the provider service in"
        Just repo -> checkRepository service repo
    pure (if source == destination then Unchanged else Move source destination)

repository :: Service -> Plan -> Maybe A.Object
repository service plan = do
    env <- KM.lookup (K.fromText service.profile) plan.environments
    A.Object repo <- KM.lookup "providerServiceRepository" env
    pure repo

checkRepository :: Service -> A.Object -> Either Text ()
checkRepository service repo =
    forM_ [("url", service.url), ("branch", service.branch)] $ \(key, configured) ->
        unless (field key repo == Just configured) $
            Left ("Cannot deploy " <> service.profile <> " because services.hostenv-provider.repository." <> K.toText key <>
                " differs between this server and the plan. Keep the configured repository URL and branch " <>
                "in the service project's .hostenv/hostenv.nix and regenerate the plan. See docs/provider-service-reference.md#move-between-servers.")

checkMoveRepository :: Service -> BL.ByteString -> Either Text ()
checkMoveRepository service raw = do
    plan <- readPlan raw
    repo <- maybe (Left ("The plan for " <> service.profile <> " is missing providerServiceRepository. " <>
        "Keep the service enabled and regenerate generated/plan.json before moving it.")) Right (repository service plan)
    checkRepository service repo

requireStationary :: Placement -> Either Text ()
requireStationary Unchanged = Right ()
requireStationary (Move source destination) =
    Left ("This change moves the environment from " <> source <> " to " <> destination <>
        ". Complete the provider service handoff before deploying the move.")

needsFleet :: Plan -> Plan -> Bool
needsFleet old new = any (\(key,node) -> KM.lookup key new.assignments /= Just node) (KM.toList old.assignments)

checkScope :: Targets -> Plan -> Plan -> Either Text ()
checkScope PublishOnly _ _ = Right ()
checkScope WholeFleet _ _ = Right ()
checkScope targets old new = do
    when (needsFleet old new) $
        Left "Moving or removing an environment needs a fleet deployment to clean up its previous server. Review the full plan before deploying."
    case targets of
        Servers nodes -> forM_ nodes $ \node ->
            unless (KM.member (K.fromText node) new.machines) $
                Left ("Server " <> node <> " is missing from the plan. Check the requested server.")
        OneProfile name node -> do
            let key = K.fromText name
                setting attr plan = KM.lookup key plan.environments >>= KM.lookup attr
                user plan = do
                    A.Object host <- setting "hostenv" plan
                    field "userName" host
                server plan = KM.lookup (K.fromText node) plan.machines
                wider reason = Left ("Cannot deploy " <> name <> " alone because " <> reason <>
                    ". Review the changes and deploy server " <> node <> ".")
            unless (all ((== Just node) . KM.lookup key . (.assignments)) [old,new]) $
                wider "the profile is missing or its expected server changed"
            unless (server old == server new && old.settings == new.settings) $
                wider "the system configuration changed"
            unless (setting "uid" old == setting "uid" new && user old == user new) $
                wider "the Unix account changed"
            unless (setting "requiredSecretFiles" old == setting "requiredSecretFiles" new) $ wider "the required secret files changed"

project :: Text -> Plan -> KM.KeyMap A.Object
project input plan = KM.filter ((== Just input) . field "providerInput") plan.environments

-- Only a project request with permission to cover the fleet may select it.
-- A later failure never changes this decision.
projectTargets :: Text -> Plan -> Plan -> Either Text Targets
projectTargets input old new = do
    let other plan = KM.filter ((/= Just input) . field "providerInput") plan.environments
        profiles = KM.keys (project input new)
        nodes = sort (nub [node | key <- profiles, Just node <- [KM.lookup key new.assignments]])
        elsewhere = foldr (KM.delete . K.fromText)
    unless (other old == other new) $
        Left ("The update for " <> input <> " changes another project's environments. Review the provider plan before deploying.")
    if needsFleet old new || elsewhere old.machines nodes /= elsewhere new.machines nodes
        then Right WholeFleet
        else case (profiles, nodes) of
            (_, []) -> Left ("Provider input " <> input <> " has no enabled environments to deploy. Check the project configuration before sending another webhook.")
            ([key], [node])
                | let target = OneProfile (K.toText key) node
                , Right () <- checkScope target old new -> Right target
            (_, n:ns) -> Right (Servers (n :| ns))

-- Both the project pin and the separate application pin affect activation.
-- A new pin alone need not change any environment field in plan.json.
data Inputs = Inputs Plan A.Object deriving (Eq, Show)

-- Only an acknowledged handoff can account for a change of service
-- placement in an older project request. All other scope checks still apply.
data CompletedMove = CompletedMove Service Text Text

afterHandoff :: CompletedMove -> Targets -> Inputs -> Inputs -> Either Text Inputs
afterHandoff (CompletedMove service source destination) targets before@(Inputs old pins) (Inputs current _) = do
    move <- placement (Just service) old current
    case move of
        Unchanged -> pure before
        Move from to -> do
            unless (source == from && destination == to) $
                Left "The service placement differs from the completed move. Check the deployment history before retrying."
            let key = K.fromText service.profile
            case targets of
                OneProfile name _ | name == service.profile ->
                    Left "The requested service account moved. Review its new placement before deploying it."
                _ -> pure ()
            -- The new endpoint of the moved service is not an input to a
            -- deployment of an unrelated profile on another server.
            let settings = if targetSettings targets old == targetSettings targets current
                    then current.settings else old.settings
            pure (Inputs old{assignments = KM.insert key destination old.assignments,settings = settings} pins)

targetSettings :: Targets -> Plan -> A.Object
targetSettings targets plan = case KM.lookup "nodeConnections" plan.settings of
    Just (A.Object connections) | not (null (nodes targets)) ->
        let used = KM.filterWithKey (\key _ -> K.toText key `elem` nodes targets) connections
        in KM.insert "nodeConnections" (A.Object used) plan.settings
    _ -> plan.settings

-- A retry pinned to an older generation may use the old activation only
-- where it still describes exactly the same accounts and server settings.
checkPinnedScope :: Targets -> Plan -> Plan -> Either Text ()
checkPinnedScope targets old current = do
    let changed = Left "The requested generation would alter the current placement or system. Review the target before retrying."
        same k = KM.lookup k old.environments == KM.lookup k current.environments
        on nodes plan = KM.filterWithKey (\k _ -> maybe False (`elem` nodes) (KM.lookup k plan.assignments)) plan.environments
    case targets of
        OneProfile name node -> do
            let key = K.fromText name
            unless (same key && KM.lookup key old.assignments == Just node && KM.lookup key current.assignments == Just node &&
                KM.lookup (K.fromText node) old.machines == KM.lookup (K.fromText node) current.machines) changed
        Servers nodes -> unless (on nodes old == on nodes current &&
            all (\n -> KM.lookup (K.fromText n) old.machines == KM.lookup (K.fromText n) current.machines) nodes) changed
        _ -> changed
    unless (targetSettings targets old == targetSettings targets current) changed

retry :: Text -> Targets -> Inputs -> Inputs -> Either Text Targets
retry = retryAgainst []

retryAgainst :: [((Text, Text), Inputs)] -> Text -> Targets -> Inputs -> Inputs -> Either Text Targets
retryAgainst confirmed input saved (Inputs original pins) (Inputs current now) = do
    let desired = project input original
        accepted = project input current
        same lock name = KM.member (K.fromText name) lock && KM.lookup (K.fromText name) lock == KM.lookup (K.fromText name) now
        samePin = same pins
        app key = "env-" <> K.toText key
        unresolved = Left ("The accepted plan no longer accounts for the requested update to " <> input <>
            ". Compare the project revisions and placements before retrying.")
    unless (samePin input && sort (KM.keys desired) == sort (KM.keys accepted) && all (samePin . app) (KM.keys desired)) unresolved
    checkScope saved original current
    case saved of
        PublishOnly -> unless (not (KM.null accepted)) unresolved
        WholeFleet -> pure ()
        OneProfile name _ -> unless (KM.keys desired == [K.fromText name]) unresolved
        Servers nodes -> do
            let affected plan = KM.filterWithKey (\key env ->
                    field "providerInput" env /= Just input && maybe False (`elem` nodes) (KM.lookup key plan.assignments)) plan.environments
                after = affected current
            unless (all (\key -> maybe False (`elem` nodes) (KM.lookup key current.assignments)) (KM.keys accepted)) unresolved
            forM_ (KM.toList (KM.union (affected original) after)) $ \(key, env) -> do
                let other = field "providerInput" env
                    baseline = KM.lookup key current.assignments >>= \node -> lookup (node, K.toText key) confirmed
                    unchanged (Inputs plan lock) = KM.lookup key plan.environments == KM.lookup key after &&
                        same lock (app key) && maybe False (same lock) other
                unless (unchanged (Inputs original pins) && all unchanged baseline) $
                    Left ("Retrying " <> input <> " would also change " <> maybe (K.toText key) id other <>
                        " on " <> T.intercalate ", " (NE.toList nodes) <> ". Review that project's outstanding deployment first.")
    pure saved

-- Only single-parent commits recorded by the installation are its own
-- pushes. An operator commit or merge requires a provider deployment.
providerChange :: Bool -> Text -> [(Text, Text)] -> Either Text (Maybe Targets)
providerChange forward changes known = do
    unless forward $
        Left "The provider branch no longer contains the last checked revision. Review the remote branch history before resuming deployments."
    let own entry = case T.words entry of
            [after, before] -> (before, after) `elem` known
            _ -> False
    pure (if all own (T.lines changes) then Nothing else Just WholeFleet)

data Publication = Confirm | Push | Superseded | Replan deriving (Eq, Show)

publication :: Targets -> Text -> Text -> Text -> Bool -> Bool -> Bool -> Either Text Publication
publication targets base proposal upstream forward included newer
    | not forward = Left "The provider branch history changed. Restore the expected branch or review the provider checkout before resuming publication."
    | proposal /= base && included = Right Confirm
    | newer = Right Superseded
    | targets == PublishOnly || upstream == base = reviewedPublication base proposal upstream
    | otherwise = Right Replan

-- A reviewed tree is valid only against its original branch tip. An
-- earlier push can be confirmed without repeating it.
reviewedPublication :: Text -> Text -> Text -> Either Text Publication
reviewedPublication base proposal upstream
    | upstream == proposal = Right Confirm
    | upstream == base = Right Push
    | otherwise = Left "The upstream branch has moved. Check the latest provider commit and prepare the change again."

-- Convert the previous queue format once at the storage boundary. A
-- registration has generation zero. A missing target list on a project
-- delivery is never a registration.
decodeRequest :: Bool -> BL.ByteString -> Either Text Targets
decodeRequest registration raw = do
    value <- either (Left . T.pack) Right (A.eitherDecode' raw)
    targets <- case value of
        -- Older workers also wrote null after a scoped deployment failed.
        -- It cannot establish that a fleet deployment was authorised.
        A.Null -> Left "The saved request does not record its original scope. Review the pending project update before authorising a fleet deployment."
        A.Array _ -> case A.fromJSON value of
            A.Success [] | registration -> Right PublishOnly
            A.Success [(node, Just name)] -> checkedTargets (OneProfile name node)
            A.Success values | all ((== Nothing) . snd) values, Just servers <- NE.nonEmpty (map fst values) -> checkedTargets (Servers servers)
            _ -> Left "Review the saved deployment targets before resuming the queue."
        _ -> either (Left . T.pack) Right (parseEither A.parseJSON value)
    unless (registration == (targets == PublishOnly)) $
        Left "The saved request type differs from the queued delivery. Check provider_publication before retrying."
    pure targets

nodes :: Targets -> [Text]
nodes (OneProfile _ node) = [node]
nodes (Servers servers) = NE.toList servers
nodes _ = []

-- A new submission can share work that was in flight when it arrived.
-- After a restart the request also owns its earlier, interrupted attempts.
-- A fleet attempt can confirm one server before another fails. Check
-- each target's confirmation in remainingTargets.
data Attempt = Attempt {ownRequest :: Bool, overlapping :: Bool}

canShare :: Attempt -> Bool
canShare a = a.ownRequest || a.overlapping

-- A local system repair can be checked against the running NixOS closure.
-- An application profile is installed before its script runs. Only a recorded
-- activation since the last pause can justify resuming at verification.
mayResume :: E.History -> E.Target -> FilePath -> Bool
mayResume history target store = case history.sinceLocalDeployment of
    Just recent | target.profileName == "system" -> M.notMember target recent
                | otherwise -> activated recent
    Nothing -> activated history.latest
  where
    activated results = case M.lookup target results of
        Just previous -> previous.pending && previous.activated && previous.generation == store
        Nothing -> False

-- Check both the current state and, for an interactive request, the work
-- eligible to satisfy this submission. Keep the evidence for its result.
remainingTargets :: FilePath -> E.History -> Maybe E.History -> [Text] -> Targets -> ([E.Target], Maybe Targets)
remainingTargets store current eligible inventory scope = case scope of
    WholeFleet -> servers inventory
    Servers names -> servers (NE.toList names)
    OneProfile name node | confirmed (E.Target node name) -> ([E.Target node name], Nothing)
    _ -> ([], Just scope)
  where
    confirmed t = E.confirmedAt current store t && all (\h -> E.confirmedAt h store t) eligible
    servers names =
        let complete node = confirmed (E.Target node "system")
            covered node = E.Target node "system" :
                [E.Target node name | Just r <- [M.lookup (E.Target node "system") current.latest], name <- r.assignments]
            confirmedNodes = filter complete names
        in if null confirmedNodes then ([], Just scope)
           else (concatMap covered confirmedNodes, Servers <$> NE.nonEmpty (filter (not . complete) names))

needsFleetDeployment :: Text -> Either E.Problem a
needsFleetDeployment reason = Left . E.Review $ reason <>
    ". This change needs a fleet deployment. Review the full plan and run an unfiltered deploy."

checkDepartures :: [Text] -> M.Map Text Text -> [(Text, Text)] -> [(Text, Text)] -> Either E.Problem ()
checkDepartures selected desired cancelled departures = forM_ departures $ \(user,node) ->
    if (user,node) `elem` cancelled && M.lookup user desired /= Just node then
        when (node `elem` selected) $ Left (E.Cancelled
            ("Skipped " <> node <> " because a cancelled move left a copy of " <> user <>
             " there. Remove the abandoned copy before retrying. See docs/provider-service-reference.md#recover-a-provider-service-handoff."))
    else needsFleetDeployment ("Found " <> user <> " on " <> node <> case M.lookup user desired of
        Nothing -> " but the plan no longer assigns it to a server"
        Just destination -> " but the plan assigns it to " <> destination)

checkHandoffs :: [(Text, Integer)] -> Text -> [(Integer,Text)] -> Either E.Problem ()
checkHandoffs identities destination markers = forM_ markers $ \(uid,source) ->
    let account = maybe ("UID " <> T.pack (show uid)) id (lookup uid [(u,n) | (n,u) <- identities])
    in needsFleetDeployment ("Found an unfinished migration of " <> account <> " from " <> source <> " to " <> destination)

-- System deployments look for old accounts on other servers. Needing
-- SSH access for inspection never grants permission to activate them.
inspectionNodes :: Targets -> [Text] -> [Text] -> [Text]
inspectionNodes PublishOnly _ _ = []
inspectionNodes (OneProfile _ node) _ _ = [node]
inspectionNodes _ inventory connections = sort (nub (inventory <> connections))

handoffNodes :: Text -> BL.ByteString -> BL.ByteString -> Either Text (Text, Text)
handoffNodes profile current proposed = do
  before <- (.assignments) <$> readPlan current
  after <- (.assignments) <$> readPlan proposed
  source <- serviceNode before
  destination <- serviceNode after
  when (source == destination) $
    Left ("The reviewed plan still places " <> profile <> " on " <> source <> ".")
  -- The destination preparation and source retirement can only handle
  -- account removals for the service being moved.
  let otherRetirements =
        [ K.toText name <> " on " <> node
        | (name, node) <- KM.toAscList before
        , name /= key
        , node == source || node == destination
        , KM.lookup name after /= Just node
        ]
  unless (null otherRetirements) $
    Left ("The plan also moves or removes " <> T.intercalate ", " otherRetirements <>
      ". Apply those changes separately, then retry the provider service move.")
  pure (source, destination)
  where
    key = K.fromText profile
    serviceNode envs = maybe (Left ("The plan names no server for the provider service environment " <> profile <> ".")) Right
      (KM.lookup key envs)

-- Git supplies the ancestry observations. Only the library decides which
-- revision may be deployed and whether an earlier request is covered.
data Revision = Proposed | Reassess deriving (Eq, Show)

deploymentRevision :: Text -> Text -> Bool -> Bool -> Bool -> Bool -> Either Text Revision
deploymentRevision input accepted selectedInHead selectedInProposal forward advanced
    | not (selectedInHead || selectedInProposal) = Left ("The selected generation at " <> accepted <>
        " diverges from the checkout. Complete the pending fleet deployment before retrying " <> input <> ".")
    | forward = Right Proposed
    | advanced = Right Reassess
    | otherwise = Left "The checkout diverged from the published deployment revision. Resolve the branch before retrying."

confirmPush :: Text -> Bool -> Either Text ()
confirmPush proposal included = unless included $
    Left ("Git did not confirm the proposed commit " <> proposal <> ". Check the provider branch before retrying.")

fleetCoverage :: Text -> Bool -> Bool -> Inputs -> Inputs -> Either Text Bool
fleetCoverage input published included requested current
    | included = True <$ retry input WholeFleet requested current
    | published = Left "The provider branch no longer contains the published project update. Review the branch history before resuming fleet deployments."
    | otherwise = Right False
