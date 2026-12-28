{-# LANGUAGE TupleSections, OverloadedRecordDot, OverloadedStrings, LambdaCase, ImportQualifiedPost, NoFieldSelectors #-}
module Hostenv.Provider.API (HostedFeed, newHostedFeed, hosted, session, local) where

import qualified Hostenv.Provider.Records as Records
import qualified Hostenv.Provider.RepositoryAccess as Access
import Hostenv.Provider.Protocol.V1.Projects (savedProjects)
import Hostenv.Provider.RepositoryCheck (repositoryStatus)
import Hostenv.Provider.WebhookHost (pendingWebhookUpdates)
import Hostenv.Provider.Handoff (sourceHandoffStatus)
import Data.Aeson ((.=))
import Data.List (sort)
import Hostenv.Provider.Protocol.V1.Admin qualified as Admin
import Hostenv.Provider.Subscription qualified as Subscription
import Hostenv.Provider.Shell qualified as Shell
import Hostenv.Provider.Administration qualified as Administration
import System.Directory (getCurrentDirectory)
import Control.Concurrent
import Control.Concurrent.Async
import Control.Exception (bracket, catch, finally, throwIO)
import Control.Monad
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except
import Data.Aeson qualified as A
import Data.ByteString.Lazy qualified as BL
import Data.IORef
import GHC.Clock (getMonotonicTimeNSec)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Text (Text)
import Data.Time (UTCTime, getCurrentTime, diffUTCTime)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.IO qualified as TIO
import Hostenv.Provider.Client qualified as Client
import Hostenv.Provider.Command qualified as Command
import Hostenv.Provider.Service (CommandOutput(..))
import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), appWorkDir, uiPath)
import Hostenv.Provider.Storage
import qualified Hostenv.Provider.DB.Service as DB
import qualified Hostenv.Provider.DB.Reports as Reports
import Hostenv.Provider.Events qualified as E
import Hostenv.Provider.HostKeys qualified as Keys
import Hostenv.Provider.Operation qualified as Core
import Hostenv.Provider.ProjectUpdates (Planning,run)
import Hostenv.Provider.Protocol.V1 qualified as V
import Hostenv.Provider.Publisher qualified as P
import Hostenv.Provider.Queue qualified as Queue
import Hostenv.Provider.Util
import Network.HTTP.Types
import Network.Socket qualified as Net
import Network.Wai
import Network.Wai.Handler.Warp qualified as Warp
import Network.Wai.Handler.WebSockets (websocketsOr)
import Network.WebSockets qualified as WS
import System.IO (hFlush,stdout)
import System.Posix.Signals qualified as Signals
import System.Timeout (timeout)

type Send = V.Reply -> IO ()
type Handler = V.Request -> Send -> Planning ()

