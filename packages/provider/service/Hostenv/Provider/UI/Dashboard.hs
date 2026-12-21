{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.UI.Dashboard (Destination(..), DeploymentDecision(..), dashboard) where

import Control.Monad (forM_, unless, when)
import Control.Monad.Trans.Except (runExceptT)
import Data.Int (Int64)
import Data.List (nubBy)
import Data.Maybe (isJust, isNothing)
import Data.Text (Text)
import qualified Data.Text as T
import Database.PostgreSQL.Simple (FromRow, query, query_)
import Database.PostgreSQL.Simple.Types (Only(..), (:.)(..))
import GHC.Generics (Generic)
import Lucid
import Lucid.Base (makeAttribute)

import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), appWorkDir, uiPath)
import Hostenv.Provider.DB (SessionInfo(..), User(..), loadProjects, queueIsOpen, repositoryChangesAllowed, withDb)
import Hostenv.Provider.Handoff (MoveStatus(..), sourceHandoffStatus)
import Hostenv.Provider.HostKeys (Access(..), Connection(..), Monitor, NodeTrust(..), Server(..), Waiting(..), deploymentIdentity, projectAccess, serverId)
import Hostenv.Provider.Migration (ReviewedChange, reviewedKeyState)
import qualified Hostenv.Provider.Queue as Requests
import Hostenv.Provider.Publication (publicationStatus, recentProgress)
import Hostenv.Provider.RepositoryAccess (Review(..), Entry(..), Grant(..), scope, summary)
import Hostenv.Provider.RepositoryCheck (RepositoryStatus(..), Comparison(..), Inputs(..), Result(..), Problem(..))
import Hostenv.Provider.Service (cleanupStatus, externalRunnerStatus, recoveryStatus)
import Hostenv.Provider.Sources (Use(..), address, host)
import Hostenv.Provider.UI.Layout (adminPage)
import Hostenv.Provider.UI.Permissions (needsSignIn, projectSummary)
import Hostenv.Provider.UI.Repository (RepositoryView(..), configurationAction, repositoryPanel)
import Hostenv.Provider.WebhookHost (pendingWebhookUpdates)

data Destination = Projects | Deployments | ReviewDeployment DeploymentDecision | ConfigurationResult deriving Eq

data DeploymentDecision = AutomaticDeployments | RetryDeployment | RetryMove Int64 | DismissNotice Int64 Int64
  deriving Eq

data Deployment = Deployment
  { status :: Text, revision :: Text, output :: Text
  , retry :: Bool, permission :: Maybe Text, badPin :: Bool, scheduled :: Maybe Text
  } deriving Generic

instance FromRow Deployment

data Queue = Queue
  { fleet :: [Deployment], lastDeployed :: Maybe Text, projects :: [Deployment]
  , notices :: [(Int64, Int64, Text)], moves :: [(Int64, Int64, Text, Text)] }

