{-# LANGUAGE OverloadedRecordDot, OverloadedStrings, LambdaCase, ImportQualifiedPost, NoFieldSelectors #-}
module Hostenv.Provider.API (hosted, local) where

import Control.Concurrent
import Control.Concurrent.Async
import Control.Exception (bracket, catch, finally, throwIO)
import Control.Monad
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except
import Data.Aeson qualified as A
import Data.ByteString.Lazy qualified as BL
import Data.Char (isHexDigit)
import Data.IORef
import GHC.Clock (getMonotonicTimeNSec)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Text (Text)
import Data.Time (getCurrentTime,diffUTCTime)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error (lenientDecode)
import Data.Text.IO qualified as TIO
import Database.PostgreSQL.Simple (Only(..),query,execute)
import Hostenv.Provider.Client qualified as Client
import Hostenv.Provider.Command qualified as Command
import Hostenv.Provider.Service (CommandOutput(..))
import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), appWorkDir, uiPath)
import Hostenv.Provider.DB
import Hostenv.Provider.Events qualified as E
import Hostenv.Provider.HostKeys qualified as Keys
import Hostenv.Provider.Operation qualified as Core
import Hostenv.Provider.ProjectUpdates (Planning,run)
import Hostenv.Provider.Protocol.V1 qualified as V
import Hostenv.Provider.Publication (recentProgress)
import Hostenv.Provider.Publisher qualified as P
import Hostenv.Provider.Queue qualified as Queue
import Hostenv.Provider.Util
import Lucid
import Network.HTTP.Types
import Network.Socket qualified as Net
import Network.Wai
import Network.Wai.Handler.Warp qualified as Warp
import Network.Wai.Handler.WebSockets (websocketsOr)
import Network.WebSockets qualified as WS
import System.Environment (getEnv)
import System.FilePath ((</>))
import System.IO (hFlush,stdout)
import System.Posix.Signals qualified as Signals
import System.Timeout (timeout)

type Send = V.Reply -> IO ()
type Handler = V.Request -> Send -> Planning ()

-- Authorisation is checked again before each message, including pushed events.
socket :: Text -> (V.Hello -> IO (Maybe (IO Bool,Handler))) -> Application
socket origin authenticate req respond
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
      let write key msg = withMVar lock $ \_ -> WS.sendTextData ws (A.encode (V.Frame key msg))
          refuse = write "access" (V.Refused "Access expired or was refused. Sign in to Hostenv again.")
      first <- timeout 10000000 (WS.receiveData ws)
      case first >>= A.decode of
        Just hello | case hello of V.Browser{} -> browser /= Nothing; _ -> browser == Nothing -> do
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
                            live <- readIORef jobs >>= filterM (fmap isNothing . poll)
                            if length live >= 8
                              then write request.identifier (V.Refused "Finish an open request before starting another.")
                              else do
                                job <- async (work request)
                                writeIORef jobs (job:live)
                      watch = do
                        threadDelay 5000000
                        ok <- allowed
                        if ok then watch else refuse >> WS.sendClose ws ("Access expired" :: Text)
                  WS.withPingThread ws 20 (pure ()) (race_ watch receive)
                    `finally` (readIORef jobs >>= mapM_ cancel)
        _ -> refuse

snapshot :: Planning V.Snapshot -> V.Command -> Send -> Planning ()
snapshot readView operation send = case operation of
  V.Status -> once Nothing False
  V.Subscribe cursor -> once cursor True
  _ -> throwE "Choose status or subscribe."
  where
    once previous first = do
      view <- readView
      let pos = Client.digest (BL.toStrict (A.encode view))
      if Just pos /= previous then lift (send (V.View pos view))
        else when first (lift (send (V.Current pos)))
      case operation of
        V.Subscribe{} -> lift (threadDelay 2000000) >> once (Just pos) False
        _ -> pure ()