-- Authorisation is checked again before each message, including pushed events.
socket :: Text -> IO Bool -> (V.Hello -> IO (Maybe (IO Bool,Handler))) -> Application
socket origin moved authenticate req respond
  | maybe False (/= TE.encodeUtf8 origin) browser = deny req respond
  | otherwise = websocketsOr options accept deny req respond
  where
    browser = lookup "Origin" (requestHeaders req)
    deny _ reply = reply (responseLBS status403 [] "Open Hostenv on the provider host.")
    options = WS.defaultConnectionOptions{WS.connectionMessageDataSizeLimit = WS.SizeLimit 65536}
    accept pending = session pending `catch` disconnected
    disconnected :: WS.ConnectionException -> IO ()
    disconnected _ = pure ()
    session pending = do
      ws <- WS.acceptRequest pending
      lock <- newMVar ()
      -- A retired source can no longer answer Follow or Watch. Close
      -- the transport so a client resumes its cursor on the new owner.
      let checkOwner = do
            transferred <- moved
            when transferred $ do
              WS.sendClose ws ("Reconnect to the current provider" :: Text)
              throwIO WS.ConnectionClosed
          write key msg = withMVar lock $ \_ -> checkOwner >> WS.sendTextData ws (A.encode (V.Frame key msg))
          refuse = write "access" (V.Refused "Access expired or was refused. Sign in to Hostenv again.")
      first <- timeout 10000000 (WS.receiveData ws)
      case first >>= A.decode of
        Just hello | case hello of V.Browser{} -> browser /= Nothing; _ -> browser == Nothing -> do
          checkOwner
          auth <- authenticate hello
          case auth of
            Nothing -> refuse
            Just (allowed,handle) -> do
              let guardSession action = allowed >>= \ok -> if ok then action else do
                    refuse
                    WS.sendClose ws ("Sign in again" :: Text)
                    throwIO WS.ConnectionClosed
                  work request = do
                    let send = guardSession . write request.identifier
                    result <- trySynchronous (runExceptT (handle request send))
                    case result of
                      Left err -> send (V.Refused (serviceFailure err))
                      Right (Left why) -> send (V.Refused why)
                      _ -> pure ()
              case hello of
                V.Probe{} -> guardSession (write "ready" (V.Finished True "Ready"))
                _ -> do
                  when (browser /= Nothing) (guardSession (write "session" V.Accepted))
                  jobs <- newIORef []
                  let receive = forever $ do
                        raw <- WS.receiveData ws
                        guardSession $ case A.eitherDecode raw of
                          Left why -> write "protocol" (V.Refused ("Check the version 1 request. " <> T.pack why))
                          Right request -> do
                            live <- readIORef jobs >>= filterM (fmap isNothing . poll . snd)
                            case request.command of
                              V.StopFollowing key -> forM_ live $ \(previous,job) ->
                                when (previous.identifier == key) $ case previous.command of
                                  V.Follow{} -> cancel job
                                  _ -> pure ()
                              _ | length live >= 8 -> write request.identifier (V.Refused "Finish an open request before starting another.")
                                | otherwise -> do
                                    job <- async (work request)
                                    writeIORef jobs ((request,job):live)
                      watch = do
                        threadDelay 5000000
                        checkOwner
                        ok <- allowed
                        if ok then watch else refuse >> WS.sendClose ws ("Access expired" :: Text)
                  WS.withPingThread ws 20 (pure ()) (race_ watch receive)
                    `finally` (readIORef jobs >>= mapM_ (cancel . snd))
        _ -> refuse

snapshot :: Planning (Text,V.Snapshot) -> V.Command -> Send -> Planning ()
snapshot readView operation send = case operation of
  V.Status -> once Nothing False
  V.Subscribe cursor -> once cursor True
  _ -> throwE "Choose status or subscribe."
  where
    once previous first = do
      (pos,reply) <- Subscription.subscribe previous <$> readView
      when (first || Just pos /= previous) (lift (send reply))
      case operation of
        V.Subscribe{} -> lift (threadDelay 2000000) >> once (Just pos) False
        _ -> pure ()

stream :: Bool -> (Int -> IO [V.Reply]) -> Int -> Send -> IO ()
stream first load cursor send = do
  replies <- load cursor
  when (first && null replies) (send V.Accepted)
  mapM_ send replies
  let terminal V.Finished{} = True
      terminal V.Prepared{} = True
      terminal V.Refused{} = True
      terminal V.Missing = True
      terminal _ = False
  unless (any terminal replies) $ do
    threadDelay 300000
    stream False load (maximum (cursor:[n | V.Progress n _ <- replies])) send