loadQueue :: AppConfig -> IO Queue
loadQueue cfg = withDb cfg $ \conn -> do
  let repo = cfg.appRepository
  -- Source failures wait indefinitely. A scope (including the empty scope
  -- for a joint review) identifies a permission request. Other source
  -- failures need a corrected pin. A retry clears the hold.
  branch <- query conn
    "SELECT status, COALESCE(attempted_commit, deployed_commit, seen_commit), details, \
    \(waiting_for_cleanup OR COALESCE(retry_at > now(), false)), \
    \CASE WHEN retry_at='infinity' THEN access_scope END, \
    \COALESCE(retry_at='infinity' AND access_scope IS NULL, false), \
    \CASE WHEN isfinite(retry_at) THEN to_char(retry_at AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI:SS UTC') END, deployed_commit \
    \FROM provider_branch_deployment WHERE (provider_url, provider_branch) = (?, ?)"
    (repo.url, repo.branch)
  -- The worker can clear a temporary error while retaining the last deployment.
  let fleet = [job | job :. _ <- branch, not (T.null job.status)]
      deployed = case branch of
        [_ :. Only revision] -> revision
        _ -> Nothing
  -- A later push can share the active event ID. Show it as queued until
  -- the worker starts its generation. A failure already describes its job.
  projects <- query_ conn
    "SELECT status, '', details, retry, scope, bad_pin, scheduled FROM (\
    \ SELECT e.id, COALESCE(e.failure, 'Project ' || p.org || '/' || p.project || \
    \   CASE WHEN e.waiting_for_host_key THEN ' is waiting for SSH access.' ELSE ' is queued.' END) AS status, \
    \ COALESCE(e.failure_details, '') AS details, e.failure IS NOT NULL AND (e.waiting_for_cleanup OR (e.available_at > now() AND NOT e.waiting_for_host_key)) AS retry, \
    \ CASE WHEN e.waiting_for_access THEN COALESCE(e.access_scope, '') END AS scope, \
    \ e.failure IS NOT NULL AND e.available_at='infinity' AND NOT (e.waiting_for_access OR e.waiting_for_host_key OR e.waiting_for_cleanup) AS bad_pin, \
    \ CASE WHEN e.failure IS NOT NULL AND isfinite(e.available_at) AND NOT (e.waiting_for_host_key OR e.waiting_for_cleanup OR e.waiting_for_access) \
    \ THEN to_char(e.available_at AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI:SS UTC') END AS scheduled \
    \ FROM webhook_events e JOIN projects p ON p.id = e.project_id \
    \ WHERE e.failure IS NOT NULL OR (e.move_review_generation IS DISTINCT FROM e.generation AND NOT EXISTS \
    \ (SELECT FROM provider_project_deployment d WHERE d.event_id=e.id AND (d.generation IS NULL OR d.generation=e.generation))) \
    \ UNION ALL SELECT NULL, status, details, false, NULL, false, NULL FROM provider_project_deployment AS deployment \
    \ WHERE NOT EXISTS (SELECT FROM webhook_events WHERE id = deployment.event_id AND failure IS NOT NULL)\
    \) AS jobs ORDER BY id NULLS LAST"
  notices <- query_ conn "SELECT event_id, generation, details FROM provider_project_manual_notice ORDER BY event_id DESC, generation DESC"
  moves <- query_ conn
    "SELECT e.id, e.generation, p.org || '/' || p.project, e.cancelled_destination FROM webhook_events e \
    \JOIN projects p ON p.id = e.project_id WHERE e.generation = e.move_review_generation AND e.cancelled_destination IS NOT NULL"
  pure (Queue fleet deployed (map separateOutput projects) notices moves)
  where
    -- A scheduled retry can include the original command output after
    -- its summary. Keep that output in the deployment details.
    separateOutput :: Deployment -> Deployment
    separateOutput d = case T.breakOn "\n" d.status of
      (_, "") -> d
      (message, rest) -> d{status=message, output=T.strip (rest <> "\n" <> d.output)}

