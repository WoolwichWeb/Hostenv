{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.Publication
  ( branchPublisher, runInteractive
  , runPublication
  , checkProviderBranch
  , FleetOutcome(..)
  , runFleetDeployment
  , runHandoffCutover
  , checkHandoffCutover
  , runHandoffRetirement
  , prepareRegistration
  , webhookErrorText
  , queueRegistration
  , readHistory
  , recentProgress
  , publicationStatus
  , releaseProposal
  ) where

import Control.Exception (try)
import Control.Monad (filterM, forM, forM_, unless, void, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT(..), catchE, runExceptT, throwE, withExceptT)
import qualified Data.Aeson as A
import qualified Data.Aeson.Key as K
import qualified Data.Aeson.KeyMap as KM
import qualified Data.ByteString.Lazy as BL
import Data.Int (Int64)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Data.Text.IO as TIO
import Database.PostgreSQL.Simple (fold, SqlError(..), Connection, Only(..), execute, query, withTransaction)
import System.Exit (ExitCode(..))
import System.FilePath ( makeRelative, normalise, takeFileName, (</>))
import System.IO (stderr)

import Hostenv.Provider.Command (commandErrorText, runProviderGit)
import qualified Hostenv.Provider.Command as Command
import qualified Hostenv.Provider.Publisher as Publisher
import qualified Hostenv.Provider.Generation as Gen
import Hostenv.Provider.ProjectUpdates (readBytes,nix)
import Hostenv.Provider.SigningTarget (deployProfilePathInstallableAt)
import qualified Hostenv.Provider.Protocol.V1 as V
import qualified Hostenv.Provider.Operation as Core
import qualified Hostenv.Provider.Events as E
import qualified Hostenv.Provider.Request as Request
import qualified Hostenv.Provider.Decision as D
import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), appWorkDir, deploymentSigningKey)
import Hostenv.Provider.DB (providerPushProjectId, recordProviderPush, withDb)
import Hostenv.Provider.Handoff (Trigger(..), continueHandoffCutover, continueHandoffRetirement, provisionQueuedHandoff)
import qualified Hostenv.Provider.HandoffRecords as Records
import qualified Hostenv.Provider.GenerationTransfer as Transfer
import Hostenv.Provider.HostKeys (fleetHostKeysToApprove, projectHostKeysToApprove)
import Hostenv.Provider.RepositoryCheck (CheckMode(Worker), CheckedBranch(..), checkForUpdates)
import Hostenv.Provider.Repo (providerContext, webhookErrorText, withProviderWorktree)
import qualified Hostenv.Provider.RepositoryAccess as Access
import Database.PostgreSQL.Simple.Types (PGArray(..))
import Hostenv.Provider.Service
  ( CommandError(..), CommandOutput(..), DeployResult(..)
  , WebhookError(..), cleanupStatus, recoveryStatus, deploymentScope
  )

type Publication = ExceptT WebhookError IO

data ProfileAccess = InspectProfile | RecoverProfile

authority :: AppConfig -> Publication Core.Provider
authority = loadProvider RecoverProfile

loadProvider :: ProfileAccess -> AppConfig -> Publication Core.Provider
loadProvider access cfg = do
  initial <- lift (providerContext cfg)
  (attempt, previous) <- ExceptT (withDb cfg (readHistory cfg))
  requests <- outstandingRequests cfg
  local <- lift $ withDb cfg $ \conn -> query conn "SELECT local_since IS NOT NULL FROM provider_worker" ()
  recent <- if local == [Only True] then do
    (_,current) <- ExceptT (withDb cfg (attemptHistory cfg True Nothing))
    pure (Just current.latest)
    else pure Nothing
  let history = previous{E.requests = requests,E.sinceLocalDeployment = recent}
      provider = Core.observe history E.quiet initial
  case access of
    -- Generation.beginAt reconciles an interrupted switch in memory for a preview.
    InspectProfile -> pure provider
    RecoverProfile -> do
      report <- lift (Core.repairProfile provider)
      case report of
        Core.Report (Core.Held (Core.Failure Core.Publication message)) _ -> throwE (WebhookPaused recoveryStatus message)
        _ -> either stop (const (pure ())) (Core.describe report)
      outcome <- withExceptT WebhookPlanError (ExceptT (Core.reconcileSelection provider))
      case (attempt,outcome) of
        (Just identifier,Just event) -> do
          saved <- lift (saveProgress cfg identifier event)
          either (stop . Core.problemText) pure saved
          pure (Core.observe (E.advance history event) E.quiet initial)
        _ -> pure provider

-- The queue owns outstanding requests, including ones with no attempt.
-- The scope of a fleet request is the inventory at its accepted revision.
outstandingRequests :: AppConfig -> Publication [E.Target]
outstandingRequests cfg = do
  let repo = cfg.appRepository
      repository = (repo.url, repo.branch)
  (projects, fleets) <- lift $ withDb cfg $ \conn -> do
    projects <- query conn
      "SELECT deploy_commit, targets::text, generation = 0 FROM provider_publication WHERE deploy_commit IS NOT NULL AND (provider_url, provider_branch) = (?, ?)" repository
    fleets <- query conn
      "SELECT attempted_commit FROM provider_branch_deployment WHERE attempted_commit IS NOT NULL AND (provider_url, provider_branch) = (?, ?)" repository
    pure (projects, fleets)
  requests <- forM projects $ \(revision, raw, registration) -> do
    scope <- either stop pure (D.decodeRequest registration (BL.fromStrict (TE.encodeUtf8 raw)))
    pure (revision, scope)
  fmap concat $ forM (requests <> [(revision, D.WholeFleet) | Only revision <- fleets]) $ \(revision,scope) ->
    case scope of
      D.PublishOnly -> pure []
      D.OneProfile profile server -> pure [E.Target server profile]
      D.Servers _ -> pure [E.Target node "system" | node <- D.nodes scope]
      D.WholeFleet -> do
        let path = T.pack (normalise (cfg.appFlakeRoot </> "generated/plan.json"))
        raw <- git cfg cfg.appDataDir ["show", revision <> ":" <> path]
        plan <- either stop pure (D.readPlan (BL.fromStrict (TE.encodeUtf8 raw)))
        pure [E.Target (K.toText node) "system" | node <- KM.keys plan.machines]

operation :: IO Core.Report -> Publication Core.Progress
operation action = do
  result@(Core.Report outcome progress) <- lift action
  case outcome of
    Core.Held (Core.Cancelled message) -> throwE (WebhookPaused cleanupStatus (T.unlines (message : progress.diagnostics)))
    Core.Held (Core.Unavailable message) -> throwE (WebhookProjectUnavailable message)
    Core.Held (E.Failure E.SourcePin message) -> throwE (WebhookPinError message)
    Core.Held (E.AccessRequired scope message) -> throwE (WebhookNeedsAccess scope message)
    _ -> either stop pure (Core.describe result)

