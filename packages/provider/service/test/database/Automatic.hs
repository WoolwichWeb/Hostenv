module Automatic (source, register, progress, retained) where

import Control.Monad (void)
import Data.List.NonEmpty (NonEmpty(..))
import Data.Text qualified as T
import Database.PostgreSQL.Simple (Only(..))
import Fixture
import Hostenv.Provider.DB
import Hostenv.Provider.DB.Administration qualified as Admin
import Hostenv.Provider.DB.Deliveries qualified as Auto
import Hostenv.Provider.DB.Internal.Transaction (readSnapshot,rows)
import Hostenv.Provider.DB.Progress
import Hostenv.Provider.DB.Publication qualified as Pub
import Hostenv.Provider.DB.Repositories qualified as Repos
import Hostenv.Provider.Decision qualified as D
import Hostenv.Provider.ObservedProgress qualified as O
import Hostenv.Provider.Progress qualified as E
import System.Directory (getCurrentDirectory)
import System.Exit (die)
import System.Process (callProcess)

register :: IO Repos.Project
register = success (Repos.registerProject db login1 "org" "app" "app" source)

source :: Repos.ProjectSource
source = Repos.ProjectSource (Repos.Location "git.example.test" 321 "org/app") "main" "https://git.example.test/org/app"

progress :: IO ()
progress = do
  let hash = T.replicate 40 "a"
      proposed = T.replicate 40 "b"
      scope = D.OneProfile "shop" "node-a"
      target = E.Target "node-a" "shop"
  project <- register
  root <- getCurrentDirectory
  let store = root <> "/generation"
      observe e = O.observeProgress root e >>= either (die . show) pure
      check consumer name revision = do
        hook <- success (Auto.subscribe db login1 consumer name "https://service.test/hook" "reference" True)
        [scheduled] <- success (Auto.receiveDelivery db hook (Auto.Push "evidence" "refs/heads/main" Nothing (Just hash)))
        Just delivery <- success (Auto.claimDelivery db scheduled hash)
        let deliveryClaim = Auto.deliveryClaim delivery
            save step = do
              observed <- observe step
              commit db ("automatic progress " <> show name <> " " <> show step) "deployment.progress"
                (recordDelivery db deliveryClaim scope revision observed)
        case consumer of
          Repos.ProjectConsumer _ -> do
            commit db "save project proposal" "deployment.provider_publication"
              (Pub.saveProposal db deliveryClaim hash proposed scope)
            facts <- observe (E.DeploymentPlanned store Nothing [target])
            recordDelivery db deliveryClaim scope hash facts >>= expect "No deployment before publication" (Left Denied)
            commit db "confirm project publication" "deployment.provider_publication"
              (Pub.commitProposal db deliveryClaim "org/provider" "refs/heads/main" hash proposed)
            extra <- observe (E.DeploymentPlanned store Nothing [E.Target "node-b" "other"])
            recordDelivery db deliveryClaim D.WholeFleet proposed extra >>= expect "Original project scope" (Left Denied)
          Repos.ProviderConsumer -> pure ()
        save (E.DeploymentPlanned store Nothing [target])
        save E.DeploymentStarted
        save (E.ActivationStarted target)
        save (E.Activated target)
        save (E.VerificationFinished target E.ChecksPassed)
        save (E.TargetConfirmed target)
        commit db ("finish with activation " <> show name) "deployment.attempt_inputs"
          (Auto.finish db delivery Auto.Deployed)
          >>= expect "Finish" Auto.Completed
        success (Auto.finish db delivery Auto.Deployed) >>= expect "Replayed finish" Auto.AlreadyFinished
  check (Repos.ProjectConsumer project) "project" proposed
  check Repos.ProviderConsumer "fleet" hash

