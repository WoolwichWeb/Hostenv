module Hostenv.UI.Common where

import Data.Text (Text)
import Data.Text qualified as T
import Hostenv.Provider.Protocol.V1.Admin hiding (Action(..), Observation(..), ServerResult(..))
import Hostenv.Provider.Protocol.V1.Projects
import Hostenv.UI.State

uiPath :: Context -> Text -> Text
uiPath cfg path = case (cfg.appUiBasePath, path) of
    ("/", _) -> path
    (base, "/") -> base
    (base, _) | Just fragment <- T.stripPrefix "/#" path -> base <> "#" <> fragment
              | Just query <- T.stripPrefix "/?" path -> base <> "?" <> query
              | otherwise -> base <> path

serverId :: Server -> Text
serverId server = server.connection.identity

keyConnection :: ServerKey -> Connection
keyConnection key = Connection key.node key.destination (T.concat key.sshOpts)

currentKeys :: RepositoryStatus -> [(Connection, KeyState)]
currentKeys status = case status.result of
  Latest comparison -> [(keyConnection key, key.state) | key <- comparison.keys]
  _ -> []

allConnected :: Access -> Bool
allConnected access = not (null access.servers) && all connected access.servers
  where
    connected (Server _ _ Connected _) = True
    connected _ = False

deploymentReady :: Access -> Waiting -> Bool
deploymentReady access job = access.queueOpen && not (null job.required) &&
  all (\target -> any (connected target) access.servers) job.required
  where
    connected target (Server conn _ Connected _) = target == conn
    connected _ _ = False
