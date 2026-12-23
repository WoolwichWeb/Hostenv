module Hostenv.Provider.Client where

import Control.Concurrent (threadDelay)
import Control.Exception qualified as E
import Data.IORef
import Control.Monad (unless)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except
import Crypto.Hash (hash, Digest, SHA256)
import Crypto.Random (getRandomBytes)
import Data.Aeson qualified as A
import Data.ByteString qualified as BS
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.IO qualified as TIO
import Hostenv.Provider.Protocol.V1 qualified as V
import Hostenv.Provider.Publisher
import Hostenv.Provider.ProjectUpdates (Planning, run, io)
import Network.WebSockets qualified as WS
import System.Directory qualified as Dir
import System.Exit (ExitCode)
import System.FilePath ((</>))
import System.IO
import System.Posix.Files (setFileMode)
import System.Timeout (timeout)
import Wuss (runSecureClient)

digest :: BS.ByteString -> Text
digest bytes = T.pack (show (hash bytes :: Digest SHA256))

randomId :: IO Text
randomId = digest <$> getRandomBytes 32

destinationName :: Destination -> Text
destinationName (Destination host repo branch) = repo <> " (" <> branch <> ") at https://" <> host

localRevision :: Planning Text
localRevision = do
    status <- run "." "git" ["--no-optional-locks","status","--porcelain=v2","--branch","-uno"]
    case [rev | line <- T.lines status, Just rev <- [T.stripPrefix "# branch.oid " line]] of
        ["(initial)"] -> pure ""
        [rev] -> pure rev
        _ -> throwE "Could not read the provider revision. Check git status in the provider checkout."

checkRevision :: Text -> Planning ()
checkRevision revision = do
    current <- localRevision
    changes <- run "." "git" ["--no-optional-locks","status","--short","--untracked-files=normal"]
    unless (current == revision && T.null changes) $
        throwE ("Workstation " <> current <> ", service branch " <> revision <> ".\n" <> changes <>
                "Review git status and git log before publishing changes. A push can start a fleet deployment if automatic deployment is enabled. No workstation files were sent.")

credential :: Destination -> Bool -> Planning Text
credential dest interactive = do
    root <- lift (Dir.getXdgDirectory Dir.XdgState "hostenv/workstations")
    let path = root </> T.unpack (digest (TE.encodeUtf8 (destinationName dest)))
    exists <- lift (Dir.doesFileExist path)
    if exists then T.strip <$> io "Read workstation authorisation" (TIO.readFile path) else do
        unless interactive $ throwE "Run hostenv status in a terminal to authorise this workstation."
        answer <- io "Read the answer in a terminal" $ do
            putStr "Authorise this workstation for this provider? [y/N] "
            hFlush stdout
            T.toLower . T.strip <$> TIO.getLine
        unless (answer `elem` ["y","yes"]) (throwE "Authorisation cancelled.")
        secret <- lift randomId
        io "Save workstation authorisation" $ do
            Dir.createDirectoryIfMissing True root
            setFileMode root 0o700
            (tmp,h) <- openTempFile root "workstation"
            TIO.hPutStr h secret
            hClose h
            Dir.renameFile tmp path
        pure secret

connect :: Destination -> V.Hello -> (WS.Connection -> IO (Either Text a)) -> Planning a
connect dest hello action = ExceptT $ do
    let synchronous e = case E.fromException e :: Maybe E.SomeAsyncException of
            Just _ -> Nothing
            Nothing -> case E.fromException e :: Maybe ExitCode of
                Just _ -> Nothing
                Nothing -> Just (e :: E.SomeException)
    -- Keep caller cancellation and command exit statuses intact.
    result <- E.tryJust synchronous $ runSecureClient (T.unpack dest.host) 443 "/api/v1" $ \socket -> do
        WS.sendTextData socket (A.encode hello)
        action socket
    pure $ case result of
        Left err -> Left ("Could not communicate with " <> dest.host <> ". Check connectivity and run hostenv status. To repair the service locally, set provider.deployment.publisher to \"local\". " <> T.pack (E.displayException err))
        Right value -> value

