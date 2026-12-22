{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PackageImports #-}

module Hostenv.Provider.HandoffSnapshot
  ( writeHandoffSnapshot
  , writeHandoffSnapshotTo
  , restoreHandoffSnapshot
  ) where

import Control.Exception (evaluate)
import Control.Monad (unless, void)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT, throwE)
import "cryptonite" Crypto.Hash (Digest, SHA256, hashlazy)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BSC
import qualified Data.ByteString.Lazy as BL
import qualified Data.ByteString.Lazy.Char8 as BLC
import Data.List (isPrefixOf)
import Data.Maybe (catMaybes)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Data.Text.Encoding.Error (lenientDecode)
import Database.PostgreSQL.Simple (Connection, Only(..), query, query_, withTransaction)
import Database.PostgreSQL.Simple.Internal (withConnection)
import qualified Database.PostgreSQL.LibPQ as LibPQ
import System.Environment (getEnvironment)
import System.Exit (ExitCode(..))
import System.FilePath ((</>))
import System.IO (Handle, hSetBinaryMode, stdin, stdout)
import System.IO.Error (tryIOError)
import System.IO.Temp (withSystemTempDirectory)
import qualified System.Process.Typed as Proc

import Hostenv.Provider.Config (AppConfig(..))
import qualified Hostenv.Provider.HandoffRecords as Records
import Hostenv.Provider.DB (WebhookIntake(..), lockProviderSchema, lockWebhookIntake, withDb)

-- The caller runs these commands as the service account and carries the
-- stream over the deployment SSH connection. The archive contains secrets.
writeHandoffSnapshot :: AppConfig -> T.Text -> T.Text -> IO (Either T.Text ())
writeHandoffSnapshot cfg handoff revision = writeHandoffSnapshotTo cfg handoff revision stdout

writeHandoffSnapshotTo :: AppConfig -> T.Text -> T.Text -> Handle -> IO (Either T.Text ())
writeHandoffSnapshotTo cfg handoff revision output =
  withSystemTempDirectory "hostenv-handoff-" $ \dir -> runExceptT $ do
    Records.sealQueue cfg handoff revision
    let archive = dir </> "database.dump"
    fingerprint <- ExceptT $ withLocalDatabase cfg $
      \conn environment -> withTransaction conn $ runExceptT $ do
        -- Take the schema lock before reading any tables. Export one snapshot
        -- for both pg_dump calls once any startup migrations have committed.
        lift (lockProviderSchema conn)
        intake <- lift (lockWebhookIntake conn)
        case intake of
          Just BufferDeliveries -> pure ()
          _ -> throwE "Pause deployments on the old server before copying its database."
        active <- lift $ query conn
          "SELECT EXISTS (SELECT FROM provider_handoff_source WHERE handoff_id = ? AND reviewed_commit = ? AND phase = 'preparing' AND deadline > clock_timestamp())"
          (handoff, revision)
        unless (active == [Only True]) $
          throwE "The database copy must match the current move. Check the handoff ID and commit in the Projects page notice on the old server."
        snapshots <- lift (query_ conn "SELECT pg_export_snapshot()") :: Snapshot [Only String]
        snapshot <- case snapshots of
          [Only value] -> pure value
          _ -> throwE "PostgreSQL could not prepare a copy of the database. Check the database log on the old server before retrying."
        let consistent = ["--snapshot=" <> snapshot]
        schema <- schemaFingerprint environment consistent
        runQuietly "pg_dump" $ pgCommand environment "pg_dump"
          (consistent <> dumpOptions <> ["--format=custom", "--data-only", "--file=" <> archive] <> excludedTables)
        pure schema
    lift $ do
      archiveHash <- archiveFingerprint archive
      hSetBinaryMode output True
      BS.hPut output (snapshotPrefix handoff revision <> fingerprint <> " " <> archiveHash <> "\n")
      BL.readFile archive >>= BL.hPut output