hostedView :: Queue.HistoryCache -> Int -> Bool -> AppConfig -> Keys.Monitor -> Either Text Text -> Planning (Text,V.Snapshot)
hostedView history owner safe cfg monitor branch = do
  checkout <- T.strip <$> run (appWorkDir cfg) "git" ["rev-parse","HEAD"]
  publisher <- lift $ either (const (pure Nothing)) (Queue.publisherFor cfg) branch
  base <- P.snapshot (appWorkDir cfg) (fromMaybe "unknown" publisher <> "  " <> cfg.appWebhookHost <> "  " <> cfg.appRepository.branch) (either (const "") id branch) False
  (projects,Queue.Report number reviews work events _) <- lift $ if safe then do
      review <- runExceptT (Access.summaryFor cfg owner (appWorkDir cfg))
      (registered,summaries) <- Queue.reportOn history cfg True
      let inventory = either (const Nothing) (Just . Records.permissions) review
      pure (sort (savedProjects cfg.appGitlabHosts (Records.projectsFor registered) inventory),summaries)
    else ([],) . snd <$> Queue.reportOn history cfg False
  known <- lift (readMVar monitor)
  now <- lift getCurrentTime
  let stale (Keys.Server _ _ Keys.Connected checked _ _) = maybe True ((>= 30) . diffUTCTime now) checked
      stale _ = False
  when (null known || any stale known) $ lift (void (Keys.projectAccess cfg monitor))
  observed <- lift (readMVar monitor)
  let label :: Keys.Server -> Text
      label s = s.connection.node <> "  " <> (if safe then maybe "" (\stamp -> "Last sign-in " <> T.pack (show stamp) <> "  ") s.lastSuccess else "") <> case s.trust of
        Keys.Connected -> "Connected"
        Keys.Refused _ -> "Access refused"
        Keys.ConnectionProblem _ -> "Connection failed"
        _ -> "Review server identity"
  administration <- lift $ if not safe then pure Nothing else do
    repository <- Keys.deploymentIdentity cfg >>= repositoryStatus cfg
    queue <- Records.loadQueue cfg
    handoff <- sourceHandoffStatus cfg
    changes <- pendingWebhookUpdates cfg
    impact <- Records.approvalImpact cfg
    pure (Just (Client.digest (BL.toStrict (A.encode (repository,queue,handoff,changes,impact)))))
  let inventory = [(name,items) | (path,name) <- reviews, Just items <- [lookup path base.inventories]]
  pure (T.pack (show number) <> "-", base{V.administration = administration,V.checkoutRevision = Just checkout,
            V.prepared = map fst inventory, V.inventories = inventory,
            V.servers = if null observed then base.servers else map label observed,
            V.projects = projects <> base.projects,
            V.deployments = either (\why -> [if safe then "Branch check failed. Check the provider on Projects." else why]) (const []) branch <> work <> events})

branchTip :: AppConfig -> Planning Text
branchTip cfg = do
  let ref = "refs/heads/" <> cfg.appRepository.branch
  result <- withExceptT Command.commandErrorText $ ExceptT $
    Command.runProviderGit cfg cfg.appDataDir ["ls-remote","--refs","--",cfg.appRepository.url,ref]
  tip <- either throwE pure (Command.exactRemoteRef ref result.outStdout)
  maybe (throwE ("Check the configured branch. The repository has no " <> ref <> ".")) pure tip

ready :: AppConfig -> IO Bool
ready cfg = do
  result <- runExceptT $ do
    worker <- lift (Queue.workerReady cfg)
    unless worker (throwE "The worker is starting or paused.")
    revision <- branchTip cfg
    isJust <$> lift (Queue.publisherFor cfg revision)
  pure (either (const False) id result)

-- All tabs for one administrator share the same cursor and observations.
-- An account change must not reuse another administrator's access results.
newtype HostedFeed = HostedFeed (Int -> IO (Subscription.Feed Reports.Audience, Planning V.Snapshot))

newHostedFeed :: AppConfig -> Keys.Monitor -> IO HostedFeed
newHostedFeed cfg monitor = do
  readers <- newMVar Map.empty
  pure $ HostedFeed $ \owner -> modifyMVar readers $ \known ->
    case Map.lookup owner known of
      Just existing -> pure (known,existing)
      Nothing -> do
        load <- observeProvider owner True cfg monitor
        entry <- (,) <$> Subscription.new <*> pure (snd <$> load)
        pure (Map.insert owner entry known,entry)

observeProvider :: Int -> Bool -> AppConfig -> Keys.Monitor -> IO (Planning (Text,V.Snapshot))
observeProvider owner safe cfg monitor = do
  history <- Queue.newHistory
  cached <- newIORef Nothing
  pure $ do
    now <- lift getMonotonicTimeNSec
    previous <- lift (readIORef cached)
    branch <- case previous of
      Just (at,tip) | now - at < 30000000000 -> pure tip
      _ -> do
        tip <- lift (runExceptT (branchTip cfg))
        lift (writeIORef cached (Just (now,tip)))
        pure tip
    hostedView history owner safe cfg monitor branch

