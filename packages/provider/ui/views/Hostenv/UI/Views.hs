{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.UI.Views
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
import Hostenv.Provider.Protocol.V1.Admin hiding (Action(..), Observation(..), ServerResult(..))
import Hostenv.Provider.Protocol.V1.Projects
import Hostenv.UI.State
import Hostenv.UI.Common
import Hostenv.UI.Elements
import Miso.Html.Element qualified as H
import Miso.Property (prop,key_)
import Miso.String (ms)
import Hostenv.UI.Layout (page, adminPage)


repositorySetupPage :: Context -> ProviderRepository -> Maybe Text -> Content m a
repositorySetupPage cfg repository problem =
  page cfg "Connect provider repository" $ do
    element H.h1_ [] "Connect provider repository"
    element H.p_ [] $ do
      element H.code_ [] (toHtml repository.url)
      " on branch "
      element H.code_ [] (toHtml repository.branch)
    element H.p_ [] "Use a GitLab account that can push to this branch. After connecting the repository, set up its webhook on Deployments to deploy changes automatically."
    maybe mempty alertBox problem
    element H.form_ [method_ "post", action_ (uiPath cfg "/setup")] $ do
      element H.button_ [prop "disabled" (not cfg.controls.enabled), type_ "submit", name_ "action", value_ "connect"] "Connect repository"


loginPage :: Context -> Maybe Text -> Content m a
loginPage cfg mMsg =
  page cfg "Hostenv provider" $ do
    maybe mempty alertBox mMsg
    element H.h1_ [] "Hostenv provider"
    case cfg.loginEnabled of
      False -> element H.p_ [] "GitLab sign-in is not configured for this provider."
      True -> do
        element H.p_ [] "Sign in with GitLab to manage provider projects."
        loginButtons
  where
    Context { appGitlabHosts = hosts } = cfg
    loginButtons :: Content m a
    loginButtons =
      if length hosts <= 1
        then element H.a_ [class_ "btn", href_ (uiPath cfg "/oauth/gitlab/start")] "Sign in with GitLab"
        else mconcat (map renderHost hosts)
    renderHost :: Text -> Content m a
    renderHost host =
      element H.a_ [class_ "btn", href_ (uiPath cfg ("/oauth/gitlab/start?host=" <> host))] $ do
        toHtml ("Sign in with " :: Text)
        toHtml host

accessDeniedPage :: Context -> Content m a
accessDeniedPage cfg =
  page cfg "Access denied" $ do
    element H.h1_ [] "Access denied"
    element H.p_ [] "Your account does not have administrator access to this provider."
    element H.a_ [class_ "btn subtle", href_ (uiPath cfg "/logout")] "Sign out"

migrationPage :: Context -> ChangeState -> Content m a
migrationPage cfg migration =
  page cfg "Migrate to Tack" $ do
    element H.h1_ [] "Migrate to Tack"
    case migration of
      AwaitingPreview details -> do
        element H.p_ [] "Prepare the provider in a separate checkout. Hostenv cannot migrate exact dependency versions from flake.lock. Review the new pins and deployment plan before publishing."
        showLog details
        element H.a_ [href_ (uiPath cfg "/repository-access?migration")] "Review repository access"
        form Nothing "Prepare migration"
      KeySetup _ details -> showLog details
      Preparing -> element H.p_ [] "Preparing the migration and checking the deployment plan."
      ReadyToPublish preview details problem -> do
        element H.p_ [] $ do
          "Review the changes before committing and pushing to "
          element H.code_ [] (toHtml preview.target)
          "."
        mapM_ alertBox preview.warnings
        showLog details
        element H.pre_ [] (toHtml preview.diff)
        mapM_ alertBox problem
        form (Just preview.tree) "Commit and push"
        form Nothing "Prepare again"
      SupersededPublication reason details -> do
        alertBox reason
        showLog details
        form Nothing "Prepare again"
      Publishing -> element H.p_ [] "Publishing the reviewed migration."
      Published warnings details _ -> do
        mapM_ alertBox warnings
        element H.pre_ [] (toHtml details)
        element H.a_ [class_ "btn", href_ (uiPath cfg "/host-keys")] "Set up deployment access"
    element H.a_ [class_ "btn subtle", href_ (uiPath cfg "/migration")] "Refresh status"
  where
    showLog :: Text -> Content m a
    showLog details = element H.details_ [] $ do
      element H.summary_ [] "Migration log"
      element H.pre_ [] (toHtml details)
    form :: Maybe Text -> Text -> Content m a
    form reviewed label = element H.form_ [method_ "post", class_ "card"] $ do
      maybe mempty (\tree -> input_ [type_ "hidden", name_ "tree", value_ tree]) reviewed
      element H.button_ [prop "disabled" (not cfg.controls.enabled), class_ "btn", type_ "submit"] (toHtml label)

registerProjectPage :: Context -> Text -> (Text, Text) -> Maybe (Int64,Int64) -> Content m a
registerProjectPage cfg name (host, repo) replacement =
  adminPage cfg "/" "Set up automatic updates" $ do
    element H.h1_ [] "Set up automatic updates"
    element H.p_ [] $ do
      "Create a GitLab webhook for "
      element H.strong_ [] (toHtml (host <> "/" <> repo))
      " using the existing Tack pin "
      element H.code_ [] (toHtml name)
      ". Future pushes can trigger deployments."
    element H.form_ [method_ "post", action_ (uiPath cfg "/register-project"), class_ "card"] $ do
      input_ [type_ "hidden", name_ "pin", value_ name]
      input_ [type_ "hidden", name_ "host", value_ host]
      input_ [type_ "hidden", name_ "repository", value_ repo]
      case replacement of
        Nothing -> pure ()
        Just (previous,current) -> do
          element H.p_ [] $ do
            "The GitLab project at this address has changed. Check the project ID in GitLab before continuing. Hostenv will accept pushes from project "
            element H.strong_ [] (toHtml (T.pack (show current)))
            " and stop accepting them from project "
            element H.strong_ [] (toHtml (T.pack (show previous)))
            "."
          element H.p_ [] "Hostenv will create a new webhook address and secret. You can remove the old webhook in GitLab under Settings → Webhooks."
          input_ [type_ "hidden", name_ "previous", value_ (T.pack (show previous))]
          input_ [type_ "hidden", name_ "replacement", value_ (T.pack (show current))]
      element H.div_ [class_ "actions"] $ do
        element H.button_ [prop "disabled" (not cfg.controls.enabled), class_ "btn", type_ "submit"] "Create GitLab webhook"
        element H.a_ [href_ (uiPath cfg "/")] "Cancel"

addProjectPage :: Context -> Text -> [GitlabProject] -> Content m a
addProjectPage cfg version repos =
  adminPage cfg "/" "Add project" $ do
    element H.h1_ [] "Add project"
    element H.p_ [] "Choose a GitLab repository. Leave the organisation and project fields blank to use the repository path."
    element H.form_ [method_ "post", class_ "card"] $ do
      element H.label_ [for_ "project-repository"] "Repository"
      element H.select_ [id_ "project-repository", name_ "repo_id"] (mconcat (map renderRepoOption repos))
      element H.label_ [for_ "project-branch"] "Hostenv configuration branch"
      input_ [id_ "project-branch", type_ "text", name_ "branch", placeholder_ "Repository default branch"]
      element H.p_ [] "Leave this blank to use the selected repository's default branch, or enter the branch containing the project's .hostenv settings."
      element H.label_ [for_ "project-organisation"] "Organisation (optional)"
      input_ [id_ "project-organisation", type_ "text", name_ "org", placeholder_ "organisation"]
      element H.label_ [for_ "project-name"] "Project name (optional)"
      input_ [id_ "project-name", type_ "text", name_ "project", placeholder_ "project"]
      element H.label_ [] $ do
        input_ [type_ "checkbox", name_ "approve", value_ version]
        " Allow Hostenv to read this repository as "
        element H.strong_ [] (toHtml cfg.signedIn)
        " if the new project needs private access."
      element H.p_ [] "Adding a project also sets up automatic updates. If webhook setup fails, any read permission you approved is kept."
      element H.div_ [class_ "actions"] $ do
        element H.button_ [prop "disabled" (not cfg.controls.enabled), class_ "btn", type_ "submit"] "Add project"
        element H.a_ [href_ (uiPath cfg "/")] "Cancel"
  where
    renderRepoOption :: GitlabProject -> Content m a
    renderRepoOption repo =
      let GitlabProject { glProjectId = repoId, glProjectPath = repoPath } = repo
       in element H.option_ [value_ (T.pack (show repoId))] (toHtml repoPath)

successPage :: Context -> Text -> Content m a
successPage cfg msg =
  adminPage cfg "/" "Project added" $ do
    element H.h1_ [] "Project added"
    element H.p_ [] (toHtml msg)
    element H.a_ [class_ "btn", href_ (uiPath cfg "/")] "Back to projects"

errorPage :: Context -> Text -> Content m a
errorPage cfg msg =
  page cfg "Something went wrong" $ do
    element H.h1_ [] "Something went wrong"
    alertBox msg
    element H.a_ [class_ "btn subtle", href_ (uiPath cfg "/")] "Back to projects"

alertBox :: Text -> Content m a
alertBox msg =
  element H.div_ [class_ "alert"] (toHtml msg)
