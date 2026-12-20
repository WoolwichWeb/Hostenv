{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.UI.Repository (RepositoryView(..), configurationAction, accessLink, repositoryPanel) where

import Control.Monad (forM_, unless, when)
import Data.Maybe (isJust)
import Data.Text (Text)
import qualified Data.Text as T
import Data.Time (defaultTimeLocale, formatTime)
import Lucid

import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), uiPath)
import Hostenv.Provider.HostKeys (Access(..), Connection(..), Server(..), NodeTrust(..))
import Hostenv.Provider.RepositoryCheck

-- A failed configuration check can still have a current branch comparison.
-- Keep the recovery action in the task summary, and the comparison in place.
configurationAction :: AppConfig -> Bool -> Text -> Text -> Html ()
configurationAction cfg servers target reason = do
  div_ $ do
    h3_ "Server configuration check blocked"
    p_ (toHtml (T.strip (T.takeWhile (/= '\n') reason)))
    p_ "This check does not require server sign-in."
  accessLink cfg target (if servers then "&check&servers" else "&check")

accessLink :: AppConfig -> Text -> Text -> Html ()
accessLink cfg target returnTo = do
  let query | T.null target = ""
            | otherwise = "&scope=" <> target <> returnTo
  a_ [href_ (uiPath cfg ("/repository-access?branch" <> query))] "Review repository access"

data RepositoryView = ProjectOverview | ServerOverview | CheckResult (Maybe Text)

