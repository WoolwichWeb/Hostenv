-- The VM controls observed deployments independently of the service's own
-- move. Use the same operations as the service for every saved outcome.
module Main where

import Control.Monad (forM_,unless,void,when)
import Data.Aeson qualified as A
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (addUTCTime,getCurrentTime)
import Database.PostgreSQL.Simple (Only(..))
import Hostenv.Provider.DB.Accounts qualified as Accounts
import Hostenv.Provider.DB.Hooks qualified as Hooks
import Hostenv.Provider.DB.Internal.Claims qualified as Claims
import Hostenv.Provider.DB.Internal.Connection
import Hostenv.Provider.DB.Internal.Inputs (decodeWork)
import Hostenv.Provider.DB.Internal.Progress (record)
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types
import Hostenv.Provider.DB.Progress qualified as Progress
import Hostenv.Provider.DB.Repositories qualified as Repos
import Hostenv.Provider.DB.Requests qualified as Requests
import Hostenv.Provider.Progress qualified as E
import Hostenv.Provider.Protocol.V1 qualified as V
import System.Environment (getArgs)
import System.FilePath (takeFileName)

db :: Database
db = database "host=/run/postgresql dbname=provider user=provider" (Just "fixture")

check :: IO (Either Problem a) -> IO a
check action = action >>= either (fail . ("Check the provider fixture operation. " <>) . show) pure

write :: Tx a -> IO a
write = check . runWrite db "Set up the provider move fixture"

setup :: Text -> Text -> IO ()
setup address endpoint = do
  now <- getCurrentTime
  (login,connection) <- check $ Accounts.signIn db (Accounts.InitialAdmin "https://source" "admin")
    (Accounts.Identity "source" 1 "admin" "Fixture Admin")
    (Accounts.Session "review" "fixture" (addUTCTime 86400 now))
    (Accounts.Credentials "fixture-provider-token" (Just "fixture-refresh-0") (Just (addUTCTime 3600 now))
      "api read_repository" (Just "https://provider.hosting.test/ui/oauth/gitlab/callback"))
  let location = Repos.Location "source" 2 "example/site"
  project <- check $ Repos.registerProject db login "fixture" "site" "fixture__site"
    (Repos.ProjectSource location "main" "https://source/example/site.git")
  grant <- check $ Repos.grantAccess db login (Repos.ProjectConsumer project) location Repos.ReadAccess connection
  write $ do
    change "INSERT INTO repository.grant_checks(provider_id,grant_id,consumer_repo,external_consumer_id,checked_at) \
      \SELECT provider_id,id,'example/site',2,now() FROM repository.access_grants WHERE id=?" (Only grant)
    change "UPDATE repository.projects SET webhook_address=? WHERE id=?" (address,project)
  hook <- check $ Hooks.prepare db login (Just 1) "source" 2 "fixture-webhook" endpoint
  check $ Hooks.confirm db hook 11

submit :: Text -> Text -> V.Task -> Requests.Selection -> IO ()
submit key revision task selected = void $ check $
  Requests.submitRequest db (Login 1) (RequestId key) (Requests.Inputs "https://source/example/provider.git" "main" revision task) selected

-- Claim only the synthetic operation. A reporting retry must not pick up
-- the real workstation request or another waiting service deployment.
claim :: Text -> IO Work
claim key = write $ do
  (p,op,owner) <- one "SELECT a.provider_id,c.operation_id,a.installation_id FROM local.authority a \
    \JOIN deployment.client_requests c USING(provider_id) WHERE a.mode='active' AND c.public_request_id=? FOR UPDATE" (Only key)
  c@(Claim _ _ _ attempt n) <- Claims.startAttempt p op owner
  (name,rev,revision,task,pin) <- decodeWork p op
  change "INSERT INTO deployment.attempt_inputs(provider_id,attempt_id,revision_id) VALUES (?,?,?)" (p,attempt,rev)
  void (event p op (Just n) "claimed")
  pure (Work c name rev revision task pin)

planned :: Work -> FilePath -> [(E.Target,Text)] -> IO ()
planned work store targets = do
  write (record work (E.DeploymentPlanned store Nothing (map fst targets)) targets Nothing)
  check (Progress.confirmPublication db work (Requests.workRevision work))
  write (record work E.DeploymentStarted [] (Just (store,1)))

emit :: Work -> E.ProgressEvent -> IO ()
emit work e = write (record work e [] Nothing)