dashboard :: AppConfig -> SessionInfo -> Monitor -> ReviewedChange -> Destination -> Maybe Text -> IO (Html ())
dashboard cfg sess monitor job screen receipt = do
  access <- projectAccess cfg monitor
  open <- either (const (queueIsOpen cfg)) (pure . (.queueOpen)) access
  handoff <- sourceHandoffStatus cfg
  receiving <- if open then pure False else withDb cfg repositoryChangesAllowed
  updates <- pendingWebhookUpdates cfg
  (_, repository) <- deploymentIdentity cfg >>= reviewedKeyState cfg job
  queue <- loadQueue cfg
  let csrf = sess.sessionCsrf
      servers = serverIssues cfg screen access
      problems = moveNotice screen open handoff . (handoffAccess <>)
      handoffAccess = [row "Review repository access on this server"
        "Deployments stay paused until Hostenv can read both revisions and finish the move."
        (div_ [class_ "actions"] $ do
          link cfg "/repository-access" "Review the move commit"
          link cfg "/repository-access?branch" "Review the latest branch")
        | receiving, Just (Stalled _) <- [handoff]]
      notice :: [Entry] -> Html ()
      notice pins = forM_ receipt $ \key -> case
        [e | e <- pins, scope e.repo e.use == key, Just g <- [e.grant], isJust g.checked, isNothing g.failure] of
        [e] -> p_ [class_ "check-result", role_ "status"] $
          toHtml ("Hostenv can read " <> address e.repo <> ". Automatic updates are unchanged.")
        _ -> p_ [class_ "panel"] $ do
          "Review the current access for this repository. "
          link cfg "/repository-access" "View permissions"
  case screen of
    ReviewDeployment decision -> pure $ deploymentReview cfg csrf open repository queue decision
    Deployments -> do
      publication <- publicationStatus cfg
      progress <- recentProgress cfg
      requests <- Requests.summary cfg
      holds <- withDb cfg $ \conn -> query_ conn "SELECT id,pause FROM provider_request WHERE pause IS NOT NULL"
      pins <- if isNothing receipt then pure [] else either (const []) (.entries) <$> runExceptT (summary cfg sess (appWorkDir cfg))
      pure $ adminPage cfg "/deployments" "Deployments" $ do
        h1_ "Deployments"
        notice pins
        problems servers
        forM_ holds $ \(key,reason) -> section_ [class_ "panel"] $ do
          h2_ "Deployments paused"
          p_ $ toHtml ("Request " <> key <> " · " <> reason :: Text)
          if reason == cleanupStatus then do
            p_ "Check which copy of the service is abandoned and remove it before resuming the queue."
            a_ [href_ "https://gitlab.com/woolwichweb/hostenv/-/blob/main/docs/provider-service-reference.md#recover-a-provider-service-handoff"] "Review the service move"
          else p_ "Restore the missing generation on the provider server before resuming the queue."
          when open $ form_ [method_ "post", action_ (uiPath cfg "/deployment")] $ do
            p_ "Resuming allows queued deployments to proceed. Submit the failed request again if it is still needed."
            input_ [type_ "hidden", name_ "csrf", value_ csrf]
            input_ [type_ "hidden", name_ "request", value_ key]
            button_ [type_ "submit", name_ "action", value_ "resume"] "Resume deployments"
        deploymentPanel cfg open progress publication updates repository queue
        unless (null requests) $ section_ [class_ "panel"] $ do
          h2_ "Recent requests"
          forM_ requests (p_ . toHtml)
    _ -> do
      projects <- withDb cfg loadProjects
      inventory <- runExceptT (summary cfg sess (appWorkDir cfg))
      let pins = either (const []) (.entries) inventory
          -- A newer provider branch can need a repository outside the
          -- current checkout. Only confirm a checked provider grant.
          granted = do
            key <- receipt
            review <- either (const Nothing) Just inventory
            case [address e.repo | e <- review.entries <> review.obsolete, e.use == Provider,
                   scope e.repo Provider == key, Just g <- [e.grant], isJust g.checked, isNothing g.failure] of
              [name] -> Just name
              _ -> Nothing
          config = case repository.problem of
            Just (PermissionRequired _ key why) -> Just (key, why)
            _ -> Nothing
          otherActions = queueIssues cfg queue pins config
                    <> [row "GitLab notifications need a new address" "Keep the old addresses working until GitLab has the new ones."
                            (link cfg "/deployments#webhooks" "Review addresses") | not (null updates)]
      pure $ case (screen, repository.result) of
        (ConfigurationResult, Latest comparison) | isJust comparison.inputs.publicKey ->
          adminPage cfg "/host-keys" "Server configuration checked" $ do
            p_ [class_ "eyebrow"] "Server configuration"
            h1_ "Server configuration checked"
            repositoryPanel cfg csrf (CheckResult granted) access repository
            problems (servers <> otherActions)
            link cfg "/" "Back to projects"
        _ -> adminPage cfg "/" "Projects" $ do
          div_ [class_ "header"] $ do
            div_ [class_ "state"] $ do
              h1_ "Projects"
              span_ [class_ "note"] (toHtml ("@" <> sess.sessionUser.userUsername))
            when open $ a_ [class_ "btn", href_ (uiPath cfg "/add-project")] "Add project from GitLab"
            a_ [href_ "/api/v1/projects"] "Prepare and deploy a generation"
            a_ [href_ "/api/v1/authorise"] "Workstation access"
          notice pins
          let inventoryIssue = [row "Hostenv couldn’t list the projects" reason
                                  (link cfg "/repository-access?branch" "Check the branch again") | Left reason <- [inventory]]
          problems (servers <> otherActions <> inventoryIssue)
          forM_ inventory (projectSummary cfg projects)
          repositoryPanel cfg csrf ProjectOverview access repository

