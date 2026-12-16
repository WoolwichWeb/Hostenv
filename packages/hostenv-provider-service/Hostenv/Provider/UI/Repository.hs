{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.UI.Repository (repositoryPanel) where

import Control.Monad (forM_, unless, when)
import Data.Text (Text)
import qualified Data.Text as T
import Data.Time (defaultTimeLocale, formatTime)
import Lucid

import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), uiPath)
import Hostenv.Provider.HostKeys (Access(..), Server(..), NodeTrust(..))
import Hostenv.Provider.RepositoryCheck

repositoryPanel :: AppConfig -> Text -> Text -> Either Text Access -> RepositoryStatus -> Html ()
repositoryPanel cfg csrf returnTo access status = section_ [id_ "repository", class_ "repository"] $ do
  h2_ "Provider repository"
  p_ $ do
    strong_ (toHtml repo.projectPath)
    " · Branch "
    code_ (toHtml repo.branch)
    if status.automatic then " · Automatic deployments are enabled." else " · Automatic deployments are off."
  div_ [role_ "status"] $ do
    forM_ status.problem showProblem
    case status.result of
      Unchecked -> do
        p_ "No successful check yet."
        forM_ status.checkout $ \revision -> p_ ("Hostenv’s working copy · " >> code_ (toHtml revision))
      Historical comparison -> do
        p_ $ strong_ "Historical result. " >> "Check for updates to compare the current settings and revisions."
        details_ $ do
          summary_ (toHtml ("Last successful check · " <> checkedAt comparison))
          p_ $ toHtml (comparison.inputs.url <> " · Branch " <> comparison.inputs.branch)
          revisions comparison
          keyList False comparison.keys
      Latest comparison -> do
        p_ $ do
          strong_ (toHtml (describe comparison.relationship))
          " Last successful check · "
          toHtml (checkedAt comparison)
        p_ $ "Latest change · " >> toHtml comparison.summary
        keyList True comparison.keys
        details_ (summary_ "Compared revisions and deployment key" >> revisions comparison)
  form_ [method_ "post", action_ (uiPath cfg "/deployment")] $ do
    input_ [type_ "hidden", name_ "csrf", value_ csrf]
    input_ [type_ "hidden", name_ "action", value_ "check-repository"]
    input_ [type_ "hidden", name_ "return", value_ returnTo]
    button_ [class_ "btn", type_ "submit"] "Check for updates"
    span_ " Checks GitLab without updating the working copy or deploying."
  when (returnTo == "projects") $
    script_ ("document.querySelector('#repository form').addEventListener('submit', event => { event.target.querySelector('button').textContent = 'Checking GitLab…'; });" :: Text)
  where
    repo = cfg.appRepository
    checkedAt :: Comparison -> Text
    checkedAt comparison = T.pack (formatTime defaultTimeLocale "%F %T UTC" comparison.checked)
    revisions :: Comparison -> Html ()
    revisions comparison = do
      p_ ("Provider checkout · " >> code_ (toHtml cfg.appDataDir))
      p_ ("GitLab · " >> code_ (toHtml comparison.remote))
      p_ ("Hostenv’s working copy · " >> code_ (toHtml comparison.inputs.working))
      forM_ comparison.inputs.publicKey $ \key -> p_ ("Deployment key · " >> code_ (toHtml key))
    keyList :: Bool -> [ServerKey] -> Html ()
    keyList live keys = unless (null keys) $ do
      let connection :: ServerKey -> [NodeTrust]
          connection key = [server.trust | Right snapshot <- [access], server <- snapshot.servers,
                              server.connection == keyConnection key]
          rows = ul_ $ forM_ keys $ \key -> li_ $ do
            strong_ (toHtml key.node)
            case key.state of
              Missing -> " · Key missing"
              Configured -> " · Key configured"
              RestrictedKey restrictions -> do
                " · Key configured with restrictions "
                code_ (toHtml (T.intercalate ", " restrictions))
              UnrestrictedDuplicate restrictions -> do
                strong_ " · Unrestricted copy of the same key"
                " · Options on the restricted entry "
                code_ (toHtml (T.intercalate ", " restrictions))
            when live $ case connection key of
              [Connected] -> do
                " · SSH sign-in successful."
                when (key.state == Missing) $ strong_ " The next deployment could remove access. Add the key before deploying."
              [Refused _] -> " · SSH sign-in refused."
              [ConnectionProblem _] -> " · Server unreachable."
              [NeedsReview _] -> " · Verify the server identity to check access."
              [ReviewKey {}] -> " · Verify the server identity to check access."
              _ -> " · Check the server address. No matching connection was confirmed."
      let duplicates = [key.node | key <- keys, UnrestrictedDuplicate _ <- [key.state]]
      when (live && not (null duplicates)) $ div_ [class_ "alert"] $ do
        strong_ (toHtml ("Review the unrestricted key on " <> T.intercalate ", " duplicates <> ". "))
        "An unrestricted copy can bypass the SSH options on the same key. Check provider.deployPublicKeys and remove the unrestricted copy if those options should apply."
      if length keys <= 4 then rows else do
        let atRisk = [key.node | live, key <- keys, key.state == Missing, [Connected] <- [connection key]]
        unless (null atRisk) $ p_ $ strong_ $ toHtml $
          "The next deployment could remove SSH access to " <> T.intercalate ", " atRisk <> "."
        details_ $ do
          summary_ (toHtml ("Deployment key and SSH access · " <> T.pack (show (length keys)) <> " servers"))
          rows
      when live $ do
        when (any ((== Missing) . (.state)) keys) $
          p_ $ do
            "Add the public key only to the configurations marked missing. "
            a_ [href_ (if returnTo == "access" then "#authorise" else uiPath cfg "/host-keys#authorise")] "View key instructions"
        when (any (restricted . (.state)) keys) $
          p_ "Keep the existing restrictions. Check whether they allow Hostenv to sign in."
        when (any ((/= Missing) . (.state)) keys) $
          p_ $ do
            "Check "
            a_ [href_ (uiPath cfg "/")] "Deployment status on Projects"
            " to see what has been deployed."
    restricted (RestrictedKey _) = True
    restricted _ = False