placement :: Core.Provider -> AppConfig -> Publication D.Placement
placement provider candidate = withExceptT WebhookExternalRunnerRequired $
  ExceptT (Core.reviewPlacement provider (appWorkDir candidate))

-- Keep the original delivery number even if GitLab sends a newer push
-- while this attempt is running. The queue owns retries and acknowledgement.
data Delivery = Interactive Text Text (Text -> IO ()) (Maybe Text) (Maybe D.Inputs) | FleetRevision Text Int64 | ProjectRevision Int64 Int64 Text (Maybe D.Inputs)

readHistory :: AppConfig -> Connection -> IO (Either WebhookError (Maybe Int64, E.History))
readHistory cfg = attemptHistory cfg False Nothing

attemptHistory :: AppConfig -> Bool -> Maybe Text -> Connection -> IO (Either WebhookError (Maybe Int64, E.History))
attemptHistory cfg currentOnly overlap conn = fold conn
  "SELECT p.attempt,p.event::text,COALESCE(a.request_id=r.id,false),COALESCE(p.change_number>r.accepted_number, \
  \ EXISTS(SELECT FROM deployment.confirmations cf JOIN deployment.events ce ON (ce.provider_id,ce.id)=(cf.provider_id,cf.event_id) \
  \ WHERE ce.operation_id=p.operation_id AND ce.attempt_number=a.attempt_number AND cf.change_number>r.accepted_number)) \
  \FROM provider_progress p JOIN provider_attempt a ON a.id=p.attempt LEFT JOIN provider_request r ON r.id=? \
  \WHERE (a.provider_url,a.provider_branch)=(?,?) AND (?::text IS NULL OR r.revision=a.revision) \
  \AND (NOT ? OR NOT EXISTS (SELECT FROM provider_worker w WHERE w.local_since > a.started_at)) \
  \ORDER BY p.sequence"
  (overlap,cfg.appRepository.url,cfg.appRepository.branch,overlap,currentOnly) (Right (Nothing,E.emptyHistory)) apply
  where
    apply previous (_,_,own,concurrent)
      | Just _ <- overlap, not (D.canShare (D.Attempt own concurrent)) = pure previous
    apply (Left err) _ = pure (Left err)
    apply (Right (pending,previous)) (attempt,raw,_,_) = case A.eitherDecodeStrict' (TE.encodeUtf8 raw) of
      Left err -> pure (Left (WebhookPlanError ("Check the saved deployment event in provider_progress. " <> T.pack err)))
      Right event -> do
        let owner = case event of
              E.DeploymentPlanned{} -> Just attempt
              _ -> pending
            next = E.advance previous event
        next `seq` pure (Right (owner, next))

json :: A.ToJSON a => a -> Text
json = TE.decodeUtf8 . BL.toStrict . A.encode

saveProgress :: AppConfig -> Int64 -> E.ProgressHandler
saveProgress cfg attempt event = do
  facts <- runExceptT $ case event of
    E.DeploymentPlanned store _ targets -> do
      ref <- Gen.entryPoint store
      paths <- forM targets $ \(E.Target server profile) ->
        T.strip <$> nix "." ["eval","--raw","--no-update-lock-file","--no-write-lock-file",
          T.unpack (deployProfilePathInstallableAt ref server profile) <> ".outPath"]
      pure (Just (json paths),Nothing)
    E.DeploymentStarted -> (,) Nothing <$> Transfer.selection (Records.checkoutRoot cfg)
    _ -> pure (Nothing,Nothing)
  case facts of
    Left reason -> pure (Left (E.Failure E.Recording reason))
    Right (outputs,selection) -> do
      saved <- try (withDb cfg $ \conn -> query conn
        "SELECT deployment.progress_event(?,?::jsonb,?::jsonb,?)" (attempt,json event,outputs,selection))
      pure $ case saved of
        Right [Only True] -> Right ()
        Right _ -> Left (E.Failure E.Recording "PostgreSQL did not save the deployment event. Check the database before retrying.")
        Left err -> Left (E.Failure E.Recording ("Check PostgreSQL before retrying deployment attempt " <>
          T.pack (show attempt) <> ". " <> TE.decodeUtf8 (sqlErrorMsg err)))

