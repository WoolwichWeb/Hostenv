module Hostenv.UI (renderPage) where

import Control.Monad (when, forM_)
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Hostenv.Provider.Protocol.V1.Admin hiding (Action(..), Observation(..), ServerResult(..))
import Hostenv.Provider.Protocol.V1.Projects
import Hostenv.UI.State
import Hostenv.UI.Access
import Hostenv.UI.Common
import Hostenv.UI.Dashboard
import Hostenv.UI.Layout
import Hostenv.UI.Permissions
import Hostenv.UI.Views
import Hostenv.UI.Elements
import Miso.Html.Element qualified as H
import Miso.Property (prop,key_)
import Miso.String (ms)

renderPage :: Context -> Page -> Content m a
renderPage cfg screen = case screen of
  WorkstationResult message -> adminPage cfg "/workstations" "Workstation access" $ do
    element H.h1_ [] "Workstation access"
    element H.p_ [] (toHtml message)
    element H.a_ [href_ (uiPath cfg "/workstations")] "Review workstation access"
  WorkstationAccess device grants -> adminPage cfg "/workstations" "Workstation access" $ do
    element H.h1_ [] "Workstation access"
    let accessForm key approve = element H.form_ [method_ "post",action_ (uiPath cfg ("/workstations?device=" <> key))] $ do
          when approve $ element H.button_ [prop "disabled" (not cfg.controls.enabled), name_ "action",value_ "allow"] "Allow administration from this workstation"
          element H.button_ [prop "disabled" (not cfg.controls.enabled), name_ "action",value_ "revoke"] "Revoke access"
    case device of
      Just key -> do
        element H.p_ [] (toHtml ("Only approve the address printed by your own CLI for " <> cfg.appRepository.url <> " on " <> cfg.appRepository.branch <> "."))
        element H.code_ [] (toHtml key)
        accessForm key True
      Nothing | null grants -> element H.p_ [] "You have no authorised workstations."
              | otherwise -> do
          element H.p_ [] "Compare the identifier with the end of the link printed by the CLI. You can authorise a workstation again by running hostenv status."
          forM_ grants $ \(key,expiry) -> do
            element H.code_ [] (toHtml key)
            element H.p_ [] (toHtml ("Access expires on " <> expiry <> "."))
            accessForm key False
  Dashboard destination receipt overview -> dashboard cfg destination receipt overview
  ServerAccess notice access identity change repository ->
    hostKeysPage cfg notice access identity change repository
  ConnectRepository repository problem -> repositorySetupPage cfg repository problem
  Migrate change -> migrationPage cfg change
  RegisterProject name repo replacement -> registerProjectPage cfg name repo replacement
  AddProject version repos -> addProjectPage cfg version repos
  ProjectAdded msg -> successPage cfg msg
  Login msg -> loginPage cfg msg
  Denied -> accessDeniedPage cfg
  Failed msg -> errorPage cfg msg
  ProjectFailed msg -> adminPage cfg "/" "Could not add project" $ do
    element H.p_ [class_ "alert"] (toHtml msg)
    element H.a_ [href_ (uiPath cfg "/repository-access")] "Review repository access"
    element H.p_ [] "If the project needs other private repositories, review their permissions and add the project again with the same name and branch."
    element H.a_ [href_ (uiPath cfg "/add-project")] "Back to Add project"
  SavedPermission suffix repo reason -> adminPage cfg "/repository-access" "Repository access saved" $ do
    element H.h1_ [] "Repository access saved"
    case repo of
      Nothing -> element H.p_ [] "Hostenv could not check for further inputs."
      Just name -> element H.p_ [] $ toHtml ("Hostenv couldn’t check which other repositories " <> name <> " needs." :: Text)
    element H.p_ [class_ "alert"] (toHtml (T.takeWhile (/= '\n') reason))
    element H.p_ [] "After fixing the problem, refresh the review. You don’t need to grant the same access again."
    element H.a_ [href_ (uiPath cfg ("/repository-access" <> suffix))] "Refresh review"
    diagnostic reason
  RepositoryAccess errors discovered suffix back allUses bulk target reconnect projects impact result ->
    adminPage cfg "/repository-access" "Repository access" $ do
      forM_ errors $ \reason -> do
        element H.p_ [class_ "alert"] (toHtml (T.takeWhile (/= '\n') reason))
        diagnostic reason
      when (discovered) $ element H.p_ [class_ "panel"] "The project declares further inputs. Review the additional permissions separately."
      let decision = case (result,target) of
            (Right review,Just key) -> case [e | e <- review.entries, e.scope == key] of
              [entry] -> Just review{entries=[entry],obsolete=[]}
              _ -> Nothing
            _ -> Nothing
          focused = isJust decision || case (result, target, reconnect) of
            (Right _, Nothing, Just _) -> not bulk
            _ -> False
      case (result,decision) of
        (Left reason,_) -> element H.p_ [class_ "alert"] (toHtml reason)
        (Right full,Just review) -> accessReview cfg suffix projects impact (Single back full.entries) review
        (Right review,Nothing) | target == Nothing -> accessReview cfg suffix projects impact
          (if bulk then Bulk back else maybe OverviewAccess Reconnect reconnect) review
        _ -> element H.p_ [class_ "alert"] "This use has changed. Open the full review and check the current repositories."
      element H.div_ [class_ "actions"] $ do
        let bulkReview = case (result,target) of (Right _,Nothing) -> bulk; _ -> False
        when (not focused && not bulkReview) $
          element H.a_ [href_ (uiPath cfg back)] (if bulk || target /= Nothing then "Back without changes" else "Back to Projects")
        when (not bulk && not focused) $
          element H.a_ [href_ (uiPath cfg ("/repository-access" <> allUses))] "Review all repositories"
        let failedCheck = case decision of
              Just review -> any (isJust . (.problem)) review.entries
              Nothing -> False
        when (not focused || failedCheck || not (null errors)) $
          element H.a_ [href_ (uiPath cfg ("/repository-access" <> suffix))] "Refresh review"
