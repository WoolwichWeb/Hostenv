module Session where

import Admin qualified
import Browser
import Control.Concurrent (forkIO)
import Control.Monad (void,when,unless,forM_)
import Data.Aeson qualified as A
import Data.Aeson ((.=))
import Data.IORef
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Miso.DSL
import Model
import Text.Read (readMaybe)

configure :: IO (Config,Location)
configure = do
  base <- meta "base"
  protocol <- fromMaybe 0 . readMaybe . T.unpack <$> meta "protocol"
  loc <- jsg "location"
  origin <- textProp loc "origin"
  path <- textProp loc "pathname"
  doc <- jsg "document"
  isHosted <- present =<< (doc # "querySelector" $ ["link[rel=manifest]"::Text])
  token <- if isHosted then pure Nothing else do
    secret <- T.drop 1 <$> textProp loc "hash"
    push True path
    pure (Just secret)
  cls <- jsg "BroadcastChannel"
  supportsChannel <- present cls
  channel <- if isHosted && supportsChannel
    then Just <$> new cls ["hostenv:" <> base]
    else pure Nothing
  let cfg = Config origin base ("ws" <> T.drop 4 origin <> "/api/v" <> T.pack (show protocol)) protocol token channel
      fallback = Location path "" "" Nothing []
  here <- fromMaybe fallback <$> Admin.locationAt cfg loc
  target <- readTab ("hostenv-return:" <> base)
  case target of
    Just href | isHosted && path == home cfg -> do
      storeTab ("hostenv-return:" <> base) Nothing
      url href >>= Admin.locationAt cfg >>= \case
        Just dest -> push True href >> pure (cfg,dest)
        Nothing -> pure (cfg,here)
    _ -> pure (cfg,here)

partition :: Config -> Session -> Text
partition cfg s = encode (cfg.origin,cfg.base,s.service,s.repository,s.branch,s.account)

identify :: Config -> Int -> IO Action
identify cfg epoch = attempt (pure failed) $ do
  options <- json (A.object ["cache" .= ("no-store"::Text),
    "headers" .= A.object ["Authorization" .= ("Bearer " <> t) | Just t <- [cfg.token]]])
  response <- jsgf "fetch" (cfg.base <> "/session",options) >>= await
  status <- response ! "status" >>= fromJSValUnchecked
  case status :: Int of
    403 | not (hosted cfg) -> pure (Identified epoch Nothing)
    code | code == 200 || code == 403 -> do
      value <- (response # "json" $ ()) >>= await
      path <- jsg "location" >>= flip textProp "pathname"
      if hosted cfg && (code == 403 || path == cfg.base <> "/login" || (cfg.base <> "/oauth/") `T.isPrefixOf` path)
        then do
          info <- parse value
          reason <- meta "auth-error"
          pure (maybe (Identified epoch Nothing)
            (\options -> SignedOut epoch options (if T.null reason then Nothing else Just reason)) info)
        else maybe failed (Identified epoch . Just) <$> parse value
    _ -> pure failed
  where failed = Lost epoch ("Cannot contact " <> cfg.origin <> ".")

broadcast :: Config -> Bool -> Text -> IO ()
broadcast cfg active key = forM_ cfg.channel $ \channel -> do
  value <- json (A.object [ (if active then "active" else "forget") .= key ])
  void (channel # "postMessage" $ [value])

later :: Int -> IO () -> IO ()
later ms f = do
  cb <- asyncCallback f
  void (jsg2 "setTimeout" cb ms)

expire :: Sink -> Text -> Text -> IO ()
expire sink key date = do
  deadline <- expiry date
  let check = do
        delta <- (deadline -) <$> now
        if delta > 0 then later (ceiling (min delta 2147483647)) check
                     else sink (Expire key date)
  check

start :: Config -> Sink -> IO ()
start cfg sink = do
  Admin.events cfg sink
  listen global "online" (const (sink Connect))
  listen global "offline" (const (sink Offline))
  listen global "pageshow" $ \ev -> flag ev "persisted" >>= flip when reload
  forM_ cfg.channel $ \channel -> listen channel "message" $ \ev -> do
    value <- ev ! "data"
    let readKey k = fromMaybe "" <$> (value ! k >>= fromJSVal)
    sink =<< (AccountChanged <$> readKey "active" <*> readKey "forget")
  sink Connect
  when (hosted cfg) $ do
    listen global "focus" (const (sink CheckSession))
    doc <- jsg "document"
    listen doc "visibilitychange" $ \_ -> flag doc "hidden" >>= flip unless (sink CheckSession)
    attempt (pure ()) (releases cfg sink)

-- A waiting worker asks each window whether its current review can be closed.
releases :: Config -> Sink -> IO ()
releases cfg sink = do
  sw <- jsg "navigator" >>= (! "serviceWorker")
  available <- present sw
  when available $ do
    controlled <- newIORef =<< present =<< sw ! "controller"
    listen sw "controllerchange" $ \_ -> do
      previous <- atomicModifyIORef' controlled (\old -> (True,old))
      when previous reload
    listen sw "message" $ \event -> do
      value <- event ! "data"
      parse value >>= \case
        Just ("review"::Text) -> event ! "ports" >>= (! "0") >>= sink . Review
        _ -> value ! "blocked" >>= fromJSVal >>= mapM_ (sink . Blocked)
    opts <- json (A.object ["scope" .= (if T.null cfg.base then "/" else cfg.base),
                           "updateViaCache" .= ("none"::Text)])
    reg <- (sw # "register" $ (cfg.base <> "/sw.js",opts)) >>= await
    registered <- present reg
    when registered $ do
      let showWaiting = do
            waiting <- present =<< reg ! "waiting"
            active <- present =<< sw ! "controller"
            when (waiting && active) (sink Available)
          check = void $ forkIO $ do
            attempt (pure ()) (void ((reg # "update" $ ()) >>= await))
            showWaiting
          watch = do
            worker <- reg ! "installing"
            exists <- present worker
            when exists (listen worker "statechange" (const showWaiting))
      listen reg "updatefound" (const watch)
      listen global "focus" (const check)
      doc <- jsg "document"
      listen doc "visibilitychange" $ \_ -> flag doc "hidden" >>= flip unless check
      watch
      showWaiting

restart :: IO ()
restart = do
  sw <- jsg "navigator" >>= (! "serviceWorker")
  reg <- sw ! "ready" >>= await
  waiting <- reg ! "waiting"
  ok <- present waiting
  when ok (void (waiting # "postMessage" $ ["restart"::Text]))

answer :: JSVal -> Maybe Text -> IO ()
answer port review = void (port # "postMessage" $ [fromMaybe "" review])
