module Hostenv.Provider.DB.Internal.Transaction
  ( Tx, runWrite, readSnapshot, onConnection, rows, one, change, event, actorEvent, wake, intake, allocate
  , gate, checkCopy, lockProvider, advanceCounter, succeedOperation, explainHold ) where

import Control.Exception (Exception, IOException, catch, throwIO)
import Control.Monad (unless,void)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except
import Control.Monad.Trans.Reader
import Data.Int (Int64)
import Data.Text (Text)
import Database.PostgreSQL.Simple
import Database.PostgreSQL.Simple.Transaction
import Hostenv.Provider.DB.Internal.Connection
import Hostenv.Provider.DB.Internal.Types

newtype Abort = Abort Problem deriving Show
instance Exception Abort

type Tx = ExceptT Problem (ReaderT Connection IO)

-- A normal return commits, even if the value is Left. Unwind through
-- the driver's rollback handler before converting a refusal back to Left.
run :: TransactionMode -> Database -> Text -> Tx a -> IO (Either Problem a)
run mode db stage tx = withDb db (\c ->
    withTransactionMode mode c $ do
      result <- runReaderT (runExceptT tx) c
      either (throwIO . Abort) (pure . Right) result)
  `catch` (\(Abort reason) -> pure (Left reason))
  `catch` (\err -> pure (Left (DatabaseError stage (sqlState err))))
  `catch` (\(_ :: ResultError) -> pure (Left (DatabaseError stage "Unexpected result type")))
  `catch` (\(_ :: FormatError) -> pure (Left (DatabaseError stage "Invalid parameters")))
  `catch` (\(_ :: QueryError) -> pure (Left (DatabaseError stage "Unexpected result shape")))
  `catch` (\(_ :: IOException) -> pure (Left (DatabaseError stage "Check the connection and committed state")))

runWrite, readSnapshot :: Database -> Text -> Tx a -> IO (Either Problem a)
runWrite = run (TransactionMode ReadCommitted ReadWrite)
readSnapshot = run (TransactionMode RepeatableRead ReadOnly)

onConnection :: (Connection -> IO a) -> Tx a
onConnection use = lift ask >>= liftIO . use

rows :: (ToRow p, FromRow r) => Query -> p -> Tx [r]
rows q p = onConnection (\c -> query c q p)

one :: (ToRow p, FromRow r) => Query -> p -> Tx r
one q p = rows q p >>= \case
  [r] -> pure r
  _ -> throwE UnexpectedRows

change :: ToRow p => Query -> p -> Tx ()
change q p = do
  count <- onConnection (\c -> execute c q p)
  unless (count == 1) (throwE UnexpectedRows)

-- The caller takes the authority lock before locking this provider.
lockProvider :: Provider -> Tx ()
lockProvider p = void (one @(Only Provider) @(Only Provider)
  "SELECT id FROM repository.providers WHERE id=? FOR NO KEY UPDATE" (Only p))

gate :: Text -> Tx ()
gate expected = do
  current <- rows "SELECT state FROM local.provider_queue_state FOR UPDATE" ()
  unless (current == [Only expected]) (throwE Stale)

checkCopy :: Text -> Tx ()
checkCopy ref = do
  Only issue <- one "SELECT handoff.discrepancy(?)" (Only ref)
  maybe (pure ()) (throwE . CopyChanged) issue

advanceCounter :: Provider -> Tx ()
advanceCounter p =
  change "UPDATE deployment.change_counters SET last_number=last_number+1 WHERE provider_id=?" (Only p)

succeedOperation :: Provider -> Operation -> Maybe Int64 -> Tx ()
succeedOperation p op attempt = do
  change "UPDATE deployment.operations SET outcome='succeeded',completed_at=clock_timestamp() WHERE provider_id=? AND id=? AND outcome IS NULL" (p,op)
  void (event p op attempt "result")

explainHold :: Provider -> Hold -> Text -> Tx ()
explainHold p h reason =
  change "INSERT INTO deployment.hold_explanations(provider_id,hold_id,explanation) VALUES (?,?,?)" (p,h,reason)

-- Callers hold the operation lock before appending to its event stream.
event :: Provider -> Operation -> Maybe Int64 -> Text -> Tx (Event,Int64)
event p op n label = actorEvent p op n label Nothing

actorEvent :: Provider -> Operation -> Maybe Int64 -> Text -> Maybe Person -> Tx (Event,Int64)
actorEvent p op n label actor = do
  advanceCounter p
  one "INSERT INTO deployment.events(provider_id,operation_id,attempt_number,event_type,actor_id,sequence_number) \
      \SELECT ?,?,?,?,?,coalesce(max(sequence_number),0)+1 FROM deployment.events \
      \WHERE provider_id=? AND operation_id=? RETURNING id,sequence_number" (p,op,n,label,actor,p,op)

allocate :: Provider -> Text -> Int -> Tx Operation
allocate p kind priority = fromOnly <$> one
  "WITH n AS (INSERT INTO deployment.change_counters AS c VALUES (?,1) \
  \ON CONFLICT (provider_id) DO UPDATE SET last_number=c.last_number+1 RETURNING provider_id,last_number) \
  \INSERT INTO deployment.operations(provider_id,kind,priority,accepted_number) \
  \SELECT provider_id,?,?,last_number FROM n RETURNING id" (p,kind,priority)

intake :: Tx ()
intake = do
  open <- rows "SELECT state FROM local.provider_queue_state FOR SHARE" ()
  unless (open == [Only ("open" :: Text)]) (throwE Denied)

wake :: Tx ()
wake = change "UPDATE local.provider_worker SET wake=clock_timestamp(),recheck_at=NULL WHERE singleton" ()