stream :: (Int -> IO [V.Reply]) -> Int -> Send -> IO ()
stream load cursor send = do
  replies <- load cursor
  mapM_ send replies
  let terminal V.Finished{} = True
      terminal V.Refused{} = True
      terminal _ = False
  unless (any terminal replies) $ do
    threadDelay 300000
    stream load (maximum (cursor:[n | V.Progress n _ <- replies])) send

hostedView :: AppConfig -> Keys.Monitor -> Either Text Text -> Planning V.Snapshot
hostedView cfg monitor branch = do
  checkout <- T.strip <$> run (appWorkDir cfg) "git" ["rev-parse","HEAD"]
  publisher <- lift $ either (const (pure Nothing)) (Queue.publisherFor cfg) branch
  base <- P.snapshot (appWorkDir cfg) (fromMaybe "unknown" publisher <> "  " <> cfg.appWebhookHost <> "  " <> cfg.appRepository.branch) (either (const "") id branch) False
  events <- lift (recentProgress cfg)
  work <- lift (Queue.summary cfg)
  known <- lift (readMVar monitor)
  now <- lift getCurrentTime
  let stale (Keys.Server _ _ Keys.Connected checked) = maybe True ((>= 30) . diffUTCTime now) checked
      stale _ = False
  when (null known || any stale known) $ lift (void (Keys.projectAccess cfg monitor))
  observed <- lift (readMVar monitor)
  let label :: Keys.Server -> Text
      label s = s.connection.node <> "  " <> case s.trust of
        Keys.Connected -> "Connected"
        Keys.Refused _ -> "Access refused"
        Keys.ConnectionProblem _ -> "Connection failed"
        _ -> "Review server identity"
  pure base{V.checkoutRevision = Just checkout,
            V.servers = if null observed then base.servers else map label observed,
            V.deployments = either pure (const []) branch <> work <> events}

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

hostedHandler :: AppConfig -> Keys.Monitor -> Int -> Handler
hostedHandler cfg monitor owner request send = case request.command of
  V.CheckBranch -> branchTip cfg >>= lift . send . V.Revision
  V.Submit rev task -> do
    when (T.null rev) (throwE "Check status and submit the full provider revision.")
    ExceptT (Queue.enqueue cfg owner request.identifier rev task)
    lift (send V.Accepted >> stream (Queue.follow cfg owner request.identifier) 0 send)
  V.Follow key n -> lift (stream (Queue.follow cfg owner key) n send)
  other -> do
    -- A new view reads the branch straight away. During a subscription
    -- progress can change much more frequently than the provider revision.
    cached <- lift (newIORef Nothing)
    let readView = do
          now <- lift getMonotonicTimeNSec
          previous <- lift (readIORef cached)
          branch <- case previous of
            Just (at,tip) | now - at < 30000000000 -> pure tip
            _ -> do
              tip <- lift (runExceptT (branchTip cfg))
              lift (writeIORef cached (Just (now,tip)))
              pure tip
          hostedView cfg monitor branch
    snapshot readView other send

hosted :: AppConfig -> Keys.Monitor -> Application
hosted cfg monitor req respond = case pathInfo req of
  ["api","v1"] -> socket cfg.appUiBaseUrl authenticate req respond
  ["api","v1","authorise"] -> authorise cfg req respond
  ["api","v1","projects"] -> withAdmin cfg req respond (\s -> page s.sessionCsrf respond)
  ["api","v1",file] -> asset file respond
  _ -> respond (responseLBS status400 [] "Use the version 1 WebSocket at /api/v1.")
  where
    repo = cfg.appRepository
    browser token = do
      session <- getSessionInfo cfg req
      pure [s.sessionUser.userId | Just s <- [session],s.sessionCsrf == token,s.sessionUser.userRole == "admin"]
    workstation secret = withDb cfg $ \conn -> do
      let device = Client.digest (TE.encodeUtf8 secret)
      rows <- query conn
        "WITH renewed AS (UPDATE provider_workstation w SET expires_at=now()+interval '30 days' FROM users u \
        \WHERE w.device=? AND w.expires_at>now() AND w.expires_at<now()+interval '29 days' AND u.id=w.user_id AND u.role='admin') \
        \SELECT u.id FROM provider_workstation w JOIN users u ON u.id=w.user_id WHERE w.device=? AND w.expires_at>now() AND u.role='admin'"
        (device,device)
      pure [n | Only n <- rows]
    access lookupUser = lookupUser >>= \case
      [owner] -> pure (Just ((==[owner]) <$> lookupUser,hostedHandler cfg monitor owner))
      _ -> pure Nothing
    authenticate (V.Browser token) = access (browser token)
    authenticate (V.Workstation url branch secret)
      | url == repo.url && branch == repo.branch = access (workstation secret)
    authenticate (V.Probe url branch)
      | url == repo.url && branch == repo.branch = pure (Just (ready cfg,\_ _ -> throwE "Check readiness only."))
    authenticate _ = pure Nothing

