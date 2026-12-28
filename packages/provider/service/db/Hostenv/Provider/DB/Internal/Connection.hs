module Hostenv.Provider.DB.Internal.Connection (Database, database, withDb) where

import Control.Exception (bracket)
import Control.Monad (forM_, unless)
import Data.ByteString (ByteString)
import Data.Text (Text)
import Data.Text.Encoding (encodeUtf8)
import Database.PostgreSQL.LibPQ qualified as PQ
import Database.PostgreSQL.Simple (Connection, close, connectPostgreSQL)
import Database.PostgreSQL.Simple.Internal (withConnection)
import Hostenv.Provider.Client qualified as Client

-- Neither the connection string nor the optional GitLab client secret
-- belongs in a log or an exception.
data Database = Database ByteString (Maybe Text)

database :: ByteString -> Maybe Text -> Database
database = Database

withDb :: Database -> (Connection -> IO a) -> IO a
withDb (Database settings secret) use = bracket (connectPostgreSQL settings) close $ \conn -> do
  forM_ secret $ \value -> do
    let key = encodeUtf8 (Client.digest (encodeUtf8 ("hostenv.gitlab.credentials/" <> value)))
    result <- withConnection conn $ \raw ->
      PQ.execParams raw "SELECT set_config('hostenv.credential_key',$1,false)"
        [Just (PQ.Oid 25,key,PQ.Text)] PQ.Text
    status <- traverse PQ.resultStatus result
    unless (status == Just PQ.TuplesOk) $
      fail "PostgreSQL could not open the protected GitLab credentials."
  use conn