describe :: Relationship -> Text
describe relationship = case relationship of
  Current -> "Repository up to date."
  NewerRemote n -> "GitLab is " <> commits n <> " ahead of Hostenv."
  NewerLocal n -> "Hostenv has " <> commits n <> " missing from GitLab."
  Diverged local remote -> "The histories have diverged. Hostenv has " <> commits local <>
    " and GitLab has " <> commits remote <> " missing from the other copy."
  where
    commits 1 = "one commit"
    commits n = T.pack (show n) <> " commits"

showProblem :: Problem -> Html ()
showProblem problem = div_ [class_ "alert"] $ do
  h3_ "Repository check failed"
  problemDetails problem

problemDetails :: Problem -> Html ()
problemDetails problem = case problem of
  MissingBranch -> "GitLab has no branch with this name. Check the configured branch or restore it, then check for updates."
  LookupFailed reason -> do
    "Could not look up the branch on GitLab. Check the connection and repository permissions, then try again."
    details reason
  FetchFailed revision reason -> do
    "Could not compare GitLab commit "
    code_ (toHtml revision)
    ". Check the Git error and try again."
    details reason
  CheckTimedOut revision -> do
    "The automatic check timed out at commit "
    code_ (toHtml revision)
    ". Select Check for updates to try again. See Deployment status on Projects for the deployment result."
  EvaluationFailed revision reason -> do
    "Could not evaluate the provider configuration at "
    code_ (toHtml revision)
    ". Check the plan for this revision and try again."
    details reason
  LocalFailure reason -> "Could not check the provider repository. Check the service configuration and try again." >> details reason
  InputsChanged -> "The working copy or deployment settings changed. Check for updates again."
  where
    details :: Text -> Html ()
    details reason = details_ (summary_ "Show technical details" >> pre_ (toHtml reason))
