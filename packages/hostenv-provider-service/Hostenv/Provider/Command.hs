{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.Command
  ( runCommand
  , runCommandOrDie
  , renderCommand
  , commandErrorText
  , exitCodeToInt
  ) where

import qualified Data.ByteString.Lazy as BL
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Data.Text.Encoding.Error (lenientDecode)
import System.Exit (ExitCode (..), exitFailure)
import System.IO (hPutStrLn, stderr)
import System.IO.Error (tryIOError)
import qualified System.Process.Typed as Proc

import Hostenv.Provider.Config (AppConfig)
import Hostenv.Provider.Service (CommandError, CommandOutput(..), CommandRunner, CommandSpec(..))
import qualified Hostenv.Provider.Service as Service

runCommand :: AppConfig -> CommandRunner
runCommand _ spec = do
  let command = Proc.setWorkingDir spec.cmdCwd $
        Proc.setStdin Proc.nullStream $
          Proc.proc (T.unpack spec.cmdName) (map T.unpack spec.cmdArgs)
  result <- tryIOError (Proc.readProcess command)
  pure $ case result of
    Left err -> Left (Service.CommandError spec (ExitFailure 1) "" (T.pack (show err)))
    Right (ExitSuccess, out, err) -> Right (CommandOutput (decode out) (decode err))
    Right (code, out, err) -> Left (Service.CommandError spec code (decode out) (decode err))
  where
    decode = TE.decodeUtf8With lenientDecode . BL.toStrict

runCommandOrDie :: AppConfig -> CommandSpec -> IO ()
runCommandOrDie cfg spec = do
  res <- runCommand cfg spec
  case res of
    Right _ -> pure ()
    Left err -> do
      hPutStrLn stderr ("hostenv-provider-service: command failed: " <> T.unpack (renderCommand err.errSpec))
      hPutStrLn stderr (T.unpack err.errStderr)
      exitFailure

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

exitCodeToInt :: ExitCode -> Maybe Int
exitCodeToInt ExitSuccess = Just 0
exitCodeToInt (ExitFailure n) = Just n
