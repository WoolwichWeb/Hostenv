{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.Administration (Handler, AccessSetup(..), dispatch) where

import qualified Hostenv.Provider.Protocol.V1.Admin as P
import Hostenv.Provider.Records
import Control.Monad (void, when, forM_)
import Control.Monad.Trans.Except (runExceptT, throwE)
import Control.Monad.IO.Class (liftIO)
import Data.Maybe (isJust, listToMaybe)
import qualified Hostenv.Provider.RepositoryAccess as Access
import qualified Data.ByteString.Char8 as BSC
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Text (Text)
import qualified Data.Text as T
import Database.PostgreSQL.Simple (Only(..), query, execute, execute_)

import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), appWorkDir)
import Hostenv.Provider.DB (SessionInfo(..), User(..), loadProjects, withDb, withQueueSettings, repositoryChangesAllowed, queuePausedMessage)
import Hostenv.Provider.Gitlab (GitlabProject(..), loadUserProjects)
import Hostenv.Provider.HostKeys (Connection(..), DeploymentIdentity(..), Comparison(..), Monitor, allConnected, checkAccess, observedAccess, deploymentIdentity, generateDeploymentIdentity, resumeSshDeployments, trustHostKey)
import Hostenv.Provider.Fingerprint (reviewToken, validReview)
import Hostenv.Provider.Repo (withQueueChanges, withCheckoutLock)
import Hostenv.Provider.Project (PinnedProject(..), addProjectFlow, loadPinnedProjects, registerPinnedProject, replacementFor, setupProviderWebhook)
import Hostenv.Provider.RepositoryCheck (RepositoryStatus(..), Problem(..), CheckMode(Manual), reviewBranch, checkForUpdates)
import Hostenv.Provider.Migration (Change(..), ReviewedChange, reviewedChangeState, reviewedKeyState, prepareChange, publishChange, clearSetupError)


needsReview :: Access.Review -> Bool
needsReview r = any (\e -> (not (isJust e.grant) && not e.anonymous) || isJust e.problem) r.entries


type Handler = SessionInfo -> P.Action -> IO P.Observation
data AccessSetup = AccessSetup Monitor BSC.ByteString ReviewedChange

validId :: Text -> Bool
validId key = T.length key == 64 && T.all (\ch -> elem ch ("0123456789abcdef" :: String)) key

dispatch :: AppConfig -> Bool -> Maybe (ReviewedChange, IO ()) -> AccessSetup
         -> Maybe (ProviderRepository, IO (Either Text Bool)) -> Handler
