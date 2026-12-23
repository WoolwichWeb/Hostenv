{-# LANGUAGE OverloadedRecordDot, OverloadedStrings #-}
module Hostenv.Provider.Subscription (Feed, new, watch, changes) where

import Control.Concurrent
import Control.Monad (when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except
import Data.Text (Text)
import qualified Data.Text as T
import GHC.Clock (getMonotonicTimeNSec)
import Data.Word (Word64)
import Hostenv.Provider.ProjectUpdates (Planning)
import qualified Hostenv.Provider.Protocol.V1 as V
import Hostenv.Provider.Util (randomToken)

-- One history per provider process. The random prefix prevents a cursor
-- from being reused when the service (or the private session) restarts.
data History = History Text Int Word64 (Maybe V.Snapshot) [(Text,V.Reply)]
type Feed = MVar History

new :: IO Feed
new = do
  prefix <- randomToken 16
  newMVar (History prefix 0 0 Nothing [])

changes :: V.Snapshot -> V.Snapshot -> [V.Change]
changes old newView =
  [V.Header (header newView) | header newView /= header old] <>
  edits V.Projects old.projects newView.projects <>
  edits V.Servers old.servers newView.servers <>
  edits V.Deployments old.deployments newView.deployments
  where
    header s = s{V.projects=[],V.servers=[],V.deployments=[]}
    edits group before after =
      [V.Set group i (Just x) | (i,x,y) <- zip3 [0..] after (map Just before <> repeat Nothing), Just x /= y] <>
      [V.Set group i Nothing | i <- reverse [length after .. length before - 1]]

watch :: Feed -> Planning V.Snapshot -> Maybe Text -> (V.Reply -> IO ()) -> Planning ()
watch feed load = loop (0 :: Int)
  where
    loop ticks previous send = do
      (pos,replies) <- ExceptT $ modifyMVar feed $ \history@(History prefix n at current logEntries) -> do
        now <- getMonotonicTimeNSec
        -- Serialising the read and publication prevents a slower reader
        -- overwriting an update another tab has already received.
        value <- case current of
          Just cached | now - at < 900000000 -> pure (Right cached)
          _ -> runExceptT load
        case value of
          Left problem -> pure (history,Left problem)
          Right view -> do
            let cursor i = prefix <> "." <> T.pack (show i)
                changed = current /= Just view
                next = if changed then n+1 else n
                entries = case current of
                  Just old | changed -> take 128 ((cursor n,V.Changes (cursor n) (cursor next) (changes old view)):logEntries)
                  _ -> logEntries
                replay = case previous of
                  Just p | p == cursor next -> []
                  Just p | found@(_:_) <- dropWhile ((/= p) . fst) (reverse entries) -> map snd found
                  _ -> [V.View (cursor next) view]
                stamp = if now - at < 900000000 && not changed then at else now
            pure (History prefix next stamp (Just view) entries, Right (cursor next,replay))
      lift $ do
        mapM_ send replies
        when (ticks `mod` 10 == 0) (send (V.Current pos))
        threadDelay 1500000
      loop (ticks+1) (Just pos) send