-- One project reaches node-a before the move and node-b after a further
-- fleet deployment. Only its own confirmations count towards completion.
retained :: FilePath -> IO ()
retained fixture = do
  let hash = T.replicate 40 "a"
      proposed = T.replicate 40 "b"
      scope = D.Servers ("node-a" :| ["node-b"])
      a = E.Target "node-a" "system"
      b = E.Target "node-b" "system"
      hook consumer name = success (Auto.subscribe db login1 consumer name "https://service.test/hook" "reference" True)
      claimAt scheduled = do
        Just delivery <- success (Auto.claimDelivery db scheduled hash)
        pure delivery
      receive subscription name = do
        [scheduled] <- success (Auto.receiveDelivery db subscription (Auto.Push name "refs/heads/main" Nothing (Just hash)))
        claimAt scheduled
      defer delivery = do
        void (success (Auto.details db delivery "org/provider"))
        [] <- success (Auto.reschedule db delivery Auto.Temporary "Resume on the new installation." "")
        success (Admin.retryProjects db login1) >>= expect "Brought retry forward" True
  project <- register
  projectHook <- hook (Repos.ProjectConsumer project) "project"
  fleetHook <- hook Repos.ProviderConsumer "provider"
  root <- getCurrentDirectory
  let store = root <> "/generation"
      observe e = O.observeProgress root e >>= either (die . show) pure
      select number generation = do
        let link = "provider-plan-" <> number <> "-link"
        callProcess "ln" ["-sfn",root <> "/" <> generation,link]
        callProcess "ln" ["-sfn",link,"provider-plan"]
        observe E.DeploymentStarted
      planned nodes = observe (E.DeploymentPlanned store Nothing nodes)
      save claim limits rev event = do
        facts <- observe event
        success (recordDelivery db claim limits rev facts)
      projectProgress claim = save claim scope proposed
      activate saveStep target = mapM_ saveStep
        [E.ActivationStarted target,E.Activated target,E.VerificationFinished target E.ChecksPassed,E.TargetConfirmed target]
      fleet number generation = do
        delivery <- receive fleetHook (T.pack number)
        let claim = Auto.deliveryClaim delivery
            saveFleet = save claim D.WholeFleet hash
        saveFleet (E.DeploymentPlanned (root <> "/" <> generation) Nothing [])
        link <- select number generation
        saveFleet E.DeploymentStarted
        success (Auto.finish db delivery Auto.Deployed) >>= expect ("Completed selection " <> number) Auto.Completed
        pure link
      check claim label link plan expected =
        success (confirmedDelivery db claim link plan) >>= expect label expected
  initial <- receive projectHook "initial"
  let originalClaim = Auto.deliveryClaim initial
      again = claimAt (Auto.deliveryOperation initial)
  success (Pub.saveProposal db originalClaim hash proposed scope)
  success (Pub.commitProposal db originalClaim "org/provider" "refs/heads/main" hash proposed)
  projectProgress originalClaim (E.DeploymentPlanned store Nothing [a,b])
  original <- select "1" "generation"
  projectProgress originalClaim E.DeploymentStarted
  activate (projectProgress originalClaim) a
  first <- planned [a]
  second <- planned [b]
  both <- planned [a,b]
  empty <- planned []
  outside <- planned [E.Target "node-c" "system"]
  wrongStore <- observe (E.DeploymentPlanned (root <> "/move") Nothing [a])
  check originalClaim "No receipt before transfer" original first False
  defer initial
  -- A different operation confirmed node-b on the very same pin and output.
  -- Even this exact match cannot complete the pending project target.
  unrelated <- receive fleetHook "elsewhere"
  let other = Auto.deliveryClaim unrelated
      otherProgress = save other D.WholeFleet hash
  otherProgress (E.DeploymentPlanned store Nothing [b])
  _ <- select "2" "generation"
  otherProgress E.DeploymentStarted
  activate otherProgress b
  success (Auto.finish db unrelated Auto.Deployed) >>= expect "Other operation finished" Auto.Completed
  receipt <- fleet "10" "move"
  callProcess "psql" ["-XqAt","-v","ON_ERROR_STOP=1","-1","-f",fixture]
  moved <- again
  let movedClaim = Auto.deliveryClaim moved
  check movedClaim "Receipt covers first system" receipt first True
  check movedClaim "Other operation cannot cover second system" receipt second False
  check movedClaim "One confirmed server cannot complete a two-server plan" receipt both False
  check movedClaim "Empty subset" receipt empty False
  check movedClaim "Unrelated server" receipt outside False
  check movedClaim "Wrong intended generation" receipt wrongStore False
  check movedClaim "Retained selection cannot become current again" original first False
  wrongNumber <- select "9" "move"
  check movedClaim "Receipt path, wrong number" wrongNumber first False
  wrongPath <- select "10" "later"
  check movedClaim "Receipt number, wrong path" wrongPath first False
  _ <- select "10" "move"
  defer moved
  later <- fleet "11" "later"
  resumed <- again
  let resumedClaim = Auto.deliveryClaim resumed
  check resumedClaim "Old receipt selection" receipt first False
  check resumedClaim "Later selection covers first" later first True
  check resumedClaim "Later selection missing second" later second False
  check resumedClaim "Later selection alone leaves work outstanding" later both False
  wrongLaterNumber <- select "12" "later"
  check resumedClaim "Later path, wrong number" wrongLaterNumber first False
  wrongLaterPath <- select "11" "move"
  check resumedClaim "Later number, wrong path" wrongLaterPath first False
  current <- select "11" "later"
  projectProgress resumedClaim (E.DeploymentPlanned store Nothing [b])
  recordTransferredStart db resumedClaim receipt >>= expect "Old receipt cannot start retained deployment" (Left Denied)
  commit db "start retained project work" "deployment.progress" (recordTransferredStart db resumedClaim current)
  activate (projectProgress resumedClaim) b
  check resumedClaim "Confirmations from both project attempts" current both True
  commit db "finish retained project work" "deployment.attempt_inputs" (Auto.finish db resumed Auto.Deployed)
    >>= expect "Completed retained project" Auto.Completed
  numbers <- success $ readSnapshot db "Read numbered links" $
    rows "SELECT generation_number FROM deployment.selections ORDER BY generation_number" ()
  expect "Retained work preserves the current selection" (map Only [1,2,10,11 :: Int]) numbers