hostedHandler :: HostedFeed -> AppConfig -> Keys.Monitor -> Int -> Reports.Viewer -> Handler
hostedHandler (HostedFeed reader) cfg monitor owner viewer request send = case request.command of
  V.CheckBranch -> branchTip cfg >>= lift . send . V.Revision
  V.Submit rev task -> do
    when (T.null rev) (throwE "Check status and submit the full provider revision.")
    ExceptT (Queue.enqueue cfg owner request.identifier rev task)
    lift (send V.Accepted >> stream False (Queue.follow cfg owner request.identifier) 0 send)
  V.Follow key n -> lift (stream True (Queue.follow cfg owner key) n send)
  V.Watch pos -> do
    (feed,readView) <- lift (reader owner)
    Subscription.watch feed access readView pos send
  other -> do
    load <- lift (observeProvider owner False cfg monitor)
    snapshot (Subscription.authorised access load) other send
  where
    access = ExceptT (databaseResult (Reports.currentAudience cfg.appDatabase viewer))

-- During a provider change an HTTP keep-alive connection and the next
-- WebSocket upgrade can reach different instances. Bind the new socket to
-- the identity used for the browser's saved copy before sending any data.
browserToken :: AppConfig -> SessionInfo -> Text
browserToken cfg sess = Client.digest . BL.toStrict . A.encode $
  (sess.sessionCsrf, cfg.appUiBaseUrl, cfg.appUiBasePath, cfg.appRepository.url,
   cfg.appRepository.branch, sess.sessionUser.userId, sess.sessionUser.userGitlabId)

session :: AppConfig -> Bool -> Application
session cfg active req respond = do
  current <- getSessionInfo cfg req
  let denied = respond (Shell.session status403 (A.object
        ["hosts" .= cfg.appGitlabHosts,"enabled" .= isJust cfg.appGitlabSecrets,"denied" .= isJust current]))
  case current of
    Just s | s.sessionUser.userRole == "admin" -> do
      rows <- requireDB (DB.sessionStatus cfg.appDatabase s.sessionId)
      case rows of
        [(expiry,publisher)] -> respond $ Shell.session status200 $ A.object
          ["protocols" .= [1 :: Int],"expiry" .= (expiry :: UTCTime),"csrf" .= s.sessionCsrf,
           "socketToken" .= browserToken cfg s,"hosts" .= cfg.appGitlabHosts,"enabled" .= isJust cfg.appGitlabSecrets,"denied" .= False,
           "publisher" .= (publisher :: Text),"account" .= (s.sessionUser.userId,s.sessionUser.userGitlabId),"name" .= s.sessionUser.userUsername,
           "service" .= cfg.appUiBaseUrl,"branch" .= cfg.appRepository.branch,
           "repository" .= Client.digest (TE.encodeUtf8 cfg.appRepository.url),"active" .= active]
        _ -> denied
    _ -> denied

