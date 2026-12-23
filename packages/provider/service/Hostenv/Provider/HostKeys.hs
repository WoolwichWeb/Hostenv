{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PackageImports #-}

module Hostenv.Provider.HostKeys
  ( HostKey(..)
  , Connection(..)
  , planConnections
  , proposalConnections
  , sshArgs
  , NodeTrust(..)
  , DeploymentIdentity(..)
  , deploymentIdentity
  , defaultIdentityPath
  , managedIdentityDir
  , ensureDeploymentIdentity
  , generateDeploymentIdentity
  , Server(..)
  , Waiting(..)
  , Access(..)
  , Monitor
  , newMonitor
  , monitorAccess
  , checkAccess
  , observedAccess
  , projectAccess
  , cachedAccess
  , serverId
  , connectionId
  , reviewId
  , deploymentReady
  , allConnected
  , projectHostKeysToApprove
  , fleetHostKeysToApprove
  , Comparison(..)
  , trustHostKey
  , resumeSshDeployments
  , isHostKeyFailure
  ) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.MVar (MVar, modifyMVar, newMVar)
import Control.Exception (SomeAsyncException, fromException, tryJust)
import Control.Concurrent.Async (mapConcurrently)
import Control.Monad (forM, forM_, forever, unless, void, when)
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
import Data.Maybe (fromMaybe, isJust)
import Data.Time (UTCTime, getCurrentTime)
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Data.Text.IO as TIO
import Database.PostgreSQL.Simple.Types (PGArray(..))
import Database.PostgreSQL.Simple (In(..), Only(..), execute, executeMany, query, query_, withTransaction)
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

import qualified Hostenv.Provider.Decision as D
import qualified Hostenv.Provider.DeployVerification as Verify
import Hostenv.Provider.Command (commandErrorText, runCommand)
import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), appWorkDir)
import Hostenv.Provider.DB (withDb, queueIsOpen)
import Hostenv.Provider.Fingerprint (validReview, matchesConsole)
import Hostenv.Provider.Util (serviceFailure)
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
  = Connected
  | NeedsReview Bool
  | ReviewKey Text [HostKey] (NonEmpty HostKey)
  | Refused Text
  | ConnectionProblem Text

data Server = Server
  { connection :: Connection
  , address :: Text
  , trust :: NodeTrust
  , lastSuccess :: Maybe UTCTime
  , endpoint :: Maybe (Text,Text)
  , holds :: [Text]
  }

data Waiting = Waiting
  { event :: Maybe Int64
  , description :: Text
  , required :: [Connection]
  }

data Access = Access
  { servers :: [Server]
  , waiting :: [Waiting]
  , queueOpen :: Bool
  }

allConnected :: Access -> Bool
allConnected access = not (null access.servers) && all connected access.servers
  where
    connected (Server _ _ Connected _ _ _) = True
    connected _ = False

deploymentReady :: Access -> Waiting -> Bool
deploymentReady access job = access.queueOpen && not (null job.required) &&
  all (\target -> any (connected target) access.servers) job.required
  where
    connected target (Server conn _ Connected _ _ _) = target == conn
    connected _ _ = False

readConnections :: Maybe D.Targets -> AppConfig -> IO (Either Text [Connection])
readConnections targets cfg = do
  result <- A.eitherDecodeFileStrict' cfg.appWebhookConfig.whPlanPath
  pure $ either (Left . ("Could not read deployment connections from generated/plan.json. " <>) . T.pack) Right $
    result >>= parseEither (planConnections targets)

-- Without a pending request the page lists the configured servers.
planConnections :: Maybe D.Targets -> A.Value -> Parser [Connection]
planConnections targets = A.withObject "deployment plan" $ \o -> do
  nodes <- o A..: "nodes"
  connectionsFor targets nodes o

proposalConnections :: D.Plan -> Parser [Connection]
proposalConnections plan = connectionsFor Nothing plan.machines plan.settings

