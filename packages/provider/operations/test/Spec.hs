{-# LANGUAGE OverloadedStrings, OverloadedRecordDot, ImportQualifiedPost #-}
module Main where

import Control.Monad (forM_, unless)
import Data.Aeson qualified as A
import Data.ByteString.Lazy.Char8 qualified as BL
import Data.Aeson.KeyMap qualified as KM
import Data.Either (isLeft)
import Data.List.NonEmpty (NonEmpty(..))
import Data.Text qualified as T
import Hostenv.Provider.Decision qualified as D
import Hostenv.Provider.Operation qualified as Core
import Hostenv.Provider.Events qualified as E
import Hostenv.Provider.Protocol.V1 qualified as V
import Hostenv.Provider.Publisher qualified as Publisher
import Hostenv.Provider.Request qualified as R
import TestDeployVerification qualified
import TestDnsObservationCache qualified
import TestTlsReadiness qualified
import Hostenv.Provider.Generation qualified as Gen
import Hostenv.Provider.Sources qualified as Sources
import Hostenv.Provider.Fetch qualified as Fetch
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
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

repositoryInventory :: IO ()
repositoryInventory = do
    let manifest = T.unlines
            [ "[inputs.projects.shop]", "url='gitlab:example/shop'", "follows.lib='library'"
            , "[inputs.projects.museum]", "url='gitlab:example/museum'", "follows.lib='library'"
            , "[inputs.infrastructure.library]", "url='gitlab:example/library'"
            , "[inputs.infrastructure.settings]", "url='gitlab:example/server-settings'"
            , "[inputs.infrastructure.public]", "url='github:example/public'"
            , "[inputs.env-one]", "group='hostenv-environments'", "url='git+https://gitlab.com/example/shop.git?ref=main'"
            , "[inputs.env-two]", "group='hostenv-environments'", "url='gitlab:example/shop/test'" ]
        env = A.object ["providerInput" A..= ("shop" :: T.Text)]
        plan = KM.singleton "environments" (A.object ["one" A..= env,"two" A..= env])
        locked :: Sources.Pin -> A.Value
        locked pin = A.object $
            ["rev" A..= T.replicate 40 "a", "narHash" A..= ("sha256-" <> T.replicate 43 "A" <> "=")] <>
            case pin.source of
                Sources.Git -> ["type" A..= ("git" :: T.Text),"url" A..= ("https://gitlab.com/example/shop.git" :: T.Text)]
                kind -> ["type" A..= (case kind of Sources.Public k -> k; _ -> "gitlab"),
                         "owner" A..= ("example" :: T.Text),"repo" A..= T.drop 8 (Sources.path pin.repo)]
    pins <- either (die . T.unpack) pure (Sources.declarations manifest plan)
    let lock = KM.insert "$declared" (A.toJSON (Map.fromList [(p.name,p.url) | p <- pins])) $
            KM.fromMapText (Map.fromList [(p.name,locked p) | p <- pins])
    parsed <- either (die . T.unpack) pure (Sources.inventory manifest plan lock)
    let grouped = Sources.repositories parsed
        uses repo = [(owner,length ps) | (r,entries) <- Map.toList grouped,Sources.path r == repo,(owner,ps) <- Map.toList entries]
    expect "One row per repository" 5 (Map.size grouped)
    expect "All shop revisions" [(Sources.Project "shop",3)] (uses "example/shop")
    expect "Separate library permissions" [(Sources.Project "museum",1),(Sources.Project "shop",1)] (uses "example/library")
    expect "Infrastructure" [(Sources.Provider,1)] (uses "example/server-settings")
    held "all_follow" (Sources.declarations ("[all_follow]\nlib='library'\n" <> manifest) plan)
    held "all_follow" (Sources.declarations ("[all_follow]\nlibrary=['lib']\n[groups.projects]\nexclude_follow=['flake:lib']\n" <> manifest) plan)
    let local = manifest <> "[inputs.infrastructure.vendor]\nurl='path:./vendor'\nflake=false\n"
        localLock location = KM.insert "vendor" (A.object ["type" A..= A.String "path","path" A..= A.String location]) $
            KM.insert "$declared" (A.toJSON (Map.fromList (("vendor","path:./vendor") : [(p.name,p.url) | p <- pins]))) lock
    expect "A locked local tree needs no repository permission" (Right parsed) (Sources.inventory local plan (localLock "../vendor"))
    held "vendor" (Sources.inventory local plan (localLock "../other"))
    let channel = "https://channels.nixos.org/nixos-unstable/nixexprs.tar.xz"
        archive = "[inputs.infrastructure.channel]\ntype='fetch'\nurl='" <> channel <> "'"
        archiveLock declared kind url hash = KM.fromList
            [ ("$declared",A.object ["channel" A..= A.String declared])
            , ("channel",A.object ["type" A..= A.String kind,"url" A..= A.String url,"narHash" A..= A.String hash]) ]
        sha = "sha256-" <> T.replicate 43 "A" <> "="
        checkArchive = Sources.inventory archive KM.empty
    expect "Tack can update a channel without a read permission" (Right ([],["channel"])) (Sources.declarationSet archive KM.empty)
    expect "Public channel without a Git revision" (Right []) (checkArchive (archiveLock channel "tarball" channel sha))
    expect "Public channel with an immutable URL" (Right []) $
        checkArchive (archiveLock channel "tarball" "https://releases.nixos.org/example/nixexprs.tar.xz" sha)
    held "channel" (checkArchive (archiveLock "https://example.org/other.tar" "tarball" channel sha))
    held "channel" (checkArchive (archiveLock channel "git" channel sha))
    held "channel" (checkArchive (archiveLock channel "tarball" "file:///other" sha))
    held "channel" (checkArchive (archiveLock channel "tarball" channel "bad hash"))
    let rev = T.replicate 40 "a"
        fixed suffix = let url = "github:example/public?" <> suffix
                           declaration = "[inputs.infrastructure.lib]\nurl='" <> url <> "'"
                           entry = A.object ["type" A..= A.String "github","owner" A..= A.String "example",
                                             "repo" A..= A.String "public","narHash" A..= sha,"rev" A..= rev]
                       in Sources.inventory declaration KM.empty (KM.fromList
                            [("$declared",A.object ["lib" A..= url]),("lib",entry)])
    expect "Matching declared and locked revisions" (Right [Just rev]) (map (.revision) <$> fixed ("rev=" <> rev))
    forM_ ["rev=" <> T.replicate 40 "b","ref=main&rev=" <> T.replicate 40 "b","rev=","rev=" <> rev <> "&rev=" <> rev] $ \query ->
        held ".tack/pins.toml and .tack/pins.lock.json" (fixed query)
    let extra = T.replace "[inputs.env-two]" "follows.extra='private'\n[inputs.env-two]" manifest
            <> "[inputs.infrastructure.private]\nurl='gitlab:example/testing'\n"
            <> "[inputs.provider.shared]\nurl='gitlab:example/shared'\nfollows.lib='library'\n"
    traced <- either (die . T.unpack) pure (Sources.declarations extra plan)
    let owners n = [use | (repo,entries) <- Map.toList (Sources.repositories traced),
                          Sources.path repo == n,use <- Map.keys entries]
    expect "Environment-only library" [Sources.Project "shop"] (owners "example/testing")
    expect "Provider and both projects" [Sources.Provider,Sources.Project "museum",Sources.Project "shop"] (owners "example/library")
    held "missing" (Sources.declarations (manifest <> "[inputs.alias]\nfollows='missing'\n") plan)
    held "env-one" (Sources.declarations manifest KM.empty)
    held "shop" (Sources.inventory (T.replace "example/shop'" "example/other'" manifest) plan lock)
    held "pins.lock.json" (Sources.inventory manifest plan (KM.delete "library" lock))
    held "pins.toml" (Sources.inventory (T.replace "gitlab.com/" "user@gitlab.com/" manifest) plan lock)
    let badHash = KM.mapWithKey (\key obj -> case obj of
            A.Object value | key == "shop" -> A.Object (KM.insert "narHash" (A.String ("sha256-" <> T.replicate 44 "?")) value)
            _ -> obj) lock
    held "content hash" (Sources.inventory manifest plan badHash)
    forM_ ["localhost:7443","localhost%3A7443"] $ \domain ->
        held "git+https://localhost:7443/example/shop.git" $
            Sources.declarations ("[inputs.projects.shop]\nurl='gitlab:example/shop?host=" <> domain <> "'") KM.empty
    [clone] <- either (die . T.unpack) pure $
        Sources.declarations "[inputs.projects.shop]\nurl='git+https://localhost:7443/example/shop.git'" KM.empty
    expect "HTTPS clone accepts the GitLab port" "localhost:7443" (Sources.host clone.repo)
    let projectLock source = KM.fromList
            [ ("root",A.String "root")
            , ("nodes",A.object
                [ "root" A..= A.object ["inputs" A..= A.object
                    [ "myProjectDep" A..= A.String "data"
                    , "alias" A..= [A.String "myProjectDep"]
                    , "lib" A..= A.String "superseded" ]]
                , "data" A..= A.object ["flake" A..= False, "locked" A..= source]
                , "superseded" A..= A.object ["locked" A..= A.object ["type" A..= A.String "gitlab"]]
                , "unused" A..= A.object [] ]) ]
        archive rev = A.object
            [ "type" A..= A.String "gitlab", "owner" A..= A.String "example", "repo" A..= A.String "shop-data"
            , "rev" A..= A.String rev, "narHash" A..= A.String ("sha256-" <> T.replicate 43 "A" <> "=") ]
        envFollows = T.replace "group='hostenv-environments'" "group='hostenv-environments'\nfollows.lib='library'"
    envs <- either (die . T.unpack) pure (Sources.inventory (envFollows manifest) plan lock)
    let [prod,test] = [p | p <- envs, p.name `elem` ["env-one","env-two"], Sources.isProjectSource p]
        rev1 = T.replicate 40 "b"
        rev2 = T.replicate 40 "c"
        inspect p rev = Sources.projectDependencies p (projectLock (archive rev))
    [[one],[two]] <- either (die . T.unpack) pure (sequence [inspect prod rev1,inspect test rev2])
    expect "Project locks preserve each environment's selected data"
        [("env-one.myProjectDep",Just rev1),("env-two.myProjectDep",Just rev2)]
        [(p.name,p.revision) | p <- [one,two]]
    expect "One shop permission covers both locked revisions"
        [("example/shop-data",[Sources.Project "shop"])]
        [(Sources.path r,Map.keys uses') | (r,uses') <- Map.toList (Sources.repositories [one,two])]
    expect "A pending review keeps the original pin identities" (Right [prod,one,two])
        (A.eitherDecode (A.encode [prod,one,two]))
    held "myProjectDep" (inspect prod "bad-revision")
    let override = T.replace "follows.lib='library'" "follows={lib='library', myProjectDep='library'}" (envFollows manifest)
    replaced <- either (die . T.unpack) pure (Sources.inventory override plan lock)
    forM_ [p | p <- replaced, p.name /= "library", Set.member (Sources.Project "shop") p.uses, Sources.isProjectSource p] $ \p ->
        expect "Tack overrides the project input and its aliases" (Right []) (inspect p rev1)
    let [library] = [p | p <- replaced, p.name == "library"]
        libraryLock = KM.fromList [("root",A.String "root"),("nodes",A.object
            ["root" A..= A.object ["inputs" A..= A.object ["data" A..= A.String "data"]]
            ,"data" A..= A.object ["locked" A..= archive rev1]])]
    [libraryData] <- either (die . T.unpack) pure (Sources.projectDependencies library libraryLock)
    expect "The followed flake's private input belongs to both consumers"
        ("library.data", Set.fromList [Sources.Project "shop",Sources.Project "museum"]) (libraryData.name,libraryData.uses)
    let [settings] = [p | p <- parsed, p.name == "settings"]
    [config] <- either (die . T.unpack) pure (Sources.projectDependencies settings libraryLock)
    expect "An independent provider flake owns its locked input" (Set.singleton Sources.Provider) config.uses
    let discovery policy = do
            candidates <- Sources.declarations (policy <> envFollows manifest) plan
            mapM (\pin -> inspect pin rev1) [pin | pin <- candidates, pin.name == "env-one"]
    expect "Scoped omission" (Right [[]]) (discovery "[groups.hostenv-environments]\nomit_inputs=['flake:myProjectDep']\n")
    expect "Local keep takes precedence" (Right [[one]])
        (discovery "[omit_inputs]\nnames=['*']\n[groups.hostenv-environments]\nkeep_inputs=['myProjectDep']\n")
    expect "Tack omissions leave flake inputs alone" (Right [[one]]) (discovery "[omit_inputs]\nnames=['tack:*']\n")
    held "keep_inputs" (discovery "[groups.hostenv-environments]\nkeep_inputs=true\n")
    expect "A Git URL without a suffix keeps its clone address"
        ["https://gitlab.com/example/shop"] (Fetch.probeAddresses prod.repo [prod{Sources.url="git+https://gitlab.com/example/shop?ref=main"}])
    let raw = T.replace "url='gitlab:example/library'" "url='gitlab:example/library'\ntype='fetch'" manifest
    fetched <- either (die . T.unpack) pure (Sources.inventory raw plan lock)
    expect "A raw library has no flake inputs" [False] [Sources.isProjectSource p | p <- fetched, p.name == "library"]
    let https = A.object
            [ "type" A..= A.String "git", "url" A..= A.String "https://localhost:7443/example/archive.git"
            , "rev" A..= A.String rev1, "narHash" A..= A.String ("sha256-" <> T.replicate 43 "A" <> "=") ]
    [dep] <- either (die . T.unpack) pure (Sources.projectDependencies prod (projectLock https))
    expect "Customer clone source" (Sources.Git,"localhost:7443/example/archive") (dep.source,Sources.address dep.repo)

requestConversions :: IO ()
requestConversions = do
    let saved = Just "reviewed-hostenv-provider"
        targets = [V.Fleet, V.Server "east.one", V.Environment "app" Nothing, V.Environment "app" (Just "west")]
        tasks = [V.Prepare, V.Update True [], V.Update False ["project"]] <>
            [task target | target <- targets, task <- [V.Preview, V.Deploy Nothing, V.Deploy saved]]
    forM_ tasks $ \task ->
        expect "Hosted request round trip" (Right task) (Publisher.hostedTask (Publisher.localRequest task))
    let localOnly op = expect "Keep local options on the workstation" True (isLeft (Publisher.hostedTask op))
        request = R.deployment Gen.Fleet
        access = R.defaultAccess
    forM_ [access{R.token = Just "token"}, access{R.zone = Just "zone"}, access{R.signingKey = Just "key"}] $ \custom ->
        localOnly (R.Deploy R.WorkingTree custom request)
    forM_ [ request{R.scope = Gen.Nodes ("east" :| ["west"])}
          , request{R.buildMode = R.ForceRemoteBuild}
          , request{R.verification = R.SkipChecks}
          , request{R.migrationChoices = Map.singleton "app" R.SkipMigration}
          , request{R.onMigrationFailure = R.ContinueOnFailure}
          , request{R.cancelledMoves = [R.CancelledMove "app" "east"]}
          ] $ \custom -> do
        localOnly (R.PreviewDeployment access custom)
        localOnly (R.Deploy R.WorkingTree access custom)
    localOnly R.Initialise

decisions :: IO ()
decisions = do
    requestConversions
    let system = E.Target "a" "system"
        application = E.Target "a" "site"
        deployed = foldl' E.advance E.emptyHistory
            [E.DeploymentPlanned "/generation" Nothing [system,application], E.DeploymentStarted, E.TargetConfirmed system]
        confirmed = E.advance deployed (E.TargetConfirmed application)
    expect "A pending application still needs deployment" False (E.confirmedAt deployed "/generation" system)
    expect "A repeated notification is covered" True (E.confirmedAt confirmed "/generation" system)
    expect "A later change is not covered" False (E.confirmedAt confirmed "/next" system)
    expect "A failed retry is outstanding" False (E.confirmedAt (E.advance confirmed (E.ActivationStarted application)) "/generation" system)
    repositoryInventory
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
        [] -> do
            TestDeployVerification.main
            TestDnsObservationCache.main
            TestTlsReadiness.main
            decisions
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