repositoryPanel :: AppConfig -> Text -> RepositoryView -> Either Text Access -> RepositoryStatus -> Html ()
repositoryPanel cfg csrf view access status = section_ [id_ "repository", class_ panelClass] $ do
  case view of
    CheckResult granted -> do
      h2_ "This check is complete"
      forM_ granted $ \repoName -> p_ $ do
        "Hostenv can now read "
        strong_ (toHtml repoName)
        " for the hosting provider."
    _ -> h2_ "Server configuration"
  div_ [role_ "status"] $ do
    case status.problem of
      Just (ConfigurationFailed comparison reason) -> do
        div_ [class_ "alert"] $ do
          h3_ "Hostenv couldn’t check the server configuration"
          p_ (toHtml (T.takeWhile (/= '\n') reason))
          details_ $ do
            summary_ "Show technical details"
            p_ $ "Could not evaluate the provider configuration at " >> code_ (toHtml comparison.remote)
            pre_ (toHtml reason)
        branch comparison
      Just (RetryConfiguration comparison reason) -> do
        p_ "The repository service is temporarily unavailable."
        forM_ status.retryAt $ \date -> p_ $ toHtml ("Hostenv will retry at " <> date)
        details_ $ summary_ "Show technical details" >> pre_ (toHtml reason)
        branch comparison
      Just (PermissionRequired comparison _ _) -> branch comparison
      _ -> forM_ status.problem showProblem
    case status.result of
      Unchecked | Just PermissionRequired {} <- status.problem -> pure ()
      Unchecked -> do
        p_ "No successful check yet."
        forM_ status.checkout $ \revision -> details_ $
          summary_ "Hostenv’s working copy" >> code_ (toHtml revision)
      Historical comparison -> details_ $ do
        summary_ (toHtml ("Historical result. Last successful check · " <> checkedAt comparison))
        p_ $ toHtml (comparison.inputs.url <> " · Branch " <> comparison.inputs.branch)
        revisions comparison
        automation
        keyList False comparison.keys
      Latest comparison -> do
        when (isJust comparison.inputs.publicKey) $ div_ [class_ "check-result"] $ do
          let total = length comparison.keys
          if total > 0 && all ((== Configured) . (.state)) comparison.keys
            then do
              p_ $ if total == 1 then "The latest settings include Hostenv’s deployment key for this server."
                else toHtml ("All " <> T.pack (show total) <> " servers list Hostenv’s deployment key in the latest settings.")
              when receipt $ p_ "No further action is needed for this check."
            else if total == 0 then p_ "There are no servers in these settings."
              else unless receipt $ strong_ "Server configuration checked."
          when (receipt || any ((/= Configured) . (.state)) comparison.keys) $
            p_ [class_ "note"] "Server sign-in is a separate check."
        unless receipt $ branch comparison
        unless (receipt && all ((== Configured) . (.state)) comparison.keys) $
          keyList True comparison.keys
  unless receipt $ do
    case status.problem of
      Just PermissionRequired {} -> pure ()
      Just ConfigurationFailed {} -> pure ()
      Just RetryConfiguration {} -> pure ()
      _ -> case status.result of
        Latest _ -> pure ()
        _ -> p_ [class_ "note"] $ toHtml repo.projectPath >> " · Branch " >> code_ (toHtml repo.branch)
    form_ [method_ "post", action_ (uiPath cfg "/deployment")] $ do
      input_ [type_ "hidden", name_ "csrf", value_ csrf]
      input_ [type_ "hidden", name_ "action", value_ "check-repository"]
      input_ [type_ "hidden", name_ "return", value_ returnTo]
      button_ [class_ "link", type_ "submit"] "Check for updates"
      span_ [class_ "note"] "Checks the provider branch on GitLab without deploying."
    when (returnTo == "projects") $
      script_ ("document.querySelector('#repository form').addEventListener('submit', event => { event.target.querySelector('button').textContent = 'Checking GitLab…'; });" :: Text)
  where
    receipt = case view of CheckResult _ -> True; _ -> False
    returnTo = case view of ServerOverview -> "access"; _ -> "projects"
    panelClass
      | receipt = "repository panel success"
      | returnTo == "projects" = "repository panel overview"
      | otherwise = "repository panel"
    automation :: Html ()
    automation = p_ $ if status.automatic then "Automatic deployments are enabled." else "Automatic deployments are off."
    branch :: Comparison -> Html ()
    branch comparison = do
      p_ [class_ "note branch"] $ do
        toHtml repo.projectPath
        " · Branch "
        code_ (toHtml repo.branch)
        " · "
        span_ (toHtml (describe comparison.relationship))
        " ("
        code_ (toHtml (T.take 8 comparison.remote))
        ")"
      details_ $ do
        summary_ "Comparison details"
        p_ $ "Latest change · " >> toHtml comparison.summary
        automation
        case status.problem of
          Just (PermissionRequired _ _ why) ->
            details_ $ summary_ "Show technical details" >> pre_ (toHtml why)
          Nothing -> p_ $ "Last successful check · " >> toHtml (checkedAt comparison)
          _ -> pure ()
        revisions comparison
    repo = cfg.appRepository
    checkedAt :: Comparison -> Text
    checkedAt comparison = T.pack (formatTime defaultTimeLocale "%F %T UTC" comparison.checked)
    revisions :: Comparison -> Html ()
    revisions comparison = do
      p_ ("Provider checkout · " >> code_ (toHtml cfg.appDataDir))
      p_ ("GitLab · " >> code_ (toHtml comparison.remote))
      p_ ("Hostenv’s working copy · " >> code_ (toHtml comparison.inputs.working))
      forM_ comparison.inputs.publicKey $ \key -> p_ ("Deployment key · " >> code_ (toHtml key))
    affected :: [Text] -> Text
    affected names
      | length names <= 3 = T.intercalate ", " names
      | otherwise = T.pack (show (length names)) <> " servers"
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
        strong_ (toHtml ("Review the unrestricted key on " <> affected duplicates <> ". "))
        "An unrestricted copy can bypass the SSH options on the same key. Check provider.deployPublicKeys and remove the unrestricted copy if those options should apply."
      if receipt && length keys <= 4 then rows else do
        let atRisk = [key.node | live, key <- keys, key.state == Missing, [Connected] <- [connection key]]
        unless (null atRisk) $ p_ $ strong_ $ toHtml $
          "The next deployment could remove SSH access to " <> affected atRisk <> "."
        details_ $ do
          summary_ "View server checks"
          rows
      when live $ do
        let missing = [key.node | key <- keys, key.state == Missing]
        unless (null missing) $
          p_ $ do
            strong_ (toHtml ("Deployment key missing on " <> affected missing <> ". "))
            a_ [href_ (if returnTo == "access" then "#authorise" else uiPath cfg "/host-keys#authorise")] "View key instructions"
        when (any (restricted . (.state)) keys) $
          p_ "Some keys have restrictions. Check whether they allow Hostenv to sign in before changing them."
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
  ConfigurationFailed _ reason -> details reason
  PermissionRequired _ _ reason -> details reason
  RetryConfiguration _ reason -> details reason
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
    "The automatic check timed out"
    forM_ revision $ \tip -> " at commit " >> code_ (toHtml tip)
    ". Select Check for updates to try again. See Deployments for the deployment result."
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
