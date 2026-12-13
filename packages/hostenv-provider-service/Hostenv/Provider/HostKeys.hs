{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PackageImports #-}

module Hostenv.Provider.HostKeys
  ( HostKey(..)
  , Connection(..)
  , planConnections
  , sshArgs
  , NodeTrust(..)
  , DeploymentIdentity(..)
  , deploymentIdentity
  , defaultIdentityPath
  , managedIdentityDir
  , ensureDeploymentIdentity
  , generateDeploymentIdentity
  , keyFingerprints
  , checkHostKeys
  , fleetHostKeysToApprove
  , trustHostKey
  , sshDeploymentsWaiting
  , resumeSshDeployments
  , isHostKeyFailure
  ) where

import Control.Concurrent.Async (mapConcurrently)
import Control.Monad (filterM, forM, unless, when)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT, throwE)
import Control.Monad.Trans.Class (lift)
import "cryptonite" Crypto.Hash (Digest, SHA256, hash)
import qualified Data.Aeson as A
import qualified Data.ByteString.Lazy as BL
import qualified Data.Aeson.Key as K
import qualified Data.Aeson.KeyMap as KM
import Data.Int (Int64)
import Data.Aeson.Types (Parser, parseEither)
import qualified "memory" Data.ByteArray.Encoding as BAE
import qualified Data.ByteString as BS
import Data.Char (isAsciiLower, isAsciiUpper, isDigit)
import Data.List (nub, sort)
import Data.List.NonEmpty (NonEmpty)
import qualified Data.List.NonEmpty as NE
import Data.Maybe (fromMaybe, isNothing)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Data.Text.IO as TIO
import Database.PostgreSQL.Simple (Only(..), execute, execute_, query, query_)
import System.Directory (createDirectoryIfMissing, createFileLink, doesFileExist, getHomeDirectory, getSymbolicLinkTarget, pathIsSymbolicLink, renameDirectory)
import System.Environment (lookupEnv)
import System.Exit (ExitCode(..))
import System.FilePath ((</>), isAbsolute, takeDirectory)
import System.IO (stderr)
import System.IO.Error (catchIOError, isDoesNotExistError, tryIOError)
import System.IO.Temp (withTempDirectory)
import System.Posix.Files (getSymbolicLinkStatus, setFileMode)
import System.Timeout (timeout)
import Text.Read (readMaybe)

import Hostenv.Provider.Command (commandErrorText, runCommand)
import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), appWorkDir)
import Hostenv.Provider.DB (withDb)
import Hostenv.Provider.Repo (writePrivateFile)
import Hostenv.Provider.Service (CommandError(..), CommandOutput(..), CommandSpec(..), WebhookConfig(..))


data Connection = Connection
  { node :: Text
  , destination :: Text
  , sshOpts :: [Text]
  } deriving (Eq)

data HostKey = HostKey
  { algorithm :: Text
  , encoded :: Text
  , fingerprint :: Text
  } deriving (Eq)

data NodeTrust
  = Connected Text
  | ReviewKey Text Text [HostKey] (NonEmpty HostKey)
  | ConnectionProblem Text Text

instance A.FromJSON Connection where
  parseJSON = A.withObject "node connection" $ \o ->
    Connection "" <$> o A..: "hostname" <*> o A..:? "sshOpts" A..!= []

readConnections :: Bool -> AppConfig -> IO (Either Text [Connection])
readConnections includeDiscovery cfg = do
  result <- A.eitherDecodeFileStrict' cfg.appWebhookConfig.whPlanPath
  pure $ either (Left . ("Could not read deployment connections from generated/plan.json. " <>) . T.pack) Right $
    result >>= parseEither (planConnections includeDiscovery)

planConnections :: Bool -> A.Value -> Parser [Connection]
planConnections includeDiscovery = A.withObject "deployment plan" $ \o -> do
  hostname <- o A..: "hostenvHostname"
  user <- o A..:? "deployUser" A..!= "deploy"
  nodes <- o A..: "nodes" :: Parser A.Object
  connections <- o A..:? "nodeConnections" A..!= KM.empty
  let discovery = if includeDiscovery then KM.keys connections else []
  forM (sort (nub (KM.keys nodes <> discovery))) $ \key -> do
    let name = K.toText key
    conn <- traverse A.parseJSON (KM.lookup key connections)
    let connection = fromMaybe (Connection name (name <> "." <> hostname) []) conn
    pure connection { node = name, destination = user <> "@" <> connection.destination }

