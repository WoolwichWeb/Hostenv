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

-- A queued request always says what it may activate. An unknown tag or
-- an empty server selection cannot turn into a fleet request.
data Targets = PublishOnly | WholeFleet | Servers (NonEmpty Text) | OneProfile Text Text
    deriving (Eq, Show, Generic)
instance A.ToJSON Targets
instance A.FromJSON Targets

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
            A.Success [(node, Just name)] -> Right (OneProfile name node)
            A.Success values | all ((== Nothing) . snd) values, Just servers <- NE.nonEmpty (map fst values) -> Right (Servers servers)
            _ -> Left "Review the saved deployment targets before resuming the queue."
        _ -> either (Left . T.pack) Right (parseEither A.parseJSON value)
    let valid name = not (T.null (T.strip name)) && not (T.any (`elem` ("/\\\0" :: String)) name)
    unless (all valid (nodes targets) && case targets of
        OneProfile name _ -> valid name && name /= "system"
        _ -> True) $
        Left "The saved request has an invalid profile or server name. Check provider_publication before retrying."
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
