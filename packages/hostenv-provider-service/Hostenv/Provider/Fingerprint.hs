{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PackageImports #-}

module Hostenv.Provider.Fingerprint
  ( matchesConsole
  , reviewToken
  , validReview
  ) where

import "cryptonite" Crypto.Hash (SHA256)
import "cryptonite" Crypto.MAC.HMAC (HMAC, hmac)
import qualified "memory" Data.ByteArray as BA
import qualified "memory" Data.ByteArray.Encoding as BAE
import qualified Data.ByteString as BS
import Data.Char (isDigit)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Text.Read (readMaybe)

-- The expected value is the full SHA256 fingerprint computed from the
-- selected key. Accept either that value or one ssh-keygen output line.
matchesConsole :: Text -> Text -> Bool
matchesConsole expected input =
  let line = T.strip input
  in not (T.any (`elem` ("\r\n" :: String)) line) && T.count "SHA256:" line == 1 &&
     case T.words line of
       [value] -> value == expected
       bits : value : rest -> T.all isDigit bits && value == expected &&
         case reverse rest of
           kind : _ -> kind `elem` ["(ED25519)", "(RSA)", "(ECDSA)"]
           _ -> False
       _ -> False

-- Bind the review to the session, connection and old and new keys. The
-- server generates a fresh signing secret when it starts.
reviewToken :: BS.ByteString -> Integer -> Text -> Text -> Text
reviewToken secret issued session review =
  let stamp = T.pack (show issued)
      message = TE.encodeUtf8 (stamp <> ":" <> session <> ":" <> review)
      signature = hmac secret message :: HMAC SHA256
  in stamp <> "." <> TE.decodeUtf8 (BAE.convertToBase BAE.Base16 signature)

validReview :: BS.ByteString -> Integer -> Text -> Text -> Text -> Bool
validReview secret now session review token =
  case readMaybe (T.unpack (T.takeWhile (/= '.') token)) of
    Just issued -> issued <= now && now - issued < 900 &&
      BA.constEq (TE.encodeUtf8 token) (TE.encodeUtf8 (reviewToken secret issued session review))
    Nothing -> False
