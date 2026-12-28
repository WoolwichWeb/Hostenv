module Hostenv.Provider.DB.Checks
  ( reserve, status, saveComparison, saveFailure, retryDue ) where

import Control.Monad (void,when)
import Data.Aeson qualified as A
import Data.ByteString.Lazy qualified as BL
import Data.Int (Int64)
import Data.Text (Text)
import Data.Text.Encoding (decodeUtf8)
import Database.PostgreSQL.Simple (Only(..),execute)
import Hostenv.Provider.DB.Internal.Connection
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types
import Hostenv.Provider.Protocol.V1.Admin qualified as P

reserve :: Database -> IO (Either Problem Int64)
reserve db = runWrite db "Start repository check" $
  fromOnly <$> one "INSERT INTO local.provider_repository_check AS c(request,historical) VALUES (1,true) \
    \ON CONFLICT(singleton) DO UPDATE SET request=c.request+1,historical=true,retry_at=NULL RETURNING request" ()

status :: Database -> IO (Either Problem (Bool,[(Maybe Text,Maybe Text,Bool,Maybe Text)]))
status db = readSnapshot db "Read repository status" $ do
  Only automatic <- one "SELECT EXISTS(SELECT FROM repository.hook_registrations h JOIN repository.configuration c USING(provider_id) \
    \WHERE h.webhook_id IS NOT NULL AND h.provider_host=c.git_host AND h.provider_url=c.provider_url)" ()
  checks <- rows "SELECT success::text,failure::text,historical,to_char(retry_at AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI:SS UTC') \
    \FROM local.provider_repository_check" ()
  pure (automatic,checks)

saveComparison :: Database -> Int64 -> P.Comparison -> Bool -> IO (Either Problem ())
saveComparison db request comparison correctsKeys = runWrite db "Save repository comparison" $ do
  saved <- onConnection $ \c -> execute c
    "UPDATE local.provider_repository_check SET success=?::jsonb,failure=NULL,historical=false,retry_at=NULL WHERE request=?"
    (decodeUtf8 (BL.toStrict (A.encode comparison)),request)
  when (saved == 1 && correctsKeys) $ do
    let inputs = comparison.inputs
    void $ onConnection $ \c -> execute c
      "DELETE FROM local.provider_key_advice WHERE provider_url=? AND branch=? AND public_key=?"
      (inputs.url,inputs.branch,inputs.publicKey)

saveFailure :: Database -> Int64 -> P.Inputs -> P.Problem -> IO (Either Problem ())
saveFailure db request inputs problem = runWrite db "Save repository check failure" $ void $ onConnection $ \c ->
  execute c "UPDATE local.provider_repository_check SET failure=?::jsonb,retry_at=CASE WHEN ? THEN clock_timestamp()+interval '1 minute' END WHERE request=?"
    (decodeUtf8 (BL.toStrict (A.encode (inputs,problem))),temporary,request)
  where temporary = case problem of P.RetryConfiguration {} -> True; _ -> False

retryDue :: Database -> IO (Either Problem Bool)
retryDue db = readSnapshot db "Check for outstanding repository checks" $
  fromOnly <$> one "SELECT EXISTS (SELECT FROM local.provider_repository_check WHERE retry_at<=now())" ()