-- Save the exact connections that need approval while the proposed worktree
-- is available. The SSH page can review them without checking out the plan.
fleetHostKeysToApprove :: AppConfig -> IO (Either Text (Maybe Text))
fleetHostKeysToApprove cfg = runExceptT $ do
  connections <- ExceptT (readConnections True cfg)
  pending <- lift $ mapConcurrently (\conn -> do
    result <- ssh cfg conn []
    pure [ (conn.node, conn.destination, conn.sshOpts)
         | Left err <- [result], isHostKeyFailure (err.errStdout <> err.errStderr) ]) connections
  pure $ case concat pending of
    [] -> Nothing
    targets -> Just (TE.decodeUtf8 (BL.toStrict (A.encode targets)))

pendingFleetConnections :: AppConfig -> IO (Either Text [Connection])
pendingFleetConnections cfg = withDb cfg $ \conn -> do
  let repo = cfg.appRepository
  rows <- query conn "SELECT pending_ssh::text FROM provider_branch_deployment WHERE (provider_url, provider_branch) = (?, ?) AND pending_ssh IS NOT NULL" (repo.url, repo.branch)
  pure $ case rows of
    [Only raw] -> decodePendingConnections raw
    _ -> Right []

decodePendingConnections :: Text -> Either Text [Connection]
decodePendingConnections raw =
  either (Left . ("Could not read the pending SSH connections. " <>) . T.pack)
    (Right . map (\(name, target, opts) -> Connection name target opts)) (A.eitherDecodeStrict' (TE.encodeUtf8 raw))

pendingProjectConnections :: AppConfig -> IO (Either Text [(Int64, Maybe [Connection])])
pendingProjectConnections cfg = withDb cfg $ \conn -> do
  rows <- query_ conn "SELECT id, pending_ssh::text FROM webhook_events WHERE waiting_for_host_key"
  pure $ traverse (\(eventId, raw) -> (,) eventId <$> traverse decodePendingConnections raw) rows

reviewConnections :: AppConfig -> IO (Either Text [(Bool, Connection)])
reviewConnections cfg = do
  current <- readConnections False cfg
  pending <- pendingFleetConnections cfg
  projects <- pendingProjectConnections cfg
  pure $ do
    fleetTargets <- pending
    projectTargets <- concatMap (fromMaybe [] . snd) <$> projects
    let targets = nub (fleetTargets <> projectTargets)
    if null targets then map (\conn -> (False, conn)) <$> current
    else pure (map (\conn -> (True, conn)) targets <> [(False, conn) | conn <- either (const []) id current, conn `notElem` targets])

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

checkHostKeys :: AppConfig -> IO (Either Text [(Bool, NodeTrust)])
checkHostKeys cfg = do
  result <- reviewConnections cfg
  traverse (mapConcurrently (\(pending, conn) -> do
    status <- checkConnection cfg conn
    pure (pending, status))) result

checkConnection :: AppConfig -> Connection -> IO NodeTrust
checkConnection cfg conn = do
  result <- ssh cfg conn []
  case result of
    Right _ -> pure (Connected conn.node)
    Left err
      | isHostKeyFailure (err.errStdout <> err.errStderr) -> do
          keys <- inspectKeys cfg conn (hostKeyChanged (err.errStdout <> err.errStderr))
          pure $ either (ConnectionProblem conn.node) (\(address, old, offered) -> ReviewKey conn.node address old offered) keys
      | otherwise -> pure (ConnectionProblem conn.node (commandErrorText err))

knownHostsPath :: IO FilePath
knownHostsPath = (</> ".ssh/known_hosts") <$> getHomeDirectory

readKnownHosts :: FilePath -> IO Text
readKnownHosts path = do
  exists <- doesFileExist path
  if exists then TIO.readFile path else pure ""

inspectKeys :: AppConfig -> Connection -> Bool -> IO (Either Text (Text, [HostKey], NonEmpty HostKey))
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
            preferred = orderHostKeys output.outStdout offered
        if length old /= length knownLines
          then Left "This host matches a hashed, shared or annotated SSH entry. Review that entry in the service account's known_hosts file."
          else if changed && null old
            then Left "OpenSSH reports a changed host key outside the service account’s managed entries. Verify the replacement and update the existing SSH entry."
          else if null offered || any (`elem` old) offered
            then Left "SSH could not verify this connection. Check the service account's SSH settings and any system-wide host keys."
            else case NE.nonEmpty preferred of
              Nothing -> Left "None of the scanned host keys match the deployment connection’s HostKeyAlgorithms. Compare the node’s host keys with the service account’s SSH settings before retrying."
              Just keys -> Right (address, old, keys)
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
    setting key = lookup key (sshSettings settings)
    firstWord value = case T.words value of
      first:_ -> Just first
      [] -> Nothing
    addressChar c = isAsciiLower c || isAsciiUpper c || isDigit c || c `elem` (".-_:%" :: String)

sshSettings :: Text -> [(Text, Text)]
sshSettings output =
  [(name, T.strip rest) | line <- T.lines output, let (name, rest) = T.breakOn " " line]

orderHostKeys :: Text -> [HostKey] -> [HostKey]
orderHostKeys settings offered = nub
  [ key
  | signature <- T.splitOn "," algorithms
  , key <- offered
  , key.algorithm == keyType signature
  ]
  where
    algorithms = fromMaybe "" (lookup "hostkeyalgorithms" (sshSettings settings))
    -- RSA keys are stored as ssh-rsa even when SSH uses an RSA SHA-2 signature.
    keyType signature
      | signature `elem` ["rsa-sha2-512", "rsa-sha2-256"] = "ssh-rsa"
      | otherwise = signature

data DeploymentIdentity
  = GenerateIdentity
  | ExistingIdentity
  | ManagedIdentity Text
  deriving (Eq)

deploymentIdentity :: AppConfig -> IO (Either Text DeploymentIdentity)
deploymentIdentity cfg = identityIO $ runExceptT $ do
  home <- lift getHomeDirectory
  let entry = defaultIdentityPath home
      key = managedIdentityDir cfg </> "id_ed25519"
  linked <- lift $ do
    exists <- entryExists entry
    symbolic <- if exists then pathIsSymbolicLink entry else pure False
    if symbolic then (== key) <$> getSymbolicLinkTarget entry else pure False
  if linked
    then ManagedIdentity <$> ExceptT (readPublicIdentity key)
    else do
      nodes <- ExceptT (readConnections False cfg)
      when (null nodes) $
        throwE "Generate the provider plan with at least one deployment node before setting up a deployment key."
      settings <- ExceptT $
        traverse parseSettings <$> mapConcurrently (\node -> ssh cfg node ["-G"]) nodes
      existing <- lift (hasDeploymentIdentity cfg home entry settings)
      if existing
        then pure ExistingIdentity
        else if all (elem entry . identityFiles cfg home) settings
          then pure GenerateIdentity
          else throwE "The deployment nodes use custom SSH identity settings. Configure a deployment identity in the service account’s SSH configuration."
  where
    parseSettings = either (Left . commandErrorText) (Right . sshSettings . (.outStdout))

defaultIdentityPath :: FilePath -> FilePath
defaultIdentityPath home = home </> ".ssh/id_ed25519"

managedIdentityDir :: AppConfig -> FilePath
managedIdentityDir cfg = takeDirectory cfg.appGitConfigPath </> "deployment-ssh"

entryExists :: FilePath -> IO Bool
entryExists path = (True <$ getSymbolicLinkStatus path) `catchIOError` \err ->
  if isDoesNotExistError err then pure False else ioError err

identityFiles :: AppConfig -> FilePath -> [(Text, Text)] -> [FilePath]
identityFiles cfg home settings =
  [ expand path | ("identityfile", path) <- settings, path /= "none" ]
  where
    expand path = case T.stripPrefix "~/" path of
      Just relative -> home </> T.unpack relative
      Nothing | isAbsolute (T.unpack path) -> T.unpack path
              | otherwise -> appWorkDir cfg </> T.unpack path

hasDeploymentIdentity :: AppConfig -> FilePath -> FilePath -> [[(Text, Text)]] -> IO Bool
hasDeploymentIdentity cfg home entry settings = do
  agent <- lookupEnv "SSH_AUTH_SOCK"
  let hasAgent node = case lookup "identityagent" node of
        Just "none" -> False
        Nothing -> maybe False (not . null) agent
        Just _ -> True
      files = nub (entry : (entry <> ".pub") : concatMap (identityFiles cfg home) settings)
  if any hasAgent settings || any (elem '%') files
    then pure True
    else or <$> traverse entryExists files

readPublicIdentity :: FilePath -> IO (Either Text Text)
readPublicIdentity key = do
  exists <- doesFileExist key
  publicExists <- doesFileExist (key <> ".pub")
  if exists && publicExists then do
    raw <- TIO.readFile (key <> ".pub")
    pure $ case T.words raw of
      kind : encoded : _
        | kind == "ssh-ed25519", Just _ <- parseKey kind encoded ->
          Right (T.unwords [kind, encoded, "hostenv-provider"])
      _ -> damaged
  else pure damaged
  where
    damaged = Left "The service’s deployment key is incomplete. Restore the private key and its public key in the service state directory."

ensureDeploymentIdentity :: AppConfig -> IO (Either Text ())
ensureDeploymentIdentity cfg = runExceptT $ do
  status <- ExceptT (deploymentIdentity cfg)
  when (status == GenerateIdentity) (ExceptT (generateDeploymentIdentity cfg))

generateDeploymentIdentity :: AppConfig -> IO (Either Text ())
generateDeploymentIdentity cfg = identityIO $ runExceptT $ do
  status <- ExceptT (deploymentIdentity cfg)
  case status of
    ExistingIdentity -> throwE "The service account already has an SSH identity. Configure its public key on the deployment nodes."
    ManagedIdentity _ -> pure ()
    GenerateIdentity -> do
      home <- lift getHomeDirectory
      let entry = defaultIdentityPath home
          directory = managedIdentityDir cfg
          key = directory </> "id_ed25519"
      lift (createDirectoryIfMissing True (takeDirectory directory))
      stored <- lift (entryExists directory)
      unless stored $ ExceptT $
        withTempDirectory (takeDirectory directory) ".deployment-ssh-" $ \staging -> runExceptT $ do
          let stagedKey = staging </> "id_ed25519"
          _ <- ExceptT $ fmap (either (Left . commandErrorText) Right) $
            runCommand cfg (CommandSpec "ssh-keygen" ["-q", "-t", "ed25519", "-N", "", "-C", "hostenv-provider", "-f", T.pack stagedKey] (appWorkDir cfg))
          lift $ do
            setFileMode staging 0o700
            setFileMode stagedKey 0o600
            renameDirectory staging directory
      _ <- ExceptT (readPublicIdentity key)
      lift $ do
        let sshDirectory = takeDirectory entry
        present <- entryExists sshDirectory
        unless present $ do
          createDirectoryIfMissing True sshDirectory
          setFileMode sshDirectory 0o700
        -- OpenSSH and deploy-rs share the service account's default identity.
        -- Creation is exclusive, even if an administrator added a key meanwhile.
        createFileLink key entry

identityIO :: IO (Either Text a) -> IO (Either Text a)
identityIO action =
  either (Left . ("Could not set up the deployment SSH identity. " <>) . T.pack . show) id <$> tryIOError action

parseKey :: Text -> Text -> Maybe HostKey
parseKey kind raw = do
  bytes <- either (const Nothing) Just (BAE.convertFromBase BAE.Base64 (TE.encodeUtf8 raw) :: Either String BS.ByteString)
  if BS.null bytes || not (kind `elem` ["ssh-ed25519", "ssh-rsa", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521"])
    then Nothing
    else
      let digest = BAE.convertToBase BAE.Base64 (hash bytes :: Digest SHA256)
      in Just (HostKey kind raw ("SHA256:" <> T.dropWhileEnd (== '=') (TE.decodeUtf8 digest)))

trustHostKey :: AppConfig -> Text -> Text -> Text -> Text -> IO (Either Text ())
trustHostKey cfg name reviewedAddress previous fingerprint = runExceptT $ do
  connections <- ExceptT (reviewConnections cfg)
  case [conn | (_, conn) <- connections, conn.node == name] of
    [] -> throwE "Hostenv could not find this server in the deployment plan. Open SSH host keys again to see which servers need approval."
    candidates -> do
      statuses <- lift (mapConcurrently (checkConnection cfg) candidates)
      case nub [(old, key) | ReviewKey _ address old offered <- statuses, address == reviewedAddress
                            , previous == keyFingerprints old, key <- NE.toList offered, key.fingerprint == fingerprint] of
        [(old, key)] -> lift $ do
          path <- knownHostsPath
          linesBefore <- T.lines <$> readKnownHosts path
          let oldEntry line = case T.words line of
                [host, kind, raw] -> host == reviewedAddress && any (\k -> k.algorithm == kind && k.encoded == raw) old
                _ -> False
              line = T.unwords [reviewedAddress, key.algorithm, key.encoded]
          writePrivateFile path (T.unlines (filter (not . oldEntry) linesBefore <> [line]))
          TIO.hPutStrLn stderr ("Approved SSH host key for " <> name <> " (" <> reviewedAddress <> ") " <> fingerprint <> ".")
        _ -> throwE "The SSH keys changed since you opened this page. Review the current fingerprints before approving a key."

keyFingerprints :: [HostKey] -> Text
keyFingerprints = T.unwords . sort . map (.fingerprint)

projectDeploymentsWaiting :: AppConfig -> IO Bool
projectDeploymentsWaiting cfg = withDb cfg $ \conn -> do
  rows <- query_ conn "SELECT EXISTS (SELECT FROM webhook_events WHERE waiting_for_host_key)"
  pure (rows == [Only True])

sshDeploymentsWaiting :: AppConfig -> IO Bool
sshDeploymentsWaiting cfg = do
  projects <- projectDeploymentsWaiting cfg
  withDb cfg $ \conn -> do
    let repo = cfg.appRepository
    rows <- query conn "SELECT EXISTS (SELECT FROM provider_branch_deployment WHERE (provider_url, provider_branch) = (?, ?) AND pending_ssh IS NOT NULL)" (repo.url, repo.branch)
    pure (projects || rows == [Only True])

resumeSshDeployments :: AppConfig -> IO (Either Text Int)
resumeSshDeployments cfg = runExceptT $ do
  pending <- ExceptT (pendingFleetConnections cfg)
  projects <- ExceptT (pendingProjectConnections cfg)
  fleetBlocked <- lift (unreachable pending)
  current <- if any (isNothing . snd) projects || (null pending && null projects)
    then ExceptT (readConnections False cfg) >>= lift . unreachable
    else pure []
  projectChecks <- lift $ forM projects $ \(eventId, connections) -> do
    blocked <- maybe (pure current) unreachable connections
    pure (eventId, blocked)
  resumed <- lift $ withDb cfg $ \conn -> do
    let repo = cfg.appRepository
    fleet <- if not (null pending) && null fleetBlocked
      then
        execute conn "UPDATE provider_branch_deployment SET retry_at = now(), pending_ssh = NULL, status = 'Fleet deployment queued', details = '' WHERE (provider_url, provider_branch) = (?, ?) AND pending_ssh IS NOT NULL"
          (repo.url, repo.branch)
      else pure 0
    readyProjects <- forM [eventId | (eventId, []) <- projectChecks] $ \eventId ->
      execute conn "UPDATE webhook_events SET available_at = now(), waiting_for_host_key = false, pending_ssh = NULL WHERE id = ? AND waiting_for_host_key"
        (Only eventId)
    pure (fleet + sum readyProjects)
  if null (fleetBlocked <> current <> concatMap snd projectChecks)
    then pure (fromIntegral resumed)
    else throwE "Hostenv still cannot sign in to some servers. Check the SSH errors below."
  where
    unreachable = filterM (fmap (either (const True) (const False)) . (\conn -> ssh cfg conn []))