type Respond = Response -> IO ResponseReceived

withAdmin :: AppConfig -> Request -> Respond -> (SessionInfo -> IO ResponseReceived) -> IO ResponseReceived
withAdmin cfg req respond action = do
  user <- getSessionInfo cfg req
  case user of
    Just s | s.sessionUser.userRole == "admin" -> action s
    _ -> respond $ html status403 $ do
      a_ [href_ (uiPath cfg "/login")] "Sign in with an administrator account"
      " then reopen this address."

authorise :: AppConfig -> Application
authorise cfg req respond = withAdmin cfg req respond $ \s -> do
  let device = maybe "" (TE.decodeUtf8With lenientDecode) (join (lookup "device" (queryString req)))
      owner = s.sessionUser.userId
      change sql success = do
        result <- withQueueSettings cfg $ \conn -> void (execute conn sql (device,owner))
        case result of
          Left why -> respond (responseLBS status503 [] (BL.fromStrict (TE.encodeUtf8 why)))
          Right () -> respond (responseLBS status200 [] success)
      deny = respond (responseLBS status403 [] "Open the authorisation link printed by the CLI.")
  if T.null device && requestMethod req == "GET" then do
    grants <- withDb cfg $ \conn -> query conn
      "SELECT device,to_char(expires_at AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI UTC') FROM provider_workstation WHERE user_id=? AND expires_at>now() ORDER BY expires_at DESC"
      (Only owner)
    respond $ html status200 $ do
      h1_ "Workstation access"
      if null grants then p_ "You have no authorised workstations." else do
        p_ "Compare the identifier with the end of the link printed by the CLI. You can authorise a workstation again by running hostenv status."
        forM_ grants $ \(identifier,expiry) -> form_ [method_ "post",action_ ("/api/v1/authorise?device=" <> identifier)] $ do
          input_ [type_ "hidden",name_ "csrf",value_ s.sessionCsrf]
          code_ (toHtml identifier)
          p_ (toHtml ("Access expires on " <> expiry <> "." :: Text))
          button_ [name_ "action",value_ "revoke"] "Revoke access"
  else if T.length device /= 64 || not (T.all isHexDigit device) then deny
  else case requestMethod req of
    "GET" -> respond $ html status200 $ do
      h1_ "Workstation access"
      p_ (toHtml ("Only approve the address printed by your own CLI for " <> cfg.appRepository.url <> " on " <> cfg.appRepository.branch <> "."))
      code_ (toHtml device)
      form_ [method_ "post"] $ do
        input_ [type_ "hidden",name_ "csrf",value_ s.sessionCsrf]
        button_ [name_ "action",value_ "allow"] "Allow administration from this workstation"
        button_ [name_ "action",value_ "revoke"] "Revoke access"
    "POST" -> do
      params <- parseForm <$> strictRequestBody req
      if lookupParam "csrf" params /= Just s.sessionCsrf then deny else
        case lookupParam "action" params of
          Just "allow" -> change
            "INSERT INTO provider_workstation (device,user_id,expires_at) VALUES (?,?,now()+interval '30 days') ON CONFLICT (device) DO UPDATE SET user_id=excluded.user_id,expires_at=excluded.expires_at"
            "Access granted. Repeat the command in your terminal."
          Just "revoke" -> change "DELETE FROM provider_workstation WHERE device=? AND user_id=?" "Access revoked."
          _ -> deny
    _ -> deny