dispatch cfg active migration (AccessSetup monitor secret job) setup sess command = case command of
  P.ListWorkstations -> P.Workstations <$> withDb cfg (\conn -> query conn
    "SELECT device,to_char(expires_at AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI UTC') FROM provider_workstation WHERE user_id=? AND expires_at>now() ORDER BY expires_at DESC"
    (Only owner))
  P.GrantWorkstation device | validId device -> changeWorkstation device (P.WorkstationGranted device)
    "INSERT INTO provider_workstation (device,user_id,expires_at) VALUES (?,?,now()+interval '30 days') ON CONFLICT (device) DO UPDATE SET user_id=excluded.user_id,expires_at=excluded.expires_at"
  P.RevokeWorkstation device | validId device -> changeWorkstation device (P.WorkstationRevoked device)
    "DELETE FROM provider_workstation WHERE device=? AND user_id=?"
  P.ConnectRepository | Just (repository,connect) <- setup -> do
    result <- connect
    case result of
      Left reason -> pure (P.ConnectionFailed (provider repository) reason)
      Right migrating -> do
        reviewed <- runExceptT (Access.review cfg sess (appWorkDir cfg) migrating)
        pure (P.ConnectedRepository (if migrating then P.MigrationRequired else P.Operational)
                (either (const True) needsReview reviewed))
  P.GetConnection -> pure (P.ConnectionState state)
  _ | isJust setup -> pure (P.ConnectionState state)
  P.GetMigration | Just (change,_) <- migration -> P.MigrationState <$> reviewedChangeState change
  P.PrepareMigration | Just (change,_) <- migration -> start change (prepareChange cfg TackMigration change)
  P.PublishMigration tree | Just (change,activate) <- migration ->
    start change (publishChange cfg TackMigration change activate tree)
  P.GetPermissions source -> permissionsFor source Nothing
  P.ChangePermissions source target version choice | maybe True validId target ->
    permissionsFor source (Just (target,version,choice))
  _ | not active -> pure (P.ConnectionState state)
  P.GetOverview mode -> P.Status <$> overview cfg sess monitor (mode == P.Cached) job
  P.GetServers mode saved -> do
    now <- floor <$> getPOSIXTime
    let receiptResult = case saved of
          Just (P.Receipt name queued proof)
            | validReview secret now sess.sessionId (receipt name queued) proof -> Just (P.KeySaved name queued)
          _ -> Nothing
    showKeys (if isJust receiptResult || mode == P.Cached then observedAccess else checkAccess) receiptResult
  P.CheckServers -> showKeys checkAccess (Just P.AccessChecked)
  P.PrepareDeploymentKey -> updateKeyChange Nothing
  P.PublishDeploymentKey tree -> updateKeyChange (Just tree)
  P.RetryConnections -> updateServers $ do
    resumed <- resumeSshDeployments cfg monitor Nothing
    pure $ case resumed of
      Right [] -> Left "No waiting deployment is ready. Check the servers awaiting approval."
      _ -> fmap P.Retried resumed
  P.GenerateDeploymentKey -> updateServers $
    fmap (fmap (const P.IdentityGenerated)) (generateDeploymentIdentity cfg)
  P.TrustHostKey server token fingerprint comparison -> updateServers $ do
    let verified = case comparison of
          P.ComparedManually -> ManualConfirmation
          P.Console value -> ConsoleFingerprint value
    approved <- trustHostKey cfg secret sess.sessionId server token fingerprint verified
    case approved of
      Left err -> pure (Left err)
      Right target -> do
        resumed <- resumeSshDeployments cfg monitor (Just target)
        pure $ case resumed of
          Left reason -> Left ("Hostenv saved the host key for " <> target.node <>
            " but couldn’t retry waiting deployments. Check Deployments. " <> reason)
          Right jobs -> Right (P.KeySaved target.node (not (null jobs)))
  P.GetRegistration name -> do
    pins <- loadPinnedProjects cfg
    case pins of
      Left msg -> pure (P.Unavailable msg)
      Right projects -> case [(pin.pinName, repo) | pin <- projects, pin.pinName == name, Just repo <- [pin.pinGitlabRepository]] of
        [(pin, repo)] -> P.Registration pin repo <$> replacementFor cfg sess pin repo
        _ -> pure (P.Unavailable "No GitLab project is available for this pin. Review the current pins.")
  P.RegisterProject pin host repo replacement ->
    either P.Unavailable P.ProjectRegistered <$> registerPinnedProject cfg sess pin (host, repo) replacement
  P.ListProjects -> do
    result <- loadUserProjects cfg sess
    case result of
      Left msg -> pure (P.Unavailable msg)
      Right repos -> do
        review <- runExceptT (Access.review cfg sess (appWorkDir cfg) False)
        pure $ case review of
          Left reason -> P.Rejected reason
          Right current -> P.Repositories current.version [P.GitlabProject r.glProjectId r.glProjectPath | r <- repos]
  P.AddProject repo org project branch approval ->
    either P.ProjectRejected P.ProjectRegistered <$> addProjectFlow cfg sess repo org project branch approval
  P.CheckRepository -> do
    _ <- checkForUpdates cfg Manual
    (_, current) <- deploymentIdentity cfg >>= reviewedKeyState cfg job
    pure (P.RepositoryChecked (case current.problem of Just PermissionRequired{} -> True; _ -> False))
  P.ResumeRequest key ->
    retry $ \conn -> execute conn "UPDATE provider_request SET pause=NULL WHERE id=? AND pause IS NOT NULL" (Only key)
  P.RetryProvider -> retry retryProvider
  P.RetryProjects -> retry retryProjects
  P.RetryMove eventId generation -> do
    result <- withQueueSettings cfg $ \conn ->
      execute conn
        "UPDATE webhook_events SET cancelled_destination = NULL, move_review_generation = NULL, available_at = now() \
        \WHERE id = ? AND generation = ? AND move_review_generation = generation"
        (eventId, generation)
    pure $ case result of
      Right 1 -> P.QueueUpdated
      Right _ -> P.Rejected "The saved push changed. Review the latest move on Deployments."
      Left msg -> P.Rejected msg
  P.DismissNotice eventId generation -> do
    result <- withQueueSettings cfg $ \conn ->
      execute conn "DELETE FROM provider_project_manual_notice WHERE event_id = ? AND generation = ?" (eventId, generation)
    pure (either P.Rejected (const P.QueueUpdated) result)
  P.EnableWebhook -> either P.Rejected (const P.QueueUpdated) <$> setupProviderWebhook cfg sess cfg.appRepository
  _ -> pure (P.Rejected "This operation is unavailable. Check the provider setup and review the request again.")
  where
    owner = sess.sessionUser.userId
    changeWorkstation device success sql = do
      result <- withQueueSettings cfg $ \conn -> void (execute conn sql (device,owner))
      pure (either P.Rejected (const success) result)
    state | Just (repo,_) <- setup = P.Disconnected (provider repo)
          | not active = P.MigrationRequired
          | otherwise = P.Operational
    start change operation = do
      started <- operation
      if started then pure P.MigrationStarted else P.MigrationChanged <$> reviewedChangeState change
    permissionsFor source decision
      | (source == P.MigrationInputs) /= not active = pure (P.ConnectionState state)
      | otherwise = repositoryAccess cfg sess (if active then Nothing else migration) source decision
    receipt name queued = "saved:" <> (if queued then "yes" else "no") <> ":" <> name
    updateServers operation = do
      result <- withQueueChanges cfg operation
      case result of
        Left err -> showKeys checkAccess (Just (P.AccessFailed err))
        Right (P.KeySaved name queued) -> do
          now <- floor <$> getPOSIXTime
          let proof = reviewToken secret now sess.sessionId (receipt name queued)
          pure (P.Trusted (P.Receipt name queued proof))
        Right msg -> showKeys observedAccess (Just msg)
    updateKeyChange tree = do
      identity <- deploymentIdentity cfg
      case identity of
        Right (ManagedIdentity key) -> do
          started <- case tree of
            Nothing -> prepareChange cfg (DeploymentKey key) job
            Just reviewed -> do
              _ <- reviewedKeyState cfg job identity
              publishChange cfg (DeploymentKey key) job (pure ()) reviewed
          if started
            then pure P.KeyPublicationStarted
            else showKeys observedAccess (Just (P.AccessFailed "The deployment key preview is no longer ready. Review its current status."))
        _ -> showKeys observedAccess (Just (P.AccessFailed "A managed deployment key is required to prepare this change."))
    showKeys inspect message = do
      access <- inspect cfg monitor
      case access of
        Right result | allConnected result -> clearSetupError cfg job
        _ -> pure ()
      identity <- deploymentIdentity cfg
      (change, repository) <- reviewedKeyState cfg job identity
      now <- floor <$> getPOSIXTime
      let sign = reviewToken secret now sess.sessionId
      pure (P.ServerState message (serverAccess sign <$> access) (deploymentKey <$> identity)
                            change (configuration repository))

    -- A provider failure can clear or appear while a project retry is
    -- open. Never switch the reviewed scope when the form is submitted.
    retryProvider conn = execute conn
      "UPDATE provider_branch_deployment SET retry_at = now(), waiting_for_cleanup = false, access_scope = NULL WHERE (provider_url, provider_branch) = (?, ?) AND (waiting_for_cleanup OR retry_at > now())"
      (cfg.appRepository.url, cfg.appRepository.branch)
    retryProjects conn = execute_ conn
      "UPDATE webhook_events SET available_at = now(), waiting_for_cleanup = false, waiting_for_access = false, access_scope = NULL WHERE failure IS NOT NULL AND (waiting_for_cleanup OR (available_at > now() AND NOT waiting_for_host_key))"
    retry update = do
      result <- withQueueSettings cfg update
      case result of
        Right changed | changed > 0 -> pure P.QueueUpdated
        Right _ -> pure (P.Rejected "These deployments are no longer waiting for a retry. Check the current queue on Deployments.")
        Left msg -> pure (P.Rejected msg)

