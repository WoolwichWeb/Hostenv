{-# LANGUAGE OverloadedStrings #-}
module Main where

import Control.Monad (forM_, unless)
import Data.Aeson qualified as A
import Data.Either (isLeft)
import Data.List.NonEmpty (NonEmpty(..))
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
    expect "A new hosted request cannot reuse an old activation" False (D.mayResume done app "accepted")
    let afterPause E.History{E.latest = recent} = done{E.sinceLocalDeployment = Just recent}
    expect "Inspect a local system repair even when the hosted generation changed" True
        (D.mayResume (afterPause E.emptyHistory) system "changed")
    expect "A new request must activate a reassessed system" False
        (D.mayResume (afterPause done) system "accepted")
    expect "A local profile cannot prove that the activation script finished" False
        (D.mayResume (afterPause E.emptyHistory) app "accepted")
    expect "A recorded activation after the pause permits verification" True
        (D.mayResume (afterPause (E.advance partial (E.Activated app))) app "accepted")
    let snapshots = [("files","snapshot")]
        prepared = E.RestorePrepared app "node2" snapshots
        confirmed = E.RestoreConfirmed app snapshots
        accepted = E.MigrationAccepted app "node2"
        pending = [prepared,confirmed,accepted]
    forM_ [[confirmed],[prepared,accepted],[prepared,E.RestoreConfirmed app []],
           [prepared,confirmed,E.MigrationAccepted app "node3"]] $ \events ->
        expect "A move must retain consistent restore evidence" True (isLeft (E.migrationEvidence events))
    expect "Check the destination marker before retirement" (Right [(app,"node2")]) (E.migrationEvidence pending)
    expect "A finished migration has no outstanding marker" (Right [])
        (E.migrationEvidence (pending <> [E.MigrationCompleted app "node2"]))
    checkTargets
    checkTransferredScope
    let request = V.Request "operation" (V.Submit (T.replicate 40 "f") (V.Deploy Nothing (V.Environment "app" (Just "node.example.test"))))
    expect "A version 1 deployment round trip" (Right request) (A.eitherDecode (A.encode request))
    forM_ [ V.Request "../invalid" V.Status, V.Request "bad" (V.Follow "id" (-1))
          , V.Request "bad" (V.Submit "partial" V.Prepare)
          , V.Request "bad" (V.Submit "" (V.Deploy Nothing (V.Server "")))
          , V.Request "bad" (V.Submit "" (V.Deploy (Just "../old-hostenv-provider") V.Fleet))
          ] $ \invalid -> expect "Reject a malformed request" (Nothing :: Maybe V.Request) (A.decode (A.encode invalid))
    expect "Worker records are private" (Nothing :: Maybe V.Request)
        (A.decode "{\"identifier\":\"invalid\",\"command\":{\"tag\":\"Status\"},\"cancelledMoves\":[]}")

checkTargets :: IO ()
checkTargets = do
    let rejects client published old = do
            expect "Reject the client target" (Nothing :: Maybe V.Target) (A.decode (A.encode client))
            expect "Reject the saved target" (Nothing :: Maybe D.Targets) (A.decode (A.encode published))
            forM_ [A.encode published, A.encode old] $ \raw ->
                expect "Reject the publication" True (isLeft (D.decodeRequest False raw))
    forM_ ["east..one", "east one", "east.", ".east", "", "/east"] $ \node -> do
        rejects (V.Server node) (D.Servers (node :| [])) [(node, Nothing :: Maybe T.Text)]
        rejects (V.Environment "app" (Just node)) (D.OneProfile "app" node) [(node, Just ("app" :: T.Text))]
    forM_ ["system", "bad.name", "bad name", ""] $ \profile ->
        rejects (V.Environment profile Nothing) (D.OneProfile profile "east") [("east" :: T.Text, Just profile)]
    let node = "east.one"
        servers = D.Servers (node :| [])
        app = D.OneProfile "app" node
        target = E.Target node "app"
        plan user = either (die . T.unpack) pure . D.readPlan . A.encode $ A.object
            [ "nodes" A..= A.object ["east.one" A..= A.object []]
            , "environments" A..= A.object ["app" A..= A.object
                ["node" A..= node, "hostenv" A..= A.object ["userName" A..= (user :: T.Text)]]] ]
    forM_ [V.Server node, V.Environment "app" Nothing, V.Environment "app" (Just node), V.Fleet] $ \client -> do
        expect "Client target round trip" (Just client) (A.decode (A.encode client))
        expect "Client scope round trip" (Right client) (V.targetFor (V.scope client))
    forM_ [servers, app, D.WholeFleet] $ \saved ->
        expect "Saved scope round trip" (Right saved) (D.decodeRequest False (A.encode saved))
    expect "Read a legacy publication" (Right app)
        (D.decodeRequest False (A.encode [(node, Just ("app" :: T.Text))]))
    current@(D.Plan _ environments _ _) <- plan "app"
    D.Plan _ renamed _ _ <- plan "other"
    forM_ [Nothing, Just node] $ \expected ->
        expect "Resolve the application server" (Right app) (D.resolveScope environments (D.Profile "app" expected))
    forM_ [(renamed, D.Profile "app" Nothing), (environments, D.Profile "app" (Just "west")),
           (environments, D.Profile "missing" Nothing)] $ \(entries, scope) ->
        expect "Reject a missing or mismatched application" True (isLeft (D.resolveScope entries scope))
    expect "Only the application is in scope" [target] (D.deploymentTargets current app)
    expect "Publication alone activates nothing" [] (D.deploymentTargets current D.PublishOnly)
    forM_ [D.WholeFleet, servers] $ \scope ->
        expect "Include the system and its application" [E.Target node "system", target] (D.deploymentTargets current scope)

checkTransferredScope :: IO ()
checkTransferredScope = do
    let plan node uid = either (die . T.unpack) pure . D.readPlan . A.encode $ A.object
            [ "nodes" A..= A.object ["a" A..= A.object [],"b" A..= A.object []]
            , "nodeConnections" A..= A.object ["b" A..= (node :: T.Text)]
            , "environments" A..= A.object
                [ "provider" A..= A.object ["node" A..= node, "providerServiceRepository" A..= A.object
                    ["url" A..= ("repo" :: T.Text),"branch" A..= ("main" :: T.Text)]]
                , "app" A..= A.object ["node" A..= ("a" :: T.Text),"uid" A..= (uid :: Int)] ] ]
        target = D.OneProfile "app" "a"
        move = D.CompletedMove (D.Service "provider" "repo" "main") "a" "b"
    old <- plan "a" 2000
    current <- plan "b" 2000
    different <- plan "b" 2001
    let before = D.Inputs old mempty
        after = D.Inputs current mempty
    expect "Only the completed move can explain the changed service placement" (Right ()) $ do
        D.Inputs adjusted _ <- D.afterHandoff move target before after
        D.checkScope target adjusted current
    expect "A receipt cannot authorise a return move" True (isLeft (D.afterHandoff move target after before))
    expect "An unrelated profile can retain its store path" (Right ()) (D.checkPinnedScope target old current)
    expect "Refuse a change of UID" True (isLeft (D.checkPinnedScope target old different))
    expect "An old activation cannot restore the departed service" True
        (isLeft (D.checkPinnedScope (D.Servers (pure "a")) old current))
