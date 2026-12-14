{-# LANGUAGE OverloadedStrings, OverloadedRecordDot, ImportQualifiedPost #-}
module Main where

import Control.Monad (forM_, unless)
import Data.Aeson qualified as A
import Data.Aeson.KeyMap qualified as KM
import Data.List.NonEmpty (NonEmpty(..))
import Data.Text qualified as T
import Hostenv.Provider.Decision qualified as D
import Hostenv.Provider.Operation qualified as Core
import System.Directory (getCurrentDirectory)
import System.Environment (getArgs)
import System.Exit (die)

expect :: (Eq a, Show a) => String -> a -> a -> IO ()
expect label expected actual = unless (expected == actual) $
    die (label <> " expected " <> show expected <> " but got " <> show actual)

held :: Show a => T.Text -> Either T.Text a -> IO ()
held reason result = case result of
    Left detail | reason `T.isInfixOf` detail -> pure ()
    _ -> die ("Expected a hold explaining " <> T.unpack reason <> " but got " <> show result)

decisions :: IO ()
decisions = do
    let readPlan = either (die . T.unpack) pure . D.readPlan
    before <- readPlan "{\"nodes\":{\"one\":{},\"two\":{}},\"environments\":{\"alpha\":{\"providerInput\":\"a\",\"node\":\"one\"},\"beta\":{\"providerInput\":\"b\",\"node\":\"one\"}}}"
    let profile = D.OneProfile "alpha" "one"
        server = D.Servers ("one" :| [])
        alpha f = before{D.environments = KM.mapWithKey (\key env -> if key == "alpha" then f env else env) before.environments}
        changed = alpha (KM.insert "release" "new")
        settings = before{D.machines = KM.insert "one" (A.object ["nginx" A..= True]) before.machines}
        secrets = alpha (KM.insert "requiredSecretFiles" (A.toJSON ["key" :: T.Text]))
        move = (alpha (KM.insert "node" "two")){D.assignments = KM.insert "alpha" "two" before.assignments}
        removal = before{D.environments = KM.delete "alpha" before.environments, D.assignments = KM.delete "alpha" before.assignments}
        pins = KM.fromList [("a","1"),("b","1"),("env-alpha","1"),("env-beta","1")]
        original = D.Inputs before pins
        retry scope plan = D.retry "a" scope original (D.Inputs plan pins)
    expect "application update" (Right profile) (D.projectTargets "a" before changed)
    forM_ [(settings, "system configuration"),(secrets, "secret files")] $ \(plan,reason) -> do
        held reason (D.checkScope profile before plan)
        held reason (retry profile plan)
        expect "server permission" (Right server) (D.projectTargets "a" before plan)
    forM_ [move,removal] $ \plan -> do
        held "previous server" (D.checkScope server before plan)
        expect "fleet permission" (Right D.WholeFleet) (D.projectTargets "a" before plan)
    forM_ ["b","env-beta"] $ \key ->
        held "change b" (D.retry "a" server original (D.Inputs before (KM.insert key "2" pins)))
    let pending = D.Inputs before (KM.insert "env-beta" "2" pins)
    held "change b" (D.retryAgainst [(("one","beta"),original)] "a" server pending pending)
    expect "already confirmed" (Right server) (D.retryAgainst [(("one","beta"),pending)] "a" server pending pending)
    expect "unchanged neighbour" (Right server) (retry server before)
    expect "fleet retry" (Right D.WholeFleet) (retry D.WholeFleet before)
    held "requested update" (D.retry "a" D.WholeFleet original (D.Inputs before (KM.delete "a" pins)))
    let service = D.Service "alpha" "url" "main"
        running = alpha (KM.insert "providerServiceRepository" (A.object ["url" A..= ("url" :: T.Text), "branch" A..= ("main" :: T.Text)]))
    held "external installation" (D.placement (Just service) running before)
    held "removes" (D.placement (Just service) running removal)
    expect "external deployment" (Right D.Unchanged) (D.placement Nothing running before)
    held "handoff" (D.placement (Just service) running running{D.assignments=move.assignments} >>= D.requireStationary)
    held "generated/plan.json" (D.readPlan "{\"nodes\":{")
    held "tag" (D.decodeRequest False "{\"tag\":\"Other\"}")
    held "targets" (D.decodeRequest False "[]")
    held "scope" (D.decodeRequest False "null")
    expect "own push" (Right Nothing) (D.providerChange True "b a" [("a","b")])
    expect "provider push" (Right (Just D.WholeFleet)) (D.providerChange True "c b\nb a" [("a","b")])
    held "last checked" (D.providerChange False "" [])
    forM_ [D.PublishOnly,profile,server,D.WholeFleet] $ \scope -> do
        expect "queue round trip" (Right scope) (D.decodeRequest (scope == D.PublishOnly) (A.encode scope))
        forM_ ["progress", "translation"] $ \message -> do
            let progress = Core.Progress Nothing scope [] [] [message]
                outcome = if scope == D.PublishOnly then Core.Published else Core.Deployed scope
            expect "reported scope" (Right scope) ((.targets) <$> Core.describe (Core.Report outcome progress))
            held message (Core.describe (Core.Report (Core.Held (Core.Review message)) progress))
    expect "unconfirmed registration" (Right D.Push) (D.publication D.PublishOnly "x" "y" "x" True False False)
    expect "confirmed registration" (Right D.Confirm) (D.publication D.PublishOnly "x" "y" "y" True True False)

-- The shell fixtures provide real Git repositories and Nix stores. The
-- tests below link only the library, including for hosted operations.
main :: IO ()
main = do
    args <- getArgs
    path <- getCurrentDirectory
    let owner = Core.hosted ("service", T.pack path) Nothing
        check expected action = do
            result@(Core.Report outcome _) <- action
            unless (expected == outcome) (die ("Unexpected operation result " <> show result))
        apply target = Core.apply owner path target Nothing []
    case args of
        [] -> decisions
        ["managed", preview] -> do
            denied <- Core.apply owner path D.PublishOnly Nothing []
            case denied of
                Core.Report (Core.Held (Core.Failure Core.Authority _)) _ -> pure ()
                _ -> die (show denied)
            Core.bindProvider owner >>= either (die . T.unpack) pure
            check Core.Published (apply D.PublishOnly)
            check Core.Previewed (Core.proposal owner preview Core.Configuration)
            let refuse provider checkout = do
                    result <- Core.apply provider checkout D.WholeFleet Nothing []
                    case result of
                        Core.Report (Core.Held (Core.Failure Core.Authority _)) _ -> pure ()
                        _ -> die ("Unexpected authority result " <> show result)
            refuse owner preview
            let conflict = Core.hosted ("other", T.pack path) Nothing
            held "managed by" =<< Core.checkAuthority conflict
            refuse conflict path
            forM_ [D.OneProfile "first" "a",D.OneProfile "second" "b"] $ \target ->
                check (Core.Deployed target) (apply target)
        ["failure", kind] -> do
            let command = Core.CmdDeployProfile "first" (Just "a") Nothing False
            report <- Core.runLocal command
            case (kind, report) of
                ("validation", Core.Report (Core.Held (Core.Failure Core.Validation cause)) details)
                    | "Invalid saved deployment" `T.isInfixOf` cause && null details.results -> pure ()
                ("verification", Core.Report (Core.Held (Core.Failure Core.Verification cause)) details)
                    | "fixture failure" `T.isInfixOf` cause &&
                      ("a","first","succeeded","failed") `elem` details.results &&
                      Core.Activation `elem` details.completed -> pure ()
                _ -> die ("Unexpected failure report " <> show report)
            decisions
        ["local"] -> do
            check Core.Published (Core.runLocal (Core.CmdPlan False Nothing Nothing))
            check (Core.Deployed (D.OneProfile "first" "a")) $
                Core.runLocal (Core.CmdDeployProfile "first" (Just "a") Nothing False)
        ["update", input] -> check Core.Published (Core.runLocal (Core.CmdPlan False (Just [T.pack input]) Nothing))
        _ -> die "Use the operations test without arguments or run it from a provider fixture."