repositoryAccess :: AppConfig -> SessionInfo -> Maybe (ReviewedChange, IO ()) -> P.Source
                 -> Maybe (Maybe Text,Text,P.PermissionChange) -> IO P.Observation
repositoryAccess cfg sess migration source decision = case decision of
  Nothing -> report []
  Just (target,version,choice) -> do
    let (selected,remove) = case choice of
          P.Recheck key -> ([key],Nothing)
          P.Allow keys -> (keys,Nothing)
          P.Remove key -> ([],Just key)
        -- Pending approvals store the source and scope for the retry worker.
        mode | migrating = "?migration"
             | setup = "?setup"
             | Just key <- target = (if branch then "?branch&" else "?") <> "scope=" <> key
             | branch = "?branch"
             | otherwise = ""
    result <- withCheckoutLock cfg $ runExceptT $ do
      allowed <- liftIO (withDb cfg repositoryChangesAllowed)
      when (not allowed) (throwE queuePausedMessage)
      current <- inspect
      saved <- Access.submit cfg sess current mode version selected remove
      let uses Access.Review{Access.entries=entries} =
            [Access.scope e.repo e.use | e <- entries, not e.anonymous, e.grant == Nothing]
          repeatCheck = not migrating && not (null saved.restored)
      next <- liftIO $ runExceptT $ if not repeatCheck || not (null saved.errors)
        then pure (P.PermissionsChanged [] Nothing)
        else do
          updated <- inspect
          let incomplete = [key | e <- updated.entries, isJust e.problem, isJust e.grant,
                                  let key = Access.scope e.repo e.use, setup || elem key saved.restored]
          pure (P.PermissionsChanged (filter (`notElem` uses current) (uses updated)) (listToMaybe incomplete))
      pure (repeatCheck,saved.errors,next)
    -- Discovery can fail after the grant has been saved.
    when (case result of Right (check,_,_) -> check; _ -> False) $
      void (checkForUpdates cfg Manual)
    case result of
      Left reason -> report [reason]
      Right (_,_,Left reason) -> pure (P.DiscoveryFailed reason)
      Right (_,[],Right next) -> do
        forM_ migration $ \(change,_) -> void (prepareChange cfg TackMigration change)
        pure next
      Right (check,errors,_) -> report (["Hostenv saved the permissions it could confirm." | check] <> errors)
  where
    migrating = isJust migration
    setup = source == P.InitialInputs
    branch = source == P.Branch
    inspect | branch = reviewBranch cfg (\dir -> Access.review cfg sess dir False)
            | otherwise = Access.review cfg sess (appWorkDir cfg) migrating
    report errors = do
      result <- runExceptT inspect
      (projects,impact) <- withDb cfg $ \db -> (,) <$> loadProjects db <*> approvalImpact db
      pure (P.Permissions (projectsFor projects) impact (permissions <$> result) errors)
