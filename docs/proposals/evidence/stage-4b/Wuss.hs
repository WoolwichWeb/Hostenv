-- Substitute the transport only for the copy of Client.hs compiled by run.sh.
-- Reply on a private socket pair. Disconnect after three messages so the
-- real CLI has to reconnect with the last sequence it received.
module Wuss (runSecureClient) where

import Control.Concurrent.Async (concurrently)
import Control.Exception (bracket)
import Control.Monad (forM_, void)
import Data.Aeson qualified as A
import Data.ByteString.Lazy qualified as BL
import Hostenv.Provider.Protocol.V1 qualified as V
import Network.Socket qualified as S
import Network.WebSockets qualified as WS
import Network.WebSockets.Stream (makeSocketStream)

runSecureClient :: String -> Int -> String -> WS.ClientApp a -> IO a
runSecureClient host _ path client = bracket
  (S.socketPair S.AF_UNIX S.Stream S.defaultProtocol)
  (\(a,b) -> S.close a >> S.close b) $ \(a,b) -> do
    stream <- makeSocketStream a
    let server = do
          socket <- WS.makePendingConnection b WS.defaultConnectionOptions >>= WS.acceptRequest
          void (WS.receiveData socket :: IO BL.ByteString)
          raw <- WS.receiveData socket
          case A.eitherDecode raw of
            Right (V.Request key (V.Follow "pilot" cursor)) -> do
              initial <- BL.readFile "replies.json" >>= either fail pure . A.eitherDecode
              case take 3 initial of
                [_,_,V.Progress lastSeen _] | cursor == 0 || cursor == lastSeen -> pure ()
                _ -> fail "Expected Follow to resume after the third progress message"
              replies <- BL.readFile (if cursor == 0 then "replies.json" else "suffix.json")
                >>= either fail pure . A.eitherDecode
              forM_ (if cursor == 0 then take 3 replies else replies) $
                WS.sendTextData socket . A.encode . V.Frame key
              WS.sendClose socket ("End of test stream" :: BL.ByteString)
            _ -> fail "Expected Follow for the pilot request"
    fst <$> concurrently (WS.runClientWithStream stream host path WS.defaultConnectionOptions [] client) server
