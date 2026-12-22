{-# LANGUAGE OverloadedStrings #-}
module Main where

import Control.Monad (forM_, unless)
import Data.Aeson qualified as A
import Data.Text qualified as T
import Hostenv.Provider.Protocol.V1 qualified as V
import Hostenv.Provider.Progress qualified as E
import Hostenv.Provider.Decision qualified as D
import System.Exit (die)
import TestDnsBackoff qualified
import TestDnsTransition qualified
import TestEnvironmentState qualified
import TestMigrationHandoff qualified
import TestSigningTargets qualified

expect :: (Eq a, Show a) => String -> a -> a -> IO ()
expect label expected actual = unless (expected == actual) $
    die (label <> " expected " <> show expected <> " but got " <> show actual)

main :: IO ()
main = do
    TestDnsBackoff.main
    TestDnsTransition.main
    TestEnvironmentState.main
    TestMigrationHandoff.main
    TestSigningTargets.main
    let system = E.Target "node1" "system"
        app = E.Target "node1" "app"
        other = E.Target "node2" "system"
        started = [E.DeploymentPlanned "accepted" Nothing [system,app,other], E.DeploymentStarted]
        partial = foldl E.advance E.emptyHistory (started <> [E.TargetConfirmed system])
        done = E.advance partial (E.TargetConfirmed app)
        failed = E.advance done (E.TargetFailed other (E.Failure E.Activation "Deployment failed."))
        remaining current recent = D.remainingTargets "accepted" current (Just recent) ["node1","node2"] D.WholeFleet
    expect "An outstanding application keeps its server pending" ([],Just D.WholeFleet) (remaining partial partial)
    expect "A previous confirmation cannot satisfy a later request" ([],Just D.WholeFleet) (remaining done E.emptyHistory)
    expect "A fleet failure leaves only the unconfirmed server to deploy"
        ([system,app],Just (D.Servers (pure "node2"))) (remaining failed failed)
    expect "A completed profile can satisfy an overlapping request"
        ([app],Nothing) (D.remainingTargets "accepted" failed (Just failed) [] (D.OneProfile "app" "node1"))
    expect "A later attempt can invalidate a shared confirmation"
        ([],Just D.WholeFleet) (remaining partial failed)
    expect "A different generation still needs deployment" ([],Just D.WholeFleet)
        (D.remainingTargets "changed" done Nothing ["node1","node2"] D.WholeFleet)
    expect "An interrupted request can use its own progress" True (D.canShare (D.Attempt True False))
    expect "An overlapping request can use confirmed targets" True (D.canShare (D.Attempt False True))
    expect "An earlier attempt cannot replace an intentional redeployment" False (D.canShare (D.Attempt False False))
    let request = V.Request "operation" (V.Submit (T.replicate 40 "f") (V.Deploy Nothing (V.Environment "app" (Just "node.example.test"))))
    expect "A version 1 deployment round trip" (Right request) (A.eitherDecode (A.encode request))
    forM_ [ V.Request "../invalid" V.Status, V.Request "bad" (V.Follow "id" (-1))
          , V.Request "bad" (V.Submit "partial" V.Prepare)
          , V.Request "bad" (V.Submit "" (V.Deploy Nothing (V.Server "")))
          , V.Request "bad" (V.Submit "" (V.Deploy (Just "../old-hostenv-provider") V.Fleet))
          ] $ \invalid -> expect "Reject a malformed request" (Nothing :: Maybe V.Request) (A.decode (A.encode invalid))
    expect "Worker records are private" (Nothing :: Maybe V.Request)
        (A.decode "{\"identifier\":\"invalid\",\"command\":{\"tag\":\"Status\"},\"cancelledMoves\":[]}")
