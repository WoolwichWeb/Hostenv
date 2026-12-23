module Navigation where

import Admin qualified
import Browser
import Control.Monad (forM_,when,unless)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust,isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Hostenv.Provider.Protocol.V1 qualified as V
import Hostenv.Provider.Protocol.V1.Admin qualified as P
import Hostenv.UI.State qualified as A
import Hostenv.UI.Actions qualified as Actions
import Hostenv.UI.Common (uiPath)
import Miso (get,put,modify,io,io_,issue,sync_,withSink)
import Miso.DSL (jsg,setField)
import Miso.String (ms)
import Miso.WebSocket qualified as WS
import Model
import Session qualified

send :: Text -> V.Command -> App
send key cmd = do
  m <- get
  forM_ m.socket $ \ws -> when m.accepted (WS.sendText ws (ms (encode (V.Request key cmd))))

page :: Location -> Text
page loc = loc.path <> loc.search

href :: Location -> Text
href loc = page loc <> if T.null loc.anchor then "" else "#" <> loc.anchor

focus :: Text -> App
focus target = do
  m <- get
  forM_ m.screen $ \s -> withSink (\sink -> Session.later 20 (sink (Focus s.id target)))

move :: Maybe Bool -> Location -> App
move history loc = do
  m <- get
  if loc.route == Just A.Servers && maybe False (not . (.session.active)) m.account
    then io_ (assign (href loc))
    else do
      forM_ history $ \replace -> sync_ (push replace (href loc))
      -- Following a bookmark on the open page keeps the current observation.
      -- A redirect after a decision must fetch its result, even on the same page.
      if history /= Just True && page loc == page m.location && loc.anchor /= m.location.anchor && isJust m.screen
        then do
          put m{location=loc,alert=""}
          focus loc.anchor
        else do
          put m{location=loc,screen=Nothing,inspection=Nothing,dirty=False,paused=False,
                refreshing=False,filterText="",selection=Nothing,comparisons=Map.empty,alert=""}
          inspect False

canInspect :: Model -> Bool
canInspect m = m.accepted && isJust m.location.route &&
  (m.current || not (dashboard m.location)) &&
  not (maybe False (\d -> d.page == page m.location) m.decision)

inspect :: Bool -> App
inspect background = do
  m <- get
  when (canInspect m) $
    io (Query <$> identifier <*> pure background <*> pure m.location)

queryScreen :: Text -> Bool -> Location -> App
queryScreen key background loc = do
  m <- get
  forM_ loc.route $ \route -> when (loc == m.location && canInspect m) $ do
    let params = loc.params <> [("status",Nothing) | background && route `elem` [A.ProjectsHome,A.DeploymentList,A.Servers]]
    put m{inspection=Just key,refreshing=background && isJust m.screen && not (online m)}
    send key (V.Admin (Actions.inspect route params))

decide :: A.Route -> A.Query -> A.Fields -> App
decide route params fields = do
  m <- get
  when (online m && isNothing m.decision) $ case Actions.decision route params fields of
    Left reason -> put m{receipt=reason}
    Right (P.ChangePermissions _ Nothing _ (P.Allow uses))
      | Just selected <- m.selection, any (`notElem` selected) uses ->
          put m{receipt="Check the selected repositories again. The permissions on the form differ from your selection."}
    Right action -> do
      let label = maybe "Administration" (.title) m.screen
          pending = Decision "" (page m.location) label route params fields
          -- Even an untouched form must keep newly offered uses out of a retry.
          selection = case action of
            P.ChangePermissions _ Nothing _ (P.Allow uses) -> Just uses
            _ -> m.selection
      put m{decision=Just pending,selection,inspection=Nothing,receipt="",outcome=Nothing,destination=Nothing}
      io $ do
        key <- identifier
        pure (SendDecision pending{identifier=key} action)

