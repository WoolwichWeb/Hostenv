{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.HandoffReservation (checkDestinationReservation, destinationWaitingForOwnership, installRenewedTicket, prepareQueue, reserveFromTicket, restorePrivateTicket, takeOverFromTicket) where

import qualified Data.Aeson as A
import Data.Aeson.Types (Parser, parseEither)
import qualified Data.ByteString.Lazy as BL
import Data.Int (Int64)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Database.PostgreSQL.Simple (Only(..), execute, query, query_)
import System.IO.Error (isDoesNotExistError, tryIOError)
import System.Posix.Files (getSymbolicLinkStatus)

import Hostenv.Provider.Config (AppConfig(..))
import Hostenv.Provider.DB (ensureSchema, reserveHandoffDestination, withDb)
import Hostenv.Provider.Handoff (takeOverHandoff, tokenHash)
import Hostenv.Provider.HandoffFiles (readPrivateFile)
import qualified Hostenv.Provider.HostKeys as SSH
import Hostenv.Provider.Operation (validNodeName)
import Hostenv.Provider.Repo (withCheckoutLock, writePrivateFile)
import Hostenv.Provider.Util (databaseConnectionFailure)

data Reservation = Reservation Text Text Text Text

parseReservation :: A.Object -> Parser Reservation
parseReservation o = do
  handoff <- hexField o "handoff" [48]
  revision <- hexField o "revision" [40, 64]
  tokenDigest <- hexField o "tokenHash" [64]
  ownershipDigest <- hexField o "ownershipHash" [64]
  pure (Reservation handoff revision tokenDigest ownershipDigest)

hexField :: A.Object -> A.Key -> [Int] -> Parser Text
hexField o key widths = do
  value <- o A..: key
  if T.length value `elem` widths && T.all (\c -> c `elem` ("0123456789abcdef" :: String)) value
    then pure value
    else fail "Expected a hexadecimal handoff value."

reserve :: AppConfig -> Reservation -> IO (Either Text ())
reserve cfg (Reservation handoff revision tokenDigest ownershipDigest) =
  reserveHandoffDestination cfg handoff revision tokenDigest ownershipDigest

reserveFromTicket :: AppConfig -> Text -> Text -> BL.ByteString -> IO (Either Text ())
reserveFromTicket cfg handoff revision bytes =
  case A.eitherDecode bytes >>= parseEither (A.withObject "handoff ticket" parseTicket) of
    Right reservation@(Reservation ticketId ticketRevision _ _)
      | ticketId == handoff, ticketRevision == revision -> reserve cfg reservation
    _ -> pure (Left "Send the ticket for this move on standard input.")
  where parseTicket = fmap fst . parsePrivateTicket

parsePrivateTicket :: A.Object -> Parser (Reservation, Text)
parsePrivateTicket o = do
  reservation@(Reservation _ _ digest _) <- parseReservation o
  token <- hexField o "token" [64]
  if digest == tokenHash token then pure (reservation, token) else fail "The handoff token does not match the reservation."

installRenewedTicket :: AppConfig -> Text -> Text -> Int64 -> BL.ByteString -> IO (Either Text ())
installRenewedTicket cfg handoff revision generation bytes =
  case (cfg.appHandoffTicketFile, A.eitherDecode bytes >>= parseEither (A.withObject "renewed handoff ticket" parsePrivateTicket)) of
    (Just file, Right (Reservation ticketId ticketRevision digest ownership, _))
      | (ticketId, ticketRevision) == (handoff, revision) -> withCheckoutLock cfg $ do
          updated <- withDb cfg $ \conn -> execute conn
            "UPDATE provider_handoff_destination SET token_hash = ?, renewal_generation = ? \
            \FROM provider_queue_state AS queue WHERE queue.state = 'closed' \
            \AND handoff_id = ? AND reviewed_commit = ? AND ownership_hash = ? AND NOT owned \
            \AND (renewal_generation < ? OR (renewal_generation = ? AND token_hash = ?))"
            (digest, generation, handoff, revision, ownership, generation, generation, digest)
          if updated == 1
            then Right <$> writePrivateFile file (TE.decodeUtf8 (BL.toStrict bytes))
            else pure (Left "The new server's move record has changed. Check its deployment log before renewing the ticket again.")
    _ -> pure (Left "Hostenv could not install the renewed ticket. Check the service configuration on the new server and the ticket sent from the old server.")

-- A reboot can clear the ticket after the source has already granted
-- ownership. Restore the same credential so the destination can retry.
restorePrivateTicket :: AppConfig -> Text -> Text -> BL.ByteString -> IO (Either Text ())
restorePrivateTicket cfg handoff revision bytes =
  case (cfg.appHandoffTicketFile, A.eitherDecode bytes >>= parseEither (A.withObject "handoff ticket" parsePrivateTicket)) of
    (Just file, Right (Reservation ticketId ticketRevision digest ownership, _))
      | (ticketId, ticketRevision) == (handoff, revision) -> withCheckoutLock cfg $ do
          rows <- withDb cfg $ \conn -> query conn
            "SELECT owned FROM provider_handoff_destination WHERE handoff_id = ? AND reviewed_commit = ? \
            \AND token_hash = ? AND ownership_hash = ? AND restored"
            (handoff, revision, digest, ownership)
          case rows of
            [Only True] -> pure (Right ())
            [Only False] -> Right <$> writePrivateFile file (TE.decodeUtf8 (BL.toStrict bytes))
            _ -> pure (Left "The ticket differs from the move recorded on the new server. Check the handoff ID and commit before trying again.")
    _ -> pure (Left "Hostenv could not restore the ticket for this move. Check the service configuration on the new server and the ticket sent from the old server.")

destinationWaitingForOwnership :: AppConfig -> IO Bool
destinationWaitingForOwnership cfg = withDb cfg $ \conn -> do
  rows <- query_ conn "SELECT EXISTS (SELECT FROM provider_handoff_destination WHERE NOT owned)"
  pure (rows == [Only True])

takeOverFromTicket :: AppConfig -> FilePath -> IO (Either Text ())
takeOverFromTicket cfg file = do
  ticket <- readPrivateFile file
  case ticket of
    Left err -> pure (Left err)
    Right bytes -> case A.eitherDecodeStrict' bytes >>= parseEither (A.withObject "handoff ticket" parseCallback) of
      Right (Reservation handoff revision _ _, token, destination, source, generation) ->
        takeOverHandoff cfg handoff revision destination token source generation
      Left _ -> pure (Left "Hostenv could not read the details in the ticket for this move. Check the handoff ID and commit in the Projects page notice.")
  where
    parseCallback o = do
      (reservation, token) <- parsePrivateTicket o
      node <- o A..: "source"
      address <- o A..: "sourceAddress"
      options <- o A..: "sourceSshOptions"
      destination <- o A..: "destination"
      generation <- o A..: "generation"
      if validNodeName destination && validNodeName node && destination /= node && not (T.null address)
        then pure (reservation, token, destination, SSH.Connection node address options, generation)
        else fail "Missing source or destination."

readReservation :: FilePath -> IO (Either Text Reservation)
readReservation file = do
  result <- readPrivateFile file
  pure $ do
    bytes <- result
    case A.eitherDecodeStrict' bytes >>= parseEither (A.withObject "handoff reservation" parseReservation) of
      Right reservation -> Right reservation
      Left _ -> Left ("Hostenv could not read the move record at " <> T.pack file <> ". Check that the deployment installed the file for this move. See the move notice on Projects.")

checkDestinationReservation :: AppConfig -> Text -> Text -> IO (Either Text ())
checkDestinationReservation cfg handoff revision = case cfg.appHandoffReservationFile of
  Nothing -> pure (Left "The new server cannot save the move record. Check that it is running a version of the provider service that supports moves.")
  Just file -> do
    result <- readReservation file
    pure $ do
      Reservation savedId savedRevision _ _ <- result
      if savedId == handoff && savedRevision == revision
        then Right ()
        else Left "The credentials are for a different move. Check the handoff ID and commit recorded on the new server."

-- The deployment installs this non-secret reservation before activating
-- the profile. It persists across reboots, independently of the private
-- ticket kept in the application's runtime directory.
prepareQueue :: AppConfig -> IO (Either Text ())
prepareQueue cfg = case cfg.appHandoffReservationFile of
  Nothing -> normalStartup
  Just file -> do
    observed <- tryIOError (getSymbolicLinkStatus file)
    case observed of
      Left err | isDoesNotExistError err -> normalStartup
      Left err -> pure (Left (unreadable file err))
      Right _ -> readReservation file >>= either (pure . Left) (reserve cfg)
  where
    normalStartup = do
      -- A connection error from libpq can include the connection string.
      result <- tryIOError (ensureSchema cfg)
      pure $ case result of
        Left _ -> Left databaseConnectionFailure
        Right () -> Right ()
    unreadable file err = "Could not read the handoff reservation at " <> T.pack file <> ". Check that the service account can read it. " <> T.pack (show err)
