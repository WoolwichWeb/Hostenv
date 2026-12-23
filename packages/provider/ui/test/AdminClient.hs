-- Exercise the same decisions as the browser in shell and VM fixtures.
-- The old fixtures compare numeric outcomes and follow local redirects.
-- Those conventions are confined to this test adapter. Only the session
-- lookup uses HTTP. Each inspection and decision uses the real WebSocket.
module Main where

import Control.Exception (bracket)
import Control.Monad (when)
import Data.Aeson qualified as A
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.IO qualified as TIO
import GHC.Generics (Generic)
import Hostenv.Provider.Protocol.V1 qualified as V
import Hostenv.Provider.Protocol.V1.Admin qualified as P
import Hostenv.UI (renderPage)
import Hostenv.UI.Actions qualified as Actions
import Hostenv.UI.Common (uiPath)
import Hostenv.UI.Elements (Views,render)
import Hostenv.UI.State
import Miso.Html.Render (toHtml)
import Network.HTTP.Types.URI (parseQueryText)
import Network.Socket qualified as Net
import Network.WebSockets qualified as WS
import Network.WebSockets.Stream (makeSocketStream)
import System.Console.GetOpt
import System.Environment (getArgs)
import System.Exit (die, exitFailure)
import System.Process (readProcess)
import System.Timeout (timeout)
import Text.Read (readMaybe)

data Session = Session { name, service, socketToken :: Text } deriving (Generic,A.FromJSON)
data Option = Socket String | Cookie String | Data Fields | Output String | Format Text
            | Limit String | Follow | Fail | Quiet deriving Eq

options :: [OptDescr Option]
options =
  [ Option "" ["unix-socket"] (ReqArg Socket "PATH") ""
  , Option "b" ["cookie"] (ReqArg Cookie "COOKIE") ""
  , Option "o" ["output"] (ReqArg Output "FILE") ""
  , Option "w" ["write-out"] (ReqArg (Format . T.pack) "FORMAT") ""
  , Option "d" ["data"] (ReqArg (Data . map (\(k,v) -> (k,fromMaybe "" v)) . parseQueryText . TE.encodeUtf8 . T.pack) "FIELDS") ""
  , Option "" ["data-urlencode"] (ReqArg (Data . pure . fmap (T.drop 1) . T.breakOn "=" . T.pack) "FIELD") ""
  , Option "" ["max-time"] (ReqArg Limit "SECONDS") ""
  , Option "" ["max-redirs"] (ReqArg (const Quiet) "COUNT") ""
  , Option "L" ["location"] (NoArg Follow) ""
  , Option "sS" ["silent","show-error"] (NoArg Quiet) ""
  , Option "f" ["fail"] (NoArg Fail) "" ]

main :: IO ()
main = getOpt Permute options <$> getArgs >>= \case
  (opts,[url],[]) | socket:_ <- [path | Socket path <- opts] -> do
    let limit = last (60:[n | Limit arg <- opts, Just n <- [readMaybe arg]])
        cookie = last ("":[c | Cookie c <- opts])
        form = case [fields | Data fields <- opts] of [] -> Nothing; xs -> Just (concat xs)
    result <- timeout (limit * 1000000) (request socket cookie (elem Follow opts) (T.pack url) form)
    (code,destination,body) <- maybe (die ("Timed out waiting for " <> url)) pure result
    case [path | Output path <- opts] of
      path:_ -> BL.writeFile path body
      [] -> BL.putStr body
    mapM_ (TIO.putStr . T.replace "%{http_code}" (T.pack (show code)) . T.replace "%{redirect_url}" destination)
      [format | Format format <- opts]
    when (code >= 400 && elem Fail opts) exitFailure
  (_,_,errors) -> die ("Supply --unix-socket, a session cookie and the review address. " <> unlines errors)

type Outcome = (Int,Text,BL.ByteString)

request :: FilePath -> String -> Bool -> Text -> Maybe Fields -> IO Outcome
request path cookie follow url fields = do
  session <- readProcess "curl" ["--silent","--show-error","--unix-socket",path,"--cookie",cookie,"http://localhost/ui/session"] ""
  case A.decodeStrict (TE.encodeUtf8 (T.pack session)) of
    Nothing -> pure (403,"","")
    Just current -> do
      let token = maybe current.socketToken (fromMaybe "" . lookup "csrf") fields
          headers = [("Origin",TE.encodeUtf8 current.service),("Cookie",TE.encodeUtf8 (T.pack cookie))]
      bracket (Net.socket Net.AF_UNIX Net.Stream Net.defaultProtocol) Net.close $ \sock -> do
        Net.connect sock (Net.SockAddrUnix path)
        stream <- makeSocketStream sock
        WS.runClientWithStream stream "localhost" "/api/v1" WS.defaultConnectionOptions headers $ \ws -> do
          WS.sendTextData ws (A.encode (V.Browser token))
          receive ws >>= \case
            V.Accepted -> review ws current follow url fields
            V.Refused _ -> pure (403,"","")
            other -> die ("Unexpected authentication reply " <> show other)

receive :: WS.Connection -> IO V.Reply
receive ws = do
  V.Frame _ reply <- WS.receiveData ws >>= either die pure . A.eitherDecode
  pure reply

review :: WS.Connection -> Session -> Bool -> Text -> Maybe Fields -> IO Outcome
review ws session follow url fields = do
  let (address,search) = T.breakOn "?" (T.takeWhile (/='#') url)
      params = parseQueryText (TE.encodeUtf8 search)
      submitted = fromMaybe [] fields
  route <- maybe (die ("Unknown review address " <> T.unpack address)) pure
    (T.stripPrefix "http://localhost/ui" address >>= (`lookup` routes))
  case maybe (Right (Actions.inspect route params)) (Actions.decision route params) fields of
    Left why -> pure (400,"",BL.fromStrict (TE.encodeUtf8 why))
    Right command -> do
      WS.sendTextData ws (A.encode (V.Request (if follow then "review" else "inspect") (V.Admin command)))
      receive ws >>= \case
        V.Report info outcome -> do
          let ctx = Context "/ui" info.repository info.gitlabHosts info.flakeRoot info.dataDir session.name True defaults
          case Actions.resolve route params submitted outcome of
            Actions.Open next -> do
              let dest = "http://localhost" <> uiPath ctx next
              if follow then review ws session False dest Nothing else pure (302,dest,"")
            Actions.Display page -> do
              let views = snd (render (renderPage ctx page)) :: Views () ()
              pure (status outcome,"",toHtml views)
        other -> die ("Expected a provider observation, received " <> show other)
  where
    status = \case
      P.Rejected _ -> 409
      P.ConnectionFailed{} -> 409
      P.MigrationChanged{} -> 409
      P.ServerState (Just P.AccessFailed{}) _ _ _ _ -> 409
      P.Permissions _ _ _ (_:_) -> 409
      P.Unavailable _ | fields == Nothing && "register-project" `T.isInfixOf` url -> 404
      P.Unavailable _ -> 500
      P.ProjectRejected _ -> 500
      _ -> 200
