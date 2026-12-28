{-# LANGUAGE OverloadedRecordDot, OverloadedStrings, LambdaCase, ImportQualifiedPost #-}
module Hostenv.Provider.Storage
  ( User(..), SessionInfo(..), ProjectRow(..), StorageError(..)
  , databaseResult, requireDB, describeProblem, ensureSchema, bindWebhookQueue
  , providerGitConnection, providerPushProjectId, recordProviderPush, loadProjects
  , queueIsOpen, readyForDeliveries, repositoryChangesAllowed, queuePausedMessage
  , getSessionInfo, renderSessionCookie, logoutCookie
  ) where

import Control.Exception (Exception,throwIO)
import Data.Bifunctor (first)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (toLazyByteString)
import Data.ByteString.Lazy qualified as BL
import Data.Int (Int64)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Network.Wai (Request,requestHeaders)
import Web.Cookie (SetCookie(..),defaultSetCookie,parseCookies,renderSetCookie,sameSiteLax)
import Hostenv.Provider.Config (AppConfig(..),ProviderRepository(..))
import Hostenv.Provider.DB (Problem(..))
import Hostenv.Provider.DB qualified as DB
import Hostenv.Provider.DB.Service (User(..),SessionInfo(..),ProjectRow(..))
import Hostenv.Provider.DB.Service qualified as Service

queuePausedMessage :: Text
queuePausedMessage =
  "Changes are paused while Hostenv moves the provider service. Check the move notice on the Projects page."

sessionCookieName :: BS.ByteString
sessionCookieName = "hostenv_session"


renderSessionCookie :: SessionInfo -> BS.ByteString
renderSessionCookie sess =
  let cookie =
        defaultSetCookie
          { setCookieName = sessionCookieName
          , setCookieValue = TE.encodeUtf8 sess.sessionId
          , setCookiePath = Just "/"
          , setCookieHttpOnly = True
          , setCookieSecure = True
          , setCookieSameSite = Just sameSiteLax
          }
   in renderSetCookieBytes cookie

logoutCookie :: BS.ByteString
logoutCookie =
  renderSetCookieBytes
    defaultSetCookie
      { setCookieName = sessionCookieName
      , setCookieValue = ""
      , setCookiePath = Just "/"
      , setCookieMaxAge = Just 0
      }

renderSetCookieBytes :: SetCookie -> BS.ByteString
renderSetCookieBytes = BL.toStrict . toLazyByteString . renderSetCookie

newtype StorageError = StorageError Text deriving Show
instance Exception StorageError

databaseConnectionFailure :: Text
databaseConnectionFailure =
  "Could not connect to the provider database. Check that PostgreSQL is running and the service account can connect using dbUri. See docs/provider-service-reference.md#the-sign-in-page-does-not-load."

describeProblem :: Problem -> Text
describeProblem = \case
  Conflict -> "The saved details have changed or already belong to another operation. Check the current state before trying again."
  Stale -> "This operation is no longer current. Check its status before trying again."
  ExpiredReview -> "This generation has expired. Compare the current provider branch and selected generation with the reviewed inputs, then prepare the generation again."
  Incomplete -> "The operation is missing required information. Review the saved inputs and provider history."
  Denied -> "The service cannot authorise this change. Check your access and whether the queue is open."
  UnexpectedRows -> "The provider records do not match the expected state. Check the service journal and database before retrying."
  Broken _ _ reason -> "The saved operation could not be read. " <> reason
  DatabaseError _ "" -> databaseConnectionFailure
  DatabaseError _ "Check the connection and committed state" -> databaseConnectionFailure
  DatabaseError stage detail -> stage <> " failed (" <> TE.decodeUtf8 detail <> "). Check the PostgreSQL log, the service account's permissions and the saved state before retrying."
  CopyChanged reason -> "The copied database differs from the source. " <> reason
  TransferError reason -> "The database transfer failed. " <> reason
  SelectionFailed reason -> "Hostenv could not select the generation. " <> reason
  IncompatibleSchema versions -> "The provider database requires schema version 2. Found " <> T.pack (show versions) <>
    ". Keep the existing database and use the matching service version or prepare a separate empty database."

databaseResult :: IO (Either Problem a) -> IO (Either Text a)
databaseResult = fmap (first describeProblem)

requireDB :: IO (Either Problem a) -> IO a
requireDB action = databaseResult action >>= either (throwIO . StorageError) pure

ensureSchema :: AppConfig -> IO (Either Text ())
ensureSchema cfg = do
  let repo = cfg.appRepository
      start = DB.initialise cfg.appDatabase repo.url repo.branch repo.identityHost (fromMaybe "provider" cfg.appServiceProfile)
  start >>= \case
    Left (DatabaseError _ "40P01") -> databaseResult start
    result -> databaseResult (pure result)

bindWebhookQueue :: AppConfig -> Text -> Text -> IO (Either Text ())
bindWebhookQueue cfg installation path = DB.bindCheckout cfg.appDatabase installation (T.unpack path) >>= \case
  Left Conflict -> pure (Left "The webhook queue belongs to a different checkout. Use the original checkout and the provider account's original state directory. Use a separate database for a separate provider.")
  result -> databaseResult (pure result)

queueIsOpen, readyForDeliveries, repositoryChangesAllowed :: AppConfig -> IO Bool
queueIsOpen = requireDB . Service.queueIsOpen . (.appDatabase)
readyForDeliveries = requireDB . Service.readyForDeliveries . (.appDatabase)
repositoryChangesAllowed = requireDB . Service.repositoryChangesAllowed . (.appDatabase)

providerGitConnection :: AppConfig -> IO (Maybe Int)
providerGitConnection = requireDB . Service.providerGitConnection . (.appDatabase)

providerPushProjectId :: AppConfig -> IO (Maybe (Int64,Text))
providerPushProjectId cfg = requireDB (Service.providerPushProjectId cfg.appDatabase cfg.appRepository.projectPath)

recordProviderPush :: AppConfig -> Text -> Text -> Text -> IO ()
recordProviderPush cfg ref before after =
  requireDB (Service.recordProviderPush cfg.appDatabase cfg.appRepository.projectPath ref before after)

loadProjects :: AppConfig -> IO [(ProjectRow,Bool)]
loadProjects = requireDB . Service.loadProjects . (.appDatabase)

getSessionInfo :: AppConfig -> Request -> IO (Maybe SessionInfo)
getSessionInfo cfg req = case lookup "Cookie" (requestHeaders req) >>= lookup sessionCookieName . parseCookies of
  Just raw | Right sid <- TE.decodeUtf8' raw -> requireDB (Service.sessionInfo cfg.appDatabase sid)
  _ -> pure Nothing
