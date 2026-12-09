{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PackageImports #-}

module Hostenv.Provider.HostKeys
  ( HostKey(..)
  , NodeTrust(..)
  , keyFingerprints
  , checkHostKeys
  , trustHostKey
  , sshDeploymentsWaiting
  , resumeSshDeployments
  , isHostKeyFailure
  ) where

import Control.Concurrent.Async (mapConcurrently)
import Control.Monad (forM)
import "cryptonite" Crypto.Hash (Digest, SHA256, hash)
import qualified Data.Aeson as A
import qualified Data.Aeson.Key as K
import qualified Data.Aeson.KeyMap as KM
import Data.Aeson.Types (Parser)
import qualified "memory" Data.ByteArray.Encoding as BAE
import qualified Data.ByteString as BS
import Data.Char (isAsciiLower, isAsciiUpper, isDigit)
import Data.List (nub, sort)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Data.Text.IO as TIO
import Database.PostgreSQL.Simple (Only(..), execute_, query_)
import System.Directory (doesFileExist, getHomeDirectory)
import System.Exit (ExitCode(..))
import System.FilePath ((</>))
import System.IO (stderr)
import System.Timeout (timeout)
import Text.Read (readMaybe)

import Hostenv.Provider.Command (commandErrorText, runCommand)
import Hostenv.Provider.Config (AppConfig(..), appWorkDir)
import Hostenv.Provider.DB (withDb)
import Hostenv.Provider.Repo (writePrivateFile)
import Hostenv.Provider.Service (CommandError(..), CommandOutput(..), CommandSpec(..), WebhookConfig(..))


data Connection = Connection
  { node :: Text
  , destination :: Text
  , sshOpts :: [Text]
  }

data HostKey = HostKey
  { algorithm :: Text
  , encoded :: Text
  , fingerprint :: Text
  } deriving (Eq)

data NodeTrust
  = Connected Text
  | ReviewKey Text Text [HostKey] [HostKey]
  | ConnectionProblem Text Text

instance A.FromJSON Connection where
  parseJSON = A.withObject "node connection" $ \o ->
    Connection "" <$> o A..: "hostname" <*> o A..:? "sshOpts" A..!= []

readConnections :: AppConfig -> IO (Either Text [Connection])
readConnections cfg = do
  result <- A.eitherDecodeFileStrict' cfg.appWebhookConfig.whPlanPath
  pure $ either (Left . ("Could not read deployment connections from generated/plan.json. " <>) . T.pack) (\(Connections nodes) -> Right nodes) result

newtype Connections = Connections [Connection]

instance A.FromJSON Connections where
  parseJSON = A.withObject "deployment plan" $ \o -> do
    hostname <- o A..: "hostenvHostname"
    user <- o A..:? "deployUser" A..!= "deploy"
    nodes <- o A..: "nodes" :: Parser A.Object
    connections <- o A..:? "nodeConnections" A..!= KM.empty
    Connections <$> forM (sort (KM.keys nodes)) (\key -> do
      let name = K.toText key
      conn <- traverse A.parseJSON (KM.lookup key connections)
      let connection = fromMaybe (Connection name (name <> "." <> hostname) []) conn
      pure connection { node = name, destination = user <> "@" <> connection.destination })

sshArgs :: Connection -> [Text]
sshArgs conn = ["-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "UpdateHostKeys=no", "-o", "ConnectTimeout=4"]
  <> conn.sshOpts <> ["--", conn.destination]

ssh :: AppConfig -> Connection -> [Text] -> IO (Either CommandError CommandOutput)
ssh cfg conn args = do
  let spec = CommandSpec "ssh" (args <> sshArgs conn <> if null args then ["true"] else []) (appWorkDir cfg)
  result <- timeout 8000000 (runCommand cfg spec)
  pure (fromMaybe (Left (CommandError spec (ExitFailure 1) "" "SSH did not respond in time.")) result)

isHostKeyFailure :: Text -> Bool
isHostKeyFailure message = "Host key verification failed" `T.isInfixOf` message
  || hostKeyChanged message

hostKeyChanged :: Text -> Bool
hostKeyChanged = T.isInfixOf "REMOTE HOST IDENTIFICATION HAS CHANGED"

checkHostKeys :: AppConfig -> IO (Either Text [NodeTrust])
checkHostKeys cfg = do
  result <- readConnections cfg
  traverse (mapConcurrently (checkConnection cfg)) result

checkConnection :: AppConfig -> Connection -> IO NodeTrust
checkConnection cfg conn = do
  result <- ssh cfg conn []
  case result of
    Right _ -> pure (Connected conn.node)
    Left err
      | isHostKeyFailure err.errStderr -> do
          keys <- inspectKeys cfg conn (hostKeyChanged err.errStderr)
          pure $ either (ConnectionProblem conn.node) (\(address, old, offered) -> ReviewKey conn.node address old offered) keys
      | otherwise -> pure (ConnectionProblem conn.node (commandErrorText err))

knownHostsPath :: IO FilePath
knownHostsPath = (</> ".ssh/known_hosts") <$> getHomeDirectory

readKnownHosts :: FilePath -> IO Text
readKnownHosts path = do
  exists <- doesFileExist path
  if exists then TIO.readFile path else pure ""

inspectKeys :: AppConfig -> Connection -> Bool -> IO (Either Text (Text, [HostKey], [HostKey]))
inspectKeys cfg conn changed = do
  settings <- ssh cfg conn ["-G"]
  path <- knownHostsPath
  case settings of
    Right output | Just (host, port, address) <- directConnection path output.outStdout -> do
      found <- runCommand cfg (CommandSpec "ssh-keyscan" ["-T", "4", "-p", port, host] (appWorkDir cfg))
      current <- readKnownHosts path
      matches <- if T.null current then pure (Right "") else do
        result <- runCommand cfg (CommandSpec "ssh-keygen" ["-F", address, "-f", T.pack path] (appWorkDir cfg))
        pure $ case result of
          Right match -> Right match.outStdout
          Left err | T.null err.errStderr && T.null err.errStdout -> Right ""
          Left err -> Left (commandErrorText err)
      pure $ do
        scan <- either (Left . commandErrorText) Right found
        matched <- matches
        let knownLines = filter (not . T.isPrefixOf "#") (T.lines matched)
            old = [key | line <- knownLines, [name, kind, raw] <- [T.words line], name == address, Just key <- [parseKey kind raw]]
            offered = nub [key | line <- T.lines scan.outStdout, [_, kind, raw] <- [T.words line], Just key <- [parseKey kind raw]]
        if length old /= length knownLines
          then Left "This host matches a hashed, shared or annotated SSH entry. Review that entry in the service account's known_hosts file."
          else if changed && null old
            then Left "OpenSSH reports a changed host key outside the service account’s managed entries. Verify the replacement and update the existing SSH entry."
          else if null offered || any (`elem` old) offered
            then Left "SSH could not verify this connection. Check the service account's SSH settings and any system-wide host keys."
            else Right (address, old, offered)
    Right _ -> pure (Left "This SSH connection uses a proxy, a custom host-key file or an unsupported address. Configure its host key for the service account.")
    Left err -> pure (Left (commandErrorText err))

directConnection :: FilePath -> Text -> Maybe (Text, Text, Text)
directConnection path settings = do
  host <- setting "hostname"
  port <- setting "port"
  number <- readMaybe (T.unpack port) :: Maybe Int
  files <- setting "userknownhostsfile"
  let alias = setting "hostkeyalias"
      valid value = not (T.null value) && not (T.isPrefixOf "-" value) && T.all addressChar value
      address = fromMaybe (if number == 22 then host else "[" <> host <> "]:" <> port) alias
  if valid host && maybe True valid alias && number > 0 && number <= 65535
     && maybe False (`elem` ["~/.ssh/known_hosts", T.pack path]) (firstWord files)
     && all (\key -> maybe True (== "none") (setting key)) ["proxycommand", "proxyjump"]
    then Just (host, port, address) else Nothing
  where
    setting key = lookup key [(name, T.strip rest) | line <- T.lines settings, let (name, rest) = T.breakOn " " line]
    firstWord value = case T.words value of
      first:_ -> Just first
      [] -> Nothing
    addressChar c = isAsciiLower c || isAsciiUpper c || isDigit c || c `elem` (".-_:%" :: String)

parseKey :: Text -> Text -> Maybe HostKey
parseKey kind raw = do
  bytes <- either (const Nothing) Just (BAE.convertFromBase BAE.Base64 (TE.encodeUtf8 raw) :: Either String BS.ByteString)
  if BS.null bytes || not (kind `elem` ["ssh-ed25519", "ssh-rsa", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521"])
    then Nothing
    else
      let digest = BAE.convertToBase BAE.Base64 (hash bytes :: Digest SHA256)
      in Just (HostKey kind raw ("SHA256:" <> T.dropWhileEnd (== '=') (TE.decodeUtf8 digest)))

trustHostKey :: AppConfig -> Text -> Text -> Text -> Text -> IO (Either Text ())
trustHostKey cfg name reviewedAddress previous fingerprint = do
  nodes <- readConnections cfg
  case nodes of
    Left reason -> pure (Left reason)
    Right connections -> case filter ((== name) . (.node)) connections of
      [conn] -> do
        status <- checkConnection cfg conn
        case status of
          ReviewKey _ address old offered
            | address == reviewedAddress, previous == keyFingerprints old
            , [key] <- filter ((== fingerprint) . (.fingerprint)) offered -> do
                path <- knownHostsPath
                linesBefore <- T.lines <$> readKnownHosts path
                let oldEntry line = case T.words line of
                      [host, kind, raw] -> host == address && any (\k -> k.algorithm == kind && k.encoded == raw) old
                      _ -> False
                    line = T.unwords [address, key.algorithm, key.encoded]
                writePrivateFile path (T.unlines (filter (not . oldEntry) linesBefore <> [line]))
                TIO.hPutStrLn stderr ("Approved SSH host key for " <> name <> " (" <> address <> ") " <> fingerprint <> ".")
                pure (Right ())
          _ -> pure (Left "The SSH keys changed since you opened this page. Review the current fingerprints before approving a key.")
      _ -> pure (Left "This deployment node is no longer in the plan.")

keyFingerprints :: [HostKey] -> Text
keyFingerprints = T.unwords . sort . map (.fingerprint)

sshDeploymentsWaiting :: AppConfig -> IO Bool
sshDeploymentsWaiting cfg = withDb cfg $ \conn -> do
  rows <- query_ conn "SELECT EXISTS (SELECT FROM webhook_events WHERE waiting_for_host_key)"
  pure (rows == [Only True])

resumeSshDeployments :: AppConfig -> IO (Either Text Int)
resumeSshDeployments cfg = do
  status <- checkHostKeys cfg
  case status of
    Left reason -> pure (Left reason)
    Right results | all connected results -> Right . fromIntegral <$> withDb cfg (\conn ->
      execute_ conn "UPDATE webhook_events SET available_at = now(), waiting_for_host_key = false WHERE waiting_for_host_key")
    Right _ -> pure (Left "The queue is waiting for SSH access. Check the nodes below.")
  where
    connected (Connected _) = True
    connected _ = False
