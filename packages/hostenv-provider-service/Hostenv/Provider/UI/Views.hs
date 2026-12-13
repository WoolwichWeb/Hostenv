{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.UI.Views
  ( loginPage
  , repositorySetupPage
  , migrationPage
  , accessDeniedPage
  , indexPage
  , hostKeysPage
  , registerProjectPage
  , addProjectPage
  , successPage
  , errorPage
  ) where

import Control.Monad (forM_, unless, when)
import Data.Int (Int64)
import Data.List (sortOn)
import Data.List.NonEmpty (NonEmpty(..))
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Network.HTTP.Types.URI (renderSimpleQuery)
import Lucid

import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), uiPath)
import Hostenv.Provider.DB (ProjectRow(..), SessionInfo(..), User(..))
import Hostenv.Provider.Gitlab (GitlabProject(..))
import Hostenv.Provider.HostKeys (DeploymentIdentity(..), HostKey(..), NodeTrust(..), keyFingerprints)
import Hostenv.Provider.Migration (ChangeState(..), Preview(..))
import Hostenv.Provider.Project (PinnedProject(..))
import Hostenv.Provider.Service (cleanupStatus, externalRunnerStatus)

repositorySetupPage :: AppConfig -> ProviderRepository -> Text -> Maybe Text -> Html ()
repositorySetupPage cfg repository csrf problem =
  page cfg "Connect provider repository" $ do
    h1_ "Connect provider repository"
    p_ $ do
      code_ (toHtml repository.url)
      " on branch "
      code_ (toHtml repository.branch)
    p_ "Use a GitLab account that can push to this branch. After connecting the repository, set up its webhook on the Projects page to deploy changes automatically."
    maybe mempty alertBox problem
    form_ [method_ "post", action_ (uiPath cfg "/setup")] $ do
      input_ [type_ "hidden", name_ "csrf", value_ csrf]
      button_ [type_ "submit", name_ "action", value_ "connect"] "Connect repository"


loginPage :: AppConfig -> Maybe Text -> Html ()
loginPage cfg mMsg =
  page cfg "Hostenv provider" $ do
    maybe mempty alertBox mMsg
    h1_ "Hostenv provider"
    case cfg.appGitlabSecrets of
      Nothing -> p_ "GitLab sign-in is not configured for this provider."
      Just _ -> do
        p_ "Sign in with GitLab to manage provider projects."
        loginButtons
  where
    AppConfig { appGitlabHosts = hosts } = cfg
    loginButtons :: Html ()
    loginButtons =
      if length hosts <= 1
        then a_ [class_ "btn", href_ (uiPath cfg "/oauth/gitlab/start")] "Sign in with GitLab"
        else mconcat (map renderHost hosts)
    renderHost :: Text -> Html ()
    renderHost host =
      a_ [class_ "btn", href_ (uiPath cfg ("/oauth/gitlab/start?host=" <> host))] $ do
        toHtml ("Sign in with " :: Text)
        toHtml host

accessDeniedPage :: AppConfig -> Html ()
accessDeniedPage cfg =
  page cfg "Access denied" $ do
    h1_ "Access denied"
    p_ "Your account does not have administrator access to this provider."
    a_ [class_ "btn subtle", href_ (uiPath cfg "/logout")] "Sign out"

