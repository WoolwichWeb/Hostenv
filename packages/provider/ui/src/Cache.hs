{-# LANGUAGE ForeignFunctionInterface #-}
module Cache where

import Browser
import Control.Concurrent.MVar
import Control.Exception (finally)
import Control.Monad (foldM, unless, void, when)
import Data.Aeson (FromJSON(..),ToJSON,(.:?),(.!=),withObject)
import Data.Aeson qualified as A
import Data.IORef
import Data.Aeson.Types (parseMaybe)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Generics (Generic)
import Hostenv.Provider.Protocol.V1 qualified as V
import Miso.DSL hiding (new)
import Text.Read (readMaybe)

data Copy = Copy {format :: Int, cursor :: Text, view :: V.Snapshot, saved :: Double}
  deriving (Eq,Generic,FromJSON,ToJSON)

-- The generation lives with the publisher. Only the reference and the
-- proposed scope belong here. Opening this record never submits a command.
data Review = Review
  { identifier, publisher, revision, generation :: Text, target :: V.Target }
  deriving (Eq,Generic,FromJSON,ToJSON)

-- Remember deployment intent only. Never persist credentials, output,
-- repository approvals or the contents of a server comparison.
data Entry = Entry {copy :: Maybe Copy, publisher :: Text, requests :: [Text], proposals :: [(Text,V.Command)], reviews :: [Review]}
  deriving (Eq,Generic,ToJSON)

instance FromJSON Entry where
  parseJSON = withObject "Saved provider" $ \o -> do
    raw <- o .:? "copy"
    let view = case raw >>= parseMaybe parseJSON of
          Just c | c.format == 1 && not (T.null c.cursor) -> Just c
          _ -> Nothing
    Entry view <$> o .:? "publisher" .!= "" <*> o .:? "requests" .!= [] <*> o .:? "proposals" .!= []
      <*> o .:? "reviews" .!= []

empty :: Entry
empty = Entry Nothing "" [] [] []

apply :: [V.Change] -> V.Snapshot -> Maybe V.Snapshot
apply changes v = foldM edit v changes
  where
    edit old (V.Header header) = Just header{V.projects=old.projects,V.servers=old.servers,V.deployments=old.deployments}
    edit old (V.Set group i value) = case group of
      V.Projects -> (\xs -> old{V.projects=xs}) <$> replace old.projects
      V.Servers -> (\xs -> old{V.servers=xs}) <$> replace old.servers
      V.Deployments -> (\xs -> old{V.deployments=xs}) <$> replace old.deployments
      where
        replace xs = case (splitAt i xs,value) of
          ((before,rest),Just x) | length before == i -> Just (before <> (x:drop 1 rest))
          ((before,[_]),Nothing) | length before == i -> Just before
          _ -> Nothing

save :: Text -> Copy -> Entry -> Entry
save publisher incoming entry
  | Just old <- entry.copy, newer old = entry
  | otherwise = entry{publisher,copy=Just incoming}
  where
    newer old = case (T.splitOn "." old.cursor,T.splitOn "." incoming.cursor) of
      ([a,n],[b,m]) | a == b -> (readMaybe (T.unpack n) :: Maybe Int) > readMaybe (T.unpack m)
      _ -> old.saved > incoming.saved

-- Apply the same edits to the live view, the IndexedDB transaction and
-- a read that started before the user finished or cancelled a review.
data Edit = Pending Text (Maybe V.Command) | Reviewed Text (Maybe Review)
  deriving Eq

-- During a read the newest edits are at the front of the list.
applyEdits :: [Edit] -> Entry -> Entry
applyEdits edits entry = foldr applyEdit entry edits
  where
    applyEdit (Pending key command) e = e
      { requests = maybe id (const (<> [key])) command (filter (/=key) e.requests)
      , proposals = [(key,task) | Just task@V.Submit{} <- [command]] <> filter ((/=key) . fst) e.proposals }
    applyEdit (Reviewed key saved) e = e
      { reviews = [r | Just r <- [saved]] <> filter ((/=key) . (.identifier)) e.reviews }

-- Register the handlers in the same browser task as the request. If the
-- Haskell thread yields first, IndexedDB can finish an empty transaction
-- before we have asked for its object store.
foreign import javascript safe
  "let req; try { req = globalThis.indexedDB.open('hostenv', 1); } catch { $2(); return null; } \
  \req.onupgradeneeded = () => req.result.createObjectStore('providers'); \
  \req.onsuccess = $1; req.onerror = $2; return req;"
  openDatabase :: JSVal -> JSVal -> IO JSVal

foreign import javascript safe
  "try { const tx = $1.transaction('providers', $2); \
  \tx.oncomplete = $5; tx.onabort = $6; \
  \const store = tx.objectStore('providers'); const req = store.get($3); \
  \req.onsuccess = () => $4(store, req.result); } catch { $6(); }"
  readProvider :: JSVal -> JSVal -> JSVal -> JSVal -> JSVal -> JSVal -> IO ()

data Store = Store Text (IORef Bool) deriving Eq

openStore :: Text -> IO Store
openStore key = Store key <$> newIORef False

data Operation = Read | Write (Entry -> Entry) | Clear

transaction :: Store -> Operation -> IO (Maybe Entry)
transaction (Store key disposed) operation = attempt (pure Nothing) $ do
  let clearing = case operation of Clear -> True; _ -> False
  when clearing (writeIORef disposed True)
  gate <- newEmptyMVar
  let finish = void . tryPutMVar gate
  success <- asyncCallback (finish True)
  failure <- asyncCallback (finish False)
  opened <- openDatabase success failure
  ok <- takeMVar gate
  if not ok then pure Nothing else do
    db <- opened ! "result"
    flip finally (run db "close") $ do
      cancelled <- readIORef disposed
      if cancelled && not clearing then pure Nothing else do
        let mode :: Text
            mode = case operation of Read -> "readonly"; _ -> "readwrite"
        access <- toJSVal mode
        storeKey <- toJSVal key
        result <- newIORef empty
        -- IndexedDB permits the write only during the request callback.
        -- Update requests and the cursor together, even with several tabs.
        got <- syncCallback2 $ \store current -> do
          cancelled <- readIORef disposed
          unless (cancelled && not clearing) $ do
            entry <- fromMaybe empty <$> parse current
            writeIORef result entry
            case operation of
              Read -> pure ()
              Clear -> void (store # "delete" $ [key])
              Write f -> do
                value <- json (f entry)
                void (store # "put" $ (value,key))
        readProvider db access storeKey got success failure
        committed <- takeMVar gate
        if committed then Just <$> readIORef result else pure Nothing
