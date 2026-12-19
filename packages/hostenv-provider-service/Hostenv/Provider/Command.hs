{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PackageImports #-}

module Hostenv.Provider.Command
  ( runCommand
  , runProviderGit
  , exactRemoteRef
  , initialiseSubmodules
  , runCommandSpec
  , renderCommand
  , commandErrorText
  ) where

import qualified "memory" Data.ByteArray.Encoding as BAE
import qualified Data.ByteString.Lazy as BL
import Data.Char (isHexDigit)
import Data.List (isPrefixOf)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Data.Text.Encoding.Error (lenientDecode)
import Database.PostgreSQL.Simple (Only(..), query_)
import System.Directory (makeAbsolute)
import System.Environment (getEnvironment)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO.Error (tryIOError)
import qualified System.Process.Typed as Proc

import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..))
import Hostenv.Provider.DB (providerGitConnection, withDb)
import Hostenv.Provider.Gitlab (accessGitlabConnection)
import Hostenv.Provider.Service (CommandError(..), CommandOutput(..), CommandRunner, CommandSpec(..))
import qualified Hostenv.Provider.Service as Service

runCommand :: AppConfig -> CommandRunner
runCommand _ = runCommandSpec

runCommandSpec :: CommandRunner
runCommandSpec = runWithEnvironment Nothing

-- ls-remote patterns also match suffixes such as test/refs/heads/main.
exactRemoteRef :: T.Text -> T.Text -> Either T.Text (Maybe T.Text)
exactRemoteRef ref output = do
  records <- traverse parse (T.lines output)
  case [sha | (sha, name) <- records, name == ref] of
    [] -> Right Nothing
    [sha] -> Right (Just sha)
    _ -> Left ("Git returned several revisions for " <> ref <> ". Check the remote repository.")
  where
    parse line = case T.splitOn "\t" line of
      [sha, name] | T.length sha `elem` [40,64], T.all isHexDigit sha, "refs/" `T.isPrefixOf` name ->
        Right (sha, name)
      _ -> Left ("Git returned an unexpected reference. Check " <> ref <> " on the remote repository.")

-- A provider Git operation uses the current credential for its connection.
runProviderGit :: AppConfig -> FilePath -> [T.Text] -> IO (Either CommandError CommandOutput)
runProviderGit cfg directory args
  | remoteOperation = do
      token <- withDb cfg $ \conn -> do
        connection <- providerGitConnection conn cfg.appRepository
        maybe (pure (Left (False, signIn))) (accessGitlabConnection cfg conn) connection
      case token of
        Left (_, problem) -> pure (Left (Service.CommandError (git []) (ExitFailure 1) "" problem))
        Right accessToken -> do
          let password = TE.decodeUtf8 (BAE.convertToBase BAE.Base64 (TE.encodeUtf8 ("oauth2:" <> accessToken)))
              authConfig = "--config-env=http." <> cfg.appRepository.url <> ".extraHeader=" <> T.pack authVariable
              redact = T.replace password "[redacted]" . T.replace accessToken "[redacted]"
              clean result = case result of
                Left err -> Left err
                  { Service.errStdout = redact err.errStdout
                  , Service.errStderr = redact err.errStderr <> if any (`T.isInfixOf` err.errStderr) gitAuthenticationErrors then "\n" <> signIn else ""
                  }
                Right out -> Right out
                  { outStdout = redact out.outStdout, outStderr = redact out.outStderr }
          clean <$> runWithEnvironment (Just (providerEnvironment [(authVariable, "Authorization: Basic " <> T.unpack password)]))
            (git ["-c", "http.extraHeader=", authConfig])
  | otherwise = runWithEnvironment (Just (providerEnvironment [])) (git [])
  where
    remoteOperation = case args of
      command : _ | command `elem` ["clone", "fetch", "push"] -> True
      "ls-remote" : rest -> not (["--get-url"] `isPrefixOf` rest)
      _ -> False
    git options = CommandSpec "git" (["-c", "http.followRedirects=false"] <> options <> args) directory
    authVariable = "HOSTENV_PROVIDER_GIT_AUTHORIZATION"
    gitAuthenticationErrors = ["Authentication failed", "could not read Username", "error: 401", "error: 403"]
    signIn = "Sign in to Hostenv again with the GitLab administrator account that connected the provider repository. Check that the account can push to " <> cfg.appRepository.branch <> "."
    providerEnvironment auth env =
      auth <> [("GIT_TERMINAL_PROMPT", "0")]
      <> [("GIT_CONFIG_GLOBAL", "/dev/null"), ("GIT_CONFIG_NOSYSTEM", "1")]
      <> filter (\(key, _) -> key `notElem` ["GIT_CONFIG_GLOBAL", "GIT_CONFIG_NOSYSTEM", "GIT_TERMINAL_PROMPT", authVariable]) env

-- Use Git's configured access to each submodule, without passing on the
-- provider repository's credentials. Always check out the recorded commits.
initialiseSubmodules :: AppConfig -> FilePath -> IO (Either CommandError ())
initialiseSubmodules cfg directory = do
  let git = runProviderGit cfg directory
  files <- git ["ls-files", "--", ".gitmodules"]
  case files of
    Left err -> pure (Left err)
    Right output | T.null output.outStdout -> pure (Right ())
    Right _ -> fmap (const ()) <$> git ["submodule", "update", "--init", "--recursive", "--checkout"]

runWithEnvironment :: Maybe ([(String, String)] -> [(String, String)]) -> CommandRunner
runWithEnvironment overrideEnvironment spec = do
  let command = Proc.setWorkingDir spec.cmdCwd $
        Proc.setStdin Proc.nullStream $
          Proc.proc (T.unpack spec.cmdName) (map T.unpack spec.cmdArgs)
  result <- tryIOError $ do
    process <- if spec.cmdName == "tack" then do
        pins <- makeAbsolute (spec.cmdCwd </> ".tack")
        environment <- getEnvironment
        pure (Proc.setEnv (("TACK_DIR", pins) : filter ((/= "TACK_DIR") . fst) environment) command)
      else case overrideEnvironment of
        Just override -> do
          environment <- getEnvironment
          pure (Proc.setEnv (override environment) command)
        Nothing -> pure command
    Proc.readProcess process
  pure $ case result of
    Left err -> Left (Service.CommandError spec (ExitFailure 1) "" (T.pack (show err)))
    Right (ExitSuccess, out, err) -> Right (CommandOutput (decode out) (decode err))
    Right (code, out, err) -> Left (Service.CommandError spec code (decode out) (decode err))
  where
    decode = TE.decodeUtf8With lenientDecode . BL.toStrict

renderCommand :: CommandSpec -> T.Text
renderCommand spec = T.unwords (spec.cmdName : spec.cmdArgs)

commandErrorText :: CommandError -> T.Text
commandErrorText cmdErr =
  let stdoutText = T.strip cmdErr.errStdout
      stderrText = T.strip cmdErr.errStderr
      exitStatus =
        case cmdErr.errExit of
          ExitSuccess -> "0"
          ExitFailure code -> T.pack (show code)
      details
        | not (T.null stderrText) = ["Error output:\n" <> stderrText]
        | not (T.null stdoutText) = ["Output:\n" <> stdoutText]
        | otherwise = []
   in T.unlines
        ( [ "Command failed: " <> renderCommand cmdErr.errSpec
          , "Exit status: " <> exitStatus
          ]
            <> details
        )
