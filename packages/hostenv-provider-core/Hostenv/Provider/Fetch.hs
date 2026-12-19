{-# LANGUAGE PackageImports #-}
module Hostenv.Provider.Fetch (probe, probeAddresses, fetch, projectInputs, update) where

import Control.Concurrent.STM (atomically)
import Control.Exception (onException)
import Control.Monad (forM_, unless, when)
import Control.Monad.Trans.Except (ExceptT(..), throwE)
import Data.Aeson qualified as A
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString.Lazy qualified as BL
import "memory" Data.ByteArray.Encoding qualified as BAE
import Data.Char (isAlphaNum, isAscii)
import Data.Set qualified as S
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error (lenientDecode)
import Data.Text.IO qualified as TIO
import Hostenv.Provider.ProjectUpdates (Planning)
import Hostenv.Provider.Sources
import Network.HTTP.Types.URI (urlEncode)
import System.Directory (makeAbsolute, getXdgDirectory, XdgDirectory(XdgCache))
import System.Environment (getEnvironment)
import System.Exit (ExitCode(..))
import System.FilePath ((</>), isAbsolute)
import System.IO.Error (tryIOError)
import System.IO.Temp (withSystemTempDirectory)
import System.Process.Typed qualified as Proc
import System.Process qualified as Process

-- Only run fixed download commands here. Neither the working directory nor
-- the Git and Nix settings come from a provider checkout.
download :: Repository -> Maybe Text -> Maybe FilePath -> String -> [Text] -> Planning Text
download repo secret tack program args = do
    case secret of
        Just t | T.null t || not (T.all (\c -> isAscii c && (isAlphaNum c || c `elem` ("-._~+/=" :: String))) t) ->
            throwE ("Sign in again on " <> host repo <> " to obtain a usable GitLab credential.")
        _ -> pure ()
    ExceptT $ runDownload repo secret tack program args

runDownload :: Repository -> Maybe Text -> Maybe FilePath -> String -> [Text] -> IO (Either Text Text)
runDownload repo secret tack program args = do
    result <- tryIOError $ withSystemTempDirectory "hostenv-fetch" $ \tmp -> do
        cache <- getXdgDirectory XdgCache ""
        let git = tmp </> "gitconfig"
            nix = tmp </> "nix.conf"
            api = "https://" <> host repo <> "/api/v4/projects/" <> escape (path repo) <> "/repository/"
            basic token = TE.decodeUtf8 (BAE.convertToBase BAE.Base64 (TE.encodeUtf8 ("oauth2:" <> token)))
            header url token = "[http \"" <> url <> "\"]\n\textraHeader = Authorization: " <> token <> "\n"
            configs token = foldMap (\url -> header url ("Basic " <> basic token))
                [clone repo, "https://" <> address repo] <> header api ("Bearer " <> token)
            access token = address repo <> "=OAuth2:" <> token
            -- Only the redirect-rejecting Nix helper may receive API tokens.
            archiveToken = if program == "hostenv-prefetch" then secret else Nothing
            clean = filter ((`elem` ["PATH","LANG","SSL_CERT_FILE","NIX_SSL_CERT_FILE","GIT_SSL_CAINFO","NIX_REMOTE","NIX_STORE_DIR","TMPDIR"]) . fst)
            redact value = case secret of
                Nothing -> value
                Just token -> T.replace (basic token) "[redacted]" (T.replace token "[redacted]" value)
            options = [("GIT_CONFIG_GLOBAL",git),("GIT_CONFIG_NOSYSTEM","1"),("GIT_TERMINAL_PROMPT","0"),
                       ("NIX_USER_CONF_FILES",nix),("TACK_NIX_CONF_TOKENS","0"),("HOME",tmp),("XDG_CACHE_HOME",cache)]
        env <- clean <$> getEnvironment
        dir <- traverse makeAbsolute tack
        TIO.writeFile git ("[http]\n\tfollowRedirects = false\n" <> maybe "" configs secret)
        TIO.writeFile nix ("extra-experimental-features = nix-command flakes\nnetrc-file = /dev/null\naccess-tokens = "
            <> maybe "" access archiveToken <> "\n")
        let command = Proc.setEnv (options <> [("TACK_DIR",d) | Just d <- [dir]] <> env) $
                Proc.setWorkingDir tmp $ Proc.setCloseFds True $ Proc.setStdin Proc.nullStream $
                Proc.proc program (map T.unpack args)
            decode = redact . TE.decodeUtf8With lenientDecode . BL.toStrict
        -- A cancelled download must stop before the private files are removed.
        -- readProcess waits for the child even after cancellation.
        let capture = Proc.setStdout Proc.byteStringOutput . Proc.setStderr Proc.byteStringOutput
        (status,out,err) <- Proc.withProcessTerm (capture command) $ \child ->
            (atomically $ (,,) <$> Proc.waitExitCodeSTM child <*> Proc.getStdout child <*> Proc.getStderr child)
                `onException` Process.terminateProcess (Proc.unsafeProcessHandle child)
        pure $ case status of
            ExitSuccess -> Right (decode out)
            -- Tack writes the cause for each pin to stdout and a summary to stderr.
            ExitFailure code -> Left (T.pack program <> " could not fetch " <> address repo <> " (exit " <> T.pack (show code) <> ").\n"
                <> T.strip (decode out <> "\n" <> decode err))
    pure (either (Left . ("Could not prepare the download. " <>) . T.pack . show) id result)
  where escape = TE.decodeUtf8 . urlEncode False . TE.encodeUtf8

clone :: Repository -> Text
clone repo = "https://" <> address repo <> ".git"

probeAddresses :: Repository -> [Pin] -> [Text]
probeAddresses repo [] = [clone repo]
probeAddresses repo pins = S.toList $ S.fromList
    [if p.source == Git then T.takeWhile (/= '?') (T.drop 4 p.url) else clone repo | p <- pins]

probe :: Repository -> [Pin] -> Maybe Text -> Planning ()
probe repo pins token = forM_ (probeAddresses repo pins) $ \url -> do
    refs <- download repo token Nothing "git" ["ls-remote","--",url,"HEAD"]
    when (T.null refs) $ throwE ("No HEAD was found in " <> address repo <> ". Check the default branch.")

fetch :: Pin -> Maybe Text -> Planning ()
fetch pin token = () <$ prefetch pin token

projectInputs :: Pin -> Maybe Text -> Planning [Pin]
projectInputs pin token
    | isProjectSource pin = prefetch pin token >>= readProjectLock pin
    | otherwise = pure []

prefetch :: Pin -> Maybe Text -> Planning FilePath
prefetch pin token = case (pin.revision,pin.hash) of
    (Just rev,Just expected) -> do
        let repo = pin.repo
            git = T.takeWhile (/= '?') pin.url <> "?rev=" <> rev <> "&shallow=1"
                <> maybe "" (("&ref=" <>) . TE.decodeUtf8 . urlEncode False . TE.encodeUtf8) pin.gitRef
            ref = case pin.source of
                GitLab -> "gitlab:" <> T.replace "/" "%2F" (T.dropEnd 1 (fst (T.breakOnEnd "/" (path repo))))
                    <> "/" <> snd (T.breakOnEnd "/" (path repo)) <> "/" <> rev <> "?host=" <> host repo
                Git -> git
                Local -> git
                Public kind -> kind <> ":" <> path repo <> "/" <> rev <> "?host=" <> host repo
            failure = "Check pin " <> pin.name <> " at " <> rev <> " in " <> address repo <> " against its lock file."
            program = case (pin.source,token) of
                (GitLab,Just _) -> "hostenv-prefetch"
                _ -> "nix"
        output <- download repo token Nothing program ["--option","flake-registry","","flake","prefetch","--json","--refresh","--",ref]
        case A.decodeStrict' (TE.encodeUtf8 output) of
            Just obj -> do
                unless (KM.lookup "hash" obj == Just (A.String expected)) $
                    throwE ("The downloaded content hash differs. " <> failure)
                case (KM.lookup "locked" obj, KM.lookup "storePath" obj) of
                    (Just (A.Object locked), Just (A.String storePath))
                        | KM.lookup "rev" locked == Just (A.String rev), isAbsolute (T.unpack storePath) ->
                            pure (T.unpack storePath)
                    _ -> throwE ("Nix did not return the locked revision and source path. " <> failure)
            _ -> throwE ("Nix returned no readable content hash. " <> failure)
    _ -> throwE ("Check the revision and content hash for " <> pin.name <> " in .tack/pins.lock.json.")

update :: FilePath -> Pin -> Maybe Text -> Planning ()
update directory pin token = do
    _ <- download pin.repo token (Just (directory </> ".tack")) "tack" ["update","--",pin.name]
    pure ()