migrationPage :: AppConfig -> Text -> ChangeState -> Html ()
migrationPage cfg csrf migration =
  page cfg "Migrate to Tack" $ do
    h1_ "Migrate to Tack"
    case migration of
      AwaitingPreview details -> do
        p_ "Prepare the provider in a separate checkout. Hostenv cannot migrate exact dependency versions from flake.lock. Review the new pins and deployment plan before publishing."
        showLog details
        form Nothing "Prepare migration"
      Preparing -> p_ "Preparing the migration and checking the deployment plan."
      ReadyToPublish preview details problem -> do
        p_ $ do
          "Review the changes before committing and pushing to "
          code_ (toHtml preview.target)
          "."
        mapM_ alertBox preview.warnings
        showLog details
        pre_ (toHtml preview.diff)
        mapM_ alertBox problem
        form (Just preview.tree) "Commit and push"
        form Nothing "Prepare again"
      Publishing -> p_ "Publishing the reviewed migration."
      Published warnings details -> do
        mapM_ alertBox warnings
        pre_ (toHtml details)
        a_ [class_ "btn", href_ (uiPath cfg "/host-keys")] "Set up deployment SSH"
    a_ [class_ "btn subtle", href_ (uiPath cfg "/migration")] "Refresh status"
  where
    showLog :: Text -> Html ()
    showLog details = details_ $ do
      summary_ "Migration log"
      pre_ (toHtml details)
    form :: Maybe Text -> Text -> Html ()
    form reviewed label = form_ [method_ "post", class_ "card"] $ do
      input_ [type_ "hidden", name_ "csrf", value_ csrf]
      maybe mempty (\tree -> input_ [type_ "hidden", name_ "tree", value_ tree]) reviewed
      button_ [class_ "btn", type_ "submit"] (toHtml label)

