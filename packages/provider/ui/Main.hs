module Main where

import Admin qualified
import Browser
import Cache qualified
import Connection qualified as Conn
import Control.Monad (forM_,when,unless)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust,isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Deployment qualified
import Hostenv.Provider.Protocol.V1 qualified as V
import Miso (get,put,modify,io,io_,issue,withSink,startApp,defaultEvents,component,mount,View,text)
import Miso qualified
import Miso.DSL (jsg,(!))
import Miso.Html
import Miso.Html.Property (id_,role_,href_)
import Miso.Property (prop)
import Miso.String (ms,fromMisoString)
import Miso.WebSocket qualified as WS
import Model
import Hostenv.UI.State qualified as UI
import Navigation qualified as Nav
import Requests qualified
import Session qualified

foreign export javascript "hs_start" main :: IO ()

main :: IO ()
main = do
  (config,location) <- Session.configure
  jsg "document" >>= (! "body") >>= flip run "replaceChildren"
  startApp defaultEvents ((component (initial config location) update view){mount=Just Start} :: Miso.App Model Action)

update :: Action -> App
update event = do
  m <- get
  let current n = when (n == m.epoch)
      expired = Conn.forget "Your session expired. Sign in again." True Nothing
      changed = Conn.forget "The account or provider changed. Sign in again." False Nothing
  case event of
    Start -> withSink (Session.start m.config)
    Connect -> Conn.connect
    Offline -> when (isJust m.account && not m.login) (Conn.lost "Offline.")
    Retry n -> current n Conn.connect
    Lost n reason -> current n (Conn.lost reason)
    SignedOut n options reason -> current n $ do
      Conn.identified Nothing
      when (options.denied || isJust reason || m.location.route == Just UI.SignIn) $
        modify (\s -> s{screen=Just (Admin.login m options reason),login=False,status="Hostenv"})
    Identified n fresh -> current n (Conn.identified fresh)
    Ready n account -> current n (Conn.ready account)
    Cached n entry selected opened -> current n (Conn.cached entry selected opened)
    StorageFailed n -> current n (put m{storageError=True})
    Open n socket -> if n == m.epoch then Conn.open socket else WS.close socket
    Incoming n raw -> current n (Conn.incoming (fromMisoString raw))
    Contact n contact saved -> current n $
      put m{lastContact=if T.null contact then m.lastContact else contact,
            savedAt=maybe m.savedAt id saved}
    CheckSession -> when (isJust m.account && hosted m.config) $ io $ do
      result <- Session.identify m.config m.epoch
      pure $ case result of
        Identified n account -> Checked n account
        _ -> result
    Checked n fresh -> current n $ forM_ m.account $ \a -> case fresh of
      Just s | Session.partition m.config s == a.key && s.csrf == a.session.csrf -> pure ()
      _ -> expired
    Expire key date -> forM_ m.account $ \a -> when (a.key == key && a.session.expiry == Just date) expired
    AccountChanged active revoked -> case m.account of
      Just a -> when (revoked == a.key || (not (T.null active) && active /= a.key)) changed
      -- A session lookup or the opening of its store can still be in flight.
      -- Advance the epoch before either can announce the previous account.
      Nothing | m.login || isJust m.screen -> pure ()
              | not (T.null revoked) -> changed
              | not (T.null active) -> Conn.connect
              | otherwise -> pure ()
    Login -> io_ $ do
      address >>= storeTab ("hostenv-return:" <> m.config.base) . Just
      assign (m.config.base <> "/login")
    Logout href -> Conn.forget "Signed out." True (Just href)
    Move href -> io_ (assign href)
    Navigate loc replace -> Nav.move (Just replace) loc
    Back loc -> unless (loc == m.location) (Nav.move Nothing loc)
    Focus key target -> when (Just key == fmap (.id) m.screen && target == m.location.anchor) (io_ (Admin.focusPage target))
    Query key refresh loc -> Nav.queryScreen key refresh loc
    Decide route params fields -> Nav.decide route params fields
    SendDecision choice action -> when (isJust m.decision && m.accepted) $ do
      put m{decision=Just choice}
      Nav.send choice.identifier (V.Admin action)
    Dismiss -> put m{receipt="",outcome=Nothing,destination=Nothing}
    Dirty -> put m{dirty=True}
    Compare key result -> put m{comparisons=Map.insert key result m.comparisons}
    Filter needle -> put m{filterText=needle}
    Selection uses -> put m{selection=Just uses,dirty=True}
    Pause -> put m{paused=True}
    Refresh key -> when (m.inspection == Just key && not m.paused && not m.dirty) (Nav.inspect True)
    Available -> put m{updateReady=True}
    Later -> put m{updateReady=False,updateMessage=""}
    Restart -> io_ Session.restart
    Review port -> io_ (Session.answer port (activeReview m))
    Blocked title -> put m{updateReady=True,updateMessage="Finish or cancel the open review before restarting. " <> title}
    EnterRequest value -> put m{requestId=T.strip (fromMisoString value)}
    Follow -> Requests.follow m.requestId
    Following key stream -> Requests.following key stream
    StopFollowing -> Requests.stop
    ResumeReview review -> Requests.openReview review
    ShowPreview -> forM_ m.preview (Requests.follow . (.identifier))
    CancelReview review -> Requests.cancelReview review
    ChooseTarget value -> put m{choice=fromMisoString value}
    ChooseGeneration value -> put m{generation=fromMisoString value}
    Submit revision task -> io (Begin <$> identifier <*> pure revision <*> pure task)
    Begin key revision task -> Requests.begin key revision task
    Send n key cmd -> current n $ when (maybe False (\t -> t.stream == key) m.tracking) (Nav.send key cmd)
    RetrySubmission -> Requests.retry

