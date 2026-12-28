module Fixture (db, login1, success, expect, commit, interrupt) where

import Control.Exception (bracket_)
import Control.Monad (forM_, unless, void, when)
import Data.Map.Strict qualified as Map
import Data.String (fromString)
import Data.Text (Text)
import Database.PostgreSQL.Simple (Only(..), Query, execute_, query_)
import Hostenv.Provider.DB
import Hostenv.Provider.DB.Internal.Transaction
import System.Exit (die)

db :: Database
db = database "" (Just "fixture")

expect :: (Eq a,Show a) => String -> a -> a -> IO ()
expect label expected actual = unless (actual == expected) $
  die (label <> " expected " <> show expected <> ", got " <> show actual)

success :: IO (Either Problem a) -> IO a
success action = action >>= either (die . show) pure

login1 :: Login
login1 = Login 1

-- Include local worker and ownership state as well as shared records.
-- Compare rows without printing credentials. Sequences can advance on rollback.
type State = Map.Map Text Text

committed :: Database -> IO State
committed storage =
  success $ readSnapshot storage "Compare provider records" $ do
    Only sql <- one @() @(Only String)
      "SELECT string_agg(format($query$SELECT %L, md5(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t))::text,'[]')) \
      \FROM %s t$query$,relation_name,relation_name::regclass),' UNION ALL ') FROM handoff.table_policy" ()
    onConnection $ \conn -> Map.fromList <$> query_ conn (fromString sql)

-- Both faults use a private SQLSTATE. A different refusal, an unrelated
-- database error or an operation that never writes the row must fail the test.
interrupt :: Database -> String -> Query -> IO (Either Problem a) -> IO ()
interrupt storage label table action = void (checkRollback storage label table action)

checkRollback :: Database -> String -> Query -> IO (Either Problem a) -> IO State
checkRollback storage label table action = do
  before <- committed storage
  let ddl statement = success $ runWrite storage "Set up transaction test" $
        onConnection $ \conn -> void (execute_ conn statement)
      setup trigger timing deferred = ddl $
        "CREATE FUNCTION interrupt_write() RETURNS trigger LANGUAGE plpgsql AS $$ \
        \BEGIN RAISE EXCEPTION 'Interrupted test write' USING ERRCODE='ZB401'; END $$; \
        \CREATE " <> trigger <> " TRIGGER interrupt_write " <> timing <> " INSERT OR UPDATE OR DELETE ON " <>
        table <> deferred <> " FOR EACH ROW EXECUTE FUNCTION interrupt_write()"
      remove = ddl ("DROP TRIGGER interrupt_write ON " <> table <> "; DROP FUNCTION interrupt_write()")
  forM_ [ ("before writing",setup "" "BEFORE" "")
        , ("at commit",setup "CONSTRAINT" "AFTER" " DEFERRABLE INITIALLY DEFERRED") ] $
    \(stage,install) -> do
      let context = label <> " " <> stage <> " on " <> show table
      bracket_ install remove action >>= \case
        Left (DatabaseError _ "ZB401") -> pure ()
        Left err -> die (context <> " failed before the injected error. Got " <> show err)
        Right _ -> die (context <> " committed despite the injected error.")
      after <- committed storage
      unless (before == after) $ die (context <> " changed records in " <>
        show [name | (name,digest) <- Map.toList before, Map.lookup name after /= Just digest])
  putStrLn ("Rollback verified before the write and at commit for " <> label)
  pure before

-- Observe the retry on fresh connections, after the caller receives its result.
commit :: Database -> String -> Query -> IO (Either Problem a) -> IO a
commit storage label table action = do
  before <- checkRollback storage label table action
  value <- action >>= either (die . ((label <> " failed on retry. ") <>) . show) pure
  after <- committed storage
  when (before == after) (die (label <> " did not commit a visible change."))
  observed <- committed storage
  unless (observed == after) (die (label <> " did not persist across connections."))
  putStrLn ("Commit observed through fresh connections for " <> label)
  pure value
