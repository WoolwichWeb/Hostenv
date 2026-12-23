module Admin where

import Browser
import Control.Monad (forM_,unless,void,when)
import Data.Char (isAscii,isAlphaNum,isDigit)
import Data.List (find)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe,isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Hostenv.Provider.Protocol.V1.Admin qualified as P
import Hostenv.UI (renderPage)
import Hostenv.UI.State qualified as A
import Hostenv.UI.State (Comparison(..))
import Hostenv.UI.Common (serverId,uiPath)
import Hostenv.UI.Elements qualified as UI
import Data.Foldable (toList)
import Miso (View,text)
import Miso.Html.Element qualified as H
import Miso.Html.Property qualified as Attr
import Miso.String (ms)
import Miso.DSL
import Model

screen :: Text -> A.Context -> A.Page -> Screen
screen key ctx task = Screen key (fromMaybe "Hostenv" title) ctx task
  where
    title = fst (UI.render (renderPage ctx task))

context :: Model -> P.ProviderInfo -> A.Context
context m info = A.Context (home m.config) info.repository info.gitlabHosts info.flakeRoot info.dataDir
                  (maybe "" (.session.name) m.account) True A.defaults

login :: Model -> SignIn -> Maybe Text -> Screen
login m info reason = screen "login" ctx (if info.denied then A.Denied else A.Login reason)
  where ctx = A.Context (home m.config) (P.ProviderRepository "" "" "") info.hosts "" "" "" info.enabled A.defaults

servers :: Screen -> [P.Server]
servers view = case view.task of
  A.ServerAccess _ (Right access) _ _ _ -> access.servers
  _ -> []

server :: Text -> Screen -> Maybe P.Server
server target = find ((==target) . serverId) . servers

keys :: P.Server -> [P.HostKey]
keys s = case s.trust of
  P.ReviewKey _ _ current -> toList current
  _ -> []

version :: Text -> Screen -> [Text]
version target view = maybe [] (map (.review) . keys) (server target view)

fingerprints :: Text -> Screen -> Text
fingerprints target view = maybe "unknown" (T.intercalate ", " . map (.fingerprint) . keys) (server target view)

render :: Model -> Screen -> [View () () Model Action]
render m page = snd (UI.render (renderPage page.context{A.controls=controls} page.task))
  where
    controls = A.Controls (online m && not (isJust m.decision)) m.location.anchor m.filterText
                          m.comparisons m.alert m.selection m.paused

-- A decision may finish after the operator has opened another task.
-- Show its outcome with a link to the current state of the affected records.
outcome :: Screen -> [View () () Model Action]
outcome result = case result.task of
  A.ServerAccess notice _ _ _ _ -> case notice of
    Just (A.Message message) -> showResult message "/host-keys?status" "Review deployment access"
    Just (A.KeySaved name _) -> showResult ("Saved the host key for " <> name <> ".") "/deployments" "Check deployments"
    Nothing -> review "Check deployment access." "/host-keys"
  A.ProjectAdded message -> review message "/"
  A.ProjectFailed reason -> showResult reason "/repository-access" "Review repository access"
  A.SavedPermission suffix _ reason -> review ("Repository access saved. " <> reason) ("/repository-access" <> suffix)
  A.RepositoryAccess errors _ suffix _ _ _ _ _ _ _ _ -> review (T.unlines errors) ("/repository-access" <> suffix)
  A.ConnectRepository _ reason -> review (fromMaybe "Check the repository connection." reason) "/setup"
  A.Migrate _ -> review "The migration has changed. Check the current proposal." "/migration"
  A.WorkstationResult message -> review message "/workstations"
  A.Failed message -> review message "/"
  _ -> review result.title "/"
  where
    review message path = showResult message path "Review current status"
    showResult (message :: Text) path label =
      [H.p_ [] [text (ms message)],H.a_ [Attr.href_ (ms (uiPath result.context path))] [text label]]