connectionsFor :: Maybe D.Targets -> A.Object -> A.Object -> Parser [Connection]
connectionsFor targets nodes o = do
  connections <- Verify.parseConnections o
  let inventory = sort (map K.toText (KM.keys nodes))
      required request = D.inspectionNodes request inventory (Verify.connectionNodes connections)
  forM (maybe inventory required targets) $ \name -> do
    let conn = Verify.nodeConnectionFor connections name
    pure (Connection name (Verify.connectionUser connections <> "@" <> conn.hostname) conn.sshOpts)

-- Save the exact connections that need approval while the proposed worktree
-- is available. The SSH page can review them without checking out the plan.
fleetHostKeysToApprove :: AppConfig -> IO (Either Text (Maybe Text))
fleetHostKeysToApprove cfg = projectHostKeysToApprove cfg D.WholeFleet

-- Save every required connection so a retry also checks the ones that
-- worked on the first attempt.
projectHostKeysToApprove :: AppConfig -> D.Targets -> IO (Either Text (Maybe Text))
projectHostKeysToApprove cfg targets = runExceptT $ do
  required <- ExceptT (readConnections (Just targets) cfg)
  pending <- lift $ mapConcurrently (\conn -> do
    result <- ssh cfg conn []
    pure $ case result of
      Left err -> isHostKeyFailure (err.errStdout <> err.errStderr)
      Right _ -> False) required
  pure $ if or pending then Just (TE.decodeUtf8 (BL.toStrict (A.encode (map connectionFields required)))) else Nothing

connectionFields :: Connection -> (Text, Text, [Text])
connectionFields conn = (conn.node, conn.destination, conn.sshOpts)

