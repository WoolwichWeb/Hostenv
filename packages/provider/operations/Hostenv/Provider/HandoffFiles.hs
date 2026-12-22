module Hostenv.Provider.HandoffFiles (Paths (..), readPrivateFile) where

import Control.Exception (bracket, bracketOnError)
import Data.Aeson (FromJSON (..), withObject, (.:))
import Data.Bits ((.&.))
import Data.ByteString qualified as BS
import Data.Char (isControl)
import Data.Text (Text)
import Data.Text qualified as T
import System.FilePath (isAbsolute, splitDirectories, (</>))
import System.IO (hClose)
import System.IO.Error (tryIOError)
import System.Posix.Files (fileMode, fileOwner, getFdStatus, isRegularFile)
import System.Posix.IO qualified as Posix
import System.Posix.User (getEffectiveUserID)

-- Both the deployment plan and the service configuration supply the
-- destination environment's hostenv directories.
data Paths = Paths {reservation :: FilePath, ticket :: FilePath}

instance FromJSON Paths where
    parseJSON = withObject "handoff directories" $ \dirs -> do
        state <- dirs .: "stateDir"
        runtime <- dirs .: "runtimeDir"
        let valid dir = isAbsolute dir && ".." `notElem` splitDirectories dir && not (any isControl dir)
        if valid state && valid runtime
            then pure (Paths (state </> "hostenv-provider" </> "handoff-reservation.json") (runtime </> "hostenv-provider-handoff.json"))
            else fail "Set hostenv.stateDir and hostenv.runtimeDir to absolute paths without parent directory references or control characters."

-- Check the descriptor we read from. A path can be replaced between a
-- separate permission check and opening it. A FIFO must not stall startup.
readPrivateFile :: FilePath -> IO (Either Text BS.ByteString)
readPrivateFile file = do
    result <- tryIOError $ bracket openPrivate (mapM_ hClose) (traverse BS.hGetContents)
    pure $ case result of
        Left err -> Left ("Could not read " <> T.pack file <> ". Check that the account running Hostenv can read the file and that it is not a symbolic link. " <> T.pack (show err))
        Right Nothing -> Left ("Check " <> T.pack file <> ". Use a regular file owned by the account running Hostenv, with no access for other users.")
        Right (Just bytes) -> Right bytes
  where
    flags = Posix.defaultFileFlags {Posix.nofollow = True, Posix.nonBlock = True, Posix.noctty = True, Posix.cloexec = True}
    openPrivate = bracketOnError (Posix.openFd file Posix.ReadOnly flags) Posix.closeFd $ \fd -> do
        uid <- getEffectiveUserID
        status <- getFdStatus fd
        if isRegularFile status && fileOwner status == uid && fileMode status .&. 0o077 == 0
            then Just <$> Posix.fdToHandle fd
            else Posix.closeFd fd >> pure Nothing
