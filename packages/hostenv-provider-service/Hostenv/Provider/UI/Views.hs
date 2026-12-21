{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.UI.Views
  ( loginPage
  , repositorySetupPage
  , migrationPage
  , accessDeniedPage
  , page
  , registerProjectPage
  , addProjectPage
  , successPage
  , errorPage
  ) where

import Data.Int (Int64)
import Data.Text (Text)
import qualified Data.Text as T
import Lucid
import Hostenv.Provider.UI.Layout (page, adminPage)

import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), uiPath)
import Hostenv.Provider.DB (SessionInfo(..), User(..))
import Hostenv.Provider.Gitlab (GitlabProject(..))
import Hostenv.Provider.Migration (ChangeState(..), Preview(..))

repositorySetupPage :: AppConfig -> ProviderRepository -> Text -> Maybe Text -> Html ()
repositorySetupPage cfg repository csrf problem =
  page cfg "Connect provider repository" $ do
    h1_ "Connect provider repository"
    p_ $ do
      code_ (toHtml repository.url)
      " on branch "
      code_ (toHtml repository.branch)
    p_ "Use a GitLab account that can push to this branch. After connecting the repository, set up its webhook on Deployments to deploy changes automatically."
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
        a_ [href_ (uiPath cfg "/repository-access?migration")] "Review repository access"
        form Nothing "Prepare migration"
      KeySetup _ details -> showLog details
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
      SupersededPublication reason details -> do
        alertBox reason
        showLog details
        form Nothing "Prepare again"
      Publishing -> p_ "Publishing the reviewed migration."
      Published warnings details _ -> do
        mapM_ alertBox warnings
        pre_ (toHtml details)
        a_ [class_ "btn", href_ (uiPath cfg "/host-keys")] "Set up deployment access"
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

registerProjectPage :: AppConfig -> SessionInfo -> Text -> (Text, Text) -> Maybe (Int64,Int64) -> Html ()
registerProjectPage cfg sess name (host, repo) replacement =
  adminPage cfg "/" "Set up automatic updates" $ do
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
      case replacement of
        Nothing -> pure ()
        Just (previous,current) -> do
          p_ $ do
            "The GitLab project at this address has changed. Check the project ID in GitLab before continuing. Hostenv will accept pushes from project "
            strong_ (toHtml (show current))
            " and stop accepting them from project "
            strong_ (toHtml (show previous))
            "."
          p_ "Hostenv will create a new webhook address and secret. You can remove the old webhook in GitLab under Settings → Webhooks."
          input_ [type_ "hidden", name_ "previous", value_ (T.pack (show previous))]
          input_ [type_ "hidden", name_ "replacement", value_ (T.pack (show current))]
      div_ [class_ "actions"] $ do
        button_ [class_ "btn", type_ "submit"] "Create GitLab webhook"
        a_ [href_ (uiPath cfg "/")] "Cancel"

addProjectPage :: AppConfig -> SessionInfo -> Text -> [GitlabProject] -> Html ()
addProjectPage cfg sess version repos =
  adminPage cfg "/" "Add project" $ do
    h1_ "Add project"
    p_ "Choose a GitLab repository. Leave the organisation and project fields blank to use the repository path."
    form_ [method_ "post", class_ "card"] $ do
      input_ [type_ "hidden", name_ "csrf", value_ csrfToken]
      label_ [for_ "project-repository"] "Repository"
      select_ [id_ "project-repository", name_ "repo_id"] (mconcat (map renderRepoOption repos))
      label_ [for_ "project-branch"] "Hostenv configuration branch"
      input_ [id_ "project-branch", type_ "text", name_ "branch", placeholder_ "Repository default branch"]
      p_ "Leave this blank to use the selected repository's default branch, or enter the branch containing the project's .hostenv settings."
      label_ [for_ "project-organisation"] "Organisation (optional)"
      input_ [id_ "project-organisation", type_ "text", name_ "org", placeholder_ "organisation"]
      label_ [for_ "project-name"] "Project name (optional)"
      input_ [id_ "project-name", type_ "text", name_ "project", placeholder_ "project"]
      label_ $ do
        input_ [type_ "checkbox", name_ "approve", value_ version]
        " Allow Hostenv to read this repository as "
        strong_ (toHtml sess.sessionUser.userUsername)
        " if the new project needs private access."
      p_ "Adding a project also sets up automatic updates. If webhook setup fails, any read permission you approved is kept."
      div_ [class_ "actions"] $ do
        button_ [class_ "btn", type_ "submit"] "Add project"
        a_ [href_ (uiPath cfg "/")] "Cancel"
  where
    SessionInfo { sessionCsrf = csrfToken } = sess
    renderRepoOption :: GitlabProject -> Html ()
    renderRepoOption repo =
      let GitlabProject { glProjectId = repoId, glProjectPath = repoPath } = repo
       in option_ [value_ (T.pack (show repoId))] (toHtml repoPath)

successPage :: AppConfig -> Text -> Html ()
successPage cfg msg =
  adminPage cfg "/" "Project added" $ do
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