report :: Text -> Text -> FilePath -> IO ()
report stage revision store = do
  let key = "shop-" <> T.replace "-retry" "" stage
      retry = "-retry" `T.isSuffixOf` stage
      shop = E.Target "node-b" "shop"
      systems = [(E.Target "node-a" "system","/nix/store/system-a"),(E.Target "node-b" "system","/nix/store/system-b")]
      scope = if stage == "verify" then V.Environment "shop" (Just "node-b") else V.Fleet
  unless retry (submit key revision (V.Deploy Nothing scope) Requests.Absent)
  work <- claim key
  let save = emit work
      complete = void (check $ Requests.finishRequest db (Requests.workClaim work) (Requests.Succeeded "Completed."))
      stop reason = getCurrentTime >>= check . Requests.retryAttempt db (Requests.workClaim work) reason
  if retry then do
    outstanding <- check $ Progress.resumePlan db work
    unless (outstanding == [shop]) (fail "Only node-b.shop should need a retry.")
  else do
    let machines = if stage == "verify" then [] else systems
    planned work store (machines <> [(shop,"/nix/store/shop")])
    forM_ machines $ \(machine,_) ->
      mapM_ save [E.Activated machine,E.VerificationFinished machine E.NoChecksRequired,E.TargetConfirmed machine]
    save (E.Activated shop)
  save (E.ProfileInspected shop (Just "/nix/store/shop"))
  case stage of
    "health" -> do
      save (E.VerificationFinished shop (E.ChecksFailed "Shop health check failed"))
      stop (E.Failure E.Verification "Shop health check failed")
    "verify" -> do
      save (E.VerificationFinished shop E.ChecksPassed)
      save (E.ApplicationVerified shop)
      complete
    "dns" -> do
      save (E.VerificationFinished shop E.ChecksPassed)
      let reason = E.Failure E.Dns "Shop DNS update failed"
      save (E.TargetFailed shop reason)
      stop reason
    _ -> do
      when (stage /= "dns-retry") (save (E.VerificationFinished shop E.ChecksPassed))
      save (E.DnsCompleted shop)
      save (E.TargetConfirmed shop)
      complete

main :: IO ()
main = getArgs >>= \case
  ["setup",address,url] -> setup (T.pack address) (T.pack url)
  ["waiting",revision,path] -> do
    submit "waiting-after-cancellation" (T.pack revision)
      (V.Deploy (Just (T.pack (takeFileName path))) (V.Server "source")) (Requests.Selected path)
    write $ change "INSERT INTO deployment.holds(provider_id,operation_id,reason) \
      \SELECT provider_id,operation_id,'operator' FROM deployment.client_requests WHERE public_request_id='waiting-after-cancellation'" ()
  ["prepare",revision,path] -> do
    inputs <- A.eitherDecodeFileStrict' path >>= either fail pure
    submit "earlier-result" (T.pack revision) V.Prepare Requests.Absent
    work <- claim "earlier-result"
    void (check (Requests.savePreparation db (Requests.workClaim work) inputs))
    void (check (Requests.finishRequest db (Requests.workClaim work) (Requests.Succeeded "Confirmed before the move.")))
  ["migration",revision,path,node] -> do
    let target = E.Target (T.pack node) "retired"
    submit "waiting-on-12" (T.pack revision) (V.Deploy (Just (T.pack (takeFileName path))) (V.Server "source")) (Requests.Selected path)
    submit "previous-migration" (T.pack revision) (V.Deploy Nothing V.Fleet) Requests.Absent
    work <- claim "previous-migration"
    planned work path [(target,"/nix/store/retired")]
    emit work (E.MigrationAccepted target "source")
    void (check (Requests.finishRequest db (Requests.workClaim work) (Requests.Failed "Migration interrupted")))
  ["message",key,body] -> write $ do
    (p,op) <- one "SELECT c.provider_id,c.operation_id FROM deployment.client_requests c JOIN deployment.operations o \
      \ON (o.provider_id,o.id)=(c.provider_id,c.operation_id) WHERE c.public_request_id=? AND o.outcome IS NULL FOR UPDATE" (Only key)
    (ev,_) <- event p op Nothing "progress"
    Claims.message p ev (T.pack body)
  ["report",stage,_,_] | stage `elem` ["missing","unreachable"] -> write $ do
    Only p <- one "SELECT provider_id FROM repository.configuration" ()
    Only obs <- one "INSERT INTO deployment.server_observations(provider_id,server_name,outcome) VALUES (?,'node-b',?) RETURNING id"
      (p :: Provider,if stage=="missing" then "reachable" else "unreachable" :: Text)
    change "INSERT INTO deployment.profile_observations(provider_id,observation_id,profile_name,outcome) VALUES (?,?,'shop',?)"
      (p,obs :: Observation,if stage=="missing" then "missing" else "unknown" :: Text)
    change "UPDATE deployment.change_counters SET last_number=last_number+1 WHERE provider_id=?" (Only p)
  ["report",stage,revision,store] -> report (T.pack stage) (T.pack revision) store
  _ -> fail "Choose setup, waiting, prepare, migration, message or report and supply the arguments from the handoff VM."
