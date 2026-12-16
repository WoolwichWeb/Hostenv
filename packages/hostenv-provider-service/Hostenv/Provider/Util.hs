{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PackageImports #-}

module Hostenv.Provider.Util
  ( trySynchronous
  , serviceFailure
  , databaseConnectionFailure
  , randomToken
  , parseForm
  , lookupParam
  , readInt64
  , escapeHtml
  , sanitizeName
  , splitNamespace
  , validProfileName
  , validNodeName
  ) where

import Control.Exception (SomeAsyncException, SomeException, fromException, tryJust)
import "cryptonite" Crypto.Random (getRandomBytes)
import qualified "memory" Data.ByteArray.Encoding as BAE
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BL
import Data.Char (isAlphaNum)
import Data.Int (Int64)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Database.PostgreSQL.Simple (SqlError(..))
import Network.HTTP.Types.URI (parseQuery)
import System.IO.Error (ioeGetErrorString, ioeGetFileName, ioeGetLocation)

trySynchronous :: IO a -> IO (Either SomeException a)
trySynchronous = tryJust $ \err -> case fromException err :: Maybe SomeAsyncException of
  Just _ -> Nothing
  Nothing -> Just err

databaseConnectionFailure :: Text
databaseConnectionFailure =
  "Could not connect to the provider database. Check that PostgreSQL is running and the service account can connect using dbUri. See docs/provider-service-reference.md#the-sign-in-page-does-not-load."

-- The same failure can reach the journal, a saved deployment or the web UI.
-- Never include a raw exception, SQL query or connection string.
serviceFailure :: SomeException -> Text
serviceFailure exception
  | Just err <- fromException exception =
      "PostgreSQL rejected a provider database operation (SQLSTATE " <> TE.decodeUtf8 (sqlState err) <>
      "). Check the PostgreSQL log and the service account's database permissions."
  -- postgresql-simple reports connection failures as I/O errors from libpq.
  | Just err <- fromException exception, ioeGetLocation err == "libpq" =
      databaseConnectionFailure
  | Just err <- fromException exception =
      "The provider service could not read or write data" <>
      maybe "" ((" on " <>) . T.pack) (ioeGetFileName err) <>
      " (" <> T.pack (ioeGetErrorString err) <> "). Check the service account's access to the configured files and sockets."
  | otherwise =
      "An unexpected error interrupted the operation. Check the provider service journal and the current deployment state before retrying. Report the failure if it persists."

randomToken :: Int -> IO Text
randomToken bytes = do
  raw <- getRandomBytes bytes
  pure (TE.decodeUtf8 (BAE.convertToBase BAE.Base16 (raw :: BS.ByteString)))

parseForm :: BL.ByteString -> [(BS.ByteString, BS.ByteString)]
parseForm body =
  let parsed = parseQuery (BL.toStrict body)
   in foldr collect [] parsed
  where
    collect (k, Just v) acc = (k, v) : acc
    collect _ acc = acc

lookupParam :: BS.ByteString -> [(BS.ByteString, BS.ByteString)] -> Maybe Text
lookupParam key params = TE.decodeUtf8 <$> lookup key params

readInt64 :: Text -> Maybe Int64
readInt64 t =
  case reads (T.unpack t) of
    [(n, "")] -> Just n
    _ -> Nothing

escapeHtml :: Text -> Text
escapeHtml =
  T.concatMap
    (\case
      '<' -> "&lt;"
      '>' -> "&gt;"
      '&' -> "&amp;"
      '"' -> "&quot;"
      '\'' -> "&#39;"
      c -> T.singleton c
    )

splitNamespace :: Text -> (Text, Text)
splitNamespace path =
  case T.splitOn "/" path of
    [] -> ("", path)
    [single] -> (single, single)
    (x:xs) -> (x, last xs)

sanitizeName :: Text -> Text
sanitizeName = T.filter isAlphaNum . T.toLower

validProfileName :: Text -> Bool
validProfileName name = not (T.null name) && T.all (\c -> isAlphaNum c || c == '-' || c == '_') name

validNodeName :: Text -> Bool
validNodeName = all validProfileName . T.splitOn "."