decodePendingConnections :: Text -> Either Text [Connection]
decodePendingConnections raw =
  either (Left . ("Could not read the pending SSH connections. " <>) . T.pack)
    (Right . map (\(name, target, opts) -> Connection name target opts)) (A.eitherDecodeStrict' (TE.encodeUtf8 raw))

reviewConnections :: AppConfig -> IO (Either Text ([Connection], [Waiting]))
reviewConnections cfg = withDb cfg $ \conn -> do
  current <- readConnections Nothing cfg
  let repo = cfg.appRepository
  requests <- query conn "SELECT DISTINCT pending_ssh::text FROM provider_request WHERE (provider_url,provider_branch)=(?,?) AND pending_ssh IS NOT NULL" (repo.url,repo.branch)
  fleet <- query conn "SELECT pending_ssh::text FROM provider_branch_deployment WHERE (provider_url, provider_branch) = (?, ?) AND pending_ssh IS NOT NULL" (repo.url, repo.branch)
  projects <- query_ conn "SELECT e.id, p.org || '/' || p.project, e.pending_ssh::text FROM webhook_events e JOIN projects p ON p.id = e.project_id WHERE e.waiting_for_host_key ORDER BY e.id"
  pure $ do
    branch <- forM fleet $ \(Only raw) ->
      Waiting Nothing ("Fleet deployment from " <> repo.branch) <$> decodePendingConnections raw
    updates <- forM projects $ \(eventId, project, raw) ->
      Waiting (Just eventId) ("Project " <> project) <$> maybe current decodePendingConnections raw
    interactive <- forM requests $ \(Only raw) -> decodePendingConnections raw
    let jobs = branch <> updates
        pending = concat interactive <> concatMap (.required) jobs
    nodes <- if null pending then current else pure (either (const []) id current)
    pure (nub (pending <> nodes), jobs)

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

type Monitor = MVar [Server]

newMonitor :: IO Monitor
newMonitor = newMVar []

-- Keep this with the HTTP service even when deploy-rs has a separate
-- worker. Checks never write trust or wake the deployment queue.
monitorAccess :: AppConfig -> Monitor -> IO () -> IO ()
monitorAccess cfg monitor clear = forever $ do
  result <- tryJust synchronous $ do
    access <- refreshAccess cfg monitor SignInOnly (retry . (.trust))
    when (either (const False) allConnected access) clear
  case result of
    Left err -> TIO.hPutStrLn stderr (serviceFailure err)
    Right () -> pure ()
  threadDelay 10000000
  where
    synchronous err = case fromException err :: Maybe SomeAsyncException of
      Just _ -> Nothing
      Nothing -> Just err
    retry (Refused _) = True
    retry (ConnectionProblem _) = True
    retry _ = False

-- A key scan opens an unauthenticated connection per algorithm. Limit
-- scans to the access page and to the selected server during approval.
data Inspection = SignInOnly | OfferKeys

checkAccess, observedAccess, projectAccess, cachedAccess :: AppConfig -> Monitor -> IO (Either Text Access)
checkAccess cfg monitor = refreshAccess cfg monitor OfferKeys (const True)
projectAccess cfg monitor = refreshAccess cfg monitor SignInOnly (const True)
-- Receiving a new sign-in time on another page must not itself cause
-- another sign-in and a further update to every subscriber.
cachedAccess cfg monitor = refreshAccess cfg monitor SignInOnly (const False)
observedAccess cfg monitor = refreshAccess cfg monitor OfferKeys needsKeys
  where
    needsKeys (Server _ _ (NeedsReview _) _ _ _) = True
    needsKeys (Server _ _ ReviewKey{} _ _ _) = True
    needsKeys _ = False

refreshAccess :: AppConfig -> Monitor -> Inspection -> (Server -> Bool) -> IO (Either Text Access)
refreshAccess cfg monitor inspection recheck = modifyMVar monitor $ \previous -> do
  result <- reviewConnections cfg
  case result of
    Left err -> pure ([], Left err)
    Right (nodes, jobs) -> do
      let cached = [s | s <- previous, s.connection `elem` nodes, not (recheck s)]
      fresh <- mapConcurrently (checkConnection cfg inspection) [conn | conn <- nodes, conn `notElem` map (.connection) cached]
      checked <- recordChecks cfg fresh
      forM_ checked $ \server -> void (saveComparison cfg jobs server Nothing)
      let updated = [s | conn <- nodes, s <- cached <> checked, s.connection == conn]
      open <- queueIsOpen cfg
      pure (updated, Right (Access updated jobs open))

digest :: A.ToJSON a => a -> Text
digest value = T.pack (show (hash (BL.toStrict (A.encode value)) :: Digest SHA256))

serverId :: Server -> Text
serverId = connectionId . (.connection)

connectionId :: Connection -> Text
connectionId conn = "server-" <> digest (connectionFields conn)

reviewId :: [Waiting] -> Server -> HostKey -> Text
reviewId jobs server key = case server.trust of
  ReviewKey host old offered -> digest (serverId server, server.endpoint, host, sort (map (.fingerprint) old),
    sort (map (.fingerprint) (NE.toList offered)), key.algorithm, key.fingerprint, scope, server.holds)
  _ -> ""
  where
    scope = [(job.event, job.description, map connectionFields job.required)
            | job <- jobs, server.connection `elem` job.required]

checkConnection :: AppConfig -> Inspection -> Connection -> IO Server
checkConnection cfg inspection conn = do
  settings <- ssh cfg conn ["-G"]
  path <- knownHostsPath
  let direct = either (const Nothing) (directConnection path . (.outStdout)) settings
      address = case direct of
        Just (host, port, _) | port /= "22" -> "[" <> host <> "]:" <> port
                              | otherwise -> host
        Nothing -> conn.destination
  result <- ssh cfg conn []
  status <- case result of
    Right _ -> pure Connected
    Left err
      | isHostKeyFailure (err.errStdout <> err.errStderr) ->
          let changed = hostKeyChanged (err.errStdout <> err.errStderr)
          in case inspection of
            SignInOnly -> pure (NeedsReview changed)
            OfferKeys -> do
              keys <- inspectKeys cfg settings changed
              pure $ either ConnectionProblem (\(host, old, offered) -> ReviewKey host old offered) keys
      | "Permission denied" `T.isInfixOf` err.errStderr -> pure (Refused (commandErrorText err))
      | otherwise -> pure (ConnectionProblem (commandErrorText err))
  let endpoint = (\(host,port,_) -> (host,port)) <$> direct
  holds <- case status of
    ReviewKey{} -> withDb cfg $ \db -> do
      [Only (PGArray ids)] <- query db "SELECT deployment.ssh_scope(?::jsonb)::text[]" (Only (jsonText (connectionFields conn)))
      pure ids
    _ -> pure []
  pure (Server conn address status Nothing endpoint holds)

jsonText :: A.ToJSON a => a -> Text
jsonText = TE.decodeUtf8 . BL.toStrict . A.encode

-- The signed form names the complete set of offers and the jobs
-- waiting for this connection. The database checks those jobs again.
saveComparison :: AppConfig -> [Waiting] -> Server -> Maybe (Text,HostKey) -> IO Bool
saveComparison cfg jobs server decision = case (server.endpoint,server.trust) of
  (Just (host,port),ReviewKey _ _ keys) | not (null server.holds) || isJust decision ->
    withDb cfg $ \db -> do
      let offers = [(key.algorithm,key.fingerprint,key.encoded,reviewId jobs server key) | key <- NE.toList keys]
      rows <- query db "SELECT deployment.compare_keys(?::jsonb,?::uuid[],?,?::integer,?::jsonb,?,?)"
        (jsonText (connectionFields server.connection),PGArray server.holds,host,port,jsonText offers,
          fst <$> decision,reviewId jobs server . snd <$> decision)
      pure (rows == [Only True])
  _ -> pure False

recordChecks :: AppConfig -> [Server] -> IO [Server]
recordChecks _ [] = pure []
recordChecks cfg servers = withDb cfg $ \db -> do
  now <- getCurrentTime
  let destinationId (Server conn address _ _ _ _) = digest (connectionFields conn, address)
      successes = [(destinationId s, now) | s <- servers, Connected <- [s.trust]]
  unless (null successes) $ void $ executeMany db
    "INSERT INTO provider_ssh_success VALUES (?, ?) ON CONFLICT (connection) DO UPDATE SET checked_at = EXCLUDED.checked_at"
    successes
  rows <- query db "SELECT connection, checked_at FROM provider_ssh_success WHERE connection IN ?"
    (Only (In (map destinationId servers)))
  pure [s { lastSuccess = lookup (destinationId s) rows } | s <- servers]

knownHostsPath :: IO FilePath
knownHostsPath = (</> ".ssh/known_hosts") <$> getHomeDirectory

readKnownHosts :: FilePath -> IO Text
readKnownHosts path = do
  exists <- doesFileExist path
  if exists then TIO.readFile path else pure ""

inspectKeys :: AppConfig -> Either CommandError CommandOutput -> Bool -> IO (Either Text (Text, [HostKey], NonEmpty HostKey))
inspectKeys cfg settings changed = do
  path <- knownHostsPath
  case settings of
    Right output | Just (host, port, address) <- directConnection path output.outStdout -> do
      found <- runCommand cfg (CommandSpec "ssh-keyscan" ["-T", "4", "-p", port, "-t", "ed25519,ecdsa,rsa", host] (appWorkDir cfg))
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
      nodes <- ExceptT (readConnections Nothing cfg)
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
      let encodedHash = BAE.convertToBase BAE.Base64 (hash bytes :: Digest SHA256)
      in Just (HostKey kind raw ("SHA256:" <> T.dropWhileEnd (== '=') (TE.decodeUtf8 encodedHash)))

data Comparison = ManualConfirmation | ConsoleFingerprint Text

-- Recreate the review under the checkout lock. Neither the address nor
-- the previous trust record is taken from submitted form fields.
trustHostKey :: AppConfig -> BS.ByteString -> Text -> Text -> Text -> Text -> Comparison -> IO (Either Text Connection)
trustHostKey cfg secret session server token fingerprint comparison = runExceptT $ do
  case comparison of
    ConsoleFingerprint input | not (matchesConsole fingerprint input) ->
      throwE "The fingerprints do not match. Compare one complete fingerprint from the server console."
    _ -> pure ()
  (nodes, jobs) <- ExceptT (reviewConnections cfg)
  path <- lift knownHostsPath
  before <- lift (readKnownHosts path)
  statuses <- lift (mapConcurrently (checkConnection cfg OfferKeys) (filter ((== server) . connectionId) nodes))
  now <- lift (floor <$> getPOSIXTime)
  let stale = "This review expired or the server, address or keys changed. Compare the current fingerprints again."
  case [(s, address, old, key) | s <- statuses, serverId s == server,
         ReviewKey address old offered <- [s.trust], key <- NE.toList offered, key.fingerprint == fingerprint,
         validReview secret now session (reviewId jobs s key) token] of
    [(s, address, old, key)] -> do
      (latest, waiting) <- ExceptT (reviewConnections cfg)
      current <- lift (readKnownHosts path)
      unless (s.connection `elem` latest && current == before && reviewId waiting s key == reviewId jobs s key) (throwE stale)
      recorded <- lift (saveComparison cfg jobs s (Just (session,key)))
      unless recorded (throwE stale)
      let conn = s.connection
      let oldEntry entry = case T.words entry of
            [host, kind, raw] -> host == address && any (\k -> k.algorithm == kind && k.encoded == raw) old
            _ -> False
          line = T.unwords [address, key.algorithm, key.encoded]
      lift $ do
        writePrivateFile path (T.unlines (filter (not . oldEntry) (T.lines before) <> [line]))
        TIO.hPutStrLn stderr ("Approved SSH host key for " <> conn.node <> " (" <> address <> ") " <> fingerprint <> ".")
      pure conn
    _ -> throwE stale

resumeSshDeployments :: AppConfig -> Monitor -> Maybe Connection -> IO (Either Text [Text])
resumeSshDeployments cfg monitor approved = runExceptT $ do
  let recheck server@Server{} = case approved of
        Nothing -> True
        Just target -> server.connection == target || case server.trust of
          Connected -> True
          _ -> False
  access <- ExceptT (refreshAccess cfg monitor OfferKeys recheck)
  let ready = [job | job <- access.waiting, deploymentReady access job,
               maybe True (`elem` job.required) approved]
  lift $ withDb cfg $ \conn -> withTransaction conn $ do
    let repo = cfg.appRepository
    requests <- query conn "SELECT id,pending_ssh::text FROM provider_request WHERE (provider_url,provider_branch)=(?,?) AND pending_ssh IS NOT NULL" (repo.url,repo.branch)
    forM_ requests $ \(key,raw) -> case decodePendingConnections raw of
      Right connections | deploymentReady access (Waiting Nothing "" connections) ->
        void $ execute conn "UPDATE provider_request SET pending_ssh=NULL WHERE id=?" (Only (key :: Text))
      _ -> pure ()
    results <- forM ready $ \job -> do
      changed <- case job.event of
        Nothing -> execute conn "UPDATE provider_branch_deployment SET retry_at = now(), ssh_hold_id=NULL, status = 'Fleet deployment queued', details = '' WHERE (provider_url, provider_branch) = (?, ?) AND pending_ssh IS NOT NULL"
          (repo.url, repo.branch)
        Just eventId -> execute conn "UPDATE webhook_events SET available_at = now(), waiting_for_host_key = false, ssh_hold_id=NULL WHERE id = ? AND waiting_for_host_key"
          (Only eventId)
      pure [job.description | changed == 1]
    pure (concat results)
