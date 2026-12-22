{-# LANGUAGE DeriveAnyClass #-}
module Hostenv.Provider.Protocol.V1 where

import Control.Monad (unless)
import Data.Aeson
import Data.Char (isHexDigit)
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Generics (Generic)
import Hostenv.Provider.Reservations (validProfileName)

-- Only the service supplies credentials, cancelled moves and verification policy.
data Target = Fleet | Server Text | Environment Text (Maybe Text)
    deriving (Eq, Show, Generic, ToJSON)
data Task = Prepare | Preview Target | Deploy (Maybe Text) Target | Update Bool [Text]
    deriving (Eq, Show, Generic, ToJSON)
data Command = CheckBranch | Status | Subscribe (Maybe Text) | Follow Text Int
             | Submit Text Task
    deriving (Eq, Show, Generic, ToJSON)

data Request = Request {identifier :: Text, command :: Command}
    deriving (Eq, Show, Generic, ToJSON)
data Inventory = Inventory { serversInPlan :: [Text], profilesInPlan :: [(Text,Text)] }
    deriving (Eq, Show, Generic, FromJSON, ToJSON)
data Snapshot = Snapshot
    { publisher :: Text, revision :: Text, selected :: Maybe Text, prepared :: [Text]
    , checkoutRevision :: Maybe Text, inventories :: [(Text,Inventory)]
    , nodes :: [Text], profiles :: [(Text,Text)]
    , projects :: [Text], servers :: [Text], deployments :: [Text]
    } deriving (Eq, Show, Generic, FromJSON, ToJSON)

data Reply = Revision Text | Accepted | Progress Int Text | Finished Bool Text | Refused Text
           | View Text Snapshot | Current Text
    deriving (Eq, Show, Generic, FromJSON, ToJSON)
data Frame = Frame Text Reply deriving (Eq, Show, Generic, FromJSON, ToJSON)

strict :: Options
strict = defaultOptions { rejectUnknownFields = True }

validNodeName :: Text -> Bool
validNodeName = all validProfileName . T.splitOn "."

instance FromJSON Target where
    parseJSON value = do
        target <- genericParseJSON strict value
        case target of
            Fleet -> pure ()
            Server name -> unless (validNodeName name) (fail "Choose a server name from status.")
            Environment name node -> unless (validProfileName name && name /= "system" && all validNodeName node)
                (fail "Choose an environment profile and its assigned server from status.")
        pure target

instance FromJSON Task where
    parseJSON value = do
        task <- genericParseJSON strict value
        case task of
            Deploy (Just name) _ -> unless (validProfileName name && "-hostenv-provider" `T.isSuffixOf` name)
                (fail "Use the generation identifier from preparation or status.")
            Update _ names -> unless (all validProfileName names)
                (fail "Specify project input names from the provider configuration.")
            _ -> pure ()
        pure task

instance FromJSON Command where
    parseJSON value = do
        operation <- genericParseJSON strict value
        case operation of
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
