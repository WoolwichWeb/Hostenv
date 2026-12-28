{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.UI.Dashboard (Destination(..), DeploymentDecision(..), dashboard) where

import Control.Monad (forM_, unless, when)
import Data.Int (Int64)
import Data.List (nubBy)
import Data.Maybe (isJust, isNothing)
import Data.Text (Text)
import qualified Data.Text as T
import GHC.Generics (Generic)
import Hostenv.Provider.Protocol.V1.Admin hiding (Action(..), Observation(..), ServerResult(..))
import Hostenv.Provider.Protocol.V1.Projects
import Hostenv.UI.State
import Hostenv.UI.Common
import Hostenv.UI.Elements
import Miso.Html.Element qualified as H
import Miso.Property (prop,key_)
import Miso.String (ms)

import Hostenv.UI.Layout (adminPage)
import Hostenv.UI.Permissions (needsSignIn, projectSummary)
import Hostenv.UI.Repository (RepositoryView(..), configurationAction, repositoryPanel)

dashboard :: Context -> Destination -> Maybe Text -> Overview -> Content m a
dashboard cfg screen receipt Overview{..} = do
  let pins = either (const []) (.entries) inventory
      servers = serverIssues cfg screen access
      problems = moveNotice screen open handoff . (handoffAccess <>)
      handoffAccess = [row "Review repository access on this server"
        "Deployments stay paused until Hostenv can read both revisions and finish the move."
        (element H.div_ [class_ "actions"] $ do
          link cfg "/repository-access" "Review the move commit"
          link cfg "/repository-access?branch" "Review the latest branch")
        | receiving, Just (Stalled _) <- [handoff]]
      notice :: [Entry] -> Content m a
      notice pins = forM_ receipt $ \key -> case
        [e | e <- pins, e.scope == key, Just g <- [e.grant], isJust g.checked, isNothing g.failure] of
        [e] -> element H.p_ [class_ "check-result", role_ "status"] $
          toHtml ("Hostenv can read " <> address e.repo <> ". Automatic updates are unchanged.")
        _ -> element H.p_ [class_ "panel"] $ do
          "Review the current access for this repository. "
          link cfg "/repository-access" "View permissions"
  case screen of
    ReviewDeployment decision -> deploymentReview cfg open repository queue decision
    Deployments -> do
      adminPage cfg "/deployments" "Deployments" $ do
        element H.h1_ [] "Deployments"
        notice pins
        problems servers
        forM_ holds $ \(key,reason) -> element H.section_ [class_ "panel"] $ do
          let cleanup = cleanupStatus `T.isPrefixOf` reason
              recovery = recoveryStatus `T.isPrefixOf` reason
              stopped = cleanup || recovery
          element H.h2_ [] (if stopped then "Deployments paused" else "Request paused")
          element H.p_ [] $ toHtml ("Request " <> key <> " · " <> reason :: Text)
          when cleanup $ do
            element H.p_ [] "Check which copy of the service is abandoned and remove it before resuming the queue."
            element H.a_ [href_ "https://gitlab.com/woolwichweb/hostenv/-/blob/main/docs/provider-service-reference.md#recover-a-provider-service-handoff"] "Review the service move"
          when recovery $ element H.p_ [] "Restore the missing generation on the provider server before resuming the queue."
          when open $ element H.form_ [method_ "post", action_ (uiPath cfg "/deployment")] $ do
            element H.p_ [] $ if stopped
              then "Resuming allows queued deployments to proceed. Submit the failed request again if it is still needed."
              else "After repairing the saved records, the administrator who submitted this request can recheck it. Hostenv will resume the original request only if the inputs match."
            input_ [type_ "hidden", name_ "request", value_ key]
            element H.button_ [prop "disabled" (not cfg.controls.enabled), type_ "submit", name_ "action", value_ "resume"]
              (if stopped then "Resume deployments" else "Recheck request")
        deploymentPanel cfg open progress publication updates repository queue
        unless (null requests) $ element H.section_ [class_ "panel"] $ do
          element H.h2_ [] "Recent requests"
          forM_ requests (element H.p_ [] . toHtml)
    _ -> do
      let granted = do
            key <- receipt
            review <- either (const Nothing) Just inventory
            case [address e.repo | e <- review.entries <> review.obsolete, e.use == Provider,
                   e.scope == key, Just g <- [e.grant], isJust g.checked, isNothing g.failure] of
              [name] -> Just name
              _ -> Nothing
          config = case repository.problem of
            Just (PermissionRequired _ key why) -> Just (key, why)
            _ -> Nothing
          otherActions = queueIssues cfg queue pins config
                    <> [row "GitLab notifications need a new address" "Keep the old addresses working until GitLab has the new ones."
                            (link cfg "/deployments#webhooks" "Review addresses") | not (null updates)]
      case (screen, repository.result) of
        (ConfigurationResult, Latest comparison) | isJust comparison.inputs.publicKey ->
          adminPage cfg "/host-keys" "Server configuration checked" $ do
            element H.p_ [class_ "eyebrow"] "Server configuration"
            element H.h1_ [] "Server configuration checked"
            repositoryPanel cfg (CheckResult granted) access repository
            problems (servers <> otherActions)
            link cfg "/" "Back to projects"
        _ -> adminPage cfg "/" "Projects" $ do
          element H.div_ [class_ "header"] $ do
            element H.div_ [class_ "state"] $ do
              element H.h1_ [] "Projects"
              element H.span_ [class_ "note"] (toHtml ("@" <> cfg.signedIn))
            when open $ element H.a_ [class_ "btn", href_ (uiPath cfg "/add-project")] "Add project from GitLab"
            element H.a_ [href_ (uiPath cfg "/generation")] "Prepare and deploy a generation"
            element H.a_ [href_ (uiPath cfg "/workstations")] "Workstation access"
          notice pins
          let inventoryIssue = [row "Hostenv couldn’t list the projects" reason
                                  (link cfg "/repository-access?branch" "Check the branch again") | Left reason <- [inventory]]
          problems (servers <> otherActions <> inventoryIssue)
          forM_ inventory (projectSummary cfg projects)
          repositoryPanel cfg ProjectOverview access repository

link :: Context -> Text -> Text -> Content m a
link cfg path label = element H.a_ [href_ (uiPath cfg path)] (toHtml label)

attention :: Bool -> [Content m a] -> Content m a
attention _ [] = pure ()
attention separate issues = element H.section_ [class_ "panel warning attention", makeAttribute "aria-labelledby" "attention-heading"] $ do
  element H.h2_ [id_ "attention-heading"] $ case length issues of
    1 | separate -> "One separate issue remains"
      | otherwise -> "One issue needs your attention"
    n -> toHtml (T.pack (show n) <> if separate then " separate issues remain" else " issues need your attention")
  let (urgent,others) = splitAt 3 issues
  sequence_ urgent
  unless (null others) $ element H.details_ [] $ do
    element H.summary_ [] (toHtml ("Show remaining issues (" <> T.pack (show (length others)) <> ")"))
    sequence_ others

row :: Text -> Text -> Content m a -> Content m a
row title explanation action = element H.div_ [class_ "row"] $ do
  element H.div_ [] $ do
    element H.h3_ [] (toHtml title)
    unless (T.null explanation) (element H.p_ [] (toHtml explanation))
  action

moveNotice :: Destination -> Bool -> Maybe MoveStatus -> [Content m a] -> Content m a
moveNotice screen open handoff issues = case handoff of
  Just (Stalled message) -> attention separate $
    row "The provider service move needs attention" hold (details message) : issues
  Just (Moving message) -> do
    element H.section_ [class_ "panel"] $ do
      element H.h2_ [] "The provider service is moving"
      unless open $ element H.p_ [] (toHtml hold)
      details message
    attention separate issues
  Just (Finished message) -> do
    attention separate issues
    element H.details_ [class_ "panel"] $ do
      element H.summary_ [] "Recent service move"
      element H.p_ [] (toHtml message)
      recovery
  Nothing | open -> attention separate issues
          | otherwise -> attention separate (row "The provider service is moving" hold recovery : issues)
  where
    separate = screen == ConfigurationResult
    hold = "Deployments are paused while the provider service moves."
    details :: Text -> Content m a
    details message = element H.details_ [] $ do
      element H.summary_ [] "Move details and recovery"
      element H.p_ [] (toHtml message)
      recovery
    recovery = element H.a_ [href_ "https://gitlab.com/woolwichweb/hostenv/-/blob/main/docs/provider-service-reference.md#recover-a-provider-service-handoff"] "Recover a move that has stalled"

serverIssues :: Context -> Destination -> Either Text Access -> [Content m a]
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
        review :: Server -> Content m a
        review s = link cfg ("/host-keys#" <> serverId s) ("Review key for " <> s.connection.node <>
          if length (filter (\t -> t.connection.node == s.connection.node) changed) > 1 then " · " <> s.address else "")
        identities = case changed of
          [] -> []
          [s] -> [row ("Server sign-in paused for " <> s.connection.node)
                    (impact <> "Check why the server’s SSH key changed before reconnecting.") (review s)]
          _ -> [row "Server sign-in paused after key changes" (impact <> "Confirm each new key with the server owner.") $ element H.details_ [] $ do
                  element H.summary_ [] (toHtml ("Review " <> T.pack (show (length changed)) <> " servers"))
                  forM_ changed (element H.p_ [] . review)]
    in identities <> [row "Deployment is waiting for server access" "" setup |
                        any (\j -> all (\a -> a.event /= j.event) affected) snapshot.waiting]
  where
    setup = link cfg "/host-keys" "Set up deployment access"

-- One connection can have several grants. A single grant can in turn
-- block both a deployment and the server configuration check.
queueIssues :: Context -> Queue -> [Entry] -> Maybe (Text,Text) -> [Content m a]
queueIssues cfg queue entries config =
  [element H.div_ [class_ "row", id_ "configuration-issue"] $ do
    configurationAction cfg False key why
    waiting [key] "this permission"
    | Just (key,why) <- [config], key `notElem` linked]
  <> [element H.div_ ([class_ "row"] <> [id_ "configuration-issue" | checking]) $ do
        element H.div_ [] $ do
          element H.h3_ [] $ toHtml ("Sign in again as " <> g.username <> " on " <> host e.repo)
          when checking $ element H.p_ [] "Hostenv couldn’t check the server configuration."
          waiting uses "this account"
          element H.p_ [] "Review the affected repositories before reconnecting."
        link cfg ("/repository-access?connection=" <> T.pack (show g.connection)) "Review connection"
      | (e,g) <- nubBy (\(_,a) (_,b) -> a.connection == b.connection) connections
      , let uses = [x.scope | (x,y) <- connections, y.connection == g.connection]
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
    linked = [e.scope | (e,_) <- connections]
    waiting :: [Text] -> Text -> Content m a
    waiting uses reason = case length [d | d <- jobs, Just key <- [d.permission], key `elem` uses] of
      0 -> pure ()
      1 -> element H.p_ [] (toHtml ("One deployment is waiting for " <> reason <> "."))
      n -> element H.p_ [] (toHtml (T.pack (show n) <> " deployments are waiting for " <> reason <> "."))
    pending = nubBy (\a b -> isJust a.permission && a.permission == b.permission)
      [d | d <- jobs, isJust d.permission, d.permission /= (fst <$> config) || isNothing config,
        maybe True (`notElem` linked) d.permission]
    kind :: Text -> Deployment -> Bool
    kind title d = title `T.isPrefixOf` d.status
    review = link cfg "/deployments#deployment-status" "Review deployment"

permissionLink :: Context -> Bool -> Maybe Text -> Content m a
permissionLink cfg deployments key = case key of
  Just target | not (T.null target) ->
    link cfg ("/repository-access?branch&scope=" <> target <> if deployments then "&deployments" else "") "Review repository access"
  _ -> link cfg "/repository-access?branch" "Review all repositories"

deploymentPanel :: Context -> Bool -> [Text] -> Maybe Text -> [(Text, Text, Maybe Text, Maybe Text)] -> RepositoryStatus -> Queue -> Content m a
deploymentPanel cfg open progress publication webhookUpdates repository queue = do
  element H.section_ [class_ "panel", id_ "deployment-status"] $ do
    element H.h2_ [] "Deployment status"
    forM_ publication (element H.p_ [] . toHtml)
    -- A successful sign-in or a matching checkout cannot confirm deployment.
    case repository.result of
      Latest comparison -> do
        element H.p_ [class_ "note"] $ toHtml cfg.appRepository.projectPath >> " · Branch " >> toHtml comparison.inputs.branch
        element H.p_ [] $ case queue.lastDeployed of
          Nothing -> "Hostenv has no record of a successful server deployment from this branch."
          Just revision | revision == comparison.remote ->
            "The last successful server deployment used the revision Hostenv checked on GitLab."
          Just _ -> "The last successful server deployment used a different revision from the one Hostenv checked on GitLab."
        link cfg "/host-keys#repository" "View server configuration"
      _ -> when (null jobs && isNothing publication && null queue.moves && null queue.notices) $
        element H.p_ [] "No deployment result has been recorded yet."
    forM_ jobs $ \d -> element H.div_ [class_ "row"] $ element H.div_ [] $ do
      deploymentStatus d
      when open $ forM_ d.scheduled $ \date ->
        element H.p_ [class_ "note"] $ toHtml ("Next attempt scheduled for " <> date <> ".")
    forM_ queue.moves $ \(eventId, _, name, node) -> do
      element H.p_ [] $ toHtml ("The saved pushes for " <> name <> " would move the provider service to " <> node <>
        " again. Check the deployment plan and clear any abandoned copy on that server before retrying.")
      when open $ link cfg ("/deployments?move=" <> T.pack (show eventId)) "Retry move…"
    forM_ queue.notices $ \(eventId, generation, details) -> do
      deploymentStatus (Deployment externalRunnerStatus "" details False Nothing False Nothing)
      when open $ link cfg ("/deployments?notice=" <> T.pack (show eventId) <> "&generation=" <> T.pack (show generation)) "Dismiss notice…"
    when (open && any (.retry) jobs) $
      link cfg "/deployments?retry" "Retry deployment…"
    unless (null progress) $ element H.details_ [] $ do
      element H.summary_ [] "Recent deployment events"
      element H.pre_ [] (toHtml (T.unlines progress))
  element H.section_ [class_ "panel", id_ "webhooks"] $ do
    element H.h2_ [] "Automatic deployments"
    unless (null webhookUpdates) $ do
      element H.h3_ [] "Webhooks awaiting an address update"
      element H.p_ [] "Keep the old addresses working so GitLab can still send push notifications."
      element H.ul_ [] $ forM_ webhookUpdates $ \(repo, address', owner, failure) -> element H.li_ [] $ do
        element H.strong_ [] (toHtml repo)
        " · Webhook address "
        element H.code_ [] (toHtml address')
        forM_ owner $ \username -> do
          " · Connected GitLab account "
          toHtml username
        forM_ failure (element H.p_ [] . toHtml)
      element H.a_ [href_ "https://gitlab.com/woolwichweb/hostenv/-/blob/main/docs/provider-service-reference.md#change-the-service-hostname"] "Change the service hostname"
    element H.p_ [] (if repository.automatic then "Automatic deployments are enabled." else "Automatic deployments are off.")
    when open $ do
      link cfg "/deployments?automatic" "Manage automatic deployments"
  where
    jobs = queue.fleet <> queue.projects
    deploymentStatus :: Deployment -> Content m a
    deploymentStatus (Deployment status revision details _ target badPin _)
      | recoveryStatus `T.isPrefixOf` status = do
          element H.strong_ [] title
          element H.p_ [] "Deployments are paused. Restore the missing generation on the provider server before selecting Retry deployment."
          element H.a_ [href_ "https://gitlab.com/woolwichweb/hostenv/-/blob/main/docs/provider-reference.md#recover-a-provider"] "Review recovery instructions"
          deploymentDetails details
      | cleanupStatus `T.isPrefixOf` status = do
          element H.strong_ [] title
          element H.p_ [] "Deployments are paused. Confirm which copy is abandoned and remove it before selecting Retry deployment."
          element H.a_ [href_ "https://gitlab.com/woolwichweb/hostenv/-/blob/main/docs/provider-service-reference.md#recover-a-provider-service-handoff"] "Review recovery instructions"
          deploymentDetails details
      | badPin = do
          element H.strong_ [] title
          element H.p_ [] (toHtml (T.takeWhile (/= '\n') details))
          element H.p_ [] "Check the revision in the affected repository. Correct the provider pin or the project’s lock file before retrying the deployment."
          deploymentDetails details
      | isJust target = do
          element H.strong_ [] title
          element H.p_ [] (toHtml (T.takeWhile (/= '\n') details))
          permissionLink cfg True target
          deploymentDetails details
      | status == externalRunnerStatus = do
          element H.strong_ [] title
          element H.p_ [] (toHtml details)
          element H.p_ [] $
            element H.a_ [href_ "https://gitlab.com/woolwichweb/hostenv/-/blob/main/docs/provider-service-reference.md#move-or-remove-the-provider-service"] "Move or remove the provider service"
      | otherwise = element H.p_ [] title >> deploymentDetails details
      where
        title = do
          toHtml status
          when (not (T.null revision)) $ do
            " at "
            element H.code_ [] (toHtml revision)
    deploymentDetails :: Text -> Content m a
    deploymentDetails details = when (not (T.null details)) $ element H.details_ [] $ do
      element H.summary_ [] "Deployment output"
      element H.pre_ [] (toHtml details)

-- Re-read the queue when opening a decision. A link from an old
-- overview must not offer an action which is no longer available.
deploymentReview :: Context -> Bool -> RepositoryStatus -> Queue -> DeploymentDecision -> Content m a
deploymentReview cfg open repository queue decision =
  adminPage cfg "/deployments" title $ do
    element H.p_ [class_ "eyebrow"] "Deployments"
    element H.h1_ [] (toHtml title)
    element H.section_ [class_ "panel"] $ do
      if not open then unavailable "Changes are paused during the move." else case decision of
        AutomaticDeployments -> do
          let repo = cfg.appRepository
          element H.p_ [] $ do
            "Each push to "
            element H.strong_ [] (toHtml repo.branch)
            " in "
            element H.strong_ [] (toHtml repo.projectPath)
            " can start a deployment to all servers."
          element H.p_ [class_ "inset"] $ element H.strong_ [] $ if repository.automatic
            then "If you refresh the webhook, Hostenv can deploy outstanding changes to all servers immediately."
            else "If you enable automatic deployments, Hostenv can deploy outstanding changes to all servers immediately."
          element H.p_ [] $ do
            "If you only want to inspect the settings, "
            link cfg "/host-keys#repository" "view the server configuration"
            "."
          submit "setup-provider-webhook" mempty $
            if repository.automatic then "Refresh provider webhook" else "Enable automatic deployments"
        RetryDeployment -> do
          let fleet = filter (.retry) queue.fleet
              affected = if null fleet then filter (.retry) queue.projects else fleet
          if null affected then changed else do
            element H.p_ [] $ if null fleet
              then "Retry will queue all eligible failed project deployments."
              else "Retry will queue the provider deployment for all affected servers."
            element H.ul_ [] $ forM_ affected $ \d -> element H.li_ [] (toHtml d.status)
            submit "retry" (input_ [type_ "hidden", name_ "scope", value_ (if null fleet then "projects" else "provider")]) "Retry deployment"
        RetryMove event -> case [(generation,name,node) | (id',generation,name,node) <- queue.moves, id' == event] of
          [(generation,name,node)] -> do
            element H.p_ [] $ toHtml ("Retrying the saved pushes for " <> name <> " can move the provider service to " <> node <> ".")
            element H.p_ [] "Check the plan and clear any abandoned copy on the destination server before retrying."
            submit "retry-move" (fields event generation) "Retry move"
          _ -> changed
        DismissNotice event generation -> case [text | (id',g,text) <- queue.notices, (id',g) == (event,generation)] of
          [message] -> do
            element H.p_ [] (toHtml message)
            element H.p_ [] "Dismissing this notice does not deploy the changes."
            submit "dismiss-manual-notice" (fields event generation) "Dismiss notice"
          _ -> changed
  where
    title = case decision of
      AutomaticDeployments -> "Automatic deployments"
      RetryDeployment -> "Retry deployment?"
      RetryMove _ -> "Retry the move?"
      DismissNotice _ _ -> "Dismiss this notice?"
    back = link cfg "/deployments" "Back without changes"
    unavailable :: Content m a -> Content m a
    unavailable message = element H.p_ [] message >> element H.div_ [class_ "actions"] back
    changed = unavailable "The queue has changed. Return to Deployments to see the latest status."
    fields :: Int64 -> Int64 -> Content m a
    fields event generation = do
      input_ [type_ "hidden", name_ "event", value_ (T.pack (show event))]
      input_ [type_ "hidden", name_ "generation", value_ (T.pack (show generation))]
    submit :: Text -> Content m a -> Content m a -> Content m a
    submit action extra label = element H.form_ [class_ "actions", method_ "post", action_ (uiPath cfg "/deployment")] $ do
      extra
      element H.button_ [prop "disabled" (not cfg.controls.enabled), type_ "submit", name_ "action", value_ action] label
      back