indexPage :: AppConfig -> SessionInfo -> [(ProjectRow, Bool)] -> Either Text [PinnedProject] -> Bool -> Maybe Text -> Maybe Text -> [(Text, Text, Maybe Text, Maybe Text)] -> Maybe (FilePath, Text, Text) -> Maybe Bool -> [(Text, Text, Text, Bool)] -> [(Text, Text, Bool)] -> [(Int64, Int64, Text)] -> [(Int64, Int64, Text, Text)] -> Html ()
indexPage cfg sess projects pins waiting publication handoff webhookUpdates repository providerHook fleet project notices moves =
  page cfg "Projects" $ do
    div_ [class_ "header"] $ do
      h1_ "Projects"
      div_ [class_ "actions"] $ do
        span_ [class_ "user"] (toHtml username)
        a_ [class_ "btn subtle", href_ (uiPath cfg "/logout")] "Sign out"
    when waiting $ div_ [class_ "alert"] $ do
      "A deployment is waiting for SSH host key approval. "
      a_ [href_ (uiPath cfg "/host-keys")] "Review SSH host keys"
    maybe mempty alertBox publication
    unless (null webhookUpdates) $ div_ [class_ "alert"] $ do
      h2_ "Webhooks awaiting an address update"
      p_ "Keep the old addresses working so GitLab can still send push notifications."
      ul_ $ forM_ webhookUpdates $ \(repo, address, owner, failure) -> li_ $ do
        strong_ (toHtml repo)
        " · Webhook address "
        code_ (toHtml address)
        forM_ owner $ \username -> do
          " · Connected GitLab account "
          toHtml username
        forM_ failure (p_ . toHtml)
      a_ [href_ "https://gitlab.com/woolwichweb/hostenv/-/blob/main/docs/provider-service-reference.md#change-the-service-hostname"] "Change the service hostname"
    forM_ handoff $ \message -> div_ [class_ "alert"] $ do
      p_ (toHtml message)
      a_ [href_ "https://gitlab.com/woolwichweb/hostenv/-/blob/main/docs/provider-service-reference.md#recover-a-provider-service-handoff"] "Recover a move that has stalled"
    case repository of
      Just (directory, branch, revision) -> p_ $ do
        "Provider checkout "
        code_ (toHtml directory)
        " on "
        code_ (toHtml branch)
        " at "
        code_ (toHtml revision)
      Nothing -> pure ()
    section_ [class_ "card"] $ do
      h2_ "Deployment status"
      case providerHook of
        Just True -> deploymentAction "setup-provider-webhook" "Refresh provider webhook"
        Just False -> do
          p_ "Deploy all your servers when changes reach the provider branch."
          deploymentAction "setup-provider-webhook" "Set up provider webhook"
        Nothing -> pure ()
      mapM_ (\(status, revision, details, _) -> deploymentStatus status revision details) fleet
      mapM_ (\(status, details, _) -> deploymentStatus status "" details) project
      forM_ moves $ \(eventId, generation, name, node) -> do
        p_ $ toHtml ("The saved pushes for " <> name <> " would move the provider service to " <> node <>
          " again. Check the deployment plan and clear any abandoned copy on that server before retrying.")
        form_ [method_ "post", action_ (uiPath cfg "/deployment")] $ do
          input_ [type_ "hidden", name_ "csrf", value_ csrfToken]
          input_ [type_ "hidden", name_ "event", value_ (T.pack (show eventId))]
          input_ [type_ "hidden", name_ "generation", value_ (T.pack (show generation))]
          button_ [class_ "btn", type_ "submit", name_ "action", value_ "retry-move"] "Retry move"
      forM_ notices $ \(eventId, generation, details) -> do
        deploymentStatus externalRunnerStatus "" details
        form_ [method_ "post", action_ (uiPath cfg "/deployment")] $ do
          input_ [type_ "hidden", name_ "csrf", value_ csrfToken]
          input_ [type_ "hidden", name_ "event", value_ (T.pack (show eventId))]
          input_ [type_ "hidden", name_ "generation", value_ (T.pack (show generation))]
          button_ [class_ "btn subtle", type_ "submit", name_ "action", value_ "dismiss-manual-notice"] "Dismiss notice"
      when (any (\(_, _, _, retry) -> retry) fleet || any (\(_, _, retry) -> retry) project) $
        deploymentAction "retry" "Retry deployment"
    case pins of
      Left reason -> do
        alertBox ("Could not list the Tack project pins. " <> reason)
        projectListHtml cfg projects []
      Right pinned -> projectListHtml cfg projects pinned
    div_ [class_ "footer"] $ do
      a_ [class_ "btn", href_ (uiPath cfg "/add-project")] "Add project from GitLab"
      a_ [class_ "btn subtle", href_ (uiPath cfg "/host-keys")] "SSH host keys"
  where
    SessionInfo { sessionUser = User { userUsername = username }, sessionCsrf = csrfToken } = sess
    deploymentAction :: Text -> Text -> Html ()
    deploymentAction action label = form_ [method_ "post", action_ (uiPath cfg "/deployment")] $ do
      input_ [type_ "hidden", name_ "csrf", value_ csrfToken]
      button_ [class_ "btn", type_ "submit", name_ "action", value_ action] (toHtml label)
    deploymentStatus :: Text -> Text -> Text -> Html ()
    deploymentStatus status revision details
      | cleanupStatus `T.isPrefixOf` status = div_ [class_ "alert"] $ do
          strong_ title
          p_ "Deployments are paused. Confirm which copy is abandoned and remove it before selecting Retry deployment."
          a_ [href_ "https://gitlab.com/woolwichweb/hostenv/-/blob/main/docs/provider-service-reference.md#recover-a-provider-service-handoff"] "Review recovery instructions"
          deploymentDetails details
      | status == externalRunnerStatus = div_ [class_ "alert"] $ do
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

