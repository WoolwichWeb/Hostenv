{-# LANGUAGE OverloadedStrings #-}
module Hostenv.Provider.Subscription (Feed, new, authorised, subscribe, watch, publish) where

import Control.Concurrent
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except
import qualified Data.Aeson as A
import qualified Data.ByteString.Lazy as BL
import Data.Text (Text)
import Data.Word (Word64)
import GHC.Clock (getMonotonicTimeNSec)
import qualified Hostenv.Provider.Client as Client
import qualified Hostenv.Provider.Feed as Feed
import Hostenv.Provider.ProjectUpdates (Planning)
import qualified Hostenv.Provider.Protocol.V1 as V

-- External observations may take some time. Discard them if access
-- changed while the caller was reading the checkout or servers.
authorised :: Eq a => ExceptT e IO a -> ExceptT e IO b -> ExceptT e IO b
authorised access load = do
  before <- access
  view <- load
  after <- access
  if before == after then pure view else authorised access load

subscribe :: Maybe Text -> (Text,V.Snapshot) -> (Text,V.Reply)
subscribe previous (change,view) =
  let pos = change <> Client.digest (BL.toStrict (A.encode view))
  in (pos,if previous == Just pos then V.Current pos else V.View pos view)

-- One history per provider process. The random prefix prevents a cursor
-- from being reused when the service (or the private session) restarts.
data History a = History a Word64 V.Snapshot Feed.History
type Feed a = MVar (Maybe (History a))

new :: IO (Feed a)
new = newMVar Nothing

watch :: Eq a => Feed a -> Planning a -> Planning V.Snapshot -> Maybe Text -> (V.Reply -> IO ()) -> Planning ()
watch feed access load = loop (0 :: Int)
  where
    loop ticks previous send = do
      pos <- publish getMonotonicTimeNSec feed access load previous $ \reply -> case reply of
        V.Current{} | mod ticks 10 /= 0 -> pure ()
        _ -> send reply
      lift (threadDelay 1500000)
      loop (ticks+1) (Just pos) send

-- Several connections can share a feed. Check each connection before
-- reading it and again before sending each reply, including cached edits.
publish :: Eq a => IO Word64 -> Feed a -> ExceptT e IO a -> ExceptT e IO V.Snapshot
        -> Maybe Text -> (V.Reply -> IO ()) -> ExceptT e IO Text
publish clock feed access load previous send = do
  (audience,pos,replies) <- ExceptT $ modifyMVar feed $ \prior -> do
    result <- runExceptT $ do
      current <- access
      now <- lift clock
      (at,view,entries) <- case prior of
        Just (History same at cached entries) | current == same ->
          if now - at < 900000000 then pure (at,cached,entries)
          else (\view -> (now,view,entries)) <$> load
        _ -> do
          view <- load
          fresh <- Feed.empty <$> lift Client.randomId
          pure (now,view,fresh)
      let (updated,cursor,replay) = Feed.advance entries view previous
      pure (History current at view updated,(current,cursor,replay))
    pure $ case result of
      Left err -> (Nothing,Left err)
      Right (history,batch) -> (Just history,Right batch)
  let deliver [] = pure pos
      deliver (reply:rest) = do
        current <- access
        if current == audience then lift (send reply) >> deliver rest
        else publish clock feed access load Nothing send
  deliver (replies <> [V.Current pos])