link :: AppConfig -> Text -> Text -> Html ()
link cfg path label = a_ [href_ (uiPath cfg path)] (toHtml label)

attention :: Bool -> [Html ()] -> Html ()
attention _ [] = pure ()
attention separate issues = section_ [class_ "panel warning attention", makeAttribute "aria-labelledby" "attention-heading"] $ do
  h2_ [id_ "attention-heading"] $ case length issues of
    1 | separate -> "One separate issue remains"
      | otherwise -> "One issue needs your attention"
    n -> toHtml (T.pack (show n) <> if separate then " separate issues remain" else " issues need your attention")
  let (urgent,others) = splitAt 3 issues
  sequence_ urgent
  unless (null others) $ details_ $ do
    summary_ (toHtml ("Show remaining issues (" <> T.pack (show (length others)) <> ")"))
    sequence_ others

row :: Text -> Text -> Html () -> Html ()
row title explanation action = div_ [class_ "row"] $ do
  div_ $ do
    h3_ (toHtml title)
    unless (T.null explanation) (p_ (toHtml explanation))
  action

moveNotice :: Destination -> Bool -> Maybe MoveStatus -> [Html ()] -> Html ()
moveNotice screen open handoff issues = case handoff of
  Just (Stalled message) -> attention separate $
    row "The provider service move needs attention" hold (details message) : issues
  Just (Moving message) -> do
    section_ [class_ "panel"] $ do
      h2_ "The provider service is moving"
      unless open $ p_ (toHtml hold)
      details message
    attention separate issues
  Just (Finished message) -> do
    attention separate issues
    details_ [class_ "panel"] $ do
      summary_ "Recent service move"
      p_ (toHtml message)
      recovery
  Nothing | open -> attention separate issues
          | otherwise -> attention separate (row "The provider service is moving" hold recovery : issues)
  where
    separate = screen == ConfigurationResult
    hold = "Deployments are paused while the provider service moves."
    details :: Text -> Html ()
    details message = details_ $ do
      summary_ "Move details and recovery"
      p_ (toHtml message)
      recovery
    recovery = a_ [href_ "https://gitlab.com/woolwichweb/hostenv/-/blob/main/docs/provider-service-reference.md#recover-a-provider-service-handoff"] "Recover a move that has stalled"

serverIssues :: AppConfig -> Destination -> Either Text Access -> [Html ()]
serverIssues cfg screen access = case access of
  Left _ -> [row "Hostenv couldn’t check server access" "" setup]
  Right snapshot ->
    let changed = [s | s <- snapshot.servers, NeedsReview True <- [s.trust],
                       screen /= Deployments || any (elem s.connection . (.required)) snapshot.waiting]
        affected = [j | j <- snapshot.waiting, any (\s -> s.connection `elem` j.required) changed]
        impact = case length affected of
          0 -> ""
          1 -> "One deployment is on hold. "
          n -> T.pack (show n) <> " deployments are on hold. "
        review :: Server -> Html ()
        review s = link cfg ("/host-keys#" <> serverId s) ("Review key for " <> s.connection.node <>
          if length (filter (\t -> t.connection.node == s.connection.node) changed) > 1 then " · " <> s.address else "")
        identities = case changed of
          [] -> []
          [s] -> [row ("Server sign-in paused for " <> s.connection.node)
                    (impact <> "Check why the server’s SSH key changed before reconnecting.") (review s)]
          _ -> [row "Server sign-in paused after key changes" (impact <> "Confirm each new key with the server owner.") $ details_ $ do
                  summary_ (toHtml ("Review " <> T.pack (show (length changed)) <> " servers"))
                  forM_ changed (p_ . review)]
    in identities <> [row "Deployment is waiting for server access" "" setup |
                        any (\j -> all (\a -> a.event /= j.event) affected) snapshot.waiting]
  where
    setup = link cfg "/host-keys" "Set up deployment access"

