module Requests where

import Browser
import Cache qualified
import Control.Monad (forM_,when)
import Data.List (find,nub)
import Data.Maybe (isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Deployment qualified
import Hostenv.Provider.Protocol.V1 qualified as V
import Miso (get,put,modify,io,io_,issue,withSink)
import Model
import Hostenv.Provider.Reservations (validProfileName)
import Navigation (send)

tab :: Account -> Text
tab acct = "hostenv-follow:" <> acct.key

reviewTab :: Account -> Text
reviewTab acct = "hostenv-review:" <> acct.key

-- The hosted session can open before the first publisher check. Only the
-- deployment worker for this provider can have prepared a hosted generation.
reviewPublisher :: Model -> Account -> Text
reviewPublisher m acct
  | hosted m.config = "service"
  | otherwise = acct.session.publisher

-- Each tab remembers its own subscription. The provider store holds every
-- outstanding submission, including the command needed for an explicit retry.
record :: [Cache.Edit] -> Model -> Model
record edits m = m{entry=Cache.applyEdits edits m.entry,
                   duringRead=if m.storageReady then [] else edits <> m.duringRead}

persist :: Account -> Int -> [Cache.Edit] -> Sink -> IO ()
persist acct epoch edits sink = do
  result <- Cache.transaction acct.store (Cache.Write (Cache.applyEdits edits))
  when (isNothing result) (sink (StorageFailed epoch))

restore :: Cache.Entry -> Maybe Text -> Maybe Text -> App
restore saved selected opened = do
  m <- get
  let entry = Cache.applyEdits m.duringRead saved
      requests = filter validProfileName (nub entry.requests)
      reviews = [r | r <- entry.reviews, V.validGeneration r.generation,
                     Just r.publisher == fmap (reviewPublisher m) m.account]
      previous = find (\r -> Just r.identifier == opened) reviews
      choice = case (selected,requests) of
        (Nothing,[key]) | isNothing previous -> Just key
        _ -> selected
  put m{entry=entry{Cache.copy=m.entry.copy,Cache.requests=requests,Cache.reviews=reviews},
        duringRead=[],storageReady=True}
  when (compatible m && isNothing m.tracking) $ do
    forM_ previous $ \r -> when (isNothing m.preview) (modify (Deployment.openReview r))
    when (T.null m.requestId) (mapM_ track choice)

openReview :: Cache.Review -> App
openReview r = do
  m <- get
  forM_ m.account $ \acct -> when (isNothing m.tracking && r `elem` m.entry.reviews) $ do
    put (Deployment.openReview r m){messages=[],notice=""}
    io_ (storeTab (reviewTab acct) (Just r.identifier))

cancelReview :: Cache.Review -> App
cancelReview r = do
  m <- get
  let active = m.preview == Just r
      edits = [Cache.Reviewed r.identifier Nothing]
      rest = record edits m
  put (if active then rest{preview=Nothing,generation="",messages=[],notice="Review cancelled. The saved generation remains available."}
                 else rest)
  forM_ m.account $ \acct -> withSink $ \sink -> do
    when active (storeTab (reviewTab acct) Nothing)
    persist acct m.epoch edits sink

invalidIdentifier :: Text
invalidIdentifier = "Use the request identifier from Deployments. It can contain letters, numbers, hyphens and underscores."

follow :: Text -> App
follow key = do
  m <- get
  when (online m && m.storageReady && isNothing m.tracking) (track key)

-- A manually entered identifier and a restored tab follow the same proposal.
-- An identifier from the CLI may have no command on this device.
track :: Text -> App
track key = do
  m <- get
  forM_ m.account $ \acct -> if not (validProfileName key) then do
    io_ (storeTab (tab acct) Nothing)
    put m{notice=invalidIdentifier}
  else do
    let proposal = lookup key m.entry.proposals
    io_ (storeTab (tab acct) (Just key))
    put m{requestId=key,tracking=Just (Tracking key "" 0 proposal True False False),
          messages=[],notice="Retrieving request " <> key}
    resume

resume :: App
resume = do
  m <- get
  forM_ m.tracking $ \t -> when m.accepted $ io (Following t.id <$> identifier)

following :: Text -> Text -> App
following key stream = do
  m <- get
  forM_ m.tracking $ \t -> when (key == t.id && m.accepted) $ do
    put m{tracking=Just t{stream,missing=False}}
    send stream (V.Follow key t.position)

begin :: Text -> Text -> V.Task -> App
begin key revision task = do
  m <- get
  let command = V.Submit revision task
      valid = case m.tracking of
        Nothing -> True
        Just t -> t.missing && key == t.id && t.proposed == Just command
  case (Deployment.snapshot m,m.account) of
    (Just v,Just acct) | online m && m.storageReady && not (T.null revision) && v.revision == revision && valid && not (Deployment.blocked m task) -> do
      let edits = Cache.Pending key (Just command) : [Cache.Reviewed r.identifier Nothing | Just r <- [m.preview]]
          choice = case task of
            V.PrepareReview V.Fleet -> "All servers"
            V.PrepareReview target -> Deployment.destination target
            _ -> m.choice
      put (record edits m){requestId=key,tracking=Just (Tracking key key 0 (Just command) False False False),
            messages=[],notice="Submitting " <> key,choice,preview=Nothing}
      withSink $ \sink -> do
        storeTab (tab acct) (Just key)
        storeTab (reviewTab acct) Nothing
        persist acct m.epoch edits sink
        sink (Send m.epoch key command)
    _ -> modify (\s -> s{notice="Check the connection and review the current revision before submitting."})

retry :: App
retry = do
  m <- get
  case m.tracking of
    Just Tracking{id=key,missing=True,proposed=Just (V.Submit revision task)} -> begin key revision task
    _ -> pure ()

finish :: Tracking -> Maybe Text -> Text -> App
finish t prepared notice = do
  m <- get
  forM_ m.account $ \acct -> do
    let saved = case (t.proposed,prepared) of
          (Just (V.Submit revision (V.PrepareReview target)),Just name) | V.validGeneration name ->
            Just (Cache.Review t.id (reviewPublisher m acct) revision name target)
          _ -> Nothing
        edits = Cache.Pending t.id Nothing : [Cache.Reviewed t.id (Just r) | Just r <- [saved]]
        done = (record edits m){tracking=Nothing,notice}
    case saved of
      Just r -> put (Deployment.openReview r done)
      Nothing -> put done{changed=m.changed || preparing m}
    -- Replace the pending submission and the review in one transaction.
    withSink $ \sink -> do
      forM_ saved $ \r -> storeTab (reviewTab acct) (Just r.identifier)
      persist acct m.epoch edits sink
      storeTab (tab acct) Nothing

stop :: App
stop = do
  m <- get
  forM_ m.tracking $ \t -> when (t.missing || isNothing t.proposed) $ do
    let edits = [Cache.Pending t.id Nothing | t.missing, not t.accepted]
    forM_ m.account $ \acct -> withSink $ \sink -> do
      storeTab (tab acct) Nothing
      when (not (null edits)) (persist acct m.epoch edits sink)
    when (not (T.null t.stream)) (send t.stream (V.StopFollowing t.stream))
    put (record edits m){tracking=Nothing,notice="Stopped following " <> t.id <> ". Check its status before submitting another request."}

reply :: Text -> V.Reply -> App
reply key result = do
  m <- get
  forM_ m.tracking $ \t -> when (key == t.stream) $ do
    let following = m{tracking=Just t{uncertain=False,accepted=True},notice="Following request " <> t.id}
    case result of
      V.Accepted -> put following
      V.Progress n msg | n > t.position -> put following{
        tracking=Just t{uncertain=False,position=n,accepted=True},messages=take 150 (msg:m.messages)}
      V.Prepared name -> finish t (Just name) "Completed."
      V.Finished _ msg -> finish t Nothing msg
      V.Refused msg | key == t.id && not t.uncertain && not t.accepted -> finish t Nothing msg
                    | otherwise -> issue (Lost m.epoch msg)
      V.Missing -> put m{tracking=Just t{missing=True,uncertain=False},
        notice="The service has no record of request " <> t.id <> ". Check the provider and revision before submitting again."}
      _ -> pure ()