locationAt :: Config -> JSVal -> IO (Maybe Location)
locationAt cfg value = do
  path <- textProp value "pathname"
  search <- textProp value "search"
  anchor <- T.drop 1 <$> textProp value "hash"
  origin <- textProp value "origin"
  params <- query search
  let route = routeFor cfg path
  pure $ if origin /= cfg.origin || (not (isJust route) && path /= cfg.base <> "/generation" && hosted cfg)
         then Nothing else Just (Location path search anchor (if hosted cfg then route else Nothing) params)

-- Focus changes run after the Miso patch has mounted the destination.
focusPage :: Text -> IO ()
focusPage target = do
  doc <- jsg "document"
  let focus el = do
        options <- json (Map.singleton ("preventScroll" :: Text) True)
        void (el # "focus" $ [options])
  active <- doc ! "activeElement"
  body <- doc ! "body"
  -- A keyboard user may already have moved to the next control while
  -- the page was being drawn. Leave their focus and scroll position alone.
  when (not (T.null target) || active == body) $ focusDestination doc focus target

focusDestination :: JSVal -> (JSVal -> IO ()) -> Text -> IO ()
focusDestination doc focus target = do
  if T.null target then element "#content" focus
  else do
    element "#access" $ \root -> withElement root "#overview:not([hidden]) h1, .task:not([hidden]) h1" $ \heading -> do
      title <- textProp heading "textContent"
      setField doc "title" (title <> " · Hostenv")
      focus heading
    targetElement <- doc # "getElementById" $ [target]
    visible <- present targetElement
    when visible $ do
      belongs <- (targetElement # "matches" $ ["#overview *"::Text]) >>= fromJSValUnchecked
      when belongs (withElement targetElement "a, button" focus)
      run targetElement "scrollIntoView"
  when (T.null target || target == "overview") (void (global # "scrollTo" $ (0::Int,0::Int)))

verify :: Text -> Text -> Comparison
verify expected raw
  | T.any (`elem` ("\r\n"::String)) value || T.count "SHA256:" value /= 1 || not valid =
      Comparison False False "Paste one complete SHA256 fingerprint or one line of console output."
  | fingerprint /= expected = Comparison False False "Fingerprints do not match. Check the server, address and key type before comparing again."
  | otherwise = Comparison False True "Fingerprints match"
  where
    value = T.strip raw
    fingerprint = case T.words value of
      bits:key:rest | T.all isDigit bits, kind:_ <- reverse rest, kind `elem` ["(ED25519)","(RSA)","(ECDSA)"] -> key
      _ -> value
    valid = case T.stripPrefix "SHA256:" fingerprint of
      Just hash -> T.length hash == 43 && T.all (\c -> (isAscii c && isAlphaNum c) || c == '+' || c == '/') hash
      _ -> False

copyText :: JSVal -> Text -> IO ()
copyText button sourceId = do
  doc <- jsg "document"
  source <- doc # "getElementById" $ [sourceId]
  status <- button ! "nextElementSibling"
  value <- textProp source "textContent"
  copied <- attempt (pure False) $ do
    clipboard <- jsg "navigator" >>= (! "clipboard")
    available <- present clipboard
    when available (void ((clipboard # "writeText" $ [value]) >>= await))
    pure available
  if copied then setField status "textContent" (if sourceId=="public-key" then "Public key copied." else "Copied." :: Text)
  else do
    when (sourceId=="public-key") $ element "#show-key" $ \el -> setField el "open" True
    run source "focus"
    selection <- jsg0 "getSelection"
    void (selection # "selectAllChildren" $ [source])
    setField status "textContent" ("Copying was blocked. Copy the selected text."::Text)

-- FormData includes the submitting button and omits disabled controls.
-- Collect it synchronously while the form is still mounted.
events :: Config -> Sink -> IO ()
events cfg dispatch = do
  -- Intercept navigation and submission during the browser event. Run the
  -- update after the synchronous listener returns to the Wasm scheduler.
  let defer action = asyncCallback action >>= void . jsg1 "queueMicrotask"
      sink = defer . dispatch
  doc <- jsg "document"
  let followHistory = jsg "location" >>= locationAt cfg >>= mapM_ (sink . Back)
      prevent event = run event "preventDefault"
      review form = form ! "dataset" >>= flip textProp "review"
  listen global "popstate" (const followHistory)
  listen global "hashchange" (const followHistory)
  listen doc "click" $ \event -> do
    target <- event ! "target"
    closest target "a[href]" $ \link -> do
      modified <- or <$> mapM (flag event) ["metaKey","ctrlKey","shiftKey","altKey"]
      tab <- textProp link "target"
      unless (modified || not (T.null tab)) $ do
        href <- textProp link "href"
        value <- url href
        path <- textProp value "pathname"
        origin <- textProp value "origin"
        if path == cfg.base <> "/logout" && origin == cfg.origin then prevent event >> sink (Logout href)
        else when (hosted cfg) $ locationAt cfg value >>= mapM_ (\loc -> prevent event >> sink (Navigate loc False))
    closest target "#access button" $ \button -> do
      classes <- T.words <$> textProp button "className"
      source <- button ! "dataset" >>= (! "copy")
      present source >>= \yes -> when yes $ do
        sourceId <- fromJSValUnchecked source
        defer (copyText button sourceId)
      closest button ".comparison" $ \form -> do
        key <- review form
        withElement form "[name=console]" $ \input -> do
          when ("manual" `elem` classes) $ do
            withElement form "[name=manual]" $ \check -> setField check "checked" False
            manual <- not <$> flag input "disabled"
            sink (Compare key (Comparison manual False ""))
          when ("verify" `elem` classes) $ withElement form "[name=fingerprint]" $ \expected -> do
            result <- verify <$> textProp expected "value" <*> textProp input "value"
            sink (Compare key result)
            withElement form ".match" $ \message -> do
              when result.matched (run message "focus")
              run message "scrollIntoView"
  listen doc "input" $ \event -> do
    target <- event ! "target"
    closest target "#administration form" $ \_ -> sink Dirty
    closest target "#filter-servers" $ \_ -> textProp target "value" >>= sink . Filter . T.toLower . T.strip
    closest target ".comparison" $ \form -> do
      key <- review form
      withElement form "[name=manual]" $ \check -> withElement form "[name=console]" $ \input -> do
        manual <- flag input "disabled"
        checked <- flag check "checked"
        sink (Compare key (Comparison manual (manual && checked) ""))
  listen doc "focusin" $ \event -> do
    target <- event ! "target"
    closest target "#administration a, #administration button, #administration input" $ \_ ->
      element "#retry-discovery" (\_ -> sink Pause)
  listen doc "change" $ \event -> do
    target <- event ! "target"
    closest target "#permissions-form .sources article" $ \group -> do
      sink Pause
      uses <- nodesOf group "[name=use]"
      withElement group ".select-all" $ \allBox -> do
        when (allBox == target) $ flag allBox "checked" >>= \active -> forM_ uses $ \item -> setField item "checked" active
      selected <- nodesOf doc "#permissions-form .sources [name=use]:checked"
      mapM (flip textProp "value") selected >>= sink . Selection
  listen doc "submit" $ \event -> do
    form <- event ! "target"
    closest form "#administration" $ \_ -> do
      value <- (form # "getAttribute" $ ["action"::Text]) >>= fromJSVal >>= url . fromMaybe ""
      locationAt cfg value >>= mapM_ (\loc -> forM_ loc.route $ \route -> do
        prevent event
        submitter <- event ! "submitter"
        fields <- jsg "FormData" >>= \cls -> new cls (form,submitter)
        method <- textProp form "method"
        if method == "get" then do
          params <- jsg "URLSearchParams" >>= \cls -> new cls [fields]
          setField value "search" params
          locationAt cfg value >>= mapM_ (\address -> sink (Navigate address False))
        else do
          array <- jsg "Array"
          pairs <- (array # "from" $ [fields]) >>= fromJSValUnchecked
          sink (Decide route loc.params pairs))
