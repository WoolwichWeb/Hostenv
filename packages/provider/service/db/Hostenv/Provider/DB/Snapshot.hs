module Hostenv.Provider.DB.Snapshot (writeSnapshot, restoreSnapshot) where

import Control.Exception (evaluate)
import Control.Monad (unless, void)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except (ExceptT(..),runExceptT,throwE)
import Crypto.Hash (Digest,SHA256,hashlazy)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BSC
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Lazy.Char8 qualified as BLC
import Data.List (isPrefixOf)
import Data.Maybe (catMaybes)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error (lenientDecode)
import Database.PostgreSQL.Simple (Only(..),execute_)
import Database.PostgreSQL.Simple.Internal (withConnection)
import Database.PostgreSQL.LibPQ qualified as LibPQ
import System.Environment (getEnvironment)
import System.Exit (ExitCode(..))
import System.FilePath ((</>))
import System.IO (Handle,hSetBinaryMode)
import System.IO.Error (tryIOError)
import System.IO.Temp (withSystemTempDirectory)
import System.Process.Typed qualified as Proc
import Hostenv.Provider.DB.Internal.Connection
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types
import Hostenv.Provider.DB.Schema (lockSchema)

-- Both pg_dump processes must finish before the exporting transaction
-- returns. Intake remains available for writes to the local buffer.
writeSnapshot :: Database -> T.Text -> T.Text -> Handle -> IO (Either Problem ())
writeSnapshot db handoff revision output = runWrite db "Export provider records" $ do
  void (onConnection (\conn -> execute_ conn "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ"))
  lockSchema
  Only matches <- one "SELECT EXISTS(SELECT FROM local.provider_queue_state q JOIN local.provider_handoff_source s USING(singleton) \
    \JOIN handoff.moves m USING(handoff_id) JOIN local.authority a ON (a.provider_id,a.move_id)=(m.provider_id,m.id) \
    \WHERE state='buffering' AND mode='buffering' AND s.phase='preparing' AND s.handoff_id=? AND s.reviewed_commit=? \
    \AND m.closed_at IS NULL AND s.deadline>clock_timestamp())" (handoff,revision)
  unless matches (throwE Stale)
  -- A renewal can reserve a refresh token after sealing but before this
  -- transaction. Check the same snapshot that both dumps will use.
  Only ready <- one "SELECT NOT EXISTS(SELECT FROM identity.credentials WHERE renewal_pending)" ()
  unless ready (throwE Incomplete)
  checkCopy handoff
  Only token <- one "SELECT pg_export_snapshot()" ()
  environment <- endpoint
  transfer $ withSystemTempDirectory "hostenv-export-" $ \dir -> runExceptT $ do
    let archive = dir </> "database.dump"
        consistent = ["--snapshot=" <> token]
    schema <- schemaFingerprint environment consistent
    runQuietly "pg_dump" $ pgCommand environment "pg_dump"
      (consistent <> sharedSchemas <> ["--format=custom","--data-only","--file=" <> archive])
    liftIO $ do
      archiveHash <- archiveFingerprint archive
      hSetBinaryMode output True
      BS.hPut output (snapshotPrefix handoff revision <> schema <> " " <> archiveHash <> "\n")
      BL.readFile archive >>= BL.hPut output

-- The importing psql session takes the row locks itself. Keep the schema
-- advisory lock here and check the reservation again inside the import.
restoreSnapshot :: Database -> T.Text -> T.Text -> Handle -> IO (Either Problem ())
restoreSnapshot db handoff revision input = runWrite db "Restore provider records" $ do
  lockSchema
  reservations <- rows "SELECT restored FROM local.provider_handoff_destination JOIN local.provider_queue_state USING(singleton) \
    \WHERE state='closed' AND handoff_id=? AND reviewed_commit=?" (handoff,revision)
  case reservations of
    [Only True] -> do
      liftIO (BL.hGetContents input >>= void . evaluate . BL.length)
      checkCopy handoff
    [Only False] -> do
      environment <- endpoint
      transfer $ withSystemTempDirectory "hostenv-import-" $ \dir -> runExceptT $ do
        schema <- schemaFingerprint environment []
        let prefix = snapshotPrefix handoff revision <> schema <> " "
            archive = dir </> "database.dump"
            restore = dir </> "restore.sql"
            guard = dir </> "guard.sql"
            receipt = dir </> "receipt.sql"
        liftIO (hSetBinaryMode input True)
        header <- liftIO (BS.hGet input (BS.length prefix+65))
        unless (BS.isPrefixOf prefix header && BS.length header == BS.length prefix+65) $
          throwE "Check that both servers have the same schema, move identifier and reviewed commit."
        liftIO $ do
          BL.hGetContents input >>= BL.writeFile archive
          BS.writeFile guard restoreGuard
          BS.writeFile receipt "SELECT local.restore_tables(false);\n"
        archiveHash <- liftIO (archiveFingerprint archive)
        unless (header == prefix <> archiveHash <> "\n") $
          throwE "The copy changed during transfer. Check the connection and copy the database again."
        runQuietly "pg_restore" $ pgCommand environment "pg_restore"
          ["--data-only","--no-owner","--no-privileges","--file=" <> restore,archive]
        runQuietly "psql" $ pgCommand environment "psql"
          ["-X","--quiet","--single-transaction","--set=ON_ERROR_STOP=1","-f",guard,"-f",restore,"-f",receipt]
    _ -> throwE Stale