hosted :: HostedFeed -> IO (Bool,Administration.Handler) -> AppConfig -> Keys.Monitor -> Application
hosted feed routes cfg monitor req respond = case pathInfo req of
  ["api","v1"] -> socket cfg.appUiBaseUrl (requireDB (DB.retired cfg.appDatabase)) authenticate req respond
  ["api","v1","authorise"] | requestMethod req == methodGet ->
    respond (responseLBS status302 [(hLocation, TE.encodeUtf8 (uiPath cfg "/workstations") <> rawQueryString req)] "")
  ["api","v1","projects"] -> respond (responseLBS status302 [(hLocation, TE.encodeUtf8 (uiPath cfg "/generation"))] "")
  _ -> respond (responseLBS status400 [] "Use the version 1 WebSocket at /api/v1.")
  where
    repo = cfg.appRepository
    browser token = getSessionInfo cfg req >>= \case
      -- Earlier version 1 clients send the session CSRF token directly.
      Just s | s.sessionUser.userRole == "admin", token == browserToken cfg s || token == s.sessionCsrf -> pure (Just s)
      _ -> pure Nothing
    -- Review proofs expire independently of the observation. An open
    -- comparison must keep its original deadline until the identity changes.
    observations (V.Report ctx (Admin.ServerState _ (Right view) identity change status)) =
      let unsigned (Admin.HostKey alg printValue review _) = Admin.HostKey alg printValue review ""
          stable (Admin.Server connection address (Admin.ReviewKey host old new) lastSuccess) =
            Admin.Server connection address (Admin.ReviewKey host (map unsigned old) (fmap unsigned new)) lastSuccess
          stable server = server
      in V.Report ctx (Admin.ServerState Nothing
           (Right view{Admin.servers = map stable view.servers}) identity change status)
    observations reply = reply
    serveBrowser s focus request send = do
      (active,handler) <- lift routes
      let inspect = fmap (V.Report (Records.providerInfo cfg)) . handler s
          observe previous = do
            threadDelay 2500000
            selected <- readIORef focus
            when (selected == request.identifier) $ do
              current <- inspect (Admin.GetServers Admin.Cached Nothing)
              when (observations previous /= observations current) (send current)
              observe current
      case request.command of
        V.Admin action -> lift $ do
          writeIORef focus request.identifier
          reply <- inspect action
          send reply
          case reply of
            V.Report _ Admin.ServerState{} -> observe reply
            _ -> pure ()
        _ | not active -> throwE "Finish setting up the provider before submitting a request."
        _ -> hostedHandler feed cfg monitor s.sessionUser.userId (Reports.BrowserSession s.sessionId) request send
    workstation secret = requireDB (DB.workstation cfg.appDatabase (Client.digest (TE.encodeUtf8 secret)))
    access device lookupUser = lookupUser >>= \case
      [owner] -> pure (Just ((==[owner]) <$> lookupUser,hostedHandler feed cfg monitor owner (Reports.Workstation device)))
      _ -> pure Nothing
    authenticate (V.Browser token) = browser token >>= \case
      Nothing -> pure Nothing
      Just s -> do
        focus <- newIORef ""
        let valid = maybe False (\current -> current.sessionUser.userId == s.sessionUser.userId) <$> browser token
        pure (Just (valid,serveBrowser s focus))
    authenticate (V.Workstation url branch secret)
      | url == repo.url && branch == repo.branch = do
          (active,_) <- routes
          if active then access (Client.digest (TE.encodeUtf8 secret)) (workstation secret) else pure Nothing
    authenticate (V.Probe url branch)
      | url == repo.url && branch == repo.branch = pure (Just (fst <$> routes >>= \active -> if active then ready cfg else pure False,\_ _ -> throwE "Check readiness only."))
    authenticate _ = pure Nothing