-- The Deployments page can show committed events while the worker is still
-- waiting for a health check or a DNS update.
recentProgress :: AppConfig -> Connection -> IO [Text]
recentProgress cfg conn = do
  rows <- query conn
    "SELECT a.revision,p.event::text FROM provider_progress p JOIN provider_attempt a ON a.id=p.attempt WHERE (a.provider_url,a.provider_branch)=(?,?) AND p.event->>'tag' <> 'StepCompleted' ORDER BY p.sequence DESC LIMIT 25"
    (cfg.appRepository.url,cfg.appRepository.branch)
  pure [T.take 12 revision <> "  " <> either (const "Check the saved deployment event.") E.describeEvent (A.eitherDecodeStrict' (TE.encodeUtf8 raw)) | (revision,raw) <- rows]

cancelledMoves :: AppConfig -> Publication [Request.CancelledMove]
cancelledMoves cfg = case cfg.appServiceProfile of
    Nothing -> pure []
    Just profile -> lift $ withDb cfg $ \conn -> do
      nodes <- query conn "SELECT node FROM provider_cancelled_destination" ()
      pure [Request.CancelledMove profile node | Only node <- nodes]

executeRequest :: Delivery -> AppConfig -> AppConfig -> Core.Provider -> Maybe FilePath -> D.Targets -> Publication Core.Progress
executeRequest delivery cfg candidate provider generation targets = do
  key <- lift (deploymentSigningKey cfg)
  copies <- cancelledMoves cfg
  let (eventId,number,revision) = case delivery of
        Interactive commit _ _ _ _ -> (Nothing,Nothing,commit)
        FleetRevision commit generationNumber -> (Nothing,Just generationNumber,commit)
        ProjectRevision event n commit _ -> (Just event,Just n,commit)
  let client = case delivery of
        Interactive _ identifier _ _ _ -> Just identifier
        _ -> Nothing
  ids <- lift $ withDb cfg $ \conn -> query conn
      "SELECT deployment.begin_run(?,?,?,?)"
      (revision,eventId,number,client)
  attempt <- case ids of
    [Only (Just n)] -> pure n
    _ -> stop "Hostenv could not claim this deployment. Check the publisher, ownership and holds before retrying."
  let record event = do
        result <- saveProgress cfg attempt event
        case delivery of
          Interactive _ _ send _ _ -> send (E.describeEvent event)
          _ -> pure ()
        pure result
      output = case delivery of
        Interactive _ _ send _ _ -> E.Output send send record
        _ -> E.quiet{E.receive = record}
      observed = Core.withOutput output provider
      apply = case (delivery,generation) of
        (Interactive rev _ _ _ (Just original),Just store) -> Core.applyTransferred observed store rev original
        (Interactive{},Just store) -> Core.applyGenerationAt observed (appWorkDir candidate) store
        (Interactive _ _ _ (Just name) _,_) -> Core.applyPrepared observed (appWorkDir candidate) (T.unpack name)
        (_,Nothing) -> Core.apply observed (appWorkDir candidate)
        (ProjectRevision _ _ revision (Just original), Just store) -> Core.applyTransferred observed store revision original
        (_,Just store) -> Core.applyGeneration observed store
  report@(Core.Report outcome _) <- lift (apply (Request.authorised targets copies) Request.defaultAccess{Request.signingKey = Just (T.pack key)})
  let failure = case outcome of
        Core.Held reason -> Just (E.problemText reason)
        _ -> Nothing
  lift $ withDb cfg $ \conn -> withTransaction conn $ do
    void (query conn "SELECT deployment.finish_run(?,'deployment',?)" (attempt,failure) :: IO [Only Bool])
    -- A restart between recording a failed cleanup and finishing the
    -- request must leave the whole queue on hold.
    case (client,outcome) of
      (Just identifier,Core.Held (Core.Cancelled reason)) -> void (execute conn
        "UPDATE provider_request SET pause=?,success=false,result=? WHERE id=?" (cleanupStatus,reason,identifier))
      _ -> pure ()
  operation (pure report)

runHandoffCutover :: AppConfig -> IO ()
runHandoffCutover cfg = continueHandoffCutover cfg (checkHandoffCutover cfg)

checkHandoffCutover :: AppConfig -> Text -> FilePath -> Bool -> IO (Either Text ())
checkHandoffCutover cfg reviewed ticket verifyOnly = do
  result <- runExceptT $ withProviderWorktree cfg reviewed $ \candidate ->
    do
      provider <- lift (providerContext cfg)
      void (operation (Core.handoff provider (appWorkDir candidate) (Core.Cutover (T.pack ticket) verifyOnly)))
  pure $ case result of
    Right () -> Right ()
    Left (WebhookCommandError err) -> Left (commandErrorText err)
    Left (WebhookPlanError err) -> Left err
    Left (WebhookNeedsAccess _ err) -> Left err
    Left (WebhookPinError err) -> Left err
    Left _ -> Left "Hostenv needs the commit for the move to update DNS. Check that it is still available in the provider repository on the old server."

runHandoffRetirement :: AppConfig -> IO ()
runHandoffRetirement cfg = continueHandoffRetirement cfg $ \reviewed profile source destination hosts -> do
  provider <- providerContext cfg
  void . Core.describe <$> Core.handoff provider (appWorkDir cfg) (Core.Retire reviewed profile source destination hosts)

branchRef :: Text -> Text
branchRef name = "refs/heads/" <> name

proposalRef :: Text -> Text
proposalRef commit = "refs/hostenv/proposals/" <> commit

releaseProposal :: AppConfig -> Text -> IO ()
releaseProposal cfg commit = do
  result <- gitResult cfg cfg.appDataDir ["update-ref", "-d", proposalRef commit, commit]
  case result of
    Left failure -> TIO.hPutStrLn stderr (commandErrorText failure)
    Right _ -> pure ()

stop :: Text -> Publication a
stop = throwE . WebhookPlanError

gitResult :: AppConfig -> FilePath -> [Text] -> IO (Either CommandError CommandOutput)
gitResult = runProviderGit

git :: AppConfig -> FilePath -> [Text] -> Publication Text
git cfg directory args =
  ExceptT (fmap (either (Left . WebhookCommandError) (Right . T.dropWhileEnd (== '\n') . (.outStdout))) (gitResult cfg directory args))

initialiseSubmodules :: AppConfig -> FilePath -> Publication ()
initialiseSubmodules cfg directory =
  withExceptT WebhookCommandError (ExceptT (Command.initialiseSubmodules cfg directory))

checkCheckout :: AppConfig -> ProviderRepository -> Publication ()
checkCheckout cfg repo = do
  let gitRoot = git cfg cfg.appDataDir
  currentBranch <- gitRoot ["symbolic-ref", "HEAD"]
  fetchUrl <- gitRoot ["remote", "get-url", "--all", "origin"]
  pushUrl <- gitRoot ["remote", "get-url", "--push", "--all", "origin"]
  unless (currentBranch == branchRef repo.branch && fetchUrl == repo.url && pushUrl == repo.url) $
    stop "The checkout differs from the configured repository or branch. Restore its origin and branch before resuming deployments."
  changes <- gitRoot ["status", "--porcelain=v1", "-z", "--untracked-files=all"]
  let lockPath = makeRelative cfg.appDataDir (appWorkDir cfg </> ".hostenv-provider-service.lock")
  let lock = "?? " <> T.pack (normalise lockPath)
  unless (all (\entry -> T.null entry || entry == lock) (T.splitOn "\0" changes)) $
    stop "The provider checkout contains local edits. Review and commit or set aside the edits before resuming publication."
  initialiseSubmodules cfg cfg.appDataDir

fetchTarget :: AppConfig -> ProviderRepository -> Publication Text
fetchTarget cfg repo = do
  void (git cfg cfg.appDataDir ["fetch", "--no-tags", "--", "origin", branchRef repo.branch])
  git cfg cfg.appDataDir ["rev-parse", "FETCH_HEAD"]

isAncestor :: AppConfig -> Text -> Text -> Publication Bool
isAncestor cfg older newer = do
  result <- lift (gitResult cfg cfg.appDataDir ["merge-base", "--is-ancestor", older, newer])
  case result of
    Right _ -> pure True
    Left err | err.errExit == ExitFailure 1 -> pure False
    Left err -> throwE (WebhookCommandError err)

checkProviderBranch :: AppConfig -> ProviderRepository -> Text -> Int64 -> CheckedBranch -> Publication (Maybe D.Targets)
checkProviderBranch cfg repo seen number (CheckedBranch commit _) = do
  checkCheckout cfg repo
  -- A force push can leave earlier deliveries outside the fetched history.
  -- Recheck them on the next push without treating them as deployed.
  deliveries <- lift $ withDb cfg $ \conn -> query conn
    "SELECT w.operation_id::text,array_agg(DISTINCT w.pushed_revision::text) FROM deployment.delivery_work w \
    \JOIN deployment.pending_operations o ON (o.provider_id,o.id)=(w.provider_id,w.operation_id) \
    \WHERE w.provider_id=repository.provider() AND w.queue_number IS NULL AND w.delivery_number<=? AND w.pushed_revision IS NOT NULL GROUP BY w.operation_id" (Only number)
  forM_ deliveries $ \(op,PGArray revisions) -> do
    missing <- filterM (fmap not . included) revisions
    let message = case missing of
          [] -> Nothing
          _ -> Just ("Push " <> T.intercalate ", " missing <> " is outside the fetched history. Review the provider branch before retrying.")
    lift $ withDb cfg $ \conn -> void (query conn
      "SELECT deployment.hold(repository.provider(),?::uuid,'review',?,NULL) IS NOT NULL"
      (op :: Text,message) :: IO [Only Bool])
  providerTargets cfg repo seen commit
  where
    included revision = do
      available <- lift (gitResult cfg cfg.appDataDir ["rev-parse","--verify","--quiet",revision <> "^{commit}"])
      case available of
        Left err | err.errExit == ExitFailure 1 -> pure False
        Left err -> throwE (WebhookCommandError err)
        Right _ -> isAncestor cfg revision commit

providerTargets :: AppConfig -> ProviderRepository -> Text -> Text -> Publication (Maybe D.Targets)
providerTargets cfg repo seen commit = do
  forward <- isAncestor cfg seen commit
  changes <- git cfg cfg.appDataDir ["rev-list", "--first-parent", "--parents", seen <> ".." <> commit]
  known <- lift $ withDb cfg $ \conn -> do
    project <- providerPushProjectId conn repo
    query conn "SELECT before_commit, after_commit FROM provider_published_push WHERE repository_host = ? AND repository_id = ? AND ref = ? \
      \UNION SELECT base_commit, proposed_commit FROM provider_publication WHERE provider_url = ? AND provider_branch = ? \
      \UNION SELECT revision, proposed_commit FROM provider_request WHERE provider_url = ? AND provider_branch = ? AND proposed_commit IS NOT NULL"
      (repo.identityHost, snd <$> project, branchRef repo.branch, repo.url, repo.branch, repo.url, repo.branch)
  either stop pure (D.providerChange forward changes known)

-- A successful fleet deployment also fulfils any pending project update
-- contained in the deployed revision.
deploymentInputs :: AppConfig -> Text -> Publication D.Inputs
deploymentInputs cfg revision = do
  let readFileAt file = do
        let path = T.pack (normalise (cfg.appFlakeRoot </> file))
        BL.fromStrict . TE.encodeUtf8 <$> git cfg cfg.appDataDir ["show", revision <> ":" <> path]
  plan <- readFileAt "generated/plan.json" >>= either stop pure . D.readPlan
  raw <- readFileAt ".tack/pins.lock.json"
  pins <- either (stop . (("Could not compare the Tack lock for " <> revision <> ". ") <>) . T.pack) pure (A.eitherDecode' raw)
  pure (D.Inputs plan pins)

data FleetOutcome
  = FleetDeployed (Maybe (Int64, Int64))
  | FleetWaitingForHostKeys Text

-- Only reuse confirmations for the selected generation at this exact
-- revision. A later notification still has to check the fetched branch.
unfinished :: AppConfig -> Text -> Maybe Text -> Maybe Text -> D.Targets -> Publication (Maybe D.Targets)
unfinished cfg revision requested overlap scope = do
  selected <- withExceptT WebhookPlanError (Gen.current (appWorkDir cfg </> Gen.localRoot))
  commit <- withExceptT WebhookPlanError (Gen.providerRevision selected)
  case selected of
    Just store | commit == Just revision, maybe True (== T.pack (takeFileName store)) requested -> do
      -- A confirmation before the publisher switched cannot describe a
      -- subsequent local repair. Keep confirmations made after the pause.
      (_,current) <- ExceptT (withDb cfg (attemptHistory cfg True Nothing))
      concurrent <- forM overlap $ \identifier ->
        snd <$> ExceptT (withDb cfg (attemptHistory cfg True (Just identifier)))
      inventory <- case scope of
        D.WholeFleet -> do
          bytes <- withExceptT WebhookPlanError (readBytes (store </> Gen.plan))
          plan <- either stop pure (D.readPlan bytes)
          pure (map K.toText (KM.keys plan.machines))
        _ -> pure []
      let (covered,remaining) = D.remainingTargets store current concurrent inventory scope
      shared <- case overlap of
        Just identifier | not (null covered) -> do
          matches <- withExceptT WebhookPlanError (ExceptT (Core.verifyInstalled store covered))
          if not matches then pure False else lift $ withDb cfg $ \conn -> withTransaction conn $ do
            accepted <- query conn "SELECT deployment.share(?,?,?::jsonb)" (identifier,store,json covered)
            let message = "Already confirmed for " <> T.pack store <> "  " <>
                  T.intercalate ", " [node <> "." <> name | E.Target node name <- covered]
            when (accepted == [Only True]) $
              void (execute conn "INSERT INTO provider_request_output (request,message) VALUES (?,?)" (identifier,message))
            pure (accepted == [Only True])
        _ -> pure True
      pure (if shared then remaining else Just scope)
    _ -> pure (Just scope)

-- Only a fleet deployment can authorise provisioning the new service and
-- retiring the old account. The worker holds the checkout lock throughout.
startMove :: AppConfig -> AppConfig -> Core.Provider -> Text -> Text -> Trigger -> D.Targets -> D.Placement -> Publication ()
startMove _ _ _ _ _ _ _ D.Unchanged = pure ()
startMove cfg candidate provider base revision trigger targets move = do
  unless (targets == D.WholeFleet) $
    stop "Moving the provider service requires a fleet deployment. Review both servers and deploy without a target filter."
  case cfg.appHandoffReservationFile of
    Nothing -> either (throwE . WebhookExternalRunnerRequired) pure (D.requireStationary move)
    Just _ -> do
      key <- lift (deploymentSigningKey cfg)
      started <- lift $ provisionQueuedHandoff cfg base revision trigger $ \ticket ->
        void . Core.describe <$> Core.handoff provider (appWorkDir candidate) (Core.Prepare (T.pack ticket) (Just (T.pack key)))
      either stop (throwE . WebhookHandoffStarted) started

runFleetDeployment :: AppConfig -> ProviderRepository -> Int64 -> Text -> D.Targets -> Publication FleetOutcome
runFleetDeployment cfg repo generationNumber commit targets = do
  provider <- authority cfg
  let gitRoot = git cfg cfg.appDataDir
  current <- gitRoot ["rev-parse", "HEAD"]
  forward <- isAncestor cfg current commit
  unless forward $
    stop "The local provider branch has commits missing from the remote branch. Compare the two histories before resuming deployments."
  pending <- lift $ withDb cfg $ \conn ->
    query conn "SELECT p.event_id, p.generation, p.provider_url, p.provider_branch, COALESCE(p.deploy_commit, p.proposed_commit), p.deploy_commit IS NOT NULL, p.targets::text, project.flake_input, p.requested_generation IS NULL FROM provider_publication p JOIN webhook_events e ON e.id = p.event_id JOIN projects project ON project.id = e.project_id" ()
  covered <- case pending of
    [] -> pure Nothing
    [(event, generation, url, branch, revision, published, raw, input, automatic)] -> do
      _ <- either stop pure (D.decodeRequest (generation == 0) (BL.fromStrict (TE.encodeUtf8 raw)))
      unless ((url, branch) == (repo.url, repo.branch)) $
        stop "A project update is pending for a different provider repository or branch. Restore the previous settings before resuming deployments."
      included <- isAncestor cfg revision commit
      requested <- deploymentInputs cfg revision
      currentInputs <- deploymentInputs cfg commit
      covers <- either stop pure (D.fleetCoverage input published included requested currentInputs)
      pure (if automatic && covers then Just (event, generation) else Nothing)
    _ -> stop "Hostenv found conflicting records for the project update in the database table provider_publication. Check which commit reached the provider branch before resuming deployments."
  -- Keep the managed checkout on the last deployed revision until this
  -- revision has been checked and deployed from its temporary worktree.
  waiting <- withProviderWorktree cfg commit $ \candidate -> do
    move <- placement provider candidate
    let checkKeys = withExceptT WebhookPlanError (ExceptT (fleetHostKeysToApprove candidate))
    keys <- checkKeys
    case keys of
      Just _ -> pure keys
      Nothing -> do
        startMove cfg candidate provider current commit BranchDeployment targets move
        lift (TIO.hPutStrLn stderr ("Deploying the fleet at provider revision " <> commit <> "."))
        remaining <- unfinished cfg commit Nothing Nothing targets
        (Nothing <$ forM_ remaining (executeRequest (FleetRevision commit generationNumber) cfg candidate provider Nothing)) `catchE` \failure ->
          case failure of
            WebhookPlanError _ -> do
              pendingKeys <- checkKeys
              maybe (throwE failure) (pure . Just) pendingKeys
            _ -> throwE failure
  case waiting of
    Just keys -> pure (FleetWaitingForHostKeys keys)
    Nothing -> do
      void (gitRoot ["merge", "--ff-only", commit])
      initialiseSubmodules cfg cfg.appDataDir
      lift (TIO.hPutStrLn stderr ("Fleet deployment succeeded at provider revision " <> commit <> "."))
      pure (FleetDeployed covered)

prepareUpdate :: AppConfig -> ProviderRepository -> Text -> (AppConfig -> Publication a) -> Publication (Text, Text, a)
prepareUpdate cfg repo message action = do
  provider <- authority cfg
  let gitRoot = git cfg cfg.appDataDir
  checkCheckout cfg repo
  base <- fetchTarget cfg repo
  headCommit <- gitRoot ["rev-parse", "HEAD"]
  checkpoints <- lift $ withDb cfg $ \conn ->
    query conn "SELECT seen_commit FROM provider_branch_deployment WHERE provider_url = ? AND provider_branch = ? AND seen_commit <> ''" (repo.url, repo.branch)
  let seen = case checkpoints of
        [Only checkpoint] -> checkpoint
        _ -> headCommit
  external <- providerTargets cfg repo seen base
  forM_ external $ \_ ->
    stop "The provider branch has a change awaiting deployment. On Deployments, refresh the provider webhook to check the branch, or resend the push delivery in GitLab."
  withExceptT WebhookPlanError (ExceptT (Core.captureBaseline provider))
  void (gitRoot ["merge", "--ff-only", base])
  initialiseSubmodules cfg cfg.appDataDir
  current <- gitRoot ["rev-parse", "HEAD"]
  unless (current == base) $
    stop "The local provider branch is ahead of the remote. Publish or set aside the local commits before resuming automatic updates."
  withProviderWorktree cfg base $ \candidate -> do
    let gitCandidate = git candidate candidate.appDataDir
    result <- action candidate
    dirty <- gitCandidate ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--no-renames"]
    let staged entry = T.take 1 entry `elem` ["A", "D", "M", "T"] && T.take 1 (T.drop 1 entry) == " "
    unless (all staged (filter (not . T.null) (T.splitOn "\0" dirty))) $
      stop "The planning command left files out of the proposed commit. Check the plan and Git status before retrying the project update."
    unless (T.null dirty) $
      void (gitCandidate ["-c", "user.name=Hostenv", "-c", "user.email=hostenv@localhost", "commit", "-m", message])
    proposal <- gitCandidate ["rev-parse", "HEAD"]
    void (gitRoot ["update-ref", proposalRef proposal, proposal])
    pure (base, proposal, result)

savePublication :: Connection -> ProviderRepository -> Int64 -> Int64 -> Text -> Text -> D.Targets -> IO ()
savePublication conn repo eventId generation base proposal targets = do
  let encoded = TE.decodeUtf8 (BL.toStrict (A.encode targets))
  void (execute conn "INSERT INTO provider_publication (singleton, event_id, generation, provider_url, provider_branch, base_commit, proposed_commit, targets) VALUES (TRUE, ?, ?, ?, ?, ?, ?, ?::jsonb)" (eventId, generation, repo.url, repo.branch, base, proposal, encoded))

prepareRegistration :: AppConfig -> ProviderRepository -> Text -> (AppConfig -> ExceptT Text IO D.Targets) -> ExceptT Text IO (Text, Text, D.Targets)
prepareRegistration cfg repo input action =
  withExceptT webhookErrorText $
    prepareUpdate cfg repo ("Register provider project " <> input <> ".") (withExceptT WebhookPlanError . action)

-- Queue publication after webhook setup. Keep any project pushes already
-- queued so they can deploy once the registration is published.
queueRegistration :: Connection -> ProviderRepository -> Int -> Text -> Text -> D.Targets -> IO ()
queueRegistration conn repo projectId base proposal targets = do
  _ <- execute conn "DELETE FROM provider_publication USING webhook_events WHERE provider_publication.event_id = webhook_events.id AND webhook_events.project_id = ? AND provider_publication.generation = 0 AND provider_publication.deploy_commit IS NULL" (Only projectId)
  [Only eventId] <- query conn
    "INSERT INTO webhook_events (project_id, generation) VALUES (?, 0) ON CONFLICT (provider_id,project_id) DO UPDATE SET available_at = LEAST(webhook_events.available_at, now()) RETURNING id"
    (Only projectId)
  savePublication conn repo eventId 0 base proposal targets

publicationStatus :: AppConfig -> IO (Maybe Text)
publicationStatus cfg = withDb cfg $ \conn -> do
  rows <- query conn "SELECT proposed_commit, deploy_commit FROM provider_publication" ()
  pure $ case rows of
    [(_, Just commit)] ->
      Just ("The project update is on the provider branch at " <> commit <> ".")
    [(proposal, Nothing)] ->
      Just ("Project update " <> proposal <> " is waiting for confirmation on the provider branch.")
    _ -> Nothing

-- Returning Nothing retires an unpublished proposal and leaves the newer delivery queued.
runPublication :: AppConfig -> ProviderRepository -> Int64 -> Int64 -> Text -> (Text -> IO ()) -> (DeployResult -> IO ()) -> IO (Either WebhookError (Maybe D.Targets))
runPublication cfg repo eventId generation input reportScope report = runExceptT $ do
  checkCheckout cfg repo
  pending <- lift $ withDb cfg $ \conn ->
    query conn
      "SELECT publication.provider_url, publication.provider_branch, publication.base_commit, publication.proposed_commit, publication.deploy_commit, publication.requested_generation, publication.targets::text, publication.generation = 0, (publication.generation > 0 AND event.generation > publication.generation) FROM provider_publication AS publication JOIN webhook_events AS event ON event.id = publication.event_id WHERE event.id = ?"
      (Only eventId)
  case pending of
    [] -> prepare >>= publish False
    [(url, branch, base, proposal, deployment, requested, rawTargets, registration, hasNewerDelivery)] -> do
      unless ((url, branch) == (repo.url, repo.branch)) $
        stop "The repository or branch settings changed while an update was pending. Restore the previous settings before resuming it."
      targets <- either (stop . ("Could not read the saved request in provider_publication. " <>)) pure $
        D.decodeRequest registration (BL.fromStrict (TE.encodeUtf8 rawTargets))
      case (deployment, requested) of
        (Just commit, Nothing) -> Just <$> deploy True commit targets
        (Nothing, Nothing) -> publish hasNewerDelivery (base, proposal, targets)
        (Just commit, Just store) | not registration -> do
          provider <- authority cfg
          current <- gitRoot ["rev-parse", "HEAD"]
          original <- if current == commit then pure Nothing else do
            requested <- deploymentInputs cfg commit
            active <- deploymentInputs cfg current
            (baseline,paths) <- transferredInputs targets requested active
            unless (store `elem` paths) $
              stop "The checkout has changed since this generation was requested. Check its original path in the completed move."
            _ <- withExceptT WebhookPlanError (ExceptT (Core.reassess provider input targets baseline active))
            pure (Just requested)
          Just <$> runDeployment provider commit (Just store) original targets
        _ -> stop "A generation was requested without a published deployment. Check the request in provider_publication before retrying."
    _ -> stop "Hostenv found conflicting records for the project update in the database table provider_publication. Check which commit reached the provider branch before resuming deployments."
  where
    root = cfg.appDataDir
    gitRoot = git cfg root
    target = branchRef repo.branch

    ancestor = isAncestor cfg
    prepare :: Publication (Text, Text, D.Targets)
    prepare = do
      (base, proposal, targets) <- prepareUpdate cfg repo ("Update provider project " <> input <> ".") $ \candidate -> do
        provider <- authority cfg
        let update = Access.deliveryUpdate cfg eventId generation input
            scoped = Core.withSources (Access.prepareSources cfg) update provider
        result <- operation (Core.proposal scoped (appWorkDir candidate) (Core.ProjectPush input))
        move <- placement provider candidate
        case cfg.appHandoffReservationFile of
          Nothing -> either (throwE . WebhookExternalRunnerRequired) pure (D.requireStationary move)
          Just _ -> pure ()
        pure result.targets
      lift $ withDb cfg $ \conn -> withTransaction conn $
        savePublication conn repo eventId generation base proposal targets
      pure (base, proposal, targets)

    handoffIfMoved provider base proposal targets = withProviderWorktree cfg proposal $ \candidate -> do
      move <- placement provider candidate
      case (cfg.appHandoffReservationFile, move) of
          (Just _, D.Move _ destination) -> do
            cancelled <- lift $ withDb cfg $ \conn ->
              query conn "SELECT id FROM webhook_events WHERE id = ? AND cancelled_destination = ?" (eventId, destination)
            when (cancelled == [Only eventId]) (throwE (WebhookMoveConfirmation destination))
            keys <- withExceptT WebhookPlanError (ExceptT (fleetHostKeysToApprove candidate))
            forM_ keys (throwE . WebhookWaitingForHostKeys)
            startMove cfg candidate provider base proposal (ProjectDelivery eventId generation) targets move
          _ -> either (throwE . WebhookExternalRunnerRequired) pure (D.requireStationary move)

    publish hasNewerDelivery (base, proposal, targets) = do
      provider <- authority cfg
      upstream <- fetchTarget cfg repo
      forward <- ancestor base upstream
      included <- ancestor proposal upstream
      decision <- either stop pure (D.publication targets base proposal upstream forward included hasNewerDelivery)
      case decision of
        D.Confirm -> do
          handoffIfMoved provider base proposal targets
          void (deploymentInputs cfg proposal)
          Just <$> recordAndDeploy base proposal targets
        D.Superseded -> pure Nothing
        D.Replan -> do
          lift $ withDb cfg $ \conn ->
            void (execute conn "DELETE FROM provider_publication WHERE event_id = ?" (Only eventId))
          lift (releaseProposal cfg proposal)
          stop "The provider branch changed while Hostenv was preparing the plan. Hostenv will prepare the project update again from the new commit."
        D.Push -> do
          handoffIfMoved provider base proposal targets
          void (gitRoot ["push", "--no-follow-tags", "--force-with-lease=" <> target <> ":" <> base, "--", "origin", proposal <> ":" <> target])
          confirmed <- fetchTarget cfg repo
          containsProposal <- ancestor proposal confirmed
          either stop pure (D.confirmPush proposal containsProposal)
          Just <$> recordAndDeploy base proposal targets

    recordAndDeploy base commit targets = do
      lift $ withDb cfg $ \conn -> withTransaction conn $ do
        -- A webhook that arrives during the push is queued. The worker
        -- can recognise it once the confirmed transition is recorded.
        recordProviderPush conn repo target base commit
        void (execute conn "UPDATE provider_publication SET deploy_commit = ? WHERE event_id = ?" (commit, eventId))
      deploy False commit targets

    transferredInputs targets original current = do
      moves <- lift $ withDb cfg $ \conn -> query conn
        "SELECT m.handoff_id,m.reviewed_commit,m.source_node,m.destination_node FROM provider_move m JOIN provider_handoff_destination d USING (handoff_id,reviewed_commit) WHERE d.owned AND d.retired" ()
      case (moves,cfg.appServiceProfile) of
        ([(key,revision,source,destination)],Just name) -> do
          let move = D.CompletedMove (D.Service name repo.url repo.branch) source destination
          baseline <- either stop pure (D.afterHandoff move targets original current)
          manifest <- withExceptT WebhookPlanError (Records.manifestFor cfg key revision)
          pure (baseline,Transfer.paths manifest)
        _ -> pure (original,[])

    deploy retrying commit targets = do
      headCommit <- gitRoot ["rev-parse", "HEAD"]
      provider <- authority cfg
      selected <- withExceptT WebhookPlanError (ExceptT (Core.acceptedRevision provider))
      let accepted = maybe headCommit id selected
      upToDate <- ancestor accepted headCommit
      pending <- ancestor accepted commit
      forward <- ancestor headCommit commit
      advanced <- ancestor commit headCommit
      selection <- either stop pure (D.deploymentRevision input accepted upToDate pending forward advanced)
      let revision = case selection of
            D.Proposed -> commit
            D.Reassess -> headCommit
      request <- if retrying || selection == D.Reassess then do
          requested <- deploymentInputs cfg commit
          current <- if revision == commit then pure requested else deploymentInputs cfg revision
          (baseline,_) <- transferredInputs targets requested current
          withExceptT WebhookPlanError (ExceptT (Core.reassess provider input targets baseline current))
        else pure targets
      when (selection == D.Proposed) $ do
        withExceptT WebhookPlanError (ExceptT (Core.captureBaseline provider))
        void (gitRoot ["merge", "--ff-only", revision])
        initialiseSubmodules cfg cfg.appDataDir
      -- An administrator can complete a published project request while
      -- the original notification is waiting for access or a retry.
      manual <- lift $ withDb cfg $ \conn -> query conn
        "SELECT TRUE FROM provider_attempt WHERE (provider_url,provider_branch,revision)=(?,?,?) AND request_id IS NOT NULL AND finished_at IS NOT NULL LIMIT 1"
        (repo.url,repo.branch,revision)
      remaining <- if manual == [Only True] then unfinished cfg revision Nothing Nothing request else pure (Just request)
      case remaining of
        Nothing -> lift (reportScope ("Confirmed by a deployment at " <> revision <> ".")) >> pure request
        Just scope -> runDeployment provider revision Nothing Nothing scope

    runDeployment provider revision requested original request = do
      lift (reportScope ("Provider revision " <> revision <> ". " <> deploymentScope request))
      lift (TIO.hPutStrLn stderr ("Provider revision " <> revision <> " for " <> input <> "."))
      result <- executeRequest (ProjectRevision eventId generation revision original) cfg cfg provider requested request `catchE` \failure -> do
        case failure of
          WebhookPlanError details -> do
            lift (report (DeployFailed input details))
            unless (request == D.PublishOnly) $ do
              keys <- withExceptT WebhookPlanError (ExceptT (projectHostKeysToApprove cfg request))
              forM_ keys (throwE . WebhookWaitingForHostKeys)
          _ -> pure ()
        throwE failure
      forM_ result.events $ \event -> case event of
        E.TargetConfirmed (E.Target node _) -> lift (report (DeploySucceeded node))
        _ -> pure ()
      pure result.targets

-- Always check the fetched branch, even for a retry of a saved generation.
-- A delayed delivery is not evidence of the current publisher.
branchPublisher :: AppConfig -> Bool -> Publication (CheckedBranch, Publisher.Publisher)
branchPublisher cfg fleet = do
  let repo = cfg.appRepository
  origin <- git cfg cfg.appDataDir ["remote", "get-url", "origin"]
  unless (origin == repo.url) (stop "Check the provider repository URL before resuming the queue.")
  -- A fleet delivery also refreshes the repository comparison. Reserve it
  -- before the lookup so even a failed fetch retires the previous result.
  checked@(CheckedBranch revision _) <- if fleet
    then withExceptT WebhookPlanError (ExceptT (checkForUpdates cfg Worker))
    else flip CheckedBranch (pure ()) <$> fetchTarget cfg repo
  publisher <- withProviderWorktree cfg revision $ \candidate -> do
    withExceptT (WebhookPlanError . E.problemText) (Access.fetchKeys cfg (appWorkDir candidate))
    withExceptT WebhookPlanError (Publisher.publisherAt (appWorkDir candidate))
  pure (checked,publisher)

-- After authority has reconciled a switch with a missing reply, a
-- DeploymentStarted event identifies the selected generation.
-- The original preparation may already have been released.
startedGeneration :: AppConfig -> Text -> Publication (Maybe FilePath)
startedGeneration cfg identifier = do
  rows <- lift $ withDb cfg $ \conn -> query conn
    "SELECT p.event::text FROM provider_attempt a JOIN provider_progress p ON p.attempt=a.id \
    \WHERE a.request_id=? AND p.event->>'tag'='DeploymentPlanned' AND EXISTS \
    \(SELECT FROM provider_progress e WHERE e.attempt=a.id AND e.event->>'tag'='DeploymentStarted') \
    \ORDER BY p.sequence DESC LIMIT 1" (Only identifier)
  case rows of
    [] -> pure Nothing
    [Only raw] | Just (E.DeploymentPlanned store _ _) <- A.decodeStrict' (TE.encodeUtf8 raw) -> pure (Just store)
    _ -> stop "Check the generation recorded for this request in provider_progress before retrying."

-- A second preparation may have the same output and different starting
-- inputs. Never use its link to publish an earlier accepted review.
checkAcceptedReview :: AppConfig -> Text -> Text -> Publication ()
checkAcceptedReview cfg identifier saved = do
  rows <- lift $ withDb cfg $ \conn -> query conn
    "SELECT inputs::text,expires_at IS NULL OR expires_at>statement_timestamp() \
    \FROM deployment.client_requests c JOIN deployment.accepted_preparations a USING(provider_id,operation_id) \
    \JOIN deployment.preparation_inputs r ON (r.provider_id,r.id)=(a.provider_id,a.preparation_id) \
    \WHERE c.provider_id=repository.provider() AND c.public_request_id=?" (Only identifier)
  let root = Records.checkoutRoot cfg
      expired = stop ("The starting inputs for " <> saved <> " have changed or expired. Run deploy --prepare-only and review the generation again.")
  case rows of
    [] -> pure ()
    [(raw, valid)] -> do
      linked <- withExceptT WebhookPlanError (Gen.storedPreparation root (T.unpack saved))
      case linked of
        Just (_,inputs) -> unless (valid && A.decodeStrict' (TE.encodeUtf8 raw) == Just inputs) expired
        Nothing -> do
          -- A worker can stop between selection and recording its result.
          selected <- withExceptT WebhookPlanError (Gen.current root)
          unless (fmap (T.pack . takeFileName) selected == Just saved) expired
    _ -> expired

runInteractive :: AppConfig -> Text -> Text -> Maybe FilePath -> Maybe Text -> V.Task -> (Text -> IO ()) -> Publication (Maybe Text)
runInteractive cfg identifier revision transferred pendingUpdate task send = do
  let repo = cfg.appRepository
      root = git cfg cfg.appDataDir
      output = E.Output send send (\event -> send (E.describeEvent event) >> pure (Right ()))
  checkCheckout cfg repo
  current <- root ["rev-parse","HEAD"]
  forward <- isAncestor cfg current revision
  unless (forward || transferred /= Nothing || pendingUpdate /= Nothing) (stop "The managed checkout is ahead of the requested provider revision. Review both branches.")
  let access = case task of
        V.Preview{} -> InspectProfile
        V.Update True _ -> InspectProfile
        _ -> RecoverProfile
  provider <- Core.withOutput output <$> loadProvider access cfg
  -- Include first deliveries received during activation. Their comparison
  -- starts at the managed revision before this request advanced the checkout.
  let preserveBaseline = lift $ withDb cfg $ \conn -> void $ execute conn
        "UPDATE provider_branch_deployment SET seen_commit=? WHERE (provider_url,provider_branch)=(?,?) AND seen_commit=''"
        (current,repo.url,repo.branch)
      review candidate mode request names = operation $
        Core.reviewHosted provider (appWorkDir candidate) mode request names (Just register)
      inspect candidate mode target = do
        copies <- cancelledMoves cfg
        let request = (Request.deployment (V.scope target)){Request.cancelledMoves = copies}
        review candidate mode (Just request) Nothing
      register review = do
        let saved = TE.decodeUtf8 (BL.toStrict (A.encode review))
        rows <- lift $ withDb cfg $ \conn -> query conn "SELECT deployment.prepare(?,?::jsonb)" (identifier,saved)
        case rows of
          [Only name] -> pure name
          _ -> throwE "Check the preparation history before requesting another generation."
  case task of
    V.Deploy (Just saved) target | Just store <- transferred -> do
      original@(D.Inputs plan _) <- deploymentInputs cfg revision
      targets <- either stop pure (D.resolveScope plan.environments (V.scope target))
      selected <- withExceptT WebhookPlanError (Gen.current (Records.checkoutRoot cfg)) >>=
        maybe (stop "Check the generation selected by the completed move before retrying.") pure
      latest <- withExceptT WebhookPlanError (Gen.storedPlan selected)
      either stop pure (D.checkPinnedScope targets plan latest)
      pending <- withExceptT WebhookPlanError (ExceptT (projectHostKeysToApprove cfg targets))
      forM_ pending (throwE . WebhookWaitingForHostKeys)
      Nothing <$ executeRequest (Interactive revision identifier send (Just saved) (Just original)) cfg cfg provider (Just store) targets
    V.Update False names -> do
      preserveBaseline
      (base,commit,rejected) <- case pendingUpdate of
        Just commit -> do
          failures <- lift $ withDb cfg $ \conn -> query conn
            "SELECT DISTINCT p.flake_input FROM deployment.project_update_results u JOIN repository.projects p ON (p.provider_id,p.id)=(u.provider_id,u.project_id) JOIN provider_attempt a ON a.attempt_id=u.attempt_id WHERE a.request_id=? AND u.outcome='failed'" (Only identifier)
          let rejected = [name | Only name <- failures]
          pure (revision,commit,if null rejected then Nothing else Just (Core.ProjectsRejected [] rejected))
        Nothing -> do
          prepareUpdate cfg repo "Update provider project revisions." $ \candidate -> do
            actual <- git candidate candidate.appDataDir ["rev-parse","HEAD"]
            unless (actual == revision) (stop "The provider branch advanced. Review the new revision before updating.")
            report@(Core.Report outcome _) <- lift (Core.reviewHosted provider (appWorkDir candidate) Gen.Export Nothing (Just names) Nothing)
            rejected <- case outcome of
              Core.Held problem@(Core.ProjectsRejected (_:_) _) -> pure (Just problem)
              _ -> operation (pure report) >> pure Nothing
            move <- placement provider candidate
            either (throwE . WebhookExternalRunnerRequired) pure (D.requireStationary move)
            pure rejected
      D.Inputs _ original <- deploymentInputs cfg base
      D.Inputs _ proposed <- deploymentInputs cfg commit
      let failed = case rejected of Just (Core.ProjectsRejected _ names) -> names; _ -> []
      lift $ withDb cfg $ \conn -> void (query conn "SELECT deployment.record_updates(?,?::jsonb,?::jsonb,?::jsonb)"
        (identifier,json original,json proposed,json failed) :: IO [Only Bool])
      when (commit /= base) $ do
        let target = branchRef repo.branch
        -- The webhook can arrive before Git replies. Record the proposed
        -- commit and its parent before the push so neither triggers deployment.
        lift $ withDb cfg $ \conn -> withTransaction conn $ do
          void (execute conn "UPDATE provider_request SET proposed_commit=? WHERE id=?" (commit,identifier))
          recordProviderPush conn repo target base commit
        tip <- fetchTarget cfg repo
        alreadyPublished <- isAncestor cfg commit tip
        unless (alreadyPublished || tip==base) $
          stop ("The provider branch advanced to " <> tip <> " without the proposed update " <> commit <> ". Review both commits before retrying.")
        push <- if alreadyPublished then pure (Right ()) else fmap (fmap (const ())) $ lift (gitResult cfg cfg.appDataDir ["push","--no-follow-tags","--force-with-lease=" <> target <> ":" <> base,"--","origin",commit <> ":" <> target])
        let uncertain failure = stop $ T.unlines
              [ either commandErrorText (const "") push
              , webhookErrorText failure
              , "Check whether " <> commit <> " reached " <> repo.branch <> " before retrying the update." ]
        (do confirmed <- fetchTarget cfg repo
            contains <- isAncestor cfg commit confirmed
            either stop pure (D.confirmPush commit contains)) `catchE` uncertain
        case push of
          Left err -> lift (send (commandErrorText err <> "\nThe fetched branch contains the proposed commit."))
          Right _ -> pure ()
        incorporated <- isAncestor cfg commit current
        unless incorporated (void (root ["merge","--ff-only",commit]))
        lift (releaseProposal cfg commit)
      lift (send ("Updated provider revision " <> commit))
      forM_ rejected (stop . Core.problemText)
      pure Nothing
    _ -> withProviderWorktree cfg revision $ \candidate -> case task of
      V.Prepare -> Nothing <$ review candidate Gen.Prepare Nothing Nothing
      V.Preview target -> Nothing <$ inspect candidate Gen.Preview target
      V.PrepareReview target -> do
        details <- inspect candidate Gen.Prepare target
        Just <$> either stop pure (Publisher.reviewedGeneration details)
      V.Update _ names -> Nothing <$ review candidate Gen.Preview Nothing (Just names)
      V.Deploy saved target -> do
        forM_ saved (checkAcceptedReview cfg identifier)
        plan <- lift (BL.readFile (appWorkDir candidate </> "generated/plan.json")) >>= either stop pure . D.readPlan
        targets <- either stop pure (D.resolveScope plan.environments (V.scope target))
        -- Check the requested names against the provider inventory before
        -- looking up a connection or inspecting a server.
        either stop pure (D.checkScope targets plan plan)
        move <- placement provider candidate
        pending <- withExceptT WebhookPlanError (ExceptT (projectHostKeysToApprove candidate targets))
        forM_ pending (throwE . WebhookWaitingForHostKeys)
        startMove cfg candidate provider current revision (OperatorRequest identifier saved) targets move
        -- A fresh identifier submitted after an attempt finished asks for a
        -- redeployment. Work already in flight at submission can satisfy it.
        started <- startedGeneration cfg identifier
        remaining <- unfinished cfg revision saved (Just identifier) targets
        case remaining of
          Nothing -> pure ()
          Just scope -> void (executeRequest (Interactive revision identifier send saved Nothing) cfg candidate provider started scope)
        preserveBaseline
        void (root ["merge","--ff-only",revision])
        initialiseSubmodules cfg cfg.appDataDir
        pure Nothing