-- One connection can have several grants. A single grant can in turn
-- block both a deployment and the server configuration check.
queueIssues :: AppConfig -> Queue -> [Entry] -> Maybe (Text,Text) -> [Html ()]
queueIssues cfg queue entries config =
  [div_ [class_ "row", id_ "configuration-issue"] $ do
    configurationAction cfg False key why
    waiting [key] "this permission"
    | Just (key,why) <- [config], key `notElem` linked]
  <> [div_ ([class_ "row"] <> [id_ "configuration-issue" | checking]) $ do
        div_ $ do
          h3_ $ toHtml ("Sign in again as " <> g.username <> " on " <> host e.repo)
          when checking $ p_ "Hostenv couldn’t check the server configuration."
          waiting uses "this account"
          p_ "Review the affected repositories before reconnecting."
        link cfg ("/repository-access?connection=" <> T.pack (show g.connection)) "Review connection"
      | (e,g) <- nubBy (\(_,a) (_,b) -> a.connection == b.connection) connections
      , let uses = [scope x.repo x.use | (x,y) <- connections, y.connection == g.connection]
      , let checking = maybe False (\(key,_) -> key `elem` uses) config]
  <> [row d.status (T.takeWhile (/= '\n') d.output)
        (permissionLink cfg False d.permission) | d <- pending]
  <> [row cleanupStatus "Deployments are paused until the abandoned copy has been removed." review | any (kind cleanupStatus) jobs]
  <> [row recoveryStatus "Restore the missing provider generation before retrying." review | any (kind recoveryStatus) jobs]
  <> [row "The provider settings need a correction" "Check the revision before retrying the deployment." review | any (.badPin) jobs]
  <> [row "A saved push would repeat a cancelled move" "Review the proposed destination." review | not (null queue.moves)]
  <> [row externalRunnerStatus "Review the affected changes before deploying." review | not (null queue.notices)]
  where
    jobs = queue.fleet <> queue.projects
    connections = [(e,g) | e <- entries, Just g <- [e.grant], needsSignIn g]
    linked = [scope e.repo e.use | (e,_) <- connections]
    waiting :: [Text] -> Text -> Html ()
    waiting uses reason = case length [d | d <- jobs, Just key <- [d.permission], key `elem` uses] of
      0 -> pure ()
      1 -> p_ (toHtml ("One deployment is waiting for " <> reason <> "."))
      n -> p_ (toHtml (T.pack (show n) <> " deployments are waiting for " <> reason <> "."))
    pending = nubBy (\a b -> isJust a.permission && a.permission == b.permission)
      [d | d <- jobs, isJust d.permission, d.permission /= (fst <$> config) || isNothing config,
        maybe True (`notElem` linked) d.permission]
    kind :: Text -> Deployment -> Bool
    kind title d = title `T.isPrefixOf` d.status
    review = link cfg "/deployments#deployment-status" "Review deployment"

permissionLink :: AppConfig -> Bool -> Maybe Text -> Html ()
permissionLink cfg deployments key = case key of
  Just target | not (T.null target) ->
    link cfg ("/repository-access?branch&scope=" <> target <> if deployments then "&deployments" else "") "Review repository access"
  _ -> link cfg "/repository-access?branch" "Review all repositories"

