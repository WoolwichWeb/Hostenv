module Hostenv.Provider.Feed (History, empty, changes, advance) where

import Data.Text (Text)
import Data.Text qualified as T
import Hostenv.Provider.Protocol.V1 qualified as V

data History = History Text Int (Maybe V.Snapshot) [(Text,V.Reply)]

empty :: Text -> History
empty prefix = History prefix 0 Nothing []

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

-- A cursor names the snapshot before a batch of edits. The history
-- contains only consecutive changes for one authorised audience.
advance :: History -> V.Snapshot -> Maybe Text -> (History,Text,[V.Reply])
advance (History prefix n current logEntries) view previous =
  (History prefix next (Just view) entries,cursor next,replay)
  where
    cursor i = prefix <> "." <> T.pack (show i)
    changed = current /= Just view
    next = if changed then n+1 else n
    entries = case current of
      Just old | changed -> take 128 ((cursor n,V.Changes (cursor n) (cursor next) (changes old view)):logEntries)
      _ -> logEntries
    replay = case previous of
      Just p | p == cursor next -> []
      Just p | found@(_:_) <- dropWhile ((/= p) . fst) (reverse entries) -> map snd found
      _ -> [V.View (cursor next) view]