restoreHandoffSnapshot :: AppConfig -> T.Text -> T.Text -> IO (Either T.Text ())
restoreHandoffSnapshot cfg handoff revision = withLocalDatabase cfg $
  \conn environment -> withTransaction conn $ runExceptT $ do
    lift (lockProviderSchema conn)
    reservations <- lift $ query conn
      "SELECT restored FROM provider_handoff_destination JOIN provider_queue_state USING (singleton) WHERE state = 'closed' AND handoff_id = ? AND reviewed_commit = ?"
      (handoff, revision)
    case reservations of
      [Only True] -> lift (BL.hGetContents stdin >>= void . evaluate . BL.length)
      [Only False] -> do
        fingerprint <- schemaFingerprint environment []
        let prefix = snapshotPrefix handoff revision <> fingerprint <> " "
        lift (hSetBinaryMode stdin True)
        header <- lift (BS.hGet stdin (BS.length prefix + 65))
        unless (BS.isPrefixOf prefix header && BS.length header == BS.length prefix + 65) $
          throwE "Hostenv could not restore the database on the new server. Check that both servers use the same database structure and that the copy belongs to this move."
        ExceptT $ withSystemTempDirectory "hostenv-handoff-" $ \dir -> runExceptT $ do
          let archive = dir </> "database.dump"
              restore = dir </> "restore.sql"
              guard = dir </> "guard.sql"
              receipt = dir </> "receipt.sql"
          lift $ do
            BL.hGetContents stdin >>= BL.writeFile archive
            BS.writeFile guard restoreGuard
            BS.writeFile receipt "UPDATE public.provider_handoff_destination SET restored = TRUE WHERE singleton;\n"
          archiveHash <- lift (archiveFingerprint archive)
          unless (header == prefix <> archiveHash <> "\n") $
            throwE "The database copy is incomplete or changed during transfer. Check the SSH connection between the servers and retry the move."
          runQuietly "pg_restore" $ pgCommand environment "pg_restore"
            ["--data-only", "--no-owner", "--no-privileges", "--file=" <> restore, archive]
          runQuietly "psql" $ pgCommand environment "psql"
            ["-X", "--quiet", "--single-transaction", "--set=ON_ERROR_STOP=1", "-f", guard, "-f", restore, "-f", receipt]
      _ -> throwE "The database on the new server is set up for a different move or service. Check the move record before restoring the database."

type Snapshot = ExceptT T.Text IO

withLocalDatabase
  :: AppConfig
  -> (Connection -> [(String, String)] -> IO (Either T.Text a))
  -> IO (Either T.Text a)
withLocalDatabase cfg action = case cfg.appDbConnString of
  Nothing -> pure (Left "Set services.hostenv-provider.dbUri to a local PostgreSQL connection before moving the provider service.")
  Just _ -> withDb cfg $ \conn -> do
    local <- query_ conn "SELECT inet_server_addr() IS NULL"
    socket <- withConnection conn LibPQ.host
    case socket of
      Just host | local == [Only True], any (`BS.isPrefixOf` host) ["/", "@"] -> do
        -- Use the endpoint selected by libpq. A connection string in
        -- PGDATABASE is treated as a database name, and passing it on the
        -- command line could expose credentials to other local users.
        connection <- withConnection conn $ \raw -> sequence
          [ parameter "PGDATABASE" <$> LibPQ.db raw
          , parameter "PGPORT" <$> LibPQ.port raw
          , parameter "PGUSER" <$> LibPQ.user raw
          , parameter "PGPASSWORD" <$> LibPQ.pass raw
          ]
        environment <- filter (not . isPrefixOf "PG" . fst) <$> getEnvironment
        action conn (("PGHOST", BSC.unpack host) : catMaybes connection <> environment)
      _ -> pure (Left "To move the service, set services.hostenv-provider.dbUri on each server to connect through its local PostgreSQL socket.")
  where
    parameter key = fmap ((,) key . BSC.unpack)

