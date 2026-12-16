{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.MigrationHandoff
    ( MigrationHandoff (..)
    , MigrationHandoffPhase (..)
    , clearCommand
    , handoffPhase
    , handoffSourceNode
    , markerPath
    , missingReadExitCode
    , parseHandoffListing
    , parseMigrationHandoff
    , phaseText
    , listArgs
    , readCommand
    , renderMigrationHandoff
    , writeAtomicCommand
    )
where

import Data.Maybe (catMaybes)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Read as TR

data MigrationHandoffPhase
    = HandoffAccepted
    | HandoffQuiesced
    deriving (Eq, Show)

data MigrationHandoff
    = MigrationHandoff Text MigrationHandoffPhase
    deriving (Eq, Show)

handoffSourceNode :: MigrationHandoff -> Text
handoffSourceNode (MigrationHandoff sourceNode _) = sourceNode

handoffPhase :: MigrationHandoff -> MigrationHandoffPhase
handoffPhase (MigrationHandoff _ phase) = phase

phaseText :: MigrationHandoffPhase -> Text
phaseText HandoffAccepted = "accepted"
phaseText HandoffQuiesced = "quiesced"

markerDirectory :: Text
markerDirectory = "/var/lib/hostenv/provider/migration-handoffs"

-- UIDs are stable provider identities and, unlike tenant-controlled usernames,
-- are safe path components for root-owned provider state.
markerPath :: Integer -> Text
markerPath uid = markerDirectory <> "/" <> T.pack (show uid)

renderMigrationHandoff :: MigrationHandoff -> Text
renderMigrationHandoff (MigrationHandoff sourceNode phase) =
    phaseText phase <> " " <> sourceNode

parseMigrationHandoff :: Text -> Either Text (Maybe MigrationHandoff)
parseMigrationHandoff raw =
    case T.words (T.strip raw) of
        [] -> Right Nothing
        -- Pre-two-phase markers meant that source cleanup had completed.
        [sourceNode] -> Right (Just (MigrationHandoff sourceNode HandoffQuiesced))
        ["accepted", sourceNode] -> Right (Just (MigrationHandoff sourceNode HandoffAccepted))
        ["quiesced", sourceNode] -> Right (Just (MigrationHandoff sourceNode HandoffQuiesced))
        _ -> Left ("Invalid migration recovery file: " <> T.strip raw)

-- A server with no migrations may have none of these directories. Start
-- at /var/lib so find can distinguish an absent directory from a failed
-- lookup. Prune unrelated directories and never follow symbolic links.
listArgs :: [Text]
listArgs =
    [ "sudo", "-n", "find", "/var/lib", "-mindepth", "1", "-maxdepth", "4"
    , "(", "-path", "/var/lib/hostenv", "-o", "-path", "/var/lib/hostenv/provider"
    , "-o", "-path", markerDirectory, "-o", "-path", markerDirectory <> "/*", ")"
    , "-printf", "%y%p\\0", "-o", "-prune"
    ]

parseHandoffListing :: Text -> Either Text [Integer]
parseHandoffListing raw = catMaybes <$> traverse entry (T.splitOn "\0" (T.stripStart raw))
  where
    entry "" = Right Nothing
    entry record
        | Just path <- T.stripPrefix "d" record
        , path `elem` ["/var/lib/hostenv", "/var/lib/hostenv/provider", markerDirectory] = Right Nothing
        | Just name <- T.stripPrefix ("f" <> markerDirectory <> "/") record
        , Right (uid, "") <- TR.decimal name
        , T.pack (show uid) == name = Right (Just uid)
        | otherwise = Left ("Expected a regular migration file named by UID. Check " <> T.drop 1 record <> ".")

-- The remote shell can print to stdout even when there is no marker.
missingReadExitCode :: Int
missingReadExitCode = 95

readCommand :: Integer -> Text
readCommand uid =
    let path = markerPath uid
     in T.unlines
            [ "set -euo pipefail"
            , "marker_path=" <> shellQuote path
            , "sudo -n true"
            , "if sudo test -L \"$marker_path\"; then"
            , "  echo \"migration recovery file must not be a symbolic link: $marker_path\" >&2"
            , "  exit 94"
            , "fi"
            , "if ! sudo test -e \"$marker_path\"; then"
            , "  exit " <> T.pack (show missingReadExitCode)
            , "fi"
            , "if ! sudo test -f \"$marker_path\"; then"
            , "  echo \"migration recovery path is not a regular file: $marker_path\" >&2"
            , "  exit 94"
            , "fi"
            , "if ! sudo test -s \"$marker_path\"; then"
            , "  echo \"migration recovery file is empty: $marker_path\" >&2"
            , "  exit 94"
            , "fi"
            , "sudo cat \"$marker_path\""
            ]

writeAtomicCommand :: Integer -> MigrationHandoff -> Text
writeAtomicCommand uid handoff =
    let path = markerPath uid
        payload = renderMigrationHandoff handoff
     in T.unlines
            [ "set -euo pipefail"
            , "marker_dir=" <> shellQuote markerDirectory
            , "marker_path=" <> shellQuote path
            , "sudo install -d -m 0700 -o root -g root \"$marker_dir\""
            , "if sudo test -L \"$marker_path\"; then"
            , "  echo \"migration recovery file must not be a symbolic link: $marker_path\" >&2"
            , "  exit 94"
            , "fi"
            , "tmp=$(sudo mktemp \"$marker_dir/.handoff.XXXXXX\")"
            , "cleanup_tmp() { sudo rm -f -- \"$tmp\"; }"
            , "trap cleanup_tmp EXIT HUP INT TERM"
            , "printf '%s\\n' " <> shellQuote payload <> " | sudo tee \"$tmp\" >/dev/null"
            , "sudo chown root:root \"$tmp\""
            , "sudo chmod 0600 \"$tmp\""
            , "sudo mv -f -- \"$tmp\" \"$marker_path\""
            , "trap - EXIT HUP INT TERM"
            ]

clearCommand :: Integer -> Text
clearCommand uid =
    let path = markerPath uid
     in T.unlines
            [ "set -euo pipefail"
            , "marker_path=" <> shellQuote path
            , "sudo rm -f -- \"$marker_path\""
            ]

shellQuote :: Text -> Text
shellQuote value =
    "'" <> T.replace "'" "'\"'\"'" value <> "'"
