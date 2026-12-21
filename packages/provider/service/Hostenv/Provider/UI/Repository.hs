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
    _ -> do
      h2_ "Server configuration"
      p_ [class_ "note branch"] $ toHtml repo.projectPath >> " · Branch " >> code_ (toHtml repo.branch)
  div_ [role_ "status"] $ do
    forM_ status.problem showProblem
    case status.result of
      Unchecked | Nothing <- status.problem ->
        p_ $ if checksKey then "Check whether the settings on GitLab include the SSH key Hostenv uses to sign in to your servers."
             else "Compare the branch on GitLab with Hostenv’s working copy."
      Historical _ | Nothing <- status.problem ->
        p_ "The previous result is out of date. Check the latest settings on GitLab."
      Latest comparison | isJust comparison.inputs.publicKey -> do
        let keys = comparison.keys
            configured = not (null keys) && all ((== Configured) . (.state)) keys
        div_ [class_ "check-result"] $ do
          unless receipt $ strong_ "Server configuration checked."
          if configured then do
            p_ $ do
              "The latest settings on GitLab authorise Hostenv’s SSH deployment key for "
              case length keys of
                1 -> "this server."
                2 -> "both servers."
                n -> toHtml ("all " <> T.pack (show n) <> " servers.")
            p_ "No further action is needed for this check."
          else when (null keys) $ p_ "There are no servers in these settings."
          when receipt $ p_ [class_ "note"] "Server sign-in is a separate check."
        unless (receipt && configured) $ keyList True keys
      Latest _ -> p_ $ strong_ "GitLab branch checked."
      _ -> pure ()
    unless receipt $ forM_ current $ \comparison -> do
      when (isJust status.problem) $ p_ "Hostenv read the latest change on GitLab."
  unless receipt $ do
    form_ [method_ "post", action_ (uiPath cfg "/deployment")] $ do
      input_ [type_ "hidden", name_ "csrf", value_ csrf]
      input_ [type_ "hidden", name_ "action", value_ "check-repository"]
      input_ [type_ "hidden", name_ "return", value_ returnTo]
      button_ [class_ (if recovering then "btn" else "link"), type_ "submit"] $
        if recovering then "Check configuration again" else "Check configuration"
      case status.problem of
        Just CheckTimedOut {} -> span_ [class_ "note"] "Checking manually gives Hostenv more time."
        _ -> pure ()
      when projects $ a_ [href_ (uiPath cfg "/host-keys#repository")] "View server details"
    details_ [id_ "check-details"] $ do
      summary_ "Check details"
      forM_ status.problem diagnostics
      case current of
        Just comparison -> do
          p_ $ toHtml (describe comparison.relationship)
          case comparison.relationship of
            NewerLocal _ -> reviewLocalChanges
            Diverged _ _ -> reviewLocalChanges
            _ -> pure ()
          p_ $ "Latest change · " >> toHtml comparison.summary
          unless (isJust status.problem) $ p_ $ "Last successful check · " >> toHtml (checkedAt comparison)
          revisions comparison
        Nothing -> forM_ status.checkout $ \inputs ->
          p_ ("Hostenv’s working copy · " >> code_ (toHtml inputs.working))
      automation
      case status.result of
        Historical comparison -> do
          h3_ (toHtml ("Historical result. Last successful check · " <> checkedAt comparison))
          p_ $ toHtml (comparison.inputs.url <> " · Branch " <> comparison.inputs.branch)
          revisions comparison
          keyList False comparison.keys
        _ -> pure ()
      p_ $ do
        "Hostenv checks the settings in a temporary copy. See "
        a_ [href_ (uiPath cfg "/deployments")] "Deployments"
        " for deployment results."
    when projects $
      script_ ("document.querySelector('#repository form').addEventListener('submit', event => { event.target.querySelector('button').textContent = 'Checking GitLab…'; });" :: Text)
  where
    receipt = case view of CheckResult _ -> True; _ -> False
    projects = case view of ProjectOverview -> True; _ -> False
    returnTo = case view of ServerOverview -> "access"; _ -> "projects"
    panelClass
      | receipt = "repository panel success"
      | projects = "repository panel overview"
      | otherwise = "repository panel"
    checksKey = isJust (status.checkout >>= (.publicKey))
    recovering = case status.problem of
      Just PermissionRequired {} -> False
      Just RetryConfiguration {} -> False
      other -> isJust other
    reviewLocalChanges :: Html ()
    reviewLocalChanges = p_ "Review the changes in Hostenv’s working copy before updating either copy."
    -- Reading the branch can succeed even when the key check fails.
    current = case status.problem of
      Just (PermissionRequired c _ _) -> Just c
      Just (ConfigurationFailed c _) -> Just c
      Just (RetryConfiguration c _) -> Just c
      _ -> case status.result of
        Latest c -> Just c
        _ -> Nothing
    showProblem :: Problem -> Html ()
    showProblem problem = case problem of
      PermissionRequired {} -> pure () -- The task summary offers the scoped permission review.
      RetryConfiguration {} -> do
        p_ "The repository service is temporarily unavailable."
        forM_ status.retryAt $ \date -> p_ $ toHtml ("Hostenv will retry at " <> date)
      CheckTimedOut _ -> do
        p_ [class_ "check-warning"] $ strong_ "The automatic check took too long."
        p_ $ if checksKey then "Hostenv couldn’t tell whether the settings on GitLab include its SSH deployment key."
             else "Hostenv couldn’t compare the branch on GitLab with its working copy."
      ConfigurationFailed _ reason -> do
        p_ [class_ "check-warning"] $ strong_ "Hostenv couldn’t check the deployment key."
        p_ $ toHtml (T.takeWhile (/= '\n') reason)
      MissingBranch -> p_ "GitLab has no branch with this name. Check the configured branch or restore it, then try again."
      LookupFailed _ -> p_ "Could not look up the branch on GitLab. Check the connection and repository permissions, then try again."
      FetchFailed {} -> p_ "Hostenv couldn’t compare the settings on GitLab with its copy. Open Check details to review the Git error."
      EvaluationFailed {} -> p_ "Hostenv couldn’t read the server settings. Open Check details to see which change to review."
      LocalFailure _ -> p_ "Hostenv couldn’t complete the configuration check. Open Check details to see what went wrong."
      InputsChanged -> p_ "The working copy or deployment settings changed. Check the configuration again."
    automation :: Html ()
    automation = p_ $ if status.automatic then "Automatic deployments are enabled." else "Automatic deployments are off."
    repo = cfg.appRepository
    checkedAt :: Comparison -> Text
    checkedAt comparison = T.pack (formatTime defaultTimeLocale "%F %T UTC" comparison.checked)
    revisions :: Comparison -> Html ()
    revisions comparison = do
      p_ ("Provider checkout · " >> code_ (toHtml cfg.appDataDir))
      p_ ("GitLab commit · " >> code_ (toHtml comparison.remote))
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
              [NeedsReview True] -> " · Review the changed key before reconnecting."
              [ReviewKey _ (_:_) _] -> " · Review the changed key before reconnecting."
              [NeedsReview False] -> " · Verify the server identity to check access."
              [ReviewKey _ [] _] -> " · Verify the server identity to check access."
              _ -> " · Check the server address. No matching connection was confirmed."
      let duplicates = [key.node | key <- keys, UnrestrictedDuplicate _ <- [key.state]]
      when (live && not (null duplicates)) $ div_ [class_ "alert"] $ do
        strong_ (toHtml ("Review the unrestricted key on " <> affected duplicates <> ". "))
        "An unrestricted copy can bypass the SSH options on the same key. Check provider.deployPublicKeys and remove the unrestricted copy if those options should apply."
      if receipt && length keys <= 4 then rows else do
        let atRisk = [key.node | live, key <- keys, key.state == Missing, [Connected] <- [connection key]]
        unless (null atRisk) $ p_ $ strong_ $ toHtml $
          "The next deployment could remove SSH access to " <> affected atRisk <> "."
        unless projects $ details_ $ do
          summary_ "View individual server results"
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
  Current -> "Hostenv’s copy is up to date."
  NewerRemote n -> "GitLab is " <> commits n <> " ahead of Hostenv."
  NewerLocal n -> "Hostenv has " <> commits n <> " missing from GitLab."
  Diverged local remote -> "The histories have diverged. Hostenv has " <> commits local <>
    " and GitLab has " <> commits remote <> " missing from the other copy."
  where
    commits 1 = "one commit"
    commits n = T.pack (show n) <> " commits"

diagnostics :: Problem -> Html ()
diagnostics problem = case problem of
  ConfigurationFailed comparison reason -> evaluation comparison.remote reason
  PermissionRequired _ _ reason -> pre_ (toHtml reason)
  RetryConfiguration _ reason -> pre_ (toHtml reason)
  LookupFailed reason -> pre_ (toHtml reason)
  FetchFailed revision reason -> revisionTried revision >> pre_ (toHtml reason)
  CheckTimedOut revision -> forM_ revision revisionTried
  EvaluationFailed revision reason -> evaluation revision reason
  LocalFailure reason -> pre_ (toHtml reason)
  MissingBranch -> pure ()
  InputsChanged -> pure ()
  where
    evaluation :: Text -> Text -> Html ()
    evaluation revision reason = do
      p_ $ "Could not evaluate the provider configuration at " >> code_ (toHtml revision)
      pre_ (toHtml reason)
    revisionTried :: Text -> Html ()
    revisionTried revision = p_ $ "GitLab commit Hostenv tried to check · " >> code_ (toHtml revision)
