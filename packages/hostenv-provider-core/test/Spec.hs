{-# LANGUAGE OverloadedStrings, OverloadedRecordDot, ImportQualifiedPost #-}
module Main where

import Control.Monad (forM_, unless)
import Data.Aeson qualified as A
import Data.ByteString.Lazy.Char8 qualified as BL
import Data.Aeson.KeyMap qualified as KM
import Data.List.NonEmpty (NonEmpty(..))
import Data.Text qualified as T
import Hostenv.Provider.Decision qualified as D
import Hostenv.Provider.Operation qualified as Core
import Hostenv.Provider.Events qualified as E
import Hostenv.Provider.Request qualified as R
import Hostenv.Provider.Generation qualified as Gen
import System.Directory (getCurrentDirectory)
import System.Environment (getArgs, lookupEnv)
import Data.IORef (newIORef, modifyIORef', readIORef)
import Data.List (foldl')
import System.Directory (doesFileExist)
import System.Exit (die)

expect :: (Eq a, Show a) => String -> a -> a -> IO ()
expect label expected actual = unless (expected == actual) $
    die (label <> " expected " <> show expected <> " but got " <> show actual)

held :: Show a => T.Text -> Either T.Text a -> IO ()
held reason result = case result of
    Left detail | reason `T.isInfixOf` detail -> pure ()
    _ -> die ("Expected a hold explaining " <> T.unpack reason <> " but got " <> show result)

failedCheck :: E.ProgressEvent -> Bool
failedCheck (E.VerificationFinished (E.Target "a" "first") (E.ChecksFailed _)) = True
failedCheck _ = False

decisions :: IO ()
decisions = do
    let intent = E.advance E.emptyHistory (E.DeploymentPlanned "new" Nothing [E.Target "a" "system"])
    expect "Selection took effect" (Just E.DeploymentStarted) (E.selectionOutcome (Just "new") intent)
    expect "Selection did not take effect" (Just E.SelectionNotMade) (E.selectionOutcome (Just "old") intent)
    expect "No deployment before selection" E.emptyHistory (E.reconcile Nothing intent)
    expect "Reopening an attempt is idempotent" Nothing (E.selectionOutcome (Just "new") (E.reconcile (Just "new") intent))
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
    let inspected target = D.inspectionNodes target ["one","two"] ["one","alias"]
    expect "server account discovery" ["alias","one","two"] (inspected server)
    expect "fleet account discovery" ["alias","one","two"] (inspected D.WholeFleet)
    expect "profile access" ["one"] (inspected profile)
    expect "publication without deployment" [] (inspected D.PublishOnly)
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
    history <- testHistory
    seen <- newIORef []
    let observe event = modifyIORef' seen (event:) >> pure (Right ())
        capture action = do
            result@(Core.Report _ progress) <- action
            received <- reverse <$> readIORef seen
            expect "Progress delivered in order" progress.events received
            pure result
        owner = Core.observe history E.quiet{E.receive = saveEvent} (Core.hosted ("service", T.pack path) Nothing)
        check expected action = do
            result@(Core.Report outcome _) <- action
            unless (expected == outcome) (die ("Unexpected operation result " <> show result))
        publish provider checkout target = Core.apply provider checkout (R.authorised target []) R.defaultAccess
        apply = publish owner path
        deploy request = capture $ Core.runLocalWith E.quiet{E.receive = observe} (R.Deploy R.WorkingTree R.defaultAccess request)
        profile name node = R.deployment (Gen.Profile name (Just node))
        plan change = Core.runLocal (R.Plan (R.PlanRequest R.Execute change))
    case args of
        [] -> decisions
        ["server",node] -> check (Core.Deployed (D.Servers (T.pack node :| []))) $
            deploy (R.serverDeployment (T.pack node))
        ["publish",installation] -> check Core.Published $
            publish (Core.hosted (T.pack installation, T.pack path) Nothing) path D.PublishOnly
        ["local-profile",name,node,expected] -> do
            report@(Core.Report outcome _) <- deploy (profile (T.pack name) (T.pack node))
            case (expected,outcome) of
                ("passed",Core.Deployed _) -> pure ()
                ("failed",Core.Held (Core.Failure Core.Verification _)) -> pure ()
                _ -> die (show report)
        ["adopt"] -> check Core.Completed (Core.runLocal R.Adopt)
        ["status"] -> Core.reopenWith history path >>= either (die . T.unpack) (BL.putStrLn . A.encode)
        ["hold-outstanding",node] -> do
            let outstanding = E.Target (T.pack node) "system"
                pending = E.emptyHistory{E.requests = [outstanding]}
                provider = Core.observe pending E.quiet (Core.hosted ("service", T.pack path) Nothing)
            summary <- Core.reopenWith pending path >>= either (die . T.unpack) pure
            expect "Pending request without events" [(T.pack node,"system")] summary.outstanding
            report <- publish provider path D.PublishOnly
            case report of
                Core.Report (Core.Held problem) _ | "outstanding deployment" `T.isInfixOf` Core.problemText problem -> pure ()
                _ -> die ("Expected the accepted request to prevent server retirement. " <> show report)
        ["bind"] -> do
            Core.bindProvider owner >>= either (die . T.unpack) pure
            Core.captureBaseline owner >>= either (die . T.unpack) pure
        ["fleet-failure", checkout] -> do
            report <- publish owner checkout D.WholeFleet
            case report of
                Core.Report (Core.Held (Core.Failure Core.Verification _)) _ -> pure ()
                _ -> die ("Expected verification to fail in the temporary worktree. " <> show report)
        ["finalisation-failure", node, reason] -> do
            report <- apply D.WholeFleet
            case report of
                Core.Report (Core.Held (Core.Failure step _)) details
                    | step == (if node == "a" then Core.Dns else Core.Migration)
                    , E.VerificationFinished (E.Target (T.pack node) "first") E.ChecksPassed `elem` details.events
                    , any (T.isInfixOf (T.pack reason)) details.diagnostics -> pure ()
                _ -> die ("Expected a failure after verification. " <> show report)
        ["hosted-fleet"] -> check (Core.Deployed D.WholeFleet) (apply D.WholeFleet)
        ["hosted-migration-failure", reason] -> do
            report@(Core.Report outcome progress) <- apply D.WholeFleet
            let target = E.Target "b" "first"
                matches (E.TargetFailed t (E.Failure _ detail)) = t == target && T.pack reason `T.isInfixOf` detail
                matches _ = False
            case outcome of
                Core.Held _ | any matches progress.events && E.TargetConfirmed target `notElem` progress.events -> pure ()
                _ -> die ("Expected an unconfirmed migration. " <> show report)
        "held-servers" : node : nodes -> do
            report <- apply (D.Servers (T.pack node :| map T.pack nodes))
            case report of
                Core.Report (Core.Held (Core.Review reason)) _
                    | "fleet deployment" `T.isInfixOf` reason -> pure ()
                _ -> die ("Expected a request to review a fleet deployment. " <> show report)
        ["hosted-server", node] -> do
            let target = D.Servers (T.pack node :| [])
            check (Core.Deployed target) (apply target)
        ["hosted-profile", name, node] -> do
            let target = D.OneProfile (T.pack name) (T.pack node)
            check (Core.Deployed target) (apply target)
        ["publish"] -> check Core.Published (apply D.PublishOnly)
        ["restore",number] -> do
            let running = Core.hosted ("service", T.pack path) (Just (D.Service "first" "https://git.example.test/provider" "main"))
            check Core.Published (Core.restore running number True)
        ["managed", preview] -> do
            Core.bindProvider owner >>= either (die . T.unpack) pure
            check Core.Published (apply D.PublishOnly)
            result <- Core.proposal owner preview Core.Configuration
            case result of
                Core.Report (Core.Proposed proposed) _ ->
                    expect "Release from the proposed configuration" (Just "preview")
                        (KM.lookup "first" proposed.environments >>= D.field "release")
                _ -> die ("Expected the proposed plan. " <> show result)
            let refuse provider checkout = do
                    result <- publish provider checkout D.WholeFleet
                    case result of
                        Core.Report (Core.Held (Core.Failure Core.Authority _)) _ -> pure ()
                        _ -> die ("Unexpected authority result " <> show result)
            refuse owner preview
            forM_ [D.OneProfile "first" "a",D.OneProfile "second" "b"] $ \target ->
                check (Core.Deployed target) (apply target)
        ["failure", kind] -> do
            let command = R.Deploy R.WorkingTree R.defaultAccess (profile "first" "a")
            report <- Core.runLocal command
            case (kind, report) of
                ("validation", Core.Report (Core.Held (Core.Failure Core.Validation cause)) details)
                    | "Invalid saved deployment" `T.isInfixOf` cause && null [t | E.ActivationStarted t <- details.events] -> pure ()
                ("verification", Core.Report (Core.Held (Core.Failure Core.Verification cause)) details)
                    | "fixture failure" `T.isInfixOf` cause &&
                      any failedCheck details.events &&
                      Core.Activation `elem` details.completed -> pure ()
                _ -> die ("Unexpected failure report " <> show report)
            decisions
        ["in-memory"] -> do
            report@(Core.Report outcome progress) <- deploy (R.serverDeployment "a"){R.buildMode = R.ForceRemoteBuild}
            let target = E.Target "a" "first"
                relevant = [event | event <- progress.events, event `elem`
                    [E.ActivationStarted target,E.Activated target,E.VerificationFinished target E.ChecksPassed,E.TargetConfirmed target]]
            expect "Remote build still verifies" [E.ActivationStarted target,E.Activated target,
                E.VerificationFinished target E.ChecksPassed,E.TargetConfirmed target] relevant
            unless (outcome == Core.Deployed (D.Servers ("a" :| []))) (die (show report))
        ["local"] -> do
            check Core.Published (plan R.CurrentInputs)
            check (Core.Deployed (D.OneProfile "first" "a")) $
                Core.runLocal (R.Deploy R.WorkingTree R.defaultAccess (profile "first" "a"))
        ["partial-update", mode] -> do
            let intent = if mode == "preview" then R.Preview else R.Execute
                projects = if mode == "reject" then ["org__beta"] else []
                published = if mode == "publish" then ["org__alpha","org__zeta"] else []
            Core.Report result details <- Core.runLocal (R.Plan (R.PlanRequest intent (R.UpdateProjects projects)))
            expect "per-project results" (Core.Held (Core.ProjectsRejected published ["org__beta"])) result
            expect "publication step" (not (null published)) (Core.Publication `elem` details.completed)
            expect "publication event" (not (null published)) (E.StepCompleted Core.Publication `elem` details.events)
            selected <- Core.reopen path >>= either (die . T.unpack) pure
            expect "published generation" (if null published then Nothing else selected.selected) details.generation
        ["update", input] -> check Core.Published (plan (R.UpdateProjects [T.pack input]))
        _ -> die "Use the operations test without arguments or run it from a provider fixture."

-- Simulated worker processes share the events supplied by the test driver.
-- A normal invocation uses only memory.
testHistory :: IO E.History
testHistory = lookupEnv "HOSTENV_TEST_EVENTS" >>= maybe (pure E.emptyHistory) load
  where
    load file = do
        exists <- doesFileExist file
        events <- if exists then BL.lines <$> BL.readFile file else pure []
        foldl' E.advance E.emptyHistory <$> traverse (either die pure . A.eitherDecode) events

saveEvent :: E.ProgressHandler
saveEvent event = do
    file <- lookupEnv "HOSTENV_TEST_EVENTS"
    forM_ file $ \path -> BL.appendFile path (A.encode event <> "\n")
    pure (Right ())