pgCommand :: [(String, String)] -> String -> [String] -> Proc.ProcessConfig () () ()
pgCommand environment program args =
  Proc.setEnv environment $ Proc.setStdin Proc.nullStream $ Proc.proc program args

runQuietly :: T.Text -> Proc.ProcessConfig () () () -> Snapshot ()
runQuietly program command = do
  (code, _, err) <- runProcess program (Proc.readProcess command)
  checkExit program code err

runProcess :: T.Text -> IO a -> Snapshot a
runProcess stage action = do
  result <- lift (tryIOError action)
  either (throwE . ((stage <> " could not run. Check the PostgreSQL tools. ") <>) . T.pack . show) pure result

checkExit :: T.Text -> ExitCode -> BL.ByteString -> Snapshot ()
checkExit _ ExitSuccess _ = pure ()
checkExit stage code details =
  throwE (stage <> " failed (" <> T.pack (show code) <> "). Check the PostgreSQL log on this server before retrying. " <>
    TE.decodeUtf8With lenientDecode (BL.toStrict details))

snapshotPrefix :: T.Text -> T.Text -> BS.ByteString
snapshotPrefix handoff revision = TE.encodeUtf8 ("Hostenv snapshot 1 " <> handoff <> " " <> revision <> " ")

schemaFingerprint :: [(String, String)] -> [String] -> Snapshot BS.ByteString
schemaFingerprint environment args = do
  (code, sql, err) <- runProcess "pg_dump" $ Proc.readProcess $
    pgCommand environment "pg_dump" (args <> dumpOptions <> ["--schema-only"])
  checkExit "pg_dump" code err
  -- The SQL is deterministic apart from version comments and the randomly
  -- generated psql restriction key. Keep every schema statement in the hash.
  let stable line = not (any (\prefix -> BLC.isPrefixOf prefix line) ["--", "\\restrict ", "\\unrestrict "])
  pure (fingerprint (BLC.unlines (filter stable (BLC.lines sql))))

archiveFingerprint :: FilePath -> IO BS.ByteString
archiveFingerprint path = BL.readFile path >>= evaluate . fingerprint

fingerprint :: BL.ByteString -> BS.ByteString
fingerprint bytes = BSC.pack (show (hashlazy bytes :: Digest SHA256))

dumpOptions :: [String]
dumpOptions = ["--schema=public", "--no-owner", "--no-privileges"]

localTables :: [String]
localTables =
  [ "webhook_queue_checkout"
  , "provider_queue_state"
  , "provider_ssh_success"
  , "provider_key_advice"
  , "provider_repository_check"
  , "provider_handoff_destination"
  , "provider_handoff_source"
  , "provider_forwarded_delivery"
  , "provider_delivery_buffer"
  , "provider_delivery_buffer_id_seq"
  , "oauth_states"
  ]

excludedTables :: [String]
excludedTables = map ("--exclude-table=public." <>) localTables

restoreGuard :: BS.ByteString
restoreGuard = BSC.unlines
  [ "\\set VERBOSITY terse"
  , "DO $$"
  , "DECLARE table_name text; has_rows boolean;"
  , "BEGIN"
  , "  PERFORM 1 FROM provider_handoff_destination JOIN provider_queue_state USING (singleton)"
  , "    WHERE state = 'closed' AND NOT restored FOR UPDATE;"
  , "  IF NOT FOUND THEN RAISE EXCEPTION 'The destination is not waiting for a database restore'; END IF;"
  , "  FOR table_name IN SELECT tablename FROM pg_tables WHERE schemaname = 'public' AND tablename NOT IN ("
      <> BSC.intercalate ", " (map (BSC.pack . (\name -> "'" <> name <> "'")) localTables) <> ") LOOP"
  , "    EXECUTE format('SELECT EXISTS (SELECT FROM public.%I)', table_name) INTO has_rows;"
  , "    IF has_rows THEN RAISE EXCEPTION 'The destination table % already contains data', table_name; END IF;"
  , "  END LOOP;"
  , "END $$;"
  ]
