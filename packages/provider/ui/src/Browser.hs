module Browser where

import Control.Exception (catch,SomeException)
import Control.Monad (when, void)
import Data.Aeson qualified as A
import Data.ByteString.Lazy qualified as BL
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Miso.DSL
import Miso.String (MisoString,ms)

encode :: A.ToJSON a => a -> Text
encode = TE.decodeUtf8 . BL.toStrict . A.encode

decode :: A.FromJSON a => Text -> Maybe a
decode = A.decodeStrict' . TE.encodeUtf8

-- The browser may deny access to storage, including property access.
attempt :: IO a -> IO a -> IO a
attempt fallback action = action `catch` \(_ :: SomeException) -> fallback

textProp :: JSVal -> MisoString -> IO Text
textProp obj name = obj ! name >>= fromJSValUnchecked

flag :: JSVal -> MisoString -> IO Bool
flag obj name = obj ! name >>= fromJSValUnchecked

present :: JSVal -> IO Bool
present obj = not . or <$> sequence [isNull obj,isUndefined obj]

withElement :: JSVal -> Text -> (JSVal -> IO ()) -> IO ()
withElement root selector f = do
  el <- root # "querySelector" $ [selector]
  ok <- present el
  when ok (f el)

element :: Text -> (JSVal -> IO ()) -> IO ()
element selector f = jsg "document" >>= \doc -> withElement doc selector f

closest :: JSVal -> Text -> (JSVal -> IO ()) -> IO ()
closest target selector f = do
  el <- target # "closest" $ [selector]
  ok <- present el
  when ok (f el)

nodesOf :: JSVal -> Text -> IO [JSVal]
nodesOf obj selector = do
  items <- obj # "querySelectorAll" $ [selector]
  arr <- jsg "Array"
  (arr # "from" $ [items]) >>= fromJSValUnchecked

listen :: JSVal -> Text -> (JSVal -> IO ()) -> IO ()
listen obj name f = do
  callback <- if name == "click" || name == "submit" then syncCallback1 f else asyncCallback1 f
  void (obj # "addEventListener" $ (name,callback))

run :: JSVal -> MisoString -> IO ()
run obj key = void (obj # key $ ())

json :: A.ToJSON a => a -> IO JSVal
json value = do
  api <- jsg "JSON"
  api # "parse" $ [encode value]

parse :: A.FromJSON a => JSVal -> IO (Maybe a)
parse value = do
  api <- jsg "JSON"
  valid <- present value
  if valid then decode <$> ((api # "stringify" $ [value]) >>= fromJSValUnchecked)
           else pure Nothing

identifier :: IO Text
identifier = do
  crypto <- jsg "crypto"
  (crypto # "randomUUID" $ ()) >>= fromJSValUnchecked

now :: IO Double
now = do
  date <- jsg "Date"
  (date # "now" $ ()) >>= fromJSValUnchecked

stamp :: Double -> IO Text
stamp at = do
  date <- jsg "Date" >>= \cls -> new cls [at]
  (date # "toLocaleString" $ ["en-GB" :: Text]) >>= fromJSValUnchecked

expiry :: Text -> IO Double
expiry date = do
  dates <- jsg "Date"
  (dates # "parse" $ [date]) >>= fromJSValUnchecked

address :: IO Text
address = jsg "location" >>= flip textProp "href"

assign :: Text -> IO ()
assign path = jsg "location" >>= \loc -> void (loc # "assign" $ [path])

push :: Bool -> Text -> IO ()
push replace path = do
  history <- jsg "history"
  void (history # (if replace then "replaceState" else "pushState") $ (jsNull,"" :: Text,path))

reload :: IO ()
reload = jsg "location" >>= flip run "reload"

url :: Text -> IO JSVal
url path = do
  href <- address
  jsg "URL" >>= \cls -> new cls (path,href)

meta :: Text -> IO Text
meta name = do
  doc <- jsg "document"
  item <- doc # "querySelector" $ ["meta[name=" <> name <> "]"]
  textProp item "content"

foreign import javascript safe "return globalThis.sessionStorage" tabStorage :: IO JSVal

readTab :: Text -> IO (Maybe Text)
readTab key = attempt (pure Nothing) $ do
  storage <- tabStorage
  (storage # "getItem" $ [key]) >>= fromJSVal

storeTab :: Text -> Maybe Text -> IO ()
storeTab key value = attempt (pure ()) $ do
  storage <- tabStorage
  void $ case value of
    Just v -> storage # "setItem" $ (key,v)
    Nothing -> storage # "removeItem" $ [key]

-- Preserve a bare query flag separately from a key with an empty value.
query :: Text -> IO [(Text,Maybe Text)]
query search = mapM pair (filter (not . T.null) (T.splitOn "&" (T.drop 1 search)))
  where
    pair item = do
      params <- jsg "URLSearchParams" >>= \cls -> new cls [item]
      array <- jsg "Array"
      pairs <- (array # "from" $ [params]) >>= fromJSValUnchecked
      pure $ case pairs of
        (k,v):_ -> (k,if "=" `T.isInfixOf` item then Just v else Nothing)
        _ -> ("",Nothing)