transfer :: IO (Either T.Text ()) -> Tx ()
transfer action = liftIO (tryIOError action) >>= \case
  Left err -> throwE (TransferError (T.pack (show err)))
  Right result -> either (throwE . TransferError) pure result

endpoint :: Tx [(String,String)]
endpoint = do
  Only local <- one "SELECT inet_server_addr() IS NULL" ()
  socket <- onConnection (\conn -> withConnection conn LibPQ.host)
  case socket of
    Just host | local, any (`BS.isPrefixOf` host) ["/","@"] -> do
      connection <- onConnection $ \conn -> withConnection conn $ \raw -> sequence
        [ parameter "PGDATABASE" <$> LibPQ.db raw
        , parameter "PGPORT" <$> LibPQ.port raw
        , parameter "PGUSER" <$> LibPQ.user raw
        , parameter "PGPASSWORD" <$> LibPQ.pass raw ]
      environment <- filter (not . isPrefixOf "PG" . fst) <$> liftIO getEnvironment
      pure (("PGHOST", BSC.unpack host) : catMaybes connection <> environment)
    _ -> throwE (TransferError "Connect through the local PostgreSQL socket before moving the provider.")
  where
    parameter key = fmap ((,) key . BSC.unpack)

type Snapshot = ExceptT T.Text IO
pgCommand :: [(String, String)] -> String -> [String] -> Proc.ProcessConfig () () ()
pgCommand environment program args =
  Proc.setEnv environment $ Proc.setStdin Proc.nullStream $ Proc.proc program args

runQuietly :: T.Text -> Proc.ProcessConfig () () () -> Snapshot ()
runQuietly program command = do
  (code, _, err) <- runProcess program (Proc.readProcess command)
  checkExit program code err

runProcess :: T.Text -> IO a -> Snapshot a
runProcess stage action = do
  result <- liftIO (tryIOError action)
  either (throwE . ((stage <> " could not run. Check the PostgreSQL tools. ") <>) . T.pack . show) pure result

checkExit :: T.Text -> ExitCode -> BL.ByteString -> Snapshot ()
checkExit _ ExitSuccess _ = pure ()
checkExit stage code details =
  throwE (stage <> " failed (" <> T.pack (show code) <> "). Check the PostgreSQL log on this server before retrying. " <>
    TE.decodeUtf8With lenientDecode (BL.toStrict details))

snapshotPrefix :: T.Text -> T.Text -> BS.ByteString
snapshotPrefix handoff revision = TE.encodeUtf8 ("Hostenv snapshot 2 " <> handoff <> " " <> revision <> " ")

schemaFingerprint :: [(String, String)] -> [String] -> Snapshot BS.ByteString
schemaFingerprint environment args = do
  (code, sql, err) <- runProcess "pg_dump" $ Proc.readProcess $
    pgCommand environment "pg_dump" (args <> sharedSchemas <> ["--schema=local","--schema=public"] <> ["--schema-only"])
  checkExit "pg_dump" code err
  -- The SQL is deterministic apart from version comments and the randomly
  -- generated psql restriction key. Keep every schema statement in the hash.
  let stable line = not (any (\prefix -> BLC.isPrefixOf prefix line) ["--", "\\restrict ", "\\unrestrict "])
  pure (fingerprint (BLC.unlines (filter stable (BLC.lines sql))))

archiveFingerprint :: FilePath -> IO BS.ByteString
archiveFingerprint path = BL.readFile path >>= evaluate . fingerprint

fingerprint :: BL.ByteString -> BS.ByteString
fingerprint bytes = BSC.pack (show (hashlazy bytes :: Digest SHA256))

sharedSchemas :: [String]
sharedSchemas = ["--schema=identity","--schema=repository","--schema=deployment","--schema=handoff",
                 "--no-owner","--no-privileges"]

restoreGuard :: BS.ByteString
restoreGuard = "\\set VERBOSITY terse\nSELECT local.restore_tables(true);\n"
