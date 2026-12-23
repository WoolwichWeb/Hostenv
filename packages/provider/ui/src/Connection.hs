module Connection where

import Browser
import Cache qualified
import Control.Applicative ((<|>))
import Control.Monad (forM_,unless,void,when)
import Data.Maybe (fromMaybe,isJust,isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Deployment qualified
import Hostenv.Provider.Protocol.V1 qualified as V
import Miso (get,put,modify,io,io_,issue,withSink)
import Miso.String (ms)
import Miso.WebSocket qualified as WS
import Model
import Navigation qualified as Nav
import Requests qualified
import Session qualified

forget :: Text -> Bool -> Maybe Text -> App
forget reason broadcast destination = do
  m <- get
  mapM_ WS.close m.socket
  put (initial m.config m.location){epoch=m.epoch+1,retries=m.retries,status=reason,login=hosted m.config,
    retry=not (hosted m.config),updateReady=m.updateReady}
  io_ $ do
    forM_ m.account $ \acct -> do
      when broadcast (Session.broadcast m.config False acct.key)
      storeTab (Requests.tab acct) Nothing
      storeTab (Requests.reviewTab acct) Nothing
      void (Cache.transaction acct.store Cache.Clear)
    mapM_ assign destination

connect :: App
connect = do
  m <- get
  unless (m.accepted || isJust m.socket) $ do
    let epoch = m.epoch+1
    put m{epoch,retry=False,login=False,updated=False}
    io (Session.identify m.config epoch)

lost :: Text -> App
lost reason = do
  m <- get
  mapM_ WS.close m.socket
  let epoch = m.epoch+1
      receipt = case m.decision of
        Just d -> d.label <> " · Contact lost. Check whether the change took effect before trying again."
        Nothing -> m.receipt
  put m{epoch,retries=m.retries+1,socket=Nothing,accepted=False,current=False,refreshing=False,
        status=reason <> " Reconnecting…",retry=True,login=False,inspection=Nothing,decision=Nothing,receipt,
        tracking=fmap (\t -> t{uncertain=True}) m.tracking}
  withSink $ \sink -> Session.later (min 30000 (1000 * 2 ^ min 5 m.retries)) (sink (Retry epoch))

identified :: Maybe Session -> App
identified Nothing = do
  m <- get
  forget (if hosted m.config then "Sign in with an administrator account." else
    "Access refused. Open the private address printed by hostenv serve.") True Nothing
identified (Just fresh) = do
  m <- get
  let key = Session.partition m.config fresh
  case m.account of
    Just acct | acct.key /= key -> do
                forget "The account or provider changed. Checking the new session." True Nothing
                connect
              | otherwise -> ready acct{session=fresh}
    Nothing -> io (Ready m.epoch . Account fresh key <$> Cache.openStore key)

ready :: Account -> App
ready acct = do
  m <- get
  let s = acct.session
      epoch = m.epoch
      -- A destination can accept the same session before its worker has
      -- checked the publisher. Resume the existing subscription in that
      -- interval so the request cursor and its displayed progress agree.
      switched old = old.session.publisher /= s.publisher &&
                     "unknown" `notElem` [old.session.publisher,s.publisher]
      changed = maybe False switched m.account
      base = if changed then m{entry=m.entry{Cache.copy=Nothing,Cache.reviews=[]},screen=Nothing,preview=Nothing,choice="",generation="",
                               messages=[],notice="",changed=True} else m
      next = base{account=Just acct,status="",storageReady=False}
      fail = const (Lost epoch ("Lost contact with " <> s.service <> "."))
  put next
  withSink $ \sink -> do
    Session.broadcast m.config True acct.key
    when (fmap (.session.expiry) m.account /= Just s.expiry) (mapM_ (Session.expire sink acct.key) s.expiry)
    selected <- readTab (Requests.tab acct)
    opened <- readTab (Requests.reviewTab acct)
    entry <- Cache.transaction acct.store Cache.Read
    sink (Cached epoch entry selected opened)
  when (compatible next) $
    WS.connectText (ms m.config.endpoint) (Open epoch) fail (Incoming epoch) fail

cached :: Maybe Cache.Entry -> Maybe Text -> Maybe Text -> App
cached result selected opened = do
  m <- get
  let entry = fromMaybe m.entry result
  modify (\s -> s{storageError=isNothing result || s.storageError})
  Requests.restore entry selected opened
  forM_ m.account $ \acct ->
    when (compatible m && not m.updated && not m.forceSnapshot && isNothing m.entry.copy &&
          acct.session.publisher == entry.publisher) $
      forM_ entry.copy $ \copy -> do
        modify (\s -> s{entry=s.entry{Cache.copy=Just copy}})
        io (Contact m.epoch "" . Just <$> stamp copy.saved)

open :: WS.WebSocket -> App
open ws = do
  m <- get
  forM_ m.account $ \a -> do
    let token = fromMaybe "" (m.config.token <|> a.session.socketToken <|> a.session.csrf)
    put m{socket=Just ws}
    WS.sendText ws (ms (encode (V.Browser token)))

-- Only accept deltas based on the copy in memory. An expired cursor is
-- recoverable with a new subscription and never requires replaying a command.
reset :: App
reset = do
  modify (\m -> m{forceSnapshot=True,entry=m.entry{Cache.copy=Nothing},savedAt=""})
  lost "The updates no longer match this copy. Loading a fresh snapshot."

snapshot :: Text -> V.Snapshot -> App
snapshot cursor view = do
  m <- get
  let reviewed = case m.preview of
        Just old | Deployment.revisionChanged old view -> m{changed=True,notice="",messages=[]}
        _ -> m
      copy = Cache.Copy 1 cursor view 0
  put reviewed{entry=m.entry{Cache.copy=Just copy},updated=True,forceSnapshot=False}
  saveCopy copy
  when (m.current && isJust m.screen && dashboard m.location && not m.dirty) (Nav.inspect True)

saveCopy :: Cache.Copy -> App
saveCopy copy = do
  m <- get
  forM_ m.account $ \acct -> withSink $ \sink -> do
    time <- now
    display <- stamp time
    let publisher = if hosted m.config then T.takeWhile (/=' ') copy.view.publisher else acct.session.publisher
    result <- Cache.transaction acct.store (Cache.Write (Cache.save publisher copy{Cache.saved=time}))
    case result of
      Nothing -> sink (StorageFailed m.epoch)
      Just _ -> sink (Contact m.epoch "" (Just display))

projects :: V.Reply -> App
projects result = do
  m <- get
  case result of
    V.View cursor view -> snapshot cursor view
    V.Changes before after changes -> case m.entry.copy of
      Just copy | after == copy.cursor -> pure ()
                | before == copy.cursor, Just view <- Cache.apply changes copy.view -> snapshot after view
      _ -> reset
    V.Current cursor
      | Just cursor == fmap (.cursor) m.entry.copy -> do
          -- The first Current ends replay. Fetch the dashboard once for the
          -- resulting state, then refresh it as live changes arrive.
          put m{current=True,retries=0,updated=True}
          when (not m.current && dashboard m.location && not m.dirty) (Nav.inspect (isJust m.screen))
          -- The cursor in memory can be ahead of a failed local write.
          when (m.retries > 0 && m.storageError) $ mapM_ saveCopy m.entry.copy
      | otherwise -> reset
    V.Refused why -> lost why
    _ -> pure ()

incoming :: Text -> App
incoming raw = do
  m <- get
  io (Contact m.epoch <$> (now >>= stamp) <*> pure Nothing)
  case decode raw of
    Nothing -> lost "Could not read the service reply. Check the installed protocol version."
    Just (V.Frame key result) -> case result of
      V.AccessWithdrawn msg -> forget msg True Nothing
      V.Interrupted msg -> lost msg
      V.Refused msg | key == "access" -> do
        forget msg True Nothing
        -- A reused HTTP connection can still reach the previous provider.
        -- Keep backing off until the session and socket agree.
        when (not m.accepted && hosted m.config && isJust (m.account >>= (.session.socketToken))) $
          lost "The service could not confirm the current account and provider."
      V.Refused msg | key == "protocol" -> lost msg
      V.Accepted | key == "session", Just acct <- m.account -> do
        put m{accepted=True,current=not acct.session.active,
              refreshing=acct.session.active && dashboard m.location && isJust m.screen && not m.dirty}
        when acct.session.active (Nav.send "projects" (V.Watch (if m.forceSnapshot then Nothing else fmap (.cursor) m.entry.copy)))
        Nav.inspect (isJust m.screen)
        Requests.resume
      _ | key == "projects" -> projects result
        | maybe False (\t -> t.stream == key) m.tracking -> Requests.reply key result
        | otherwise -> Nav.reply key result