hostKeysPage :: AppConfig -> SessionInfo -> Maybe Text -> Either Text [(Bool, NodeTrust)] -> Either Text DeploymentIdentity -> Maybe ChangeState -> Html ()
hostKeysPage cfg sess message results identity change =
  page cfg "SSH host keys" $ do
    div_ [class_ "header"] $ do
      h1_ "SSH host keys"
      a_ [class_ "btn subtle", href_ (uiPath cfg "/")] "Back to projects"
    maybe mempty alertBox message
    section_ $ do
      h2_ "Deployment SSH key"
      case identity of
        Left reason -> alertBox reason
        Right ExistingIdentity ->
          p_ "The service account has an SSH identity. Authorise its public key on the deployment nodes if SSH login fails."
        Right GenerateIdentity -> form_ [method_ "post", action_ path] $ do
          p_ "Generate a key for the service to sign in to the deployment nodes."
          hidden "csrf" sess.sessionCsrf
          hidden "action" "generate-identity"
          button_ [class_ "btn", type_ "submit"] "Generate deployment key"
        Right (ManagedIdentity publicKey) -> do
          pre_ (toHtml publicKey)
          case change of
            Nothing -> p_ $ do
              "Add this public key to "
              code_ "provider.deployPublicKeys"
              " in the provider configuration, then regenerate the deployment plan."
            Just state -> keyChange state
          p_ "After adding the key, apply the node configurations with your existing deployment access, then select Check access and retry."
    case results of
      Left reason -> alertBox reason
      Right nodes -> do
        let pending = [node | (True, node) <- nodes]
        unless (null pending) $ section_ [class_ "card"] $ do
          h2_ "Servers waiting for SSH approval"
          p_ "Compare each fingerprint with a trusted copy before approving it. The deployment resumes once Hostenv can connect to these servers."
          mapM_ renderNode pending
        mapM_ renderNode [node | (False, node) <- nodes]
    form_ [method_ "post", action_ path] $ do
      hidden "csrf" sess.sessionCsrf
      hidden "action" "retry"
      button_ [class_ "btn", type_ "submit"] "Check access and retry"
  where
    path = uiPath cfg "/host-keys"
    hidden :: Text -> Text -> Html ()
    hidden name value = input_ [type_ "hidden", name_ name, value_ value]
    keyChange :: ChangeState -> Html ()
    keyChange state = case state of
      AwaitingPreview problem -> do
        unless (T.null problem) (pre_ (toHtml problem))
        keyForm "prepare-deployment-key" Nothing "Preview provider configuration change"
      Preparing -> working "Preparing the deployment key change."
      ReadyToPublish preview output problem -> do
        p_ $ do
          "Review the proposed change to "
          code_ (toHtml preview.target)
          "."
        unless (T.null output) $
          details_ (summary_ (if maybe False (const True) problem then "Publication log" else "Preparation log") >> pre_ (toHtml output))
        pre_ (toHtml preview.diff)
        mapM_ alertBox problem
        keyForm "publish-deployment-key" (Just preview.tree) "Commit and push deployment key"
        keyForm "prepare-deployment-key" Nothing "Prepare again"
      Publishing -> working "Publishing the deployment key change."
      Published _ output -> do
        p_ "The deployment key was published in the provider repository."
        details_ (summary_ "Publication log" >> pre_ (toHtml output))
    working :: Text -> Html ()
    working message' = do
      p_ (toHtml message')
      a_ [href_ path] "Refresh status"
    keyForm :: Text -> Maybe Text -> Text -> Html ()
    keyForm action tree label = form_ [method_ "post", action_ path] $ do
      hidden "csrf" sess.sessionCsrf
      hidden "action" action
      mapM_ (hidden "tree") tree
      button_ [class_ "btn", type_ "submit"] (toHtml label)
    renderNode :: NodeTrust -> Html ()
    renderNode trust = case trust of
      Connected node -> p_ (toHtml (node <> " · SSH access verified"))
      ConnectionProblem node reason -> section_ $ do
        h2_ (toHtml node)
        pre_ (toHtml reason)
      ReviewKey node address old (preferred :| others) -> section_ $ do
        h2_ (toHtml node)
        p_ $ code_ (toHtml address)
        if null old
          then p_ "This host key is unknown."
          else do
            p_ "The server is presenting a different key. Verify that the key was rotated before replacing the trusted key."
            ul_ $ mapM_ (\key -> li_ (code_ (toHtml key.fingerprint))) old
        p_ "Compare the fingerprint with the one shown on the node’s console before approving it."
        approve node address old True preferred
        unless (null others) $ details_ $ do
          summary_ "Other host keys"
          mapM_ (approve node address old False) others
    approve :: Text -> Text -> [HostKey] -> Bool -> HostKey -> Html ()
    approve node address old recommended key = form_ [method_ "post", action_ path, class_ "card"] $ do
      when recommended $ strong_ "Recommended"
      code_ (toHtml (key.algorithm <> " " <> key.fingerprint))
      hidden "csrf" sess.sessionCsrf
      hidden "action" "approve"
      hidden "node" node
      hidden "address" address
      hidden "previous" (keyFingerprints old)
      hidden "fingerprint" key.fingerprint
      button_ [class_ "btn", type_ "submit"] (if null old then "Trust this key and retry" else "Replace trusted key and retry")

projectListHtml :: AppConfig -> [(ProjectRow, Bool)] -> [PinnedProject] -> Html ()
projectListHtml cfg projects pins =
  if null rows
    then p_ "No projects have been added."
    else table_ $ do
      thead_ $ tr_ $ do
        th_ "Tack pin"
        th_ "Repository"
        th_ "GitLab host"
        th_ "Automatic updates"
      tbody_ $ mapM_ renderProject (sortOn (\(name, _, _, _) -> name) rows)
  where
    rows =
      [(p.projectFlakeInput, p.projectRepoPath, p.projectGitHost, if configured then "Enabled" else pending p.projectFlakeInput "Setup incomplete")
        | (p, configured) <- projects]
      <> [(pin.pinName, repo, host, pending pin.pinName "Not registered")
         | pin <- pins
         , all (\(p, _) -> p.projectFlakeInput /= pin.pinName) projects
         , let (host, repo) = maybe ("", "") id pin.pinGitlabRepository]
    pending :: Text -> Text -> Html ()
    pending name status = do
      toHtml status
      if any (\pin -> pin.pinName == name && pin.pinGitlabRepository /= Nothing) pins
        then do
          br_ []
          let query = TE.decodeUtf8 (renderSimpleQuery True [("pin", TE.encodeUtf8 name)])
          a_ [href_ (uiPath cfg ("/register-project" <> query))] "Set up automatic updates"
        else p_ "Setup requires a pin for a configured GitLab host."
    renderProject :: (Text, Text, Text, Html ()) -> Html ()
    renderProject (name, repo, host, status) = tr_ $ do
      td_ $ code_ (toHtml name)
      td_ (toHtml repo)
      td_ (toHtml host)
      td_ status

registerProjectPage :: AppConfig -> SessionInfo -> Text -> (Text, Text) -> Html ()
registerProjectPage cfg sess name (host, repo) =
  page cfg "Set up automatic updates" $ do
    h1_ "Set up automatic updates"
    p_ $ do
      "Create a GitLab webhook for "
      strong_ (toHtml (host <> "/" <> repo))
      " using the existing Tack pin "
      code_ (toHtml name)
      ". Future pushes can trigger deployments."
    form_ [method_ "post", action_ (uiPath cfg "/register-project"), class_ "card"] $ do
      input_ [type_ "hidden", name_ "csrf", value_ sess.sessionCsrf]
      input_ [type_ "hidden", name_ "pin", value_ name]
      input_ [type_ "hidden", name_ "host", value_ host]
      input_ [type_ "hidden", name_ "repository", value_ repo]
      button_ [class_ "btn", type_ "submit"] "Create GitLab webhook"
      a_ [href_ (uiPath cfg "/")] "Cancel"

addProjectPage :: AppConfig -> SessionInfo -> [GitlabProject] -> Html ()
addProjectPage cfg sess repos =
  page cfg "Add project" $ do
    div_ [class_ "header"] $ do
      h1_ "Add project"
      div_ [class_ "actions"] $
        a_ [class_ "btn subtle", href_ (uiPath cfg "/")] "Back to projects"
    p_ "Choose a GitLab repository. Leave the organisation and project fields blank to use the repository path."
    form_ [method_ "post", class_ "card"] $ do
      input_ [type_ "hidden", name_ "csrf", value_ csrfToken]
      label_ "Repository"
      select_ [id_ "project-repository", name_ "repo_id"] (mconcat (map renderRepoOption repos))
      label_ [for_ "project-branch"] "Hostenv configuration branch"
      input_ [id_ "project-branch", type_ "text", name_ "branch", placeholder_ "Repository default branch"]
      p_ "Leave this blank to use the selected repository's default branch, or enter the branch containing the project's .hostenv settings."
      label_ "Organisation (optional)"
      input_ [type_ "text", name_ "org", placeholder_ "organisation"]
      label_ "Project name (optional)"
      input_ [type_ "text", name_ "project", placeholder_ "project"]
      button_ [class_ "btn", type_ "submit"] "Add project"
  where
    SessionInfo { sessionCsrf = csrfToken } = sess
    renderRepoOption :: GitlabProject -> Html ()
    renderRepoOption repo =
      let GitlabProject { glProjectId = repoId, glProjectPath = repoPath } = repo
       in option_ [value_ (T.pack (show repoId))] (toHtml repoPath)

successPage :: AppConfig -> Text -> Html ()
successPage cfg msg =
  page cfg "Project added" $ do
    h1_ "Project added"
    p_ (toHtml msg)
    a_ [class_ "btn", href_ (uiPath cfg "/")] "Back to projects"

errorPage :: AppConfig -> Text -> Html ()
errorPage cfg msg =
  page cfg "Something went wrong" $ do
    h1_ "Something went wrong"
    alertBox msg
    a_ [class_ "btn subtle", href_ (uiPath cfg "/")] "Back to projects"

alertBox :: Text -> Html ()
alertBox msg =
  div_ [class_ "alert"] (toHtml msg)

page :: AppConfig -> Text -> Html () -> Html ()
page _cfg title body =
  doctypehtml_ $
    html_ $ do
      head_ $ do
        meta_ [charset_ "utf-8"]
        meta_ [name_ "viewport", content_ "width=device-width,initial-scale=1"]
        title_ (toHtml title)
        style_ pageStyles
      body_ $
        main_ $
          div_ [class_ "shell"] body

pageStyles :: Text
pageStyles =
  T.concat
    [ "@font-face{font-family:ui;src:local('IBM Plex Sans'),local('Space Grotesk'),local('Avenir Next'),local('Segoe UI');}"
    , "*{box-sizing:border-box;}"
    , "body{margin:0;font-family:ui,system-ui,sans-serif;background:radial-gradient(circle at 10% 10%,#f2e8d5 0,#f8f3ea 30%,#f5f7fb 70%);color:#1e1d1a;}"
    , "main{max-width:920px;margin:40px auto;padding:0 24px;}"
    , ".shell{background:rgba(255,255,255,0.8);border-radius:20px;padding:28px 32px;box-shadow:0 20px 60px rgba(20,20,20,0.12);backdrop-filter:blur(10px);border:1px solid rgba(255,255,255,0.5);}"
    , "h1{font-size:32px;margin:0 0 12px 0;}"
    , "p{line-height:1.6;}"
    , ".btn{display:inline-block;padding:10px 16px;border-radius:999px;background:#1f2937;color:#fff;text-decoration:none;font-weight:600;border:none;cursor:pointer;}"
    , ".btn + .btn{margin-left:8px;}"
    , ".btn.subtle{background:#e8e1d6;color:#2c2a25;}"
    , ".header{display:flex;justify-content:space-between;align-items:center;margin-bottom:20px;}"
    , ".actions{display:flex;gap:12px;align-items:center;}"
    , ".user{padding:6px 12px;border-radius:999px;background:#f0ebe2;font-weight:600;}"
    , ".card{display:flex;flex-direction:column;gap:12px;padding:18px;border-radius:16px;background:#fff;border:1px solid #eee;}"
    , "label{font-weight:600;}"
    , "input,select{padding:10px 12px;border-radius:12px;border:1px solid #ddd;font-size:14px;}"
    , "table{width:100%;border-collapse:collapse;margin-top:12px;}"
    , "th,td{text-align:left;padding:10px;border-bottom:1px solid #eee;font-size:14px;}"
    , ".footer{margin-top:24px;}"
    , ".alert{background:#fce8e8;color:#9b1c1c;padding:10px 12px;border-radius:10px;margin-bottom:16px;}"
    , "code{background:#f4f4f0;padding:2px 6px;border-radius:6px;}"
    ]