html :: Status -> Html () -> Response
html status body = responseLBS status [(hContentType,"text/html; charset=utf-8"),(hCacheControl,"no-store"),("X-Frame-Options","DENY"),("Referrer-Policy","no-referrer")] (renderBS (doctypehtml_ body))

page :: Text -> Respond -> IO ResponseReceived
page token respond = respond $ html status200 $ do
  head_ $ do
    title_ "Hostenv · Projects"
    meta_ [name_ "viewport",content_ "width=device-width, initial-scale=1"]
    meta_ [name_ "session",content_ token]
    link_ [rel_ "stylesheet",href_ "/api/v1/projects.css"]
  body_ $ do
    div_ [id_ "loading"] "Loading Hostenv…"
    script_ [type_ "module",src_ "/api/v1/boot.js"] ("" :: Text)

asset :: Text -> Respond -> IO ResponseReceived
asset file respond
  | file `elem` ["hostenv-ui.wasm","boot.js","ghc_wasm_jsffi.js","wasi.js","projects.css"] = do
      dir <- getEnv "HOSTENV_UI"
      let mime = case file of
            "hostenv-ui.wasm" -> "application/wasm"
            "projects.css" -> "text/css"
            _ -> "text/javascript"
      respond (responseFile status200 [(hContentType,mime),(hCacheControl,"no-cache")] (dir </> T.unpack file) Nothing)
  | otherwise = respond (responseLBS status404 [] "Unknown application file.")

-- The private service owns only this session's active jobs. Publication
-- and inspection use the same paths as the local command line.
local :: IO ()
local = bracket open Net.close $ \sock -> do
  selected <- runExceptT (P.publisherAt ".") >>= either (fail . T.unpack) pure
  port <- Net.socketPort sock
  token <- randomToken 32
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
                _ -> runExceptT (P.snapshot "." "local" revision True) >>= \case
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
                  either throwE (const (pure ())) (Core.describe result)
            let complete result = do
                  modifyMVar_ inspected (const (pure Nothing))
                  record result
            void $ forkFinally runTask $ \result -> complete $ case result of
              Left err -> V.Finished False (serviceFailure err)
              Right (Left why) -> V.Finished False why
              Right (Right ()) -> V.Finished True "Completed."
            pure (Map.insert request.identifier (request.command,events) jobs,True)
      follow key cursor = do
        jobs <- readMVar records
        case Map.lookup key jobs of
          Nothing -> pure [V.Refused "The private session has no such request. Inspect the installed profiles."]
          Just (_,output) -> do
            replies <- reverse <$> readIORef output
            pure [msg | msg <- replies, case msg of V.Progress n _ -> n > cursor; _ -> True]
      handle request send = do
        publisher <- P.publisherAt "."
        unless (publisher == selected) (throwE "The publisher changed. Restart hostenv serve to review the new destination.")
        case publisher of
          P.Hosted -> do
            dest <- P.destination
            Client.remote dest False request send
          P.Local -> case request.command of
            V.Submit _ task -> do
              ok <- lift (start request task)
              unless ok (throwE "This request identifier already belongs to another operation.")
              lift (send V.Accepted >> stream (follow request.identifier) 0 send)
            V.Follow key n -> lift (stream (follow key) n send)
            other -> snapshot localView other send
      auth (V.Browser secret) | secret == token = pure (Just (readIORef live,handle))
      auth _ = pure Nothing
      route req respond = case pathInfo req of
        [] -> page "" respond
        ["api","v1"] -> socket origin auth req respond
        ["api","v1",file] -> asset file respond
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