-- A new observation can contain a newly signed proof for an unchanged key.
-- Keep the proof that accompanied the operator's comparison.
preserve :: Screen -> Screen -> Screen
preserve old new = case new.task of
  A.ServerAccess notice (Right access) identity change status ->
    new{task=A.ServerAccess notice (Right access{P.servers=map keep access.servers}) identity change status}
  _ -> new
  where
    proofs = Map.fromList [(key.review,key.proof) | s <- Admin.servers old, key <- Admin.keys s]
    retain (key :: P.HostKey) = key{P.proof=Map.findWithDefault key.proof key.review proofs}
    keep (s :: P.Server) = case s.trust of
      P.ReviewKey host prior offered -> s{P.trust=P.ReviewKey host prior (fmap retain offered)}
      _ -> s

display :: Text -> Bool -> Screen -> App
display key submitted fresh = do
  m <- get
  let task = fresh.task
      target = m.location.anchor
      servers = m.location.route == Just A.Servers
      background = isJust m.screen && not submitted
      notice = case task of A.ServerAccess (Just _) _ _ _ _ -> True; _ -> False
      gone = servers && "server-" `T.isPrefixOf` target && isNothing (Admin.server target fresh)
      overview = gone || (notice && "server-" `T.isPrefixOf` target)
      loc = if overview then m.location{anchor="overview"} else m.location
      view = case m.screen of
        Just old | background && servers -> preserve old fresh
        _ -> fresh
      changed = case m.screen of
        Just old | background && servers && "server-" `T.isPrefixOf` target &&
                   Admin.version target old /= Admin.version target view -> Just old
        _ -> Nothing
      message
        | notice = ""
        | gone = "This server or its address has changed. Open Server identities to check the current list."
        | Just old <- changed = "The server identity changed. Earlier fingerprints " <> Admin.fingerprints target old <>
            ". Current fingerprints " <> Admin.fingerprints target view <> ". Compare the current key before approving it."
        | submitted = ""
        | otherwise = m.alert
      reset = not background || isJust changed || gone
  if background && not servers && m.dirty then put m{refreshing=False} else do
    when overview (sync_ (push True (href loc)))
    put m{location=loc,screen=Just view,inspection=Just key,refreshing=False,alert=message,
          comparisons=if reset then Map.empty else m.comparisons,dirty=m.dirty && not reset}
    io_ (jsg "document" >>= \d -> setField d "title" view.title)
    unless (background && not overview) (focus loc.anchor)
    when (case task of A.RepositoryAccess _ _ _ _ _ _ _ _ _ _ (Right r) -> any (.retryDiscovery) r.entries; _ -> False) $
      withSink (\sink -> Session.later 60000 (sink (Refresh key)))

redirect :: Text -> App
redirect path = do
  m <- get
  if maybe False (.session.active) m.account then io $ do
    loc <- url path >>= Admin.locationAt m.config
    pure (maybe (Move path) (\dest -> Navigate dest True) loc)
  else io_ (assign path)

reply :: Text -> V.Reply -> App
reply key result = do
  m <- get
  let pending = case m.decision of
        Just choice | choice.identifier == key -> Just choice
        _ -> Nothing
      here = maybe True ((==page m.location) . (.page)) pending
      label = maybe "" (\choice -> choice.label <> " · ") pending
      resolved observation = case pending of
        Just choice -> Actions.resolve choice.route choice.params choice.fields observation
        Nothing -> maybe (Actions.Display (A.Failed "Reopen the review.")) (\r -> Actions.resolve r m.location.params [] observation) m.location.route
  when (isJust pending || m.inspection == Just key) $ do
    when (isJust pending) (put m{decision=Nothing,refreshing=False})
    case result of
      V.Report info observation -> do
        let ctx = Admin.context m info
        case resolved observation of
          Actions.Open path -> do
            let dest = uiPath ctx path
            if here then redirect dest
              else modify (\s -> s{receipt=label <> "The service has replied.",destination=Just dest})
          Actions.Display task -> do
            let resultScreen = Admin.screen key ctx task
            if here then display key (isJust pending) resultScreen
              else modify (\s -> s{receipt=label <> "The service has replied.",outcome=Just resultScreen})
      V.Refused why -> modify (\s -> s{receipt=label <> why,refreshing=False})
      _ -> pure ()
