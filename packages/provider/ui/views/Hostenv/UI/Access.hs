{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.UI.Access (AccessNotice(..), hostKeysPage) where

import Control.Monad (forM_, unless, when)
import qualified Data.Map.Strict as Map
import Data.List (sortOn)
import Data.List.NonEmpty (NonEmpty(..))
import Data.Text (Text)
import qualified Data.Text as T
import Data.Time (defaultTimeLocale, formatTime)
import Hostenv.Provider.Protocol.V1.Admin hiding (Comparison(..), Action(..), Observation(..), ServerResult(..))
import Hostenv.Provider.Protocol.V1.Projects
import Hostenv.UI.State
import Hostenv.Provider.Progress qualified as E
import Hostenv.UI.Common
import Hostenv.UI.Elements
import Miso.Html.Element qualified as H
import Miso.Property (prop,key_)
import Miso.String (ms)
import System.FilePath ((</>), normalise)

import Hostenv.UI.Layout (adminPage)
import Hostenv.UI.Repository (RepositoryView(..), configurationAction, accessLink, repositoryPanel)

priority :: Server -> Int
priority server = case server.trust of
  NeedsReview changed -> if changed then 0 else 1
  ReviewKey _ (_:_) _ -> 0
  ReviewKey {} -> 1
  ConnectionProblem {} -> 2
  Refused {} -> 3
  Connected -> 4

count :: Int -> Text
count = T.pack . show


hostKeysPage :: Context -> Maybe AccessNotice -> Either Text Access
  -> Either Text DeploymentIdentity -> ChangeState -> RepositoryStatus -> Content m a
hostKeysPage cfg message result identity change repository =
  adminPage cfg "/host-keys" "Servers" $ do
    element H.div_ [id_ "access", data_ "path" path] $ do
      element H.div_ [id_ "refresh-message", role_ "status"] (toHtml cfg.controls.alert)
      element H.div_ [id_ "overview", prop "hidden" (elem cfg.controls.target (["authorise","checks","identities"] <> map serverId nodes))] $ do
        element H.h1_ [tabindex_ "-1"] "Servers"
        element H.div_ [id_ "notice", role_ "status"] $ forM_ message $ \notice -> case notice of
          Message text -> element H.p_ [] (toHtml text)
          KeySaved name queued -> do
            element H.div_ [class_ "saved"] $ do
              element H.strong_ [] (toHtml ("Hostenv saved the host key for " <> name <> "."))
              case pending of
                next:_ | keyDone && priority next < 2 -> do
                  " Next, "
                  element H.a_ [href_ ("#" <> serverId next)] $
                    toHtml ((if priority next == 0 then "review the changed key for " else "verify ") <> next.connection.node)
                  "."
                _ -> pure ()
            when queued $ element H.p_ [] "Hostenv queued the ready deployments for retry."
        element H.div_ [id_ "progress", role_ "status"] $ do
          unless (openQueue && null changedKeys && permission == Nothing && problem == Nothing) $
            element H.section_ [class_ "panel warning attention"] $ do
              element H.h2_ [] "Needs attention"
              unless openQueue $ issue "Deployments are paused"
                "You can investigate changed server identities. Hostenv cannot save new keys during the move."
                (element H.a_ [href_ (uiPath cfg "/deployments")] "Review the move")
              unless (null changedKeys) $ do
                let links = forM_ changedKeys $ \server ->
                      element H.a_ [href_ ("#" <> serverId server)] (toHtml ("Review key for " <> serverName server))
                issue (case changedKeys of
                        [server] -> "Server sign-in paused for " <> server.connection.node
                        _ -> "Server sign-in paused after key changes")
                      "Check why the server’s SSH key changed before reconnecting." $
                  if length changedKeys == 1 then links else element H.details_ [] $ do
                    element H.summary_ [] (toHtml ("Review " <> count (length changedKeys) <> " servers"))
                    element H.div_ [class_ "actions"] links
              forM_ permission $ \(target,why) -> element H.div_ [id_ "configuration-issue", class_ "row configuration-warning"] $
                configurationAction cfg True target why
              forM_ problem $ \title -> issue title "" (element H.a_ [href_ "#authorise"] "Review deployment key")
          case change of
            Published warnings _ _ -> forM_ warnings $ \messageText ->
              warning "GitLab accepted the deployment key change" (element H.p_ [] (toHtml messageText))
            _ -> pure ()
          forM_ (either Just (const Nothing) result) $ \err -> warning "Could not check deployment access" (technical err)
        repositoryPanel cfg ServerOverview result repository
        element H.section_ [id_ "sign-in", class_ "panel"] $ do
          element H.h2_ [] "Server sign-in"
          when complete $ do
            element H.h3_ [] "Deployment access verified"
            element H.p_ [] "Hostenv can connect to every server."
            when (null jobs) $
              element H.a_ [href_ (uiPath cfg "/deployments")] "View deployment status"
          unless complete $ element H.p_ [] (toHtml accessCount)
          forM_ jobs $ \job -> element H.p_ [] $ do
            element H.strong_ [] (toHtml (jobName job))
            if ready job
              then do
                " is ready. "
                element H.a_ [href_ "#checks"] "Review and retry"
              else if not openQueue then " is on hold during the move."
              else do
                " is on hold until Hostenv can connect to "
                element H.a_ [href_ "#checks"] $ toHtml $ case job.required of
                  [] -> "the required servers"
                  names | length names > 3 -> "all " <> count (length names) <> " required servers"
                  names -> T.intercalate ", " (map (.node) names)
                "."
          element H.div_ [class_ "row"] $ do
            element H.a_ [href_ "#authorise"] $ case identity of
              Right GenerateIdentity -> "Set up deployment key"
              _ | keyDone || permission /= Nothing -> "View deployment key"
                | otherwise -> "Authorise Hostenv’s deployment key"
            element H.span_ [class_ "note"] (toHtml keyStatus)
          element H.div_ [class_ "row"] $ do
            element H.a_ [href_ "#identities"] (if outstanding == 0 then "View server identities" else "Verify server identities")
            element H.span_ [class_ "note"] (toHtml verified)
          element H.div_ [class_ "row"] $ element H.a_ [href_ "#checks"] "Check deployment access"
      task "authorise" "Hostenv’s deployment key" $ do
        element H.div_ [id_ "key-setup"] $ do
          element H.p_ [] $ element H.strong_ [] (toHtml keyStatus)
          case identity of
            Left reason -> warning "Check the service account’s SSH identity" (technical reason)
            Right ExistingIdentity -> do
              element H.p_ [] "Hostenv uses the service account’s existing SSH identity. If sign-in is refused, authorise its public key on the affected servers."
              instructions Nothing
            Right GenerateIdentity -> do
              element H.p_ [] "Generate a public key to give Hostenv permission to sign in to your servers."
              action "generate-identity" Nothing "Generate deployment key"
            Right (ManagedIdentity key) -> keySetup key
      task "identities" "Server identities" $ do
        element H.label_ [for_ "filter-servers"] "Filter servers"
        input_ [id_ "filter-servers",type_ "search"]
        element H.div_ [id_ "server-list"] $ do
          element H.p_ [] (toHtml verified)
          mapM_ serverLink pending
          unless (null known) $ element H.details_ [id_ "verified-servers"] $ do
            element H.summary_ [] (toHtml ("Verified identities (" <> count (length known) <> ")"))
            mapM_ serverLink known
      element H.div_ [id_ "server-reviews"] $ mapM_ renderServer nodes
      task "checks" "Check deployment access" $ do
        element H.div_ [id_ "retries"] $ do
          element H.p_ [] (toHtml accessCount)
          unless (null refused) $ do
            element H.p_ [] $ do
              element H.strong_ [] "Identity verified. Sign-in refused. "
              if publishedKey
                then element H.a_ [href_ "#authorise"] "View deployment instructions."
                else if null checked
                  then element H.a_ [href_ "#authorise"] "Authorise Hostenv’s deployment key" >> " on the affected servers."
                  else element H.a_ [href_ "#repository"] "Check which servers have the key on GitLab."
            let accounts = element H.ul_ [] $ forM_ refused $ \server -> element H.li_ [] $ do
                  element H.a_ [href_ ("#" <> serverId server)] $ toHtml server.connection.node
                  " · "
                  element H.code_ [] (toHtml server.connection.destination)
            if length refused <= 3 then accounts else element H.details_ [] $ do
              element H.summary_ [] $ toHtml ("Show affected accounts (" <> count (length refused) <> ")")
              accounts
          forM_ nodes $ \server -> case server.trust of
            ConnectionProblem _ -> element H.p_ [] $ do
              element H.strong_ [] (toHtml (server.connection.node <> " · Server unreachable. "))
              element H.a_ [href_ ("#" <> serverId server)] (toHtml ("Check " <> server.address))
              lastSignIn server
            _ -> pure ()
          forM_ jobs $ \job -> do
            let names = T.intercalate ", " (map (.node) job.required)
            if ready job
              then element H.p_ [] (toHtml ("Retry will queue " <> jobName job <> ". Hostenv can connect to " <> names <> "."))
              else element H.p_ [] $ do
                element H.strong_ [] (toHtml (jobName job <> ". "))
                toHtml ("Hostenv needs SSH access to " <> names <> ".")
          when (any ready jobs) $ action "retry" Nothing "Retry ready deployments"
          element H.p_ [] "Hostenv checks each connection automatically. You can check again now without starting a deployment."
          action "check" Nothing "Check deployment access"
  where
    path = uiPath cfg "/host-keys"
    repo = cfg.appRepository
    permission = case repository.problem of
      Just (PermissionRequired _ target why) -> Just (target,why)
      _ -> Nothing
    nodes = sortOn priority (either (const []) (.servers) result)
    changedKeys = takeWhile ((== 0) . priority) nodes
    (pending, known) = span ((< 3) . priority) nodes
    refused = [server | server <- nodes, Refused _ <- [server.trust]]
    jobs = either (const []) (.waiting) result
    jobName :: Waiting -> Text
    jobName job = case job.event of
      Nothing -> "Deployment from " <> repo.branch
      Just _ -> job.description
    ready job = either (const False) (\access -> deploymentReady access job) result
    openQueue = either (const True) (.queueOpen) result
    complete = either (const False) allConnected result
    outstanding = length [() | server <- nodes, priority server < 2 ||
      (priority server == 2 && server.lastSuccess == Nothing)]
    verified = case outstanding of
      0 -> count (length nodes) <> " of " <> count (length nodes) <> " verified"
      1 -> "One server identity needs verification."
      n -> count n <> " server identities need verification."
    accessCount
      | complete = "Access verified"
      | otherwise = "Hostenv can connect to " <> count (length connected)
          <> " of " <> count (length nodes) <> " servers."
          <> if null refused || outstanding > 0 then "" else " Sign-in refused. Check the deployment key."
    -- Plan and publication errors can still need attention after a
    -- comparison has established which servers need the key.
    planFailed = case change of
      KeySetup (KeyProblem ProposedPlan _) _ -> True
      _ -> False
    publicationFailed = case change of
      ReadyToPublish _ _ (Just _) -> True
      SupersededPublication {} -> True
      _ -> False
    checked = currentKeys repository
    missing = [conn.node | (conn, Missing) <- checked]
    duplicates = [conn.node | (conn, UnrestrictedDuplicate _) <- checked]
    -- reviewedKeyState has already cleared any advice the comparison resolved.
    useComparison = not (null checked) && case change of
      _ | planFailed || publicationFailed -> True
      Published {} -> True
      AwaitingPreview "" -> True
      _ -> False
    -- A failed refresh cannot bring back instructions contradicted by
    -- the last successful comparison.
    needsRefresh = null checked && case (repository.lastCheckForInputs, change) of
      _ | planFailed -> True
      (Just observed, ReadyToPublish review _ (Just _)) -> observed > review.prepared
      (Just _, SupersededPublication {}) -> True
      (Just _, AwaitingPreview "") -> True
      (Just observed, Published _ _ published) -> observed > published
      _ -> False
    publishedKey = case change of
      Published {} -> not needsRefresh && null missing && null duplicates
      _ -> False
    onlyIdentitiesLeft = not (null known) && null refused && not (null pending) && all ((< 2) . priority) pending
    keyDone = case change of
      _ | publicationFailed -> False
      ReadyToPublish {} -> False
      _ | useComparison -> null missing && null duplicates
      _ | needsRefresh -> False
      Publishing -> False
      Preparing -> False
      _ | complete -> True
      AwaitingPreview "" -> not (null nodes) && all previouslyAuthorised nodes
      Published {} -> True
      KeySetup (AlreadyConfigured _) _ -> True
      KeySetup ManualSetup{} _ -> onlyIdentitiesLeft
      _ -> False
    previouslyAuthorised :: Server -> Bool
    previouslyAuthorised server = case server.trust of
      Refused _ -> False
      _ -> server.lastSuccess /= Nothing
    keyStatus
      | publishedKey && not complete = "Key published · see deployment instructions"
      | useComparison && not (null duplicates) = "Review the unrestricted copy of the key."
      | useComparison && length missing > 3 = "Key missing on " <> count (length missing) <> " servers."
      | useComparison && not (null missing) = "Add the key for " <> T.intercalate ", " missing <> "."
      | useComparison = "Key configured on GitLab"
      | Just _ <- permission, AwaitingPreview "" <- change = "Waiting for the configuration check"
      | needsRefresh = "Check the configuration on GitLab."
      | complete && keyDone = "Access verified"
      | keyDone && onlyIdentitiesLeft = "Hostenv can connect to every server you’ve verified."
      | keyDone = "Configured · check sign-in"
      | otherwise = case change of
          Preparing -> "Preparing preview…"
          Publishing -> "Publishing…"
          KeySetup ManualSetup{} _ -> "Hostenv couldn’t add the key automatically."
          _ | Just PermissionRequired {} <- repository.problem -> "Waiting for the configuration check"
          _ -> "Check authorisation"
    problem :: Maybe Text
    problem = case change of
      _ | publicationFailed -> Just "Check whether the deployment key was published."
      KeySetup (Restricted _) _ -> Just "Review the existing SSH restrictions."
      KeySetup (DuplicateKey _) _ -> Just "Review the unrestricted copy of the deployment key."
      KeySetup (Overridden _) _ -> Just "A server configuration still omits the deployment key."
      KeySetup (KeyProblem _ (E.AccessRequired _ _)) _ -> Just "The deployment key preview needs repository access."
      KeySetup KeyProblem{} _ -> Just "Hostenv couldn’t prepare the deployment key change."
      AwaitingPreview err | not (T.null err) -> Just "Hostenv couldn’t prepare the deployment key change."
      _ -> Nothing
    issue :: Text -> Text -> Content m a -> Content m a
    issue title explanation link = element H.div_ [class_ "row"] $ do
      element H.div_ [] $ do
        element H.h3_ [] (toHtml title)
        unless (T.null explanation) $ element H.p_ [] (toHtml explanation)
      link
    task :: Text -> Text -> Content m a -> Content m a
    task anchor title body = element H.section_ [id_ anchor, class_ "task", prop "hidden" (cfg.controls.target /= anchor)] $ do
      element H.p_ [class_ "eyebrow"] "Servers"
      element H.h1_ [tabindex_ "-1"] (toHtml title)
      element H.div_ [class_ "panel"] body
      element H.a_ [href_ "#overview"] "Back to servers"
    action :: Text -> Maybe Text -> Text -> Content m a
    action name tree label
      | not openQueue && name `elem` ["generate-identity", "publish-deployment-key"] =
          element H.p_ [] "You can make this change once the move is complete."
      | otherwise = element H.form_ [method_ "post", action_ path] $ do
          hidden "action" name
          mapM_ (hidden "tree") tree
          element H.button_ [prop "disabled" (not cfg.controls.enabled), class_ "btn", type_ "submit"] (toHtml label)
    preview = action "prepare-deployment-key" Nothing
    keySetup :: Text -> Content m a
    keySetup key = do
      let showKey = element H.details_ [id_ "show-key"] $ do
            element H.summary_ [] "Show public key"
            element H.code_ [id_ "public-key", tabindex_ "0"] (toHtml key)
          manual = do
            element H.div_ [class_ "key-actions"] $ do
              element H.button_ [type_ "button", class_ "btn", data_ "copy" "public-key"] "Copy public key"
              element H.span_ [role_ "status"] mempty
              showKey
            instructions (Just key)
          details :: Text -> Content m a -> Content m a
          details title body = warning title $ do
            body
            manual
      case change of
        SupersededPublication reason output -> do
          warning "Check the publication" $ do
            element H.p_ [] "The previous preview is no longer available. Check the branch on GitLab before preparing another change."
            element H.details_ [] $ do
              element H.summary_ [] "Previous publication error and log"
              element H.pre_ [] (toHtml (reason <> "\n" <> output))
          preview "Prepare again"
        ReadyToPublish review output failure -> do
          forM_ failure $ \err -> warning "Check the publication" (element H.p_ [] (toHtml err))
          let proposal = do
                element H.p_ [] $ do
                  "Review the configuration and plan changes for "
                  element H.code_ [] (toHtml review.target)
                  "."
                element H.pre_ [] (toHtml review.diff)
                technical output
          if useComparison || needsRefresh
            then element H.details_ [] (element H.summary_ [] "Review the previous publication attempt" >> proposal)
            else proposal
          unless (maybe False (T.isPrefixOf "The upstream branch has moved.") failure) $
            action "publish-deployment-key" (Just review.tree) $
              if useComparison || needsRefresh then "Retry reviewed publication" else "Commit and push deployment key"
          preview "Prepare again"
        KeySetup (KeyProblem source failure) output -> do
          let diagnostic = technical (output <> "\n" <> E.problemText failure)
              summary :: Text -> Content m a
              summary reason = element H.p_ [] (toHtml (T.strip (T.takeWhile (/= '\n') reason)))
          case failure of
            E.AccessRequired target reason -> do
              warning "The deployment key preview needs repository access" $ do
                summary reason
                accessLink cfg target "&servers"
                diagnostic
              when (source == ProposedPlan) $ do
                element H.p_ [] "After granting access, prepare the change again to check the deployment plan."
                preview "Prepare again"
            E.Failure E.SourcePin reason -> do
              warning "Check the provider pins" $ do
                summary reason
                element H.p_ [] "Check the affected repository and revision. Correct the pin or lock file before preparing the change again."
                diagnostic
              preview "Prepare again"
            E.Failure E.RepositoryAccess reason -> do
              warning "Hostenv couldn’t read a repository" $ do
                summary reason
                element H.p_ [] "Try the preview again when the repository is available."
                diagnostic
              preview "Retry preview"
            _ -> do
              warning "Couldn’t prepare the deployment key change" $ do
                summary (E.problemText failure)
                diagnostic
              preview "Prepare again"
        _ -> pure ()
      case change of
        _ | useComparison && not publishedKey -> do
          unless (null duplicates) $ element H.p_ [] $ toHtml $
            "An unrestricted copy of this key can bypass the SSH options on " <> T.intercalate ", " duplicates <> ". Review both entries on GitLab."
          when (null missing && null duplicates) $
            element H.p_ [] "GitLab already has the key for every server. If sign-in fails, check that you deployed this configuration and that SSH permits the deployment account."
          when (null missing) showKey
          unless (null missing) $ do
            element H.p_ [] $ do
              "On your workstation, add the public key to "
              element H.code_ [] "provider.deployPublicKeys"
              " for "
              element H.strong_ [] (toHtml (T.intercalate ", " missing))
              " only. Keep existing keys and their restrictions."
            manual
          when (not (planFailed || publicationFailed) && length missing == length checked) $
            preview "Preview deployment key change"
          element H.p_ [] $ element H.a_ [href_ "#repository"] "See the key and connection status for each server"
        KeySetup (ManualSetup reason file) output -> do
          element H.section_ [class_ "manual-setup alert"] $ do
            element H.h3_ [] "Add the key from your workstation"
            element H.p_ [] $ case file of
              Just source -> do
                "Open "
                element H.code_ [] (toHtml (T.pack (configFile source)))
                ". This file supplies the "
                element H.code_ [] "provider.deployPublicKeys"
                " list in "
                element H.code_ [] (toHtml (T.pack (configFile "flake.nix")))
                "."
              Nothing -> do
                "Open "
                element H.code_ [] (toHtml (T.pack (configFile "flake.nix")))
                " and find "
                element H.code_ [] "provider.deployPublicKeys"
                ". If it imports a file, open that file."
            element H.p_ [] "Paste the key into the list on a new line in double quotes. Deploy once for all servers to let Hostenv connect over SSH."
            manual
          element H.p_ [] $ do
            when (outstanding > 0) $ do
              "After deploying, "
              element H.a_ [href_ "#identities"] "verify the server identities"
              ". "
            "After pushing your changes, "
            element H.a_ [href_ "#repository"] "check the configuration"
            " to see which servers have the key on GitLab."
          element H.p_ [] $ do
            "This page updates automatically. When Hostenv can connect to every server, you’ll see "
            element H.strong_ [] "Deployment access verified"
            "."
          technical (reason <> "\n" <> output)
        KeySetup (DuplicateKey names) output -> do
          warning "Review the unrestricted copy of the deployment key" $ do
            element H.p_ [] (toHtml ("An unrestricted copy of this key can bypass the SSH options on " <> names <> ". Review both entries on GitLab."))
            technical output
          preview "Prepare again"
        KeySetup (Restricted names) output -> do
          details "Check the restrictions on this key" $ element H.p_ [] $ toHtml $
            "The key has SSH options on " <> names <> ". Keep those restrictions. Check whether they allow Hostenv to sign in before making changes."
          technical output
          preview "Prepare again"
        KeySetup (Overridden names) output -> do
          details "Check which setting supplies the deployment keys" $ element H.p_ [] $ toHtml $
            "The deployment key is missing from the server configuration for " <> names <> ". Check how the plan and the server configuration set provider.deployPublicKeys. Keep its existing entry and any SSH options."
          technical output
          preview "Prepare again"
        KeySetup (AlreadyConfigured names) output -> do
          element H.p_ [] $ do
            toHtml ("The server configuration already includes this key for " <> names <> ". ")
            element H.a_ [href_ "#checks"] "Check deployment access"
          manual
          technical output
          preview "Prepare again"
        AwaitingPreview "" | Just _ <- permission -> do
          element H.p_ [] "Hostenv needs to read the server settings before it can tell you which servers already list this key."
          element H.p_ [] $ element H.a_ [href_ "#configuration-issue"] "Review the blocked configuration check"
          showKey
        _ | needsRefresh -> do
          element H.p_ [] $ do
            "Hostenv couldn’t confirm the current deployment keys. "
            element H.a_ [href_ "#repository"] "Check configuration"
            " before changing any keys."
          if planFailed then manual else showKey
        KeySetup KeyProblem{} _ -> manual
        AwaitingPreview err -> do
          unless (T.null err) $ warning "Couldn’t prepare the deployment key change" $ do
            element H.p_ [] "Check the command output below. If GitLab was unavailable, try the preview again."
            technical err
          when (T.null err && not complete) $ element H.p_ [] "Preview how Hostenv would add its public key to your provider configuration so it can sign in to your servers."
          unless complete $ preview (if T.null err then "Preview deployment key change" else "Retry preview")
          if complete then showKey else manual
        Preparing -> working "Fetching the provider branch and checking the plan. The changes will appear here for review." >> manual
        ReadyToPublish {} -> manual
        SupersededPublication {} -> pure ()
        Publishing -> working "Publishing the reviewed change. Wait for confirmation before deploying." >> manual
        Published {} -> do
          if useComparison
            then element H.p_ [] "GitLab already has the key for every server."
            else element H.p_ [] "Hostenv published the key."
          showKey
          unless complete $ do
            element H.p_ [] "Pull the change on your workstation and deploy it to your servers. If you’ve already deployed it, check that SSH permits the deployment account."
            instructions Nothing
      case change of
        Published _ output _ -> element H.details_ [] (element H.summary_ [] "Publication log" >> element H.pre_ [] (toHtml output))
        _ -> pure ()
    working :: Text -> Content m a
    working msg = element H.p_ [role_ "status"] (toHtml msg)
    configFile file = normalise (cfg.appFlakeRoot </> file)
    instructions :: Maybe Text -> Content m a
    instructions key = element H.details_ [id_ "manual"] $ do
      if publishedKey then element H.summary_ [] "View deployment instructions" else element H.summary_ [] "View manual setup instructions"
      element H.p_ [] $ do
        "On your workstation, update your copy of "
        element H.code_ [] (toHtml repo.url)
        " on branch "
        element H.code_ [] (toHtml repo.branch)
        "."
      element H.ol_ [] $ do
        element H.li_ [] $ case change of
          _ | needsRefresh -> "After checking for updates, add the key only for servers where it is missing. Keep existing keys and their SSH restrictions."
          _ | useComparison && not (null missing) -> do
            "Find the key list for " >> toHtml (T.intercalate ", " missing) >> " in your provider configuration. Add this line between the square brackets."
            forM_ key $ \value -> element H.code_ [class_ "key-line"] (toHtml ("\"" <> value <> "\""))
          Published {} -> "Pull the commit that Hostenv published and check that it includes the key."
          KeySetup (AlreadyConfigured _) _ -> "Pull the latest changes. The key is already in the configuration."
          KeySetup (DuplicateKey _) _ -> "Review both copies of the key and keep the intended SSH restrictions."
          KeySetup (Restricted _) _ -> "Keep the existing key. Check whether the options before it allow Hostenv to connect."
          KeySetup (Overridden _) _ -> "Check the key list in generated/plan.json for the affected servers. Correct the provider settings or server overrides that leave out the key."
          _ -> do
            case change of
              KeySetup (ManualSetup _ (Just file)) _ -> do
                "In "
                element H.code_ [] (toHtml (T.pack (configFile file)))
              _ -> do
                "Open "
                element H.code_ [] (toHtml (T.pack (configFile "flake.nix")))
                " and find "
                element H.code_ [] "deployPublicKeys"
                ". If it names another file, open that file. In the key list"
            ", add this line between the square brackets. Keep the other keys. If this key is already there, leave its line unchanged."
            case key of
              Just value -> element H.code_ [class_ "key-line"] (toHtml ("\"" <> value <> "\""))
              Nothing -> " Use the service account’s public key in double quotes."
        element H.li_ [] $ do
          "Run the following commands from "
          if cfg.appFlakeRoot `elem` ["", "."]
            then "the repository root."
            else element H.code_ [] (toHtml (T.pack cfg.appFlakeRoot)) >> "."
          " If the root state.json is missing, recover the latest reservations from the last deployment before continuing."
        element H.li_ [] $ do
          "Preview the changes."
          element H.code_ [class_ "command"] "nix run .#provider-cli -- deploy --dry-run"
          "Stop if you see unexpected changes, such as a site moving to another server."
        element H.li_ [] $ do
          "Run this once in the same directory to deploy to "
          element H.strong_ [] "all servers"
          "."
          element H.code_ [class_ "command"] "nix run .#provider-cli -- deploy"
          unless publishedKey "If you edited the configuration, commit and push it with the updated plan so the next deployment keeps the key."
      unless (publishedKey || needsRefresh) $ element H.details_ [] $ do
        element H.summary_ [] "Which servers need the key?"
        element H.p_ [] (toHtml (T.intercalate ", " (if null checked then map (.connection.node) nodes else missing)))
      element H.a_ [href_ "https://gitlab.com/woolwichweb/hostenv/-/blob/main/docs/provider-reference.md#a-plan-or-deployment-failed"] "What to check if deployment fails"
    serverName :: Server -> Text
    serverName server
      | length (filter (\s -> s.connection.node == server.connection.node) nodes) > 1 =
          server.connection.node <> " · " <> server.address
      | otherwise = server.connection.node
    serverStatus :: Server -> Text
    serverStatus server = case server.trust of
      NeedsReview changed -> if changed then "Host key changed" else "Awaiting verification"
      Connected -> "Access verified"
      Refused _ -> "Identity verified. Sign-in refused"
      ConnectionProblem _ -> "Server unreachable"
      ReviewKey _ [] _ -> "Awaiting verification"
      ReviewKey {} -> "Host key changed"
    serverLink :: Server -> Content m a
    serverLink server = element H.div_ [class_ "row", prop "hidden" (not (cfg.controls.filterText `T.isInfixOf` T.toLower (serverName server <> " " <> serverStatus server)))] $ do
      element H.a_ [href_ ("#" <> serverId server)] (toHtml (serverName server))
      element H.span_ [] (toHtml (serverStatus server))
    renderServer :: Server -> Content m a
    renderServer server = do
      let conn = server.connection
          name = conn.node
          affected = [job | job <- jobs, conn `elem` job.required]
          label = serverStatus server
          title = case priority server of
            0 -> "Check why the server identity changed"
            1 -> "Verify the server identity"
            _ -> label
          state = lookup conn checked
          changed = state == Nothing && any ((== name) . (.node) . fst) checked
          configured = maybe False (/= Missing) state
          version = case server.trust of
            Refused _ | changed -> label <> " · different connection"
            Refused _ | configured -> label <> " · configured"
            ReviewKey _ _ (preferred :| others) -> T.concat (map (.review) (preferred:others))
            _ -> label
      element H.section_ [id_ (serverId server), class_ "task server", key_ (ms (serverId server <> version)), prop "hidden" (cfg.controls.target /= serverId server), data_ "version" version] $ do
        element H.p_ [class_ "eyebrow"] (toHtml ("Servers / " <> name))
        element H.h1_ [tabindex_ "-1"] (toHtml title)
        element H.div_ [class_ "panel"] $ do
          element H.p_ [] $ element H.strong_ [] (toHtml name) >> " · " >> toHtml server.address
          case server.trust of
            NeedsReview _ -> element H.p_ [] "Open the access page again to compare this server’s keys."
            Connected -> element H.p_ [] (toHtml (name <> " · SSH access verified"))
            Refused reason -> do
              element H.p_ [] $ do
                "Hostenv verified the server but could not sign in as "
                element H.code_ [] (toHtml (T.takeWhile (/= '@') conn.destination))
                ". "
                case state of
                  Nothing | changed -> "GitLab lists a different SSH connection for this server. Check the address, account and SSH options before changing the key."
                  Just value | value /= Missing -> "Check that the configuration on GitLab has been deployed and that SSH permits this account."
                  _ -> element H.a_ [href_ "#authorise"] "Authorise Hostenv’s deployment key" >> "."
              technical reason
            ConnectionProblem reason -> do
              element H.p_ [] (toHtml ("Check the address and SSH service on " <> server.address <> "."))
              action "check" Nothing "Check deployment access"
              technical reason
            ReviewKey _ old (preferred :| others) -> do
              element H.div_ [class_ "waiting"] $ do
                unless openQueue $ element H.p_ [] "Hostenv cannot save a new key while the provider service is moving."
                case repository.problem of
                  Just PermissionRequired {} -> element H.p_ [] $ do
                    "This key is for server sign-in. You can "
                    element H.a_ [href_ "#configuration-issue"] "check the server configuration"
                    " without trusting a new key."
                  _ -> pure ()
                forM_ affected $ \job -> element H.p_ [] $ toHtml (jobName job <> " is waiting for this server.")
              unless (null old) $ element H.div_ [class_ "key-change"] $ do
                element H.p_ [] $ do
                  toHtml ("Hostenv stopped connecting to " <> name <> ". Another machine could be using its address. ")
                  element H.strong_ [] "If you can’t confirm why the key changed, stop here."
                element H.p_ [] "Confirm the change with the server owner. Compare the new fingerprint with the one on the server console."
                forM_ old $ \key -> fingerprintBlock "Saved fingerprint" key.fingerprint
                fingerprintBlock "New fingerprint" preferred.fingerprint
              let comparisons = do
                    compareForm server old affected True preferred
                    unless (null others) $ element H.details_ [] $ do
                      element H.summary_ [] "Other host keys"
                      mapM_ (compareForm server old affected False) others
              if null old then do
                comparisons
                element H.p_ [] $ element H.a_ [href_ (uiPath cfg "/")] "Go back to Projects without changes"
              else do
                element H.p_ [] $ element H.a_ [href_ (uiPath cfg "/")] "Leave the key unchanged and return to Projects"
                element H.details_ [] $ do
                  element H.summary_ [] "I know why the key changed. Compare it with the server console"
                  element H.p_ [] "Use the result from the server console. Copying the new fingerprint from this page cannot verify the server."
                  comparisons
          when (priority server >= 2) $ element H.div_ [class_ "waiting"] $ forM_ affected $ \job -> element H.p_ [] $ do
            toHtml (jobName job <> " needs this server.")
            when (length job.required > 1) $ do
              " "
              element H.a_ [href_ "#checks"] "View all required servers."
          element H.p_ [class_ "note"] (lastSignIn server)
        element H.a_ [href_ "#identities"] "Back to server identities"
    -- Approval can only release work for which the other servers already
    -- allow access. Keep the full list of waiting deployments in the summary.
    readyAfter :: Connection -> Waiting -> Bool
    readyAfter target job = openQueue && all (\conn -> conn == target || conn `elem` connected) job.required
    connected = [server.connection | server <- nodes, Connected <- [server.trust]]
    lastSignIn :: Server -> Content m a
    lastSignIn server = forM_ server.lastSuccess $ \time -> toHtml $
      " Last successful sign-in " <> T.pack (formatTime defaultTimeLocale "%F %T UTC" time)
    compareForm :: Server -> [HostKey] -> [Waiting] -> Bool -> HostKey -> Content m a
    compareForm server old affected preferred key = do
      let name = server.connection.node
          kind = case key.algorithm of
            "ssh-ed25519" -> "ed25519"
            "ssh-rsa" -> "rsa"
            _ -> "ecdsa"
          command = "sudo ssh-keygen -lf /etc/ssh/ssh_host_" <> kind <> "_key.pub"
          review = key.review
          check = Map.findWithDefault (Comparison False False "") review cfg.controls.comparisons
          approve = if null old then "Trust " <> name else "Replace trusted key for " <> name
      element H.form_ [method_ "post", action_ path, class_ "comparison", data_ "review" review] $ do
        hidden "server" (serverId server)
        hidden "review" key.proof
        hidden "fingerprint" key.fingerprint
        when (null old && preferred) $ element H.p_ [] "Check the server’s fingerprint to make sure Hostenv has reached the right machine."
        element H.ol_ [] $ do
          element H.li_ [] $ do
            element H.strong_ [] (toHtml ("Run this command on " <> name))
            element H.p_ [] "Open the server console in your hosting provider’s control panel."
            copyable ("command-" <> review) "Copy command" command
            element H.div_ [class_ "key-type"] $ do
              when preferred (element H.strong_ [] "Preferred key type · ")
              element H.code_ [] (toHtml key.algorithm)
          element H.li_ [] $ do
            element H.div_ [class_ "paste", prop "hidden" check.manual] $ do
              element H.label_ [] $ do
                element H.strong_ [] "Paste the full line the command prints"
                emit $ H.textarea_ [prop "disabled" check.manual, name_ "console", rows_ "2", spellcheck_ "false", autocomplete_ "off",
                  placeholder_ "Paste the output from the server console here"]
              element H.p_ [] $ if null old || not preferred
                then "Hostenv will compare the two fingerprints for you."
                else "Hostenv will compare your result with the new fingerprint above."
            unless (preferred && not (null old)) $ element H.div_ [class_ "reference", prop "hidden" (not check.manual && T.null check.feedback)] $
              fingerprintBlock "Fingerprint received by Hostenv" key.fingerprint
            element H.button_ [type_ "button", class_ "btn verify", prop "hidden" (check.manual || check.matched)] "Verify fingerprint"
            element H.button_ [type_ "button", class_ "manual"] (if check.manual then "Paste instead" else "Can’t copy? Compare manually")
            element H.label_ [class_ "confirm", prop "hidden" (not check.manual)] $ do
              input_ [type_ "checkbox", name_ "manual", value_ "confirmed"]
              " I compared the entire "
              when (not (null old)) "new "
              "fingerprint with the server console and every character matches."
        element H.p_ [class_ "match", role_ "status", tabindex_ "-1"] (toHtml check.feedback)
        element H.div_ [class_ "approval", prop "hidden" (not check.matched)] $ element H.div_ [class_ "waiting"] $ do
          when openQueue $ element H.p_ [] $ toHtml $ if null old
            then "Once you trust " <> name <> ", Hostenv will save its key and try to connect."
            else "Hostenv will save the new key and try to connect to " <> name <> "."
          forM_ (filter (readyAfter server.connection) affected) $ \job ->
            element H.p_ [] $ do
              "If all connections work, Hostenv will retry "
              toHtml (case job.event of
                Nothing -> "the deployment from " <> repo.branch
                Just _ -> job.description)
              "."
          if openQueue
            then element H.button_ [class_ "btn", type_ "submit", name_ "action", value_ "approve", prop "disabled" (not check.matched || not cfg.controls.enabled)] (toHtml approve)
            else element H.p_ [] $ do
              "Hostenv cannot save this key during the move. "
              element H.a_ [href_ (uiPath cfg "/deployments")] "Review the move"

hidden :: Text -> Text -> Content m a
hidden name value = input_ [type_ "hidden", name_ name, value_ value]

technical :: Text -> Content m a
technical output = unless (T.null output) $ element H.details_ [] $ do
  element H.summary_ [] "Show technical details"
  element H.pre_ [] (toHtml output)

warning :: Text -> Content m a -> Content m a
warning title body = element H.section_ [class_ "alert"] $ element H.h3_ [] (toHtml title) >> body

fingerprintBlock :: Text -> Text -> Content m a
fingerprintBlock label fp = element H.p_ [] $ element H.strong_ [] (toHtml label) >> element H.code_ [class_ "fingerprint"] (toHtml fp)

copyable :: Text -> Text -> Text -> Content m a
copyable target label value = element H.div_ [class_ "copy"] $ do
  element H.code_ [id_ target, tabindex_ "0"] (toHtml value)
  element H.button_ [type_ "button", class_ "btn subtle", data_ "copy" target] (toHtml label)
  element H.span_ [role_ "status"] mempty