deploymentPanel :: AppConfig -> Bool -> [Text] -> Maybe Text -> [(Text, Text, Maybe Text, Maybe Text)] -> RepositoryStatus -> Queue -> Html ()
deploymentPanel cfg open progress publication webhookUpdates repository queue = do
  section_ [class_ "panel", id_ "deployment-status"] $ do
    h2_ "Deployment status"
    forM_ publication (p_ . toHtml)
    -- A successful sign-in or a matching checkout cannot confirm deployment.
    case repository.result of
      Latest comparison -> do
        p_ [class_ "note"] $ toHtml cfg.appRepository.projectPath >> " · Branch " >> toHtml comparison.inputs.branch
        p_ $ case queue.lastDeployed of
          Nothing -> "Hostenv has no record of a successful server deployment from this branch."
          Just revision | revision == comparison.remote ->
            "The last successful server deployment used the revision Hostenv checked on GitLab."
          Just _ -> "The last successful server deployment used a different revision from the one Hostenv checked on GitLab."
        link cfg "/host-keys#repository" "View server configuration"
      _ -> when (null jobs && isNothing publication && null queue.moves && null queue.notices) $
        p_ "No deployment result has been recorded yet."
    forM_ jobs $ \d -> div_ [class_ "row"] $ div_ $ do
      deploymentStatus d
      when open $ forM_ d.scheduled $ \date ->
        p_ [class_ "note"] $ toHtml ("Next attempt scheduled for " <> date <> ".")
    forM_ queue.moves $ \(eventId, _, name, node) -> do
      p_ $ toHtml ("The saved pushes for " <> name <> " would move the provider service to " <> node <>
        " again. Check the deployment plan and clear any abandoned copy on that server before retrying.")
      when open $ link cfg ("/deployments?move=" <> T.pack (show eventId)) "Retry move…"
    forM_ queue.notices $ \(eventId, generation, details) -> do
      deploymentStatus (Deployment externalRunnerStatus "" details False Nothing False Nothing)
      when open $ link cfg ("/deployments?notice=" <> T.pack (show eventId) <> "&generation=" <> T.pack (show generation)) "Dismiss notice…"
    when (open && any (.retry) jobs) $
      link cfg "/deployments?retry" "Retry deployment…"
    unless (null progress) $ details_ $ do
      summary_ "Recent deployment events"
      pre_ (toHtml (T.unlines progress))
  section_ [class_ "panel", id_ "webhooks"] $ do
    h2_ "Automatic deployments"
    unless (null webhookUpdates) $ do
      h3_ "Webhooks awaiting an address update"
      p_ "Keep the old addresses working so GitLab can still send push notifications."
      ul_ $ forM_ webhookUpdates $ \(repo, address', owner, failure) -> li_ $ do
        strong_ (toHtml repo)
        " · Webhook address "
        code_ (toHtml address')
        forM_ owner $ \username -> do
          " · Connected GitLab account "
          toHtml username
        forM_ failure (p_ . toHtml)
      a_ [href_ "https://gitlab.com/woolwichweb/hostenv/-/blob/main/docs/provider-service-reference.md#change-the-service-hostname"] "Change the service hostname"
    p_ (if repository.automatic then "Automatic deployments are enabled." else "Automatic deployments are off.")
    when open $ do
      link cfg "/deployments?automatic" "Manage automatic deployments"
  where
    jobs = queue.fleet <> queue.projects
    deploymentStatus :: Deployment -> Html ()
    deploymentStatus (Deployment status revision details _ target badPin _)
      | recoveryStatus `T.isPrefixOf` status = do
          strong_ title
          p_ "Deployments are paused. Restore the missing generation on the provider server before selecting Retry deployment."
          a_ [href_ "https://gitlab.com/woolwichweb/hostenv/-/blob/main/docs/provider-reference.md#recover-a-provider"] "Review recovery instructions"
          deploymentDetails details
      | cleanupStatus `T.isPrefixOf` status = do
          strong_ title
          p_ "Deployments are paused. Confirm which copy is abandoned and remove it before selecting Retry deployment."
          a_ [href_ "https://gitlab.com/woolwichweb/hostenv/-/blob/main/docs/provider-service-reference.md#recover-a-provider-service-handoff"] "Review recovery instructions"
          deploymentDetails details
      | badPin = do
          strong_ title
          p_ (toHtml (T.takeWhile (/= '\n') details))
          p_ "Check the revision in the affected repository. Correct the provider pin or the project’s lock file before retrying the deployment."
          deploymentDetails details
      | isJust target = do
          strong_ title
          p_ (toHtml (T.takeWhile (/= '\n') details))
          permissionLink cfg True target
          deploymentDetails details
      | status == externalRunnerStatus = do
          strong_ title
          p_ (toHtml details)
          p_ $
            a_ [href_ "https://gitlab.com/woolwichweb/hostenv/-/blob/main/docs/provider-service-reference.md#move-or-remove-the-provider-service"] "Move or remove the provider service"
      | otherwise = p_ title >> deploymentDetails details
      where
        title = do
          toHtml status
          when (not (T.null revision)) $ do
            " at "
            code_ (toHtml revision)
    deploymentDetails :: Text -> Html ()
    deploymentDetails details = when (not (T.null details)) $ details_ $ do
      summary_ "Deployment output"
      pre_ (toHtml details)

-- Re-read the queue when opening a decision. A link from an old
-- overview must not offer an action which is no longer available.
deploymentReview :: AppConfig -> Text -> Bool -> RepositoryStatus -> Queue -> DeploymentDecision -> Html ()
deploymentReview cfg csrf open repository queue decision =
  adminPage cfg "/deployments" title $ do
    p_ [class_ "eyebrow"] "Deployments"
    h1_ (toHtml title)
    section_ [class_ "panel"] $ do
      if not open then unavailable "Changes are paused during the move." else case decision of
        AutomaticDeployments -> do
          let repo = cfg.appRepository
          p_ $ do
            "Each push to "
            strong_ (toHtml repo.branch)
            " in "
            strong_ (toHtml repo.projectPath)
            " can start a deployment to all servers."
          p_ [class_ "inset"] $ strong_ $ if repository.automatic
            then "If you refresh the webhook, Hostenv can deploy outstanding changes to all servers immediately."
            else "If you enable automatic deployments, Hostenv can deploy outstanding changes to all servers immediately."
          p_ $ do
            "If you only want to inspect the settings, "
            link cfg "/host-keys#repository" "view the server configuration"
            "."
          submit "setup-provider-webhook" mempty $
            if repository.automatic then "Refresh provider webhook" else "Enable automatic deployments"
        RetryDeployment -> do
          let fleet = filter (.retry) queue.fleet
              affected = if null fleet then filter (.retry) queue.projects else fleet
          if null affected then changed else do
            p_ $ if null fleet
              then "Retry will queue all eligible failed project deployments."
              else "Retry will queue the provider deployment for all affected servers."
            ul_ $ forM_ affected $ \d -> li_ (toHtml d.status)
            submit "retry" (input_ [type_ "hidden", name_ "scope", value_ (if null fleet then "projects" else "provider")]) "Retry deployment"
        RetryMove event -> case [(generation,name,node) | (id',generation,name,node) <- queue.moves, id' == event] of
          [(generation,name,node)] -> do
            p_ $ toHtml ("Retrying the saved pushes for " <> name <> " can move the provider service to " <> node <> ".")
            p_ "Check the plan and clear any abandoned copy on the destination server before retrying."
            submit "retry-move" (fields event generation) "Retry move"
          _ -> changed
        DismissNotice event generation -> case [text | (id',g,text) <- queue.notices, (id',g) == (event,generation)] of
          [message] -> do
            p_ (toHtml message)
            p_ "Dismissing this notice does not deploy the changes."
            submit "dismiss-manual-notice" (fields event generation) "Dismiss notice"
          _ -> changed
  where
    title = case decision of
      AutomaticDeployments -> "Automatic deployments"
      RetryDeployment -> "Retry deployment?"
      RetryMove _ -> "Retry the move?"
      DismissNotice _ _ -> "Dismiss this notice?"
    back = link cfg "/deployments" "Back without changes"
    unavailable :: Html () -> Html ()
    unavailable message = p_ message >> div_ [class_ "actions"] back
    changed = unavailable "The queue has changed. Return to Deployments to see the latest status."
    fields :: Int64 -> Int64 -> Html ()
    fields event generation = do
      input_ [type_ "hidden", name_ "event", value_ (T.pack (show event))]
      input_ [type_ "hidden", name_ "generation", value_ (T.pack (show generation))]
    submit :: Text -> Html () -> Html () -> Html ()
    submit action extra label = form_ [class_ "actions", method_ "post", action_ (uiPath cfg "/deployment")] $ do
      input_ [type_ "hidden", name_ "csrf", value_ csrf]
      extra
      button_ [type_ "submit", name_ "action", value_ action] label
      back
