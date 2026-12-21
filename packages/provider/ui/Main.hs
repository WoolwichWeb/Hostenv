{-# LANGUAGE ForeignFunctionInterface #-}
module Main where

import Control.Concurrent (threadDelay)
import Data.Aeson qualified as A
import Data.ByteString.Lazy qualified as BL
import Data.Text (Text)
import Data.List (nub)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Miso.DSL (global, (#), fromJSVal)
import Hostenv.Provider.Protocol.V1 qualified as V
import Miso hiding (view,update)
import Miso.Html
import Miso.Html.Property (class_, disabled_, role_, value_)
import Miso.String (ms, fromMisoString)
import Miso.WebSocket qualified as WS

foreign export javascript "hs_start" main :: IO ()
browserValue :: MisoString -> IO Text
browserValue name = do
    value <- global # ("hostenvValue" :: MisoString) $ [name]
    maybe "" id <$> fromJSVal value

data Model = Model
    { connection :: WS.WebSocket, snapshot :: Maybe V.Snapshot, cursor :: Maybe Text
    , requestId :: Text, active :: Maybe (Text,Int), messages :: [Text], notice :: Text
    , choice :: Text, generation :: Text, online :: Bool, denied :: Bool, retrying :: Bool
    } deriving Eq
data Action = Connect | Resubscribe | Open WS.WebSocket | Incoming MisoString | Closed | Error MisoString
            | EnterRequest MisoString | Follow | Send Text V.Task | Submit Text V.Task Text | ChooseTarget MisoString | ChooseGeneration MisoString

encode :: A.ToJSON a => a -> MisoString
encode = ms . TE.decodeUtf8 . BL.toStrict . A.encode

update :: MisoString -> MisoString -> Action -> Effect () () Model Action
update url token = \case
    Connect -> WS.connectText url Open (const Closed) Incoming Error
    Resubscribe -> do
        m <- get
        if m.retrying && not m.denied then
            WS.sendText m.connection (encode (V.Request "projects" (V.Subscribe Nothing)))
        else pure ()
    Open socket -> do
        modify (\m -> m{connection = socket})
        WS.sendText socket (encode (V.Browser (fromMisoString token)))
    Closed -> do
        m <- get
        if m.denied then pure () else do
            modify (\s -> s{online = False,retrying = False,notice = "Disconnected. Reconnecting…"})
            io (threadDelay 2000000 >> pure Connect)
    Error why -> modify (\m -> m{notice = fromMisoString why})
    ChooseTarget s -> modify (\m -> m{choice = fromMisoString s})
    ChooseGeneration s -> modify (\m -> m{generation = fromMisoString s})
    EnterRequest value -> modify (\m -> m{requestId = T.strip (fromMisoString value)})
    Follow -> do
        m <- get
        if m.online && m.active == Nothing && not (T.null m.requestId) then do
            modify (\s -> s{active = Just (m.requestId,0),messages = [],notice = "Retrieving request " <> m.requestId})
            WS.sendText m.connection (encode (V.Request "history" (V.Follow m.requestId 0)))
        else pure ()
    Send revision task -> io (Submit revision task <$> browserValue "identifier")
    Submit revision task key -> do
        m <- get
        case m.snapshot of
            Just v | m.online, v.revision == revision, Nothing <- m.active -> do
                modify (\s -> s{requestId = key,active = Just (key,0),messages = [],notice = "Submitting " <> key})
                WS.sendText m.connection (encode (V.Request key (V.Submit revision task)))
            _ -> modify (\s -> s{notice = "Check the connection and review the current revision before submitting."})
    Incoming raw -> do
        m <- get
        let send key op = WS.sendText m.connection (encode (V.Request key op))
            finish msg = modify (\s -> s{active = Nothing,notice = msg})
        case A.eitherDecodeStrict' (TE.encodeUtf8 (fromMisoString raw)) of
            Left _ -> finish "Could not read the service reply. Check the installed protocol version."
            Right (V.Frame key reply) -> case reply of
                V.Accepted | key == "session" -> do
                    send "projects" (V.Subscribe m.cursor)
                    case m.active of
                        Just (k,n) -> send k (V.Follow k n)
                        _ -> pure ()
                V.Accepted -> modify (\s -> s{notice = "Following request " <> key})
                V.View pos v -> modify (\s -> s{snapshot = Just v,cursor = Just pos,online = True,retrying = False,
                    notice = if s.online then s.notice else "Connected"})
                V.Current _ -> modify (\s -> s{online = True,notice = "Connected"})
                V.Progress n msg -> modify (\s -> s{messages = take 150 (msg:s.messages),
                    active = Just (s.requestId,n),notice = "Following request " <> s.requestId})
                V.Finished _ msg -> finish msg
                V.Refused msg | key == "access" -> modify (\s -> s{snapshot = Nothing, cursor = Nothing,
                    messages = [], requestId = "", choice = "", generation = "", active = Nothing, online = False, denied = True, notice = msg})
                V.Refused msg | key == "projects" -> do
                    -- The local socket can stay open when the remote provider restarts.
                    modify (\s -> s{snapshot = Nothing,cursor = Nothing,messages = [],online = False,
                        retrying = True,notice = msg})
                    io (threadDelay 5000000 >> pure Resubscribe)
                V.Revision _ -> pure ()
                V.Refused msg -> finish msg

view :: Model -> View () () Model Action
view m = main_ [] $
    [header_ [] [strong_ [] [text "HOSTENV"], span_ [role_ "status"] [text (ms m.notice)]]] <>
    case m.snapshot of
        Nothing -> [p_ [] [text "Open the private link from your terminal or sign in to the provider service." ] | m.denied]
        Just v ->
            let V.Inventory nodes profiles = case saved >>= flip lookup v.inventories of
                    Just plan -> plan
                    Nothing -> V.Inventory v.nodes v.profiles
                targets = ("All servers", V.Fleet) :
                    [(node,V.Server node) | node <- nodes] <>
                    [(profile <> " on " <> node,V.Environment profile (Just node)) | (profile,node) <- profiles]
                selected = lookup (if T.null m.choice then "All servers" else m.choice) targets
                generations = nub (v.prepared <> maybe [] pure v.selected)
                saved = if T.null m.generation then Nothing else Just m.generation
                action task label = button_ (onClick (Send v.revision task):[disabled_ | not m.online || m.active /= Nothing || T.null v.revision]) [text label]
                card heading content = section_ [] [h2_ [] [text heading],
                    if null content then p_ [] [text "No records yet."] else ul_ [] [li_ [] [text (ms t)] | t <- content]]
                option item = option_ [value_ (ms item)] [text (ms item)]
            in [ h1_ [] [text "Projects"]
               , p_ [] [text (ms (v.publisher <> "  ·  " <> if T.null v.revision then "Branch unavailable" else v.revision))]
               , div_ [] [p_ [] [text (ms ("Managed checkout  " <> revision))] | Just revision <- [v.checkoutRevision], revision /= v.revision]
               , div_ [class_ "columns"] [card "Environments" v.projects,card "Servers" v.servers]
               , section_ []
                    [ h2_ [] [text "Deployment"]
                    , p_ [] [text (ms ("Selected generation  " <> maybe "None" id v.selected))]
                    , label_ [] [text "Deploy to ",select_ [onChange ChooseTarget,value_ (ms (if T.null m.choice then "All servers" else m.choice))]
                        ([option_ [value_ (ms m.choice), disabled_] [text "Choose a target"] | selected == Nothing] <> map (option . fst) targets)]
                    , label_ [] [text "Generation ",select_ [onChange ChooseGeneration,value_ (ms m.generation)]
                        (option_ [value_ ""] [text "Working configuration"] : map option generations)]
                    , case selected of
                        Just target | all (`elem` generations) saved -> div_ [] $
                            [action (V.Preview target) "Preview changes" | saved == Nothing] <>
                            [action V.Prepare "Prepare generation" | saved == Nothing] <>
                            [action (V.Deploy saved target) "Deploy"]
                        _ -> p_ [] [text "The plan has changed. Choose a current generation and target."]
                    ]
               , section_ []
                    [ h2_ [] [text "Request progress"]
                    , label_ [] [text "Request identifier ",
                        input_ ([value_ (ms m.requestId),onInput EnterRequest] <> [disabled_ | m.active /= Nothing])]
                    , button_ (onClick Follow:[disabled_ | T.null m.requestId || not m.online || m.active /= Nothing]) [text "Follow request"]
                    , pre_ [] [text (ms (T.unlines (reverse m.messages)))] ]
               , card "Deployments" v.deployments ]

main :: IO ()
main = do
    url <- ms <$> browserValue "endpoint"
    token <- ms <$> browserValue "session"
    let initial = Model WS.emptyWebSocket Nothing Nothing "" Nothing [] "Connecting…" "" "" False False False
    startApp defaultEvents ((component initial (update url token) view){mount = Just Connect} :: App Model Action)
