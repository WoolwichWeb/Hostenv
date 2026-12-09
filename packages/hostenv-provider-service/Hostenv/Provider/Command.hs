{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.Command
  ( runCommand
  , runCommandSpec
  , renderCommand
  , commandErrorText
  ) where

import qualified Data.ByteString.Lazy as BL
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Data.Text.Encoding.Error (lenientDecode)
import System.Directory (makeAbsolute)
import System.Environment (getEnvironment)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO.Error (tryIOError)
import qualified System.Process.Typed as Proc

import Hostenv.Provider.Config (AppConfig)
import Hostenv.Provider.Service (CommandError, CommandOutput(..), CommandRunner, CommandSpec(..))
import qualified Hostenv.Provider.Service as Service

runCommand :: AppConfig -> CommandRunner
runCommand _ = runCommandSpec

runCommandSpec :: CommandRunner
runCommandSpec spec = do
  let command = Proc.setWorkingDir spec.cmdCwd $
        Proc.setStdin Proc.nullStream $
          Proc.proc (T.unpack spec.cmdName) (map T.unpack spec.cmdArgs)
  result <- tryIOError $ do
    process <- if spec.cmdName == "tack" then do
        pins <- makeAbsolute (spec.cmdCwd </> ".tack")
        environment <- getEnvironment
        pure (Proc.setEnv (("TACK_DIR", pins) : filter ((/= "TACK_DIR") . fst) environment) command)
      else pure command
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
