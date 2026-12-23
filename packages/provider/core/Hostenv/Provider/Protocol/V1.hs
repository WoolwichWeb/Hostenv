{-# LANGUAGE DeriveAnyClass #-}
module Hostenv.Provider.Protocol.V1 (module Hostenv.Provider.Protocol.V1, validNodeName) where

import Hostenv.Provider.Protocol.V1.Admin qualified as Admin
import Control.Monad (unless)
import Data.Aeson
import Data.Char (isHexDigit)
import Data.List.NonEmpty (NonEmpty(..))
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Generics (Generic)
import Hostenv.Provider.Reservations (validProfileName)
import Hostenv.Provider.Decision (validNodeName)
import Hostenv.Provider.Decision qualified as D

-- Only the service supplies credentials, cancelled moves and verification policy.
data Target = Fleet | Server Text | Environment Text (Maybe Text)
    deriving (Eq, Show, Generic, ToJSON)
data Task = Prepare | Preview Target | PrepareReview Target | Deploy (Maybe Text) Target | Update Bool [Text]
    deriving (Eq, Show, Generic, ToJSON)
data Command = CheckBranch | Status | Subscribe (Maybe Text) | Follow Text Int
             | Submit Text Task | StopFollowing Text | Admin Admin.Action | Watch (Maybe Text)
    deriving (Eq, Show, Generic, ToJSON)

data Request = Request {identifier :: Text, command :: Command}
    deriving (Eq, Show, Generic, ToJSON)
data Inventory = Inventory { serversInPlan :: [Text], profilesInPlan :: [(Text,Text)] }
    deriving (Eq, Show, Generic, FromJSON, ToJSON)
data Snapshot = Snapshot
    { publisher :: Text, revision :: Text, selected :: Maybe Text, prepared :: [Text]
    , checkoutRevision :: Maybe Text, inventories :: [(Text,Inventory)]
    , nodes :: [Text], profiles :: [(Text,Text)]
    , administration :: Maybe Text
    , projects :: [Text], servers :: [Text], deployments :: [Text]
    } deriving (Eq, Show, Generic, FromJSON, ToJSON)

-- Each edit replaces one record or removes it. The header carries the
-- remaining fields of a snapshot with the three collections left empty.
data Collection = Projects | Servers | Deployments deriving (Eq,Show,Generic,FromJSON,ToJSON)
data Change = Header Snapshot | Set Collection Int (Maybe Text)
    deriving (Eq, Show, Generic, FromJSON, ToJSON)
data Reply = Revision Text | Accepted | Progress Int Text | Finished Bool Text | Prepared Text | Refused Text
           | View Text Snapshot | Current Text
           | Report Admin.ProviderInfo Admin.Observation
           | Missing | Interrupted Text | AccessWithdrawn Text | Changes Text Text [Change]
    deriving (Eq, Show, Generic, FromJSON, ToJSON)
data Frame = Frame Text Reply deriving (Eq, Show, Generic, FromJSON, ToJSON)

strict :: Options
strict = defaultOptions { rejectUnknownFields = True }

scope :: Target -> D.Scope
scope Fleet = D.Fleet
scope (Server name) = D.Nodes (pure name)
scope (Environment name expected) = D.Profile name expected

targetFor :: D.Scope -> Either Text Target
targetFor requested = do
    D.checkScopeNames requested
    case requested of
        D.Fleet -> Right Fleet
        D.Nodes (name :| []) -> Right (Server name)
        D.Nodes _ -> Left "Choose one server or the whole fleet."
        D.Profile name node -> Right (Environment name node)

validGeneration :: Text -> Bool
validGeneration = D.validGenerationName

instance FromJSON Target where
    parseJSON value = do
        target <- genericParseJSON strict value
        either (fail . T.unpack) pure (D.checkScopeNames (scope target))
        pure target

instance FromJSON Task where
    parseJSON value = do
        task <- genericParseJSON strict value
        case task of
            Deploy (Just name) _ -> unless (validGeneration name)
                (fail "Use the generation identifier from preparation or status.")
            Update _ names -> unless (all validProfileName names)
                (fail "Specify project input names from the provider configuration.")
            _ -> pure ()
        pure task

instance FromJSON Command where
    parseJSON value = do
        operation <- genericParseJSON strict value
        case operation of
            StopFollowing key -> unless (validProfileName key) (fail "Supply the subscription identifier.")
            Follow key n -> unless (validProfileName key && n >= 0)
                (fail "Supply a request identifier and the last event number received.")
            Submit rev _ -> unless (T.null rev || (T.length rev `elem` [40,64] && T.all isHexDigit rev))
                (fail "Use the full provider commit identifier.")
            _ -> pure ()
        pure operation

instance FromJSON Request where
    parseJSON value = do
        request <- genericParseJSON strict value
        unless (validProfileName request.identifier && T.length request.identifier <= 128)
            (fail "Use a request identifier of up to 128 letters, digits, underscores or hyphens.")
        pure request

-- The first frame identifies the kind of session. A probe carries no credential.
data Hello = Browser Text | Workstation Text Text Text | Probe Text Text
    deriving (Generic, FromJSON, ToJSON)
