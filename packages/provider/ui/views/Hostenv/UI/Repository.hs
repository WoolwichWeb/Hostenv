{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.UI.Repository (RepositoryView(..), configurationAction, accessLink, repositoryPanel) where

import Control.Monad (forM_, unless, when)
import Data.Maybe (isJust)
import Data.Text (Text)
import qualified Data.Text as T
import Data.Time (defaultTimeLocale, formatTime)
import Hostenv.Provider.Protocol.V1.Admin hiding (Action(..), Observation(..), ServerResult(..))
import Hostenv.Provider.Protocol.V1.Projects
import Hostenv.UI.State hiding (Comparison)
import Hostenv.UI.Common
import Hostenv.UI.Elements
import Miso.Html.Element qualified as H
import Miso.Property (prop,key_)
import Miso.String (ms)


-- A failed configuration check can still have a current branch comparison.
-- Keep the recovery action in the task summary, and the comparison in place.
configurationAction :: Context -> Bool -> Text -> Text -> Content m a
configurationAction cfg servers target reason = do
  element H.div_ [] $ do
    element H.h3_ [] "Server configuration check blocked"
    element H.p_ [] (toHtml (T.strip (T.takeWhile (/= '\n') reason)))
    element H.p_ [] "This check does not require server sign-in."
  accessLink cfg target (if servers then "&check&servers" else "&check")

accessLink :: Context -> Text -> Text -> Content m a
accessLink cfg target returnTo = do
  let query | T.null target = ""
            | otherwise = "&scope=" <> target <> returnTo
  element H.a_ [href_ (uiPath cfg ("/repository-access?branch" <> query))] "Review repository access"

data RepositoryView = ProjectOverview | ServerOverview | CheckResult (Maybe Text)

repositoryPanel :: Context -> RepositoryView -> Either Text Access -> RepositoryStatus -> Content m a
repositoryPanel cfg view access status = element H.section_ [id_ "repository", class_ panelClass] $ do
  case view of
    CheckResult granted -> do
      element H.h2_ [] "This check is complete"
      forM_ granted $ \repoName -> element H.p_ [] $ do
        "Hostenv can now read "
        element H.strong_ [] (toHtml repoName)
        " for the hosting provider."
    _ -> do
      element H.h2_ [] "Server configuration"
      element H.p_ [class_ "note branch"] $ toHtml repo.projectPath >> " · Branch " >> element H.code_ [] (toHtml repo.branch)
  element H.div_ [role_ "status"] $ do
    forM_ status.problem showProblem
    case status.result of
      Unchecked | Nothing <- status.problem ->
        element H.p_ [] $ if checksKey then "Check whether the settings on GitLab include the SSH key Hostenv uses to sign in to your servers."
             else "Compare the branch on GitLab with Hostenv’s working copy."
      Historical _ | Nothing <- status.problem ->
        element H.p_ [] "The previous result is out of date. Check the latest settings on GitLab."
      Latest comparison | isJust comparison.inputs.publicKey -> do
        let keys = comparison.keys
            configured = not (null keys) && all ((== Configured) . (.state)) keys
        element H.div_ [class_ "check-result"] $ do
          unless receipt $ element H.strong_ [] "Server configuration checked."
          if configured then do
            element H.p_ [] $ do
              "The latest settings on GitLab authorise Hostenv’s SSH deployment key for "
              case length keys of
                1 -> "this server."
                2 -> "both servers."
                n -> toHtml ("all " <> T.pack (show n) <> " servers.")
            element H.p_ [] "No further action is needed for this check."
          else when (null keys) $ element H.p_ [] "There are no servers in these settings."
          when receipt $ element H.p_ [class_ "note"] "Server sign-in is a separate check."
        unless (receipt && configured) $ keyList True keys
      Latest _ -> element H.p_ [] $ element H.strong_ [] "GitLab branch checked."
      _ -> pure ()
    unless receipt $ forM_ current $ \comparison -> do
      when (isJust status.problem) $ element H.p_ [] "Hostenv read the latest change on GitLab."
  unless receipt $ do
    element H.form_ [method_ "post", action_ (uiPath cfg "/deployment")] $ do
      input_ [type_ "hidden", name_ "action", value_ "check-repository"]
      input_ [type_ "hidden", name_ "return", value_ returnTo]
      element H.button_ [prop "disabled" (not cfg.controls.enabled), class_ (if recovering then "btn" else "link"), type_ "submit"] $
        if recovering then "Check configuration again" else "Check configuration"
      case status.problem of
        Just CheckTimedOut {} -> element H.span_ [class_ "note"] "Checking manually gives Hostenv more time."
        _ -> pure ()
      when projects $ element H.a_ [href_ (uiPath cfg "/host-keys#repository")] "View server details"
    element H.details_ [id_ "check-details"] $ do
      element H.summary_ [] "Check details"
      forM_ status.problem diagnostics
      case current of
        Just comparison -> do
          element H.p_ [] $ toHtml (describe comparison.relationship)
          case comparison.relationship of
            NewerLocal _ -> reviewLocalChanges
            Diverged _ _ -> reviewLocalChanges
            _ -> pure ()
          element H.p_ [] $ "Latest change · " >> toHtml comparison.summary
          unless (isJust status.problem) $ element H.p_ [] $ "Last successful check · " >> toHtml (checkedAt comparison)
          revisions comparison
        Nothing -> forM_ status.checkout $ \inputs ->
          element H.p_ [] ("Hostenv’s working copy · " >> element H.code_ [] (toHtml inputs.working))
      automation
      case status.result of
        Historical comparison -> do
          element H.h3_ [] (toHtml ("Historical result. Last successful check · " <> checkedAt comparison))
          element H.p_ [] $ toHtml (comparison.inputs.url <> " · Branch " <> comparison.inputs.branch)
          revisions comparison
          keyList False comparison.keys
        _ -> pure ()
      element H.p_ [] $ do
        "Hostenv checks the settings in a temporary copy. See "
        element H.a_ [href_ (uiPath cfg "/deployments")] "Deployments"
        " for deployment results."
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
    reviewLocalChanges :: Content m a
    reviewLocalChanges = element H.p_ [] "Review the changes in Hostenv’s working copy before updating either copy."
    -- Reading the branch can succeed even when the key check fails.
    current = case status.problem of
      Just (PermissionRequired c _ _) -> Just c
      Just (ConfigurationFailed c _) -> Just c
      Just (RetryConfiguration c _) -> Just c
      _ -> case status.result of
        Latest c -> Just c
        _ -> Nothing
    showProblem :: Problem -> Content m a
    showProblem problem = case problem of
      PermissionRequired {} -> pure () -- The task summary offers the scoped permission review.
      RetryConfiguration {} -> do
        element H.p_ [] "The repository service is temporarily unavailable."
        forM_ status.retryAt $ \date -> element H.p_ [] $ toHtml ("Hostenv will retry at " <> date)
      CheckTimedOut _ -> do
        element H.p_ [class_ "check-warning"] $ element H.strong_ [] "The automatic check took too long."
        element H.p_ [] $ if checksKey then "Hostenv couldn’t tell whether the settings on GitLab include its SSH deployment key."
             else "Hostenv couldn’t compare the branch on GitLab with its working copy."
      ConfigurationFailed _ reason -> do
        element H.p_ [class_ "check-warning"] $ element H.strong_ [] "Hostenv couldn’t check the deployment key."
        element H.p_ [] $ toHtml (T.takeWhile (/= '\n') reason)
      MissingBranch -> element H.p_ [] "GitLab has no branch with this name. Check the configured branch or restore it, then try again."
      LookupFailed _ -> element H.p_ [] "Could not look up the branch on GitLab. Check the connection and repository permissions, then try again."
      FetchFailed {} -> element H.p_ [] "Hostenv couldn’t compare the settings on GitLab with its copy. Open Check details to review the Git error."
      EvaluationFailed {} -> element H.p_ [] "Hostenv couldn’t read the server settings. Open Check details to see which change to review."
      LocalFailure _ -> element H.p_ [] "Hostenv couldn’t complete the configuration check. Open Check details to see what went wrong."
      InputsChanged -> element H.p_ [] "The working copy or deployment settings changed. Check the configuration again."
    automation :: Content m a
    automation = element H.p_ [] $ if status.automatic then "Automatic deployments are enabled." else "Automatic deployments are off."
    repo = cfg.appRepository
    checkedAt :: Comparison -> Text
    checkedAt comparison = T.pack (formatTime defaultTimeLocale "%F %T UTC" comparison.checked)
    revisions :: Comparison -> Content m a
    revisions comparison = do
      element H.p_ [] ("Provider checkout · " >> element H.code_ [] (toHtml (T.pack cfg.appDataDir)))
      element H.p_ [] ("GitLab commit · " >> element H.code_ [] (toHtml comparison.remote))
      element H.p_ [] ("Hostenv’s working copy · " >> element H.code_ [] (toHtml comparison.inputs.working))
      forM_ comparison.inputs.publicKey $ \key -> element H.p_ [] ("Deployment key · " >> element H.code_ [] (toHtml key))
    affected :: [Text] -> Text
    affected names
      | length names <= 3 = T.intercalate ", " names
      | otherwise = T.pack (show (length names)) <> " servers"
    keyList :: Bool -> [ServerKey] -> Content m a
    keyList live keys = unless (null keys) $ do
      let connection :: ServerKey -> [NodeTrust]
          connection key = [server.trust | Right snapshot <- [access], server <- snapshot.servers,
                              server.connection == keyConnection key]
          rows = element H.ul_ [] $ forM_ keys $ \key -> element H.li_ [] $ do
            element H.strong_ [] (toHtml key.node)
            case key.state of
              Missing -> " · Key missing"
              Configured -> " · Key configured"
              RestrictedKey restrictions -> do
                " · Key configured with restrictions "
                element H.code_ [] (toHtml (T.intercalate ", " restrictions))
              UnrestrictedDuplicate restrictions -> do
                element H.strong_ [] " · Unrestricted copy of the same key"
                " · Options on the restricted entry "
                element H.code_ [] (toHtml (T.intercalate ", " restrictions))
            when live $ case connection key of
              [Connected] -> do
                " · SSH sign-in successful."
                when (key.state == Missing) $ element H.strong_ [] " The next deployment could remove access. Add the key before deploying."
              [Refused _] -> " · SSH sign-in refused."
              [ConnectionProblem _] -> " · Server unreachable."
              [NeedsReview True] -> " · Review the changed key before reconnecting."
              [ReviewKey _ (_:_) _] -> " · Review the changed key before reconnecting."
              [NeedsReview False] -> " · Verify the server identity to check access."
              [ReviewKey _ [] _] -> " · Verify the server identity to check access."
              _ -> " · Check the server address. No matching connection was confirmed."
      let duplicates = [key.node | key <- keys, UnrestrictedDuplicate _ <- [key.state]]
      when (live && not (null duplicates)) $ element H.div_ [class_ "alert"] $ do
        element H.strong_ [] (toHtml ("Review the unrestricted key on " <> affected duplicates <> ". "))
        "An unrestricted copy can bypass the SSH options on the same key. Check provider.deployPublicKeys and remove the unrestricted copy if those options should apply."
      if receipt && length keys <= 4 then rows else do
        let atRisk = [key.node | live, key <- keys, key.state == Missing, [Connected] <- [connection key]]
        unless (null atRisk) $ element H.p_ [] $ element H.strong_ [] $ toHtml $
          "The next deployment could remove SSH access to " <> affected atRisk <> "."
        unless projects $ element H.details_ [] $ do
          element H.summary_ [] "View individual server results"
          rows
      when live $ do
        let missing = [key.node | key <- keys, key.state == Missing]
        unless (null missing) $
          element H.p_ [] $ do
            element H.strong_ [] (toHtml ("Deployment key missing on " <> affected missing <> ". "))
            element H.a_ [href_ (if returnTo == "access" then "#authorise" else uiPath cfg "/host-keys#authorise")] "View key instructions"
        when (any (restricted . (.state)) keys) $
          element H.p_ [] "Some keys have restrictions. Check whether they allow Hostenv to sign in before changing them."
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

diagnostics :: Problem -> Content m a
diagnostics problem = case problem of
  ConfigurationFailed comparison reason -> evaluation comparison.remote reason
  PermissionRequired _ _ reason -> element H.pre_ [] (toHtml reason)
  RetryConfiguration _ reason -> element H.pre_ [] (toHtml reason)
  LookupFailed reason -> element H.pre_ [] (toHtml reason)
  FetchFailed revision reason -> revisionTried revision >> element H.pre_ [] (toHtml reason)
  CheckTimedOut revision -> forM_ revision revisionTried
  EvaluationFailed revision reason -> evaluation revision reason
  LocalFailure reason -> element H.pre_ [] (toHtml reason)
  MissingBranch -> pure ()
  InputsChanged -> pure ()
  where
    evaluation :: Text -> Text -> Content m a
    evaluation revision reason = do
      element H.p_ [] $ "Could not evaluate the provider configuration at " >> element H.code_ [] (toHtml revision)
      element H.pre_ [] (toHtml reason)
    revisionTried :: Text -> Content m a
    revisionTried revision = element H.p_ [] $ "GitLab commit Hostenv tried to check · " >> element H.code_ [] (toHtml revision)