readFrame :: WS.Connection -> IO (Either Text V.Frame)
readFrame socket = either (Left . ("Could not read a version 1 reply. " <>) . T.pack) Right . A.eitherDecode <$> WS.receiveData socket

ready :: Destination -> IO Bool
ready dest = do
    result <- timeout 4000000 $ runExceptT $ connect dest (V.Probe dest.repository dest.branch) readFrame
    pure $ case result of
        Just (Right (V.Frame _ (V.Finished True _))) -> True
        _ -> False

-- The temporary browser session also uses this client. Never forward the
-- workstation's credential, checkout files or local command-line overrides.
remote :: Destination -> Bool -> V.Request -> (V.Reply -> IO ()) -> Planning ()
remote dest interactive request send =
    forward dest interactive request send >>= either (throwE . reason) pure
  where
    reason (Denied why) = why
    reason (Withdrawn why) = why
    reason (Unavailable why) = why

data RemoteProblem = Denied Text | Withdrawn Text | Unavailable Text

-- Transport failures escape through Planning. The inner result records a
-- definitive answer from the publisher, including a withdrawn authorisation.
forward :: Destination -> Bool -> V.Request -> (V.Reply -> IO ()) -> Planning (Either RemoteProblem ())
forward dest interactive request send = do
    secret <- credential dest interactive
    cursor <- lift $ newIORef $ case request.command of
        V.Follow key n -> Just (key,n)
        _ -> Nothing
    let login = "Sign in and authorise this workstation at https://" <> dest.host <>
            "/api/v1/authorise?device=" <> digest (TE.encodeUtf8 secret) <> " then repeat the command."
        refused "access" why = Withdrawn (why <> "\n" <> login)
        refused _ why = Denied why
        readReply = withExceptT Unavailable . ExceptT . readFrame
        receive socket = do
            V.Frame key reply <- readReply socket
            case reply of
                V.Refused why -> throwE (refused key why)
                _ | key /= request.identifier -> throwE (Unavailable "The service replied to another request. Check status before retrying.")
                _ -> lift (send reply) >> case reply of
                    V.Accepted -> do
                        lift $ modifyIORef' cursor $ \case
                            Nothing -> Just (request.identifier,0)
                            prior -> prior
                        receive socket
                    V.Progress n _ -> do
                        lift (modifyIORef' cursor (fmap (\(key,_) -> (key,n))))
                        receive socket
                    V.View{} | V.Subscribe{} <- request.command -> receive socket
                    V.Current{} | V.Subscribe{} <- request.command -> receive socket
                    _ | V.Watch{} <- request.command -> receive socket
                    _ -> pure ()
        exchange command socket = runExceptT $ do
            case command of
                V.Submit revision _ -> do
                    lift (WS.sendTextData socket (A.encode (V.Request "branch" V.CheckBranch)))
                    V.Frame key answer <- readReply socket
                    case answer of
                        V.Refused why -> throwE (refused key why)
                        V.Revision current | key == "branch" -> do
                            withExceptT Denied (checkRevision current)
                            unless (current == revision) (throwE (Denied "The provider revision changed. Refresh status before submitting."))
                        _ -> throwE (Unavailable "Could not check the provider branch. Check the service version.")
                _ -> pure ()
            lift (WS.sendTextData socket (A.encode (V.Request request.identifier command)))
            receive socket
        -- Only a transport failure can reopen an accepted request. Never
        -- resubmit a deployment or retry a refusal from the service.
        attempt delays command = do
            result <- lift $ runExceptT $ connect dest (V.Workstation dest.repository dest.branch secret)
                (fmap Right . exchange command)
            case result of
                Right reply -> pure reply
                Left problem -> do
                    progress <- lift (readIORef cursor)
                    case (progress,delays) of
                        (Just (key,n),seconds:rest) -> do
                            lift (threadDelay (seconds * 1000000))
                            attempt rest (V.Follow key n)
                        _ -> throwE problem
    attempt [1,2,4,8,15] request.command