-- The private service owns only this session's active jobs. Publication
-- and inspection use the same paths as the local command line.
local :: IO ()
local = bracket open Net.close $ \sock -> do
  selected <- runExceptT (P.publisherAt ".") >>= either (fail . T.unpack) pure
  port <- Net.socketPort sock
  token <- randomToken 32
  private <- randomToken 16
  checkout <- getCurrentDirectory
  feed <- Subscription.new
  let origin = "http://127.0.0.1:" <> T.pack (show port)
  live <- newIORef True
  gate <- newMVar ()
  records <- newMVar Map.empty
  inspected <- newMVar Nothing
  -- One set of SSH observations serves all tabs. Refresh it immediately on
  -- selection changes and periodically for independent work on the servers.
  let localView = do
        revision <- Client.localRevision
        view <- P.snapshot "." "local" revision False
        case view.selected of
          Nothing -> pure view
          Just name -> do
            observation <- lift $ modifyMVar inspected $ \previous -> do
              now <- getMonotonicTimeNSec
              case previous of
                Just (saved,at,profiles) | name == saved && now - at < 30000000000 ->
                  pure (previous,Right profiles)
                _ -> runExceptT (P.browserSnapshot "." "local" revision True) >>= \case
                  Right current | current.selected == Just name ->
                    pure (Just (name,now,current.servers),Right current.servers)
                  Right _ -> pure (Nothing,Right view.servers)
                  Left why -> pure (Nothing,Left why)
            profiles <- either throwE pure observation
            pure view{V.servers = profiles}
      start :: V.Request -> V.Task -> IO Bool
      start request task = modifyMVar records $ \jobs ->
        case Map.lookup request.identifier jobs of
          Just (original,_) -> pure (jobs,original == request.command)
          Nothing -> do
            events <- newIORef []
            let record reply = atomicModifyIORef' events (\xs -> (reply:xs,()))
                report msg = atomicModifyIORef' events (\xs -> (V.Progress (1+length xs) msg:xs,()))
                output = E.Output report report (\event -> report (E.describeEvent event) >> pure (Right ()))
                runTask = withMVar gate $ \_ -> runExceptT $ do
                  openSession <- lift (readIORef live)
                  unless openSession (throwE "Reopen the private session.")
                  publisher <- P.publisherAt "."
                  unless (publisher == P.Local) (throwE "The publisher changed. Refresh the provider before deploying.")
                  revision <- Client.localRevision
                  unless (request.command == V.Submit revision task) (throwE "The checkout changed. Review the new revision.")
                  result <- lift (Core.runLocalWith output (P.localRequest task))
                  details <- either throwE pure (Core.describe result)
                  case task of
                    V.PrepareReview{} -> V.Prepared <$> either throwE pure (P.reviewedGeneration details)
                    _ -> pure (V.Finished True "Completed.")
            let complete result = do
                  modifyMVar_ inspected (const (pure Nothing))
                  record result
            void $ forkFinally runTask $ \result -> complete $ case result of
              Left err -> V.Finished False (serviceFailure err)
              Right (Left why) -> V.Finished False why
              Right (Right reply) -> reply
            pure (Map.insert request.identifier (request.command,events) jobs,True)
      follow key cursor = do
        jobs <- readMVar records
        case Map.lookup key jobs of
          Nothing -> pure [V.Missing]
          Just (_,output) -> do
            replies <- reverse <$> readIORef output
            pure [msg | msg <- replies, case msg of V.Progress n _ -> n > cursor; _ -> True]
      handle request send = do
        publisher <- P.publisherAt "."
        unless (publisher == selected) (throwE "The publisher changed. Restart hostenv serve to review the new destination.")
        case publisher of
          P.Hosted -> do
            dest <- P.destination
            outcome <- lift $ runExceptT (Client.forward dest False request send)
            case outcome of
              Left why -> lift (send (V.Interrupted why))
              Right (Left (Client.Unavailable why)) -> lift (send (V.Interrupted why))
              Right (Left (Client.Withdrawn why)) -> lift (send (V.AccessWithdrawn why))
              Right (Left (Client.Denied why)) -> throwE why
              Right (Right ()) -> pure ()
          P.Local -> case request.command of
            V.Submit _ task -> do
              ok <- lift (start request task)
              unless ok (throwE "This request identifier already belongs to another operation.")
              lift (send V.Accepted >> stream False (follow request.identifier) 0 send)
            V.Follow key n -> lift (stream True (follow key) n send)
            V.Watch pos -> Subscription.watch feed (pure ()) localView pos send
            other -> snapshot (((,) "") <$> localView) other send
      auth (V.Browser secret) | secret == token = pure (Just (readIORef live,handle))
      auth _ = pure Nothing
      route req respond = case pathInfo req of
        [] -> Shell.serve False "/" [] req respond
        ["app",name] -> Shell.serve False "/" ["app",name] req respond
        ["session"] | lookup "Authorization" (requestHeaders req) == Just ("Bearer " <> TE.encodeUtf8 token) ->
          respond $ Shell.session status200 $ A.object ["protocols" .= [1 :: Int],"account" .= private,
            "publisher" .= show selected, "service" .= origin,"repository" .= checkout,"name" .= checkout,
            "branch" .= show selected,"active" .= True]
        ["session"] -> respond (Shell.session status403 A.Null)
        ["api","v1"] -> socket origin (pure False) auth req respond
        _ -> respond (responseLBS status404 [] "Open the private link printed by hostenv serve.")
      handler stop = forM_ [Signals.sigINT,Signals.sigTERM] $ \sig ->
        void (Signals.installHandler sig (Signals.Catch (writeIORef live False >> stop)) Nothing)
      settings = Warp.setInstallShutdownHandler handler $ Warp.setGracefulShutdownTimeout (Just 1) Warp.defaultSettings
  TIO.putStrLn ("Open this private address on this computer. Keep the link private.\n" <> origin <> "/#" <> token)
  hFlush stdout
  Warp.runSettingsSocket settings sock route `finally` (writeIORef live False >> readMVar gate)
  where
    open = do
      sock <- Net.socket Net.AF_INET Net.Stream Net.defaultProtocol
      Net.bind sock (Net.SockAddrInet 0 (Net.tupleToHostAddress (127,0,0,1)))
      Net.listen sock 32
      pure sock
