{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PackageImports #-}

module Hostenv.Provider.Command
  ( runCommand
  , runProviderGit
  , runCommandSpec
  , renderCommand
  , commandErrorText
  ) where

import qualified "memory" Data.ByteArray.Encoding as BAE
import qualified Data.ByteString.Lazy as BL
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

-- Pass cancelled destinations explicitly so an older CLI rejects the
-- deployment before it can restore a stale copy of the service.
runCommand :: AppConfig -> CommandRunner
runCommand cfg spec
  | spec.cmdName == "nix"
  , Just profile <- cfg.appServiceProfile
  , "run" : ".#hostenv-provider" : "--" : "deploy" : options <- spec.cmdArgs
  , all (`notElem` options) ["--environment", "--prepare-provider-handoff"] = do
      nodes <- withDb cfg $ \conn -> query_ conn "SELECT node FROM provider_cancelled_destination"
      let exclusions = concat [["--cancelled-handoff", profile <> "=" <> node] | Only node <- nodes]
      runCommandSpec spec { Service.cmdArgs = spec.cmdArgs <> exclusions }
  | otherwise = runCommandSpec spec

runCommandSpec :: CommandRunner
runCommandSpec = runWithEnvironment Nothing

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
      <> [("GIT_CONFIG_GLOBAL", path) | Just path <- [cfg.appProviderGitConfig]]
      <> filter (\(key, _) -> key `notElem` ["GIT_CONFIG_GLOBAL", "GIT_TERMINAL_PROMPT", authVariable]) env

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
