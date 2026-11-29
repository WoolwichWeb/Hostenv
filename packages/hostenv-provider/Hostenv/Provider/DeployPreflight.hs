module Hostenv.Provider.DeployPreflight
    ( DeployPreflightConfig (..)
    , PreflightFailure (..)
    , checkNodeOs
    , sshAccessRemediation
    , signingKeyNotTrustedReason
    , runPreflight
    ) where

import Data.Text (Text)
import Data.Text qualified as T
import System.Exit (ExitCode (..))

data DeployPreflightConfig = DeployPreflightConfig
    { nodeName :: Text
    , deployUser :: Text
    , requiresTrustedKey :: Bool
    , signingPublicKey :: Maybe Text
    , runRemote :: [Text] -> IO (ExitCode, Text, Text)
    }

data PreflightFailure
    = PreflightFailure
        { failureNode :: Text
        , failureReason :: Text
        , failureRemediation :: [Text]
        }
    | UnsupportedNodeOs
        { failureNode :: Text
        , failureReason :: Text
        , failureRemediation :: [Text]
        }

signingKeyNotTrustedReason :: Text
signingKeyNotTrustedReason = "the signing key is not trusted by the remote Nix daemon"

sshAccessRemediation :: Text -> Text
sshAccessRemediation user =
    "Check that you can connect to the node over SSH as `" <> user <> "` using the SSH settings in your provider configuration."

checkNodeOs :: Text -> Text -> ([Text] -> IO (ExitCode, Text, Text)) -> IO (Maybe PreflightFailure)
checkNodeOs node user runRemote = do
    nixOsRes <- checkNixOs runRemote
    case nixOsRes of
        Left reason ->
            pure . Just $
                PreflightFailure
                    { failureNode = node
                    , failureReason = reason
                    , failureRemediation =
                        [ sshAccessRemediation user
                        , "Run `cat /etc/os-release` on the node to check that the file is readable."
                        ]
                    }
        Right False ->
            pure . Just $
                UnsupportedNodeOs
                    { failureNode = node
                    , failureReason = "the target machine is not running NixOS"
                    , failureRemediation =
                        [ "Install NixOS on this node before deploying with Hostenv."
                        ]
                    }
        Right True -> pure Nothing

runPreflight :: DeployPreflightConfig -> IO (Maybe PreflightFailure)
runPreflight cfg = do
    osFailure <- checkNodeOs cfg.nodeName cfg.deployUser cfg.runRemote
    case osFailure of
        Just failure -> pure (Just failure)
        Nothing ->
            if not cfg.requiresTrustedKey
                then pure Nothing
                else case cfg.signingPublicKey of
                    Nothing ->
                        pure . Just $
                            PreflightFailure
                                { failureNode = cfg.nodeName
                                , failureReason = "the signing public key is unavailable for the trust check"
                                , failureRemediation =
                                    [ "Run the command again with `--signing-key-file`, or set `HOSTENV_SIGNING_KEY_FILE`."
                                    ]
                                }
                    Just key -> do
                        trustedKeysRes <- readTrustedPublicKeys cfg
                        case trustedKeysRes of
                            Left reason ->
                                pure . Just $
                                    PreflightFailure
                                        { failureNode = cfg.nodeName
                                        , failureReason = reason
                                        , failureRemediation =
                                            [ "Ensure that user `" <> cfg.deployUser <> "` can run `nix config show trusted-public-keys`, with or without sudo."
                                            ]
                                        }
                            Right trustedKeys ->
                                if key `elem` trustedKeys
                                    then pure Nothing
                                    else
                                        pure . Just $
                                            PreflightFailure
                                                { failureNode = cfg.nodeName
                                                , failureReason = signingKeyNotTrustedReason
                                                , failureRemediation =
                                                    [ "The remote Nix daemon does not list the signing key in trusted-public-keys."
                                                    ]
                                                }

checkNixOs :: ([Text] -> IO (ExitCode, Text, Text)) -> IO (Either Text Bool)
checkNixOs runRemote = do
    let cmd = ["cat", "/etc/os-release"]
    (code, out, err) <- runRemote cmd
    case code of
        ExitSuccess ->
            pure $ case lookupOsReleaseKey "ID" (map T.strip (T.lines out)) of
                Just system | not (T.null system) -> Right (system == "nixos")
                _ -> Left "The /etc/os-release file does not identify the operating system. Check its ID field."
        ExitFailure _ ->
            pure (Left (commandFailure "Could not read /etc/os-release" cmd code out err))

lookupOsReleaseKey :: Text -> [Text] -> Maybe Text
lookupOsReleaseKey key lines' =
    let keyPrefix = key <> "="
        parseLine line =
            if keyPrefix `T.isPrefixOf` line
                then Just (stripOptionalQuotes (T.drop (T.length keyPrefix) line))
                else Nothing
     in foldr (<|>) Nothing (map parseLine lines')
  where
    (<|>) (Just x) _ = Just x
    (<|>) Nothing y = y

stripOptionalQuotes :: Text -> Text
stripOptionalQuotes value =
    let stripped = T.strip value
     in case (T.uncons stripped, T.unsnoc stripped) of
            (Just ('"', _), Just (_, '"')) -> T.drop 1 (T.dropEnd 1 stripped)
            (Just ('\'', _), Just (_, '\'')) -> T.drop 1 (T.dropEnd 1 stripped)
            _ -> stripped

readTrustedPublicKeys :: DeployPreflightConfig -> IO (Either Text [Text])
readTrustedPublicKeys cfg = do
    let sudoCmd = ["sudo", "nix", "config", "show", "trusted-public-keys"]
    (sudoCode, sudoOut, sudoErr) <- cfg.runRemote sudoCmd
    case sudoCode of
        ExitSuccess ->
            pure (Right (parseTrustedPublicKeys sudoOut))
        ExitFailure _ -> do
            let userCmd = ["nix", "config", "show", "trusted-public-keys"]
            (userCode, userOut, userErr) <- cfg.runRemote userCmd
            case userCode of
                ExitSuccess ->
                    pure (Right (parseTrustedPublicKeys userOut))
                ExitFailure _ ->
                    pure
                        ( Left $
                            T.intercalate
                                "\n"
                                [ commandFailure "Could not read trusted-public-keys with sudo" sudoCmd sudoCode sudoOut sudoErr
                                , commandFailure "Could not read trusted-public-keys without sudo" userCmd userCode userOut userErr
                                ]
                        )

parseTrustedPublicKeys :: Text -> [Text]
parseTrustedPublicKeys output =
    let keys = filter (not . T.null) (T.words (T.strip output))
     in dedupeKeepOrder keys

dedupeKeepOrder :: [Text] -> [Text]
dedupeKeepOrder values = reverse (fst (foldl step ([], []) values))
  where
    step (acc, seen) value =
        if value `elem` seen
            then (acc, seen)
            else (value : acc, value : seen)

showCmd :: [Text] -> Text
showCmd = T.unwords . map shellEscape

trimmedOutputFallback :: Text -> Text -> Text
trimmedOutputFallback out err =
    let out' = T.strip out
        err' = T.strip err
     in if T.null err' then out' else err'

commandFailure :: Text -> [Text] -> ExitCode -> Text -> Text -> Text
commandFailure context args code out err =
    let detail = trimmedOutputFallback out err
     in context
            <> ": "
            <> showCmd args
            <> " (exit "
            <> T.pack (show code)
            <> ")"
            <> if T.null detail then "" else " - " <> detail

shellEscape :: Text -> Text
shellEscape t =
    if T.null t
        then "''"
        else "'" <> T.replace "'" "'\\''" t <> "'"