status :: Model -> Text
status m = case m.account of
  Just _ | not (compatible m) && not m.storageReady -> "Checking outstanding requests…"
  Just a | not (compatible m) ->
    "This application uses protocol " <> number m.config.protocol <> ". The service supports " <>
    T.intercalate ", " (map number a.session.protocols) <>
    ". Select a compatible Hostenv UI release. Outstanding requests " <>
    (case m.entry.requests of
      [] | Just t <- m.tracking -> t.id
         | m.storageError -> "could not be read from this device"
         | otherwise -> "none"
      keys -> T.intercalate ", " keys) <> "."
  _ -> context <> state <> outcome <> details
  where
    number = T.pack . show
    context = case m.account of
      Just acct | hosted m.config -> T.intercalate " · "
        [acct.session.name,acct.session.service,acct.session.branch,
         "Publisher " <> maybe acct.session.publisher (T.takeWhile (/=' ') . (.publisher)) (Deployment.snapshot m),
         maybe "Checking revision" (\v -> if T.null v.revision then "Revision unavailable" else v.revision) (Deployment.snapshot m)] <> " · "
      _ -> ""
    state | not (T.null m.status) = m.status
          | Just a <- m.account = (if hosted m.config then "" else a.session.name <> " · ") <> if online m then "Connected." else "Checking for changes…"
          | otherwise = "Connecting…"
    outcome | Just t <- m.tracking, t.uncertain = " Checking the outcome of request " <> t.id <> " before continuing."
            | isJust m.decision = " Checking your decision…"
            | otherwise = ""
    details = (if T.null m.savedAt then "" else " Saved " <> m.savedAt <> ".") <>
              (if T.null m.lastContact then "" else " Last contact " <> m.lastContact <> ".")

view :: Model -> View () () Model Action
view m = div_ []
  [div_ [id_ "connection"]
    [span_ [id_ "state",role_ "status"] [text (ms (status m))]
    ,span_ [id_ "storage",role_ "status"] [text (if m.storageError then "Cannot save results on this device. Using memory for this visit." else "")]
    ,button_ [id_ "retry",hidden (not m.retry),onClick Connect] [text "Reconnect"]
    ,button_ [id_ "login",hidden (not m.login),onClick Login] [text "Sign in"]
    ,a_ [id_ "home",hidden (not (hosted m.config && generation)),href_ (ms (home m.config))] [text "Back to Projects"]]
  ,div_ [id_ "upgrade",hidden (not m.updateReady)]
    [span_ [id_ "update",role_ "status"] [text (if T.null m.updateMessage then "An update is ready." else ms m.updateMessage)]
    ,button_ [id_ "restart",onClick Restart] [text "Restart now"]
    ,button_ [id_ "later",onClick Later] [text "Later"]]
  ,div_ [hidden (T.null m.receipt),role_ "status"] $
    [text (ms m.receipt)] <>
    [a_ [href_ (ms href)] [text "View the result"] | Just href <- [m.destination]] <>
    [details_ [] (summary_ [] [text "View the result"] : Admin.outcome screen) | Just screen <- [m.outcome]] <>
    [button_ [onClick Dismiss] [text "Dismiss"]]
  ,div_ ([id_ "administration",hidden summary] <>
    [prop "data-ready" s.id | Just s <- [m.screen], online m] <>
    [prop "data-path" (Nav.page m.location) | isJust m.screen]) (maybe [p_ [role_ "status"] [text "Loading…"] | m.accepted] (Admin.render m) m.screen)
  ,div_ [id_ "deployment",hidden (not summary)] [Deployment.render m | isJust m.entry.copy]]
  where
    hidden = prop "hidden"
    generation = not (hosted m.config) || m.location.path == m.config.base <> "/generation"
    summary = compatible m && isJust m.entry.copy &&
      (generation || isNothing m.screen || (not (online m) && isNothing (activeReview m)))
