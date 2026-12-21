{-# LANGUAGE MultilineStrings #-}
{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.UI.Access (AccessNotice(..), hostKeysPage) where

import Control.Monad (forM_, unless, when)
import Data.List (sortOn)
import Data.List.NonEmpty (NonEmpty(..))
import Data.Text (Text)
import qualified Data.Text as T
import Data.Time (defaultTimeLocale, formatTime)
import Lucid
import System.FilePath ((</>), normalise)

import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), uiPath)
import qualified Hostenv.Provider.Events as E
import Hostenv.Provider.HostKeys
import Hostenv.Provider.Migration (ChangeState(..), KeyAdvice(..), Preview(..))
import Hostenv.Provider.RepositoryCheck (RepositoryStatus(..), Problem(..), KeySource(ProposedPlan), KeyState(..), currentKeys)
import Hostenv.Provider.UI.Layout (adminPage)
import Hostenv.Provider.UI.Repository (RepositoryView(..), configurationAction, accessLink, repositoryPanel)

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

data AccessNotice = Message Text | KeySaved Text Bool

hostKeysPage :: AppConfig -> Text -> (Text -> Text) -> Maybe AccessNotice -> Either Text Access
  -> Either Text DeploymentIdentity -> ChangeState -> RepositoryStatus -> Html ()
hostKeysPage cfg csrf sign message result identity change repository =
  adminPage cfg "/host-keys" "Servers" $ do
    style_ accessStyles
    div_ [id_ "access", data_ "path" path] $ do
      div_ [id_ "refresh-message", role_ "status"] mempty
      div_ [id_ "overview"] $ do
        h1_ [tabindex_ "-1"] "Servers"
        div_ [id_ "notice", role_ "status"] $ forM_ message $ \notice -> case notice of
          Message text -> p_ (toHtml text)
          KeySaved name queued -> do
            div_ [class_ "saved"] $ do
              strong_ (toHtml ("Hostenv saved the host key for " <> name <> "."))
              case pending of
                next:_ | keyDone && priority next < 2 -> do
                  " Next, "
                  a_ [href_ ("#" <> serverId next)] $
                    toHtml ((if priority next == 0 then "review the changed key for " else "verify ") <> next.connection.node)
                  "."
                _ -> pure ()
            when queued $ p_ "Hostenv queued the ready deployments for retry."
        div_ [id_ "progress", role_ "status"] $ do
          unless (openQueue && null changedKeys && permission == Nothing && problem == Nothing) $
            section_ [class_ "panel warning attention"] $ do
              h2_ "Needs attention"
              unless openQueue $ issue "Deployments are paused"
                "You can investigate changed server identities. Hostenv cannot save new keys during the move."
                (a_ [href_ (uiPath cfg "/deployments")] "Review the move")
              unless (null changedKeys) $ do
                let links = forM_ changedKeys $ \server ->
                      a_ [href_ ("#" <> serverId server)] (toHtml ("Review key for " <> serverName server))
                issue (case changedKeys of
                        [server] -> "Server sign-in paused for " <> server.connection.node
                        _ -> "Server sign-in paused after key changes")
                      "Check why the server’s SSH key changed before reconnecting." $
                  if length changedKeys == 1 then links else details_ $ do
                    summary_ (toHtml ("Review " <> count (length changedKeys) <> " servers"))
                    div_ [class_ "actions"] links
              forM_ permission $ \(target,why) -> div_ [id_ "configuration-issue", class_ "row configuration-warning"] $
                configurationAction cfg True target why
              forM_ problem $ \title -> issue title "" (a_ [href_ "#authorise"] "Review deployment key")
          case change of
            Published warnings _ _ -> forM_ warnings $ \messageText ->
              warning "GitLab accepted the deployment key change" (p_ (toHtml messageText))
            _ -> pure ()
          forM_ (either Just (const Nothing) result) $ \err -> warning "Could not check deployment access" (technical err)
        repositoryPanel cfg csrf ServerOverview result repository
        section_ [id_ "sign-in", class_ "panel"] $ do
          h2_ "Server sign-in"
          when complete $ do
            h3_ "Deployment access verified"
            p_ "Hostenv can connect to every server."
            when (null jobs) $
              a_ [href_ (uiPath cfg "/deployments")] "View deployment status"
          unless complete $ p_ (toHtml accessCount)
          forM_ jobs $ \job -> p_ $ do
            strong_ (toHtml (jobName job))
            if ready job
              then do
                " is ready. "
                a_ [href_ "#checks"] "Review and retry"
              else if not openQueue then " is on hold during the move."
              else do
                " is on hold until Hostenv can connect to "
                a_ [href_ "#checks"] $ toHtml $ case job.required of
                  [] -> "the required servers"
                  names | length names > 3 -> "all " <> count (length names) <> " required servers"
                  names -> T.intercalate ", " (map (.node) names)
                "."
          div_ [class_ "row"] $ do
            a_ [href_ "#authorise"] $ case identity of
              Right GenerateIdentity -> "Set up deployment key"
              _ | keyDone || permission /= Nothing -> "View deployment key"
                | otherwise -> "Authorise Hostenv’s deployment key"
            span_ [class_ "note"] (toHtml keyStatus)
          div_ [class_ "row"] $ do
            a_ [href_ "#identities"] (if outstanding == 0 then "View server identities" else "Verify server identities")
            span_ [class_ "note"] (toHtml verified)
          div_ [class_ "row"] $ a_ [href_ "#checks"] "Check deployment access"
      task "authorise" "Hostenv’s deployment key" $ do
        div_ [id_ "key-setup"] $ do
          p_ $ strong_ (toHtml keyStatus)
          case identity of
            Left reason -> warning "Check the service account’s SSH identity" (technical reason)
            Right ExistingIdentity -> do
              p_ "Hostenv uses the service account’s existing SSH identity. If sign-in is refused, authorise its public key on the affected servers."
              instructions Nothing
            Right GenerateIdentity -> do
              p_ "Generate a public key to give Hostenv permission to sign in to your servers."
              action "generate-identity" Nothing "Generate deployment key"
            Right (ManagedIdentity key) -> keySetup key
      task "identities" "Server identities" $ do
        div_ [id_ "server-list"] $ do
          p_ (toHtml verified)
          mapM_ serverLink pending
          unless (null known) $ details_ [id_ "verified-servers"] $ do
            summary_ (toHtml ("Verified identities (" <> count (length known) <> ")"))
            mapM_ serverLink known
      div_ [id_ "server-reviews"] $ mapM_ renderServer nodes
      task "checks" "Check deployment access" $ do
        div_ [id_ "retries"] $ do
          p_ (toHtml accessCount)
          unless (null refused) $ do
            p_ $ do
              strong_ "Identity verified. Sign-in refused. "
              if publishedKey
                then a_ [href_ "#authorise"] "View deployment instructions."
                else if null checked
                  then a_ [href_ "#authorise"] "Authorise Hostenv’s deployment key" >> " on the affected servers."
                  else a_ [href_ "#repository"] "Check which servers have the key on GitLab."
            let accounts = ul_ $ forM_ refused $ \server -> li_ $ do
                  a_ [href_ ("#" <> serverId server)] $ toHtml server.connection.node
                  " · "
                  code_ (toHtml server.connection.destination)
            if length refused <= 3 then accounts else details_ $ do
              summary_ $ toHtml ("Show affected accounts (" <> count (length refused) <> ")")
              accounts
          forM_ nodes $ \server -> case server.trust of
            ConnectionProblem _ -> p_ $ do
              strong_ (toHtml (server.connection.node <> " · Server unreachable. "))
              a_ [href_ ("#" <> serverId server)] (toHtml ("Check " <> server.address))
              lastSignIn server
            _ -> pure ()
          forM_ jobs $ \job -> do
            let names = T.intercalate ", " (map (.node) job.required)
            if ready job
              then p_ (toHtml ("Retry will queue " <> jobName job <> ". Hostenv can connect to " <> names <> "."))
              else p_ $ do
                strong_ (toHtml (jobName job <> ". "))
                toHtml ("Hostenv needs SSH access to " <> names <> ".")
          when (any ready jobs) $ action "retry" Nothing "Retry ready deployments"
          p_ "Hostenv checks each connection automatically. You can check again now without starting a deployment."
          action "check" Nothing "Check deployment access"
    script_ accessScript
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
    issue :: Text -> Text -> Html () -> Html ()
    issue title explanation link = div_ [class_ "row"] $ do
      div_ $ do
        h3_ (toHtml title)
        unless (T.null explanation) $ p_ (toHtml explanation)
      link
    task :: Text -> Text -> Html () -> Html ()
    task anchor title body = section_ [id_ anchor, class_ "task narrow", hidden_ ""] $ do
      p_ [class_ "eyebrow"] "Servers"
      h1_ [tabindex_ "-1"] (toHtml title)
      div_ [class_ "panel"] body
      a_ [href_ "#overview"] "Back to servers"
    action :: Text -> Maybe Text -> Text -> Html ()
    action name tree label
      | not openQueue && name `elem` ["generate-identity", "publish-deployment-key"] =
          p_ "You can make this change once the move is complete."
      | otherwise = form_ [method_ "post", action_ path] $ do
          hidden "csrf" csrf
          hidden "action" name
          mapM_ (hidden "tree") tree
          button_ [class_ "btn", type_ "submit"] (toHtml label)
    preview = action "prepare-deployment-key" Nothing
    keySetup :: Text -> Html ()
    keySetup key = do
      let showKey = details_ [id_ "show-key"] $ do
            summary_ "Show public key"
            code_ [id_ "public-key", tabindex_ "0"] (toHtml key)
          manual = do
            div_ [class_ "key-actions"] $ do
              button_ [type_ "button", class_ "btn", data_ "copy" "public-key"] "Copy public key"
              span_ [role_ "status"] mempty
              showKey
            instructions (Just key)
          details :: Text -> Html () -> Html ()
          details title body = warning title $ do
            body
            manual
      case change of
        SupersededPublication reason output -> do
          warning "Check the publication" $ do
            p_ "The previous preview is no longer available. Check the branch on GitLab before preparing another change."
            details_ $ do
              summary_ "Previous publication error and log"
              pre_ (toHtml (reason <> "\n" <> output))
          preview "Prepare again"
        ReadyToPublish review output failure -> do
          forM_ failure $ \err -> warning "Check the publication" (p_ (toHtml err))
          let proposal = do
                p_ $ do
                  "Review the configuration and plan changes for "
                  code_ (toHtml review.target)
                  "."
                pre_ (toHtml review.diff)
                technical output
          if useComparison || needsRefresh
            then details_ (summary_ "Review the previous publication attempt" >> proposal)
            else proposal
          unless (maybe False (T.isPrefixOf "The upstream branch has moved.") failure) $
            action "publish-deployment-key" (Just review.tree) $
              if useComparison || needsRefresh then "Retry reviewed publication" else "Commit and push deployment key"
          preview "Prepare again"
        KeySetup (KeyProblem source failure) output -> do
          let diagnostic = technical (output <> "\n" <> E.problemText failure)
              summary :: Text -> Html ()
              summary reason = p_ (toHtml (T.strip (T.takeWhile (/= '\n') reason)))
          case failure of
            E.AccessRequired target reason -> do
              warning "The deployment key preview needs repository access" $ do
                summary reason
                accessLink cfg target "&servers"
                diagnostic
              when (source == ProposedPlan) $ do
                p_ "After granting access, prepare the change again to check the deployment plan."
                preview "Prepare again"
            E.Failure E.SourcePin reason -> do
              warning "Check the provider pins" $ do
                summary reason
                p_ "Check the affected repository and revision. Correct the pin or lock file before preparing the change again."
                diagnostic
              preview "Prepare again"
            E.Failure E.RepositoryAccess reason -> do
              warning "Hostenv couldn’t read a repository" $ do
                summary reason
                p_ "Try the preview again when the repository is available."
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
          unless (null duplicates) $ p_ $ toHtml $
            "An unrestricted copy of this key can bypass the SSH options on " <> T.intercalate ", " duplicates <> ". Review both entries on GitLab."
          when (null missing && null duplicates) $
            p_ "GitLab already has the key for every server. If sign-in fails, check that you deployed this configuration and that SSH permits the deployment account."
          when (null missing) showKey
          unless (null missing) $ do
            p_ $ do
              "On your workstation, add the public key to "
              code_ "provider.deployPublicKeys"
              " for "
              strong_ (toHtml (T.intercalate ", " missing))
              " only. Keep existing keys and their restrictions."
            manual
          when (not (planFailed || publicationFailed) && length missing == length checked) $
            preview "Preview deployment key change"
          p_ $ a_ [href_ "#repository"] "See the key and connection status for each server"
        KeySetup (ManualSetup reason file) output -> do
          section_ [class_ "manual-setup alert"] $ do
            h3_ "Add the key from your workstation"
            p_ $ case file of
              Just source -> do
                "Open "
                code_ (toHtml (configFile source))
                ". This file supplies the "
                code_ "provider.deployPublicKeys"
                " list in "
                code_ (toHtml (configFile "flake.nix"))
                "."
              Nothing -> do
                "Open "
                code_ (toHtml (configFile "flake.nix"))
                " and find "
                code_ "provider.deployPublicKeys"
                ". If it imports a file, open that file."
            p_ "Paste the key into the list on a new line in double quotes. Deploy once for all servers to let Hostenv connect over SSH."
            manual
          p_ $ do
            when (outstanding > 0) $ do
              "After deploying, "
              a_ [href_ "#identities"] "verify the server identities"
              ". "
            "After pushing your changes, "
            a_ [href_ "#repository"] "check the configuration"
            " to see which servers have the key on GitLab."
          p_ $ do
            "This page updates automatically. When Hostenv can connect to every server, you’ll see "
            strong_ "Deployment access verified"
            "."
          technical (reason <> "\n" <> output)
        KeySetup (DuplicateKey names) output -> do
          warning "Review the unrestricted copy of the deployment key" $ do
            p_ (toHtml ("An unrestricted copy of this key can bypass the SSH options on " <> names <> ". Review both entries on GitLab."))
            technical output
          preview "Prepare again"
        KeySetup (Restricted names) output -> do
          details "Check the restrictions on this key" $ p_ $ toHtml $
            "The key has SSH options on " <> names <> ". Keep those restrictions. Check whether they allow Hostenv to sign in before making changes."
          technical output
          preview "Prepare again"
        KeySetup (Overridden names) output -> do
          details "Check which setting supplies the deployment keys" $ p_ $ toHtml $
            "The deployment key is missing from the server configuration for " <> names <> ". Check how the plan and the server configuration set provider.deployPublicKeys. Keep its existing entry and any SSH options."
          technical output
          preview "Prepare again"
        KeySetup (AlreadyConfigured names) output -> do
          p_ $ do
            toHtml ("The server configuration already includes this key for " <> names <> ". ")
            a_ [href_ "#checks"] "Check deployment access"
          manual
          technical output
          preview "Prepare again"
        AwaitingPreview "" | Just _ <- permission -> do
          p_ "Hostenv needs to read the server settings before it can tell you which servers already list this key."
          p_ $ a_ [href_ "#configuration-issue"] "Review the blocked configuration check"
          showKey
        _ | needsRefresh -> do
          p_ $ do
            "Hostenv couldn’t confirm the current deployment keys. "
            a_ [href_ "#repository"] "Check configuration"
            " before changing any keys."
          if planFailed then manual else showKey
        KeySetup KeyProblem{} _ -> manual
        AwaitingPreview err -> do
          unless (T.null err) $ warning "Couldn’t prepare the deployment key change" $ do
            p_ "Check the command output below. If GitLab was unavailable, try the preview again."
            technical err
          when (T.null err && not complete) $ p_ "Preview how Hostenv would add its public key to your provider configuration so it can sign in to your servers."
          unless complete $ preview (if T.null err then "Preview deployment key change" else "Retry preview")
          if complete then showKey else manual
        Preparing -> working "Fetching the provider branch and checking the plan. The changes will appear here for review." >> manual
        ReadyToPublish {} -> manual
        SupersededPublication {} -> pure ()
        Publishing -> working "Publishing the reviewed change. Wait for confirmation before deploying." >> manual
        Published {} -> do
          if useComparison
            then p_ "GitLab already has the key for every server."
            else p_ "Hostenv published the key."
          showKey
          unless complete $ do
            p_ "Pull the change on your workstation and deploy it to your servers. If you’ve already deployed it, check that SSH permits the deployment account."
            instructions Nothing
      case change of
        Published _ output _ -> details_ (summary_ "Publication log" >> pre_ (toHtml output))
        _ -> pure ()
    working :: Text -> Html ()
    working msg = p_ [role_ "status"] (toHtml msg)
    configFile file = normalise (cfg.appFlakeRoot </> file)
    instructions :: Maybe Text -> Html ()
    instructions key = details_ [id_ "manual"] $ do
      if publishedKey then summary_ "View deployment instructions" else summary_ "View manual setup instructions"
      p_ $ do
        "On your workstation, update your copy of "
        code_ (toHtml repo.url)
        " on branch "
        code_ (toHtml repo.branch)
        "."
      ol_ $ do
        li_ $ case change of
          _ | needsRefresh -> "After checking for updates, add the key only for servers where it is missing. Keep existing keys and their SSH restrictions."
          _ | useComparison && not (null missing) -> do
            "Find the key list for " >> toHtml (T.intercalate ", " missing) >> " in your provider configuration. Add this line between the square brackets."
            forM_ key $ \value -> code_ [class_ "key-line"] (toHtml ("\"" <> value <> "\""))
          Published {} -> "Pull the commit that Hostenv published and check that it includes the key."
          KeySetup (AlreadyConfigured _) _ -> "Pull the latest changes. The key is already in the configuration."
          KeySetup (DuplicateKey _) _ -> "Review both copies of the key and keep the intended SSH restrictions."
          KeySetup (Restricted _) _ -> "Keep the existing key. Check whether the options before it allow Hostenv to connect."
          KeySetup (Overridden _) _ -> "Check the key list in generated/plan.json for the affected servers. Correct the provider settings or server overrides that leave out the key."
          _ -> do
            case change of
              KeySetup (ManualSetup _ (Just file)) _ -> do
                "In "
                code_ (toHtml (configFile file))
              _ -> do
                "Open "
                code_ (toHtml (configFile "flake.nix"))
                " and find "
                code_ "deployPublicKeys"
                ". If it names another file, open that file. In the key list"
            ", add this line between the square brackets. Keep the other keys. If this key is already there, leave its line unchanged."
            case key of
              Just value -> code_ [class_ "key-line"] (toHtml ("\"" <> value <> "\""))
              Nothing -> " Use the service account’s public key in double quotes."
        li_ $ do
          "Run the following commands from "
          if cfg.appFlakeRoot `elem` ["", "."]
            then "the repository root."
            else code_ (toHtml cfg.appFlakeRoot) >> "."
          " If the root state.json is missing, recover the latest reservations from the last deployment before continuing."
        li_ $ do
          "Preview the changes."
          code_ [class_ "command"] "nix run .#hostenv-provider -- plan --dry-run"
          "Stop if you see unexpected changes, such as a site moving to another server."
        li_ $ do
          "Run this once in the same directory to deploy to "
          strong_ "all servers"
          "."
          code_ [class_ "command"] "nix run .#hostenv-provider -- plan && nix run .#hostenv-provider -- deploy"
          unless publishedKey "If you edited the configuration, commit and push it with the updated plan so the next deployment keeps the key."
      unless (publishedKey || needsRefresh) $ details_ $ do
        summary_ "Which servers need the key?"
        p_ (toHtml (T.intercalate ", " (if null checked then map (.connection.node) nodes else missing)))
      a_ [href_ "https://gitlab.com/woolwichweb/hostenv/-/blob/main/docs/provider-reference.md#a-plan-or-deployment-failed"] "What to check if deployment fails"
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
    serverLink :: Server -> Html ()
    serverLink server = div_ [class_ "row"] $ do
      a_ [href_ ("#" <> serverId server)] (toHtml (serverName server))
      span_ (toHtml (serverStatus server))
    renderServer :: Server -> Html ()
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
            ReviewKey _ _ (preferred :| others) -> T.concat (map (reviewId jobs server) (preferred:others))
            _ -> label
      section_ [id_ (serverId server), class_ "task server narrow", hidden_ "", data_ "version" version] $ do
        p_ [class_ "eyebrow"] (toHtml ("Servers / " <> name))
        h1_ [tabindex_ "-1"] (toHtml title)
        div_ [class_ "panel"] $ do
          p_ $ strong_ (toHtml name) >> " · " >> toHtml server.address
          case server.trust of
            NeedsReview _ -> p_ "Open the access page again to compare this server’s keys."
            Connected -> p_ (toHtml (name <> " · SSH access verified"))
            Refused reason -> do
              p_ $ do
                "Hostenv verified the server but could not sign in as "
                code_ (toHtml (T.takeWhile (/= '@') conn.destination))
                ". "
                case state of
                  Nothing | changed -> "GitLab lists a different SSH connection for this server. Check the address, account and SSH options before changing the key."
                  Just value | value /= Missing -> "Check that the configuration on GitLab has been deployed and that SSH permits this account."
                  _ -> a_ [href_ "#authorise"] "Authorise Hostenv’s deployment key" >> "."
              technical reason
            ConnectionProblem reason -> do
              p_ (toHtml ("Check the address and SSH service on " <> server.address <> "."))
              action "check" Nothing "Check deployment access"
              technical reason
            ReviewKey _ old (preferred :| others) -> do
              div_ [class_ "waiting"] $ do
                unless openQueue $ p_ "Hostenv cannot save a new key while the provider service is moving."
                case repository.problem of
                  Just PermissionRequired {} -> p_ $ do
                    "This key is for server sign-in. You can "
                    a_ [href_ "#configuration-issue"] "check the server configuration"
                    " without trusting a new key."
                  _ -> pure ()
                forM_ affected $ \job -> p_ $ toHtml (jobName job <> " is waiting for this server.")
              unless (null old) $ div_ [class_ "key-change"] $ do
                p_ $ do
                  toHtml ("Hostenv stopped connecting to " <> name <> ". Another machine could be using its address. ")
                  strong_ "If you can’t confirm why the key changed, stop here."
                p_ "Confirm the change with the server owner. Compare the new fingerprint with the one on the server console."
                forM_ old $ \key -> fingerprintBlock "Saved fingerprint" key.fingerprint
                fingerprintBlock "New fingerprint" preferred.fingerprint
              let comparisons = do
                    compareForm server old affected True preferred
                    unless (null others) $ details_ $ do
                      summary_ "Other host keys"
                      mapM_ (compareForm server old affected False) others
              if null old then do
                comparisons
                p_ $ a_ [href_ (uiPath cfg "/")] "Go back to Projects without changes"
              else do
                p_ $ a_ [href_ (uiPath cfg "/")] "Leave the key unchanged and return to Projects"
                details_ $ do
                  summary_ "I know why the key changed. Compare it with the server console"
                  p_ "Use the result from the server console. Copying the new fingerprint from this page cannot verify the server."
                  comparisons
          when (priority server >= 2) $ div_ [class_ "waiting"] $ forM_ affected $ \job -> p_ $ do
            toHtml (jobName job <> " needs this server.")
            when (length job.required > 1) $ do
              " "
              a_ [href_ "#checks"] "View all required servers."
          p_ [class_ "note"] (lastSignIn server)
        a_ [href_ "#identities"] "Back to server identities"
    -- Approval can only release work for which the other servers already
    -- allow access. Keep the full list of waiting deployments in the summary.
    readyAfter :: Connection -> Waiting -> Bool
    readyAfter target job = openQueue && all (\conn -> conn == target || conn `elem` connected) job.required
    connected = [server.connection | server <- nodes, Connected <- [server.trust]]
    lastSignIn :: Server -> Html ()
    lastSignIn server = forM_ server.lastSuccess $ \time -> toHtml $
      " Last successful sign-in " <> formatTime defaultTimeLocale "%F %T UTC" time
    compareForm :: Server -> [HostKey] -> [Waiting] -> Bool -> HostKey -> Html ()
    compareForm server old affected preferred key = do
      let name = server.connection.node
          kind = case key.algorithm of
            "ssh-ed25519" -> "ed25519"
            "ssh-rsa" -> "rsa"
            _ -> "ecdsa"
          command = "sudo ssh-keygen -lf /etc/ssh/ssh_host_" <> kind <> "_key.pub"
          review = reviewId jobs server key
          approve = if null old then "Trust " <> name else "Replace trusted key for " <> name
      form_ [method_ "post", action_ path, class_ "comparison"] $ do
        hidden "csrf" csrf
        hidden "server" (serverId server)
        hidden "review" (sign review)
        hidden "fingerprint" key.fingerprint
        when (null old && preferred) $ p_ "Check the server’s fingerprint to make sure Hostenv has reached the right machine."
        ol_ $ do
          li_ $ do
            strong_ (toHtml ("Run this command on " <> name))
            p_ "Open the server console in your hosting provider’s control panel."
            copyable ("command-" <> review) "Copy command" command
            div_ [class_ "key-type"] $ do
              when preferred (strong_ "Preferred key type · ")
              code_ (toHtml key.algorithm)
          li_ $ do
            div_ [class_ "paste"] $ do
              label_ $ do
                strong_ "Paste the full line the command prints"
                textarea_ [name_ "console", rows_ "2", spellcheck_ "false", autocomplete_ "off",
                  placeholder_ "Paste the output from the server console here"] ""
              p_ $ if null old || not preferred
                then "Hostenv will compare the two fingerprints for you."
                else "Hostenv will compare your result with the new fingerprint above."
            unless (preferred && not (null old)) $ div_ [class_ "reference", hidden_ ""] $
              fingerprintBlock "Fingerprint received by Hostenv" key.fingerprint
            button_ [type_ "button", class_ "btn verify"] "Verify fingerprint"
            button_ [type_ "button", class_ "manual"] "Can’t copy? Compare manually"
            label_ [class_ "confirm", hidden_ ""] $ do
              input_ [type_ "checkbox", name_ "manual", value_ "confirmed"]
              " I compared the entire "
              when (not (null old)) "new "
              "fingerprint with the server console and every character matches."
        p_ [class_ "match", role_ "status", tabindex_ "-1"] mempty
        div_ [class_ "approval", hidden_ ""] $ div_ [class_ "waiting"] $ do
          when openQueue $ p_ $ toHtml $ if null old
            then "Once you trust " <> name <> ", Hostenv will save its key and try to connect."
            else "Hostenv will save the new key and try to connect to " <> name <> "."
          forM_ (filter (readyAfter server.connection) affected) $ \job ->
            p_ $ do
              "If all connections work, Hostenv will retry "
              toHtml (case job.event of
                Nothing -> "the deployment from " <> repo.branch
                Just _ -> job.description)
              "."
          if openQueue
            then button_ [class_ "btn", type_ "submit", name_ "action", value_ "approve", disabled_ ""] (toHtml approve)
            else p_ $ do
              "Hostenv cannot save this key during the move. "
              a_ [href_ (uiPath cfg "/deployments")] "Review the move"

hidden :: Text -> Text -> Html ()
hidden name value = input_ [type_ "hidden", name_ name, value_ value]

technical :: Text -> Html ()
technical output = unless (T.null output) $ details_ $ do
  summary_ "Show technical details"
  pre_ (toHtml output)

warning :: Text -> Html () -> Html ()
warning title body = section_ [class_ "alert"] $ h3_ (toHtml title) >> body

fingerprintBlock :: Text -> Text -> Html ()
fingerprintBlock label fp = p_ $ strong_ (toHtml label) >> code_ [class_ "fingerprint"] (toHtml fp)

copyable :: Text -> Text -> Text -> Html ()
copyable target label value = div_ [class_ "copy"] $ do
  code_ [id_ target, tabindex_ "0"] (toHtml value)
  button_ [type_ "button", class_ "btn subtle", data_ "copy" target] (toHtml label)
  span_ [role_ "status"] mempty

accessStyles :: Text
accessStyles = """
  #access [hidden] { display:none }
  #access .saved { background:#f6fffa; border-left:5px solid #197151; padding:.8rem 1rem }
  #notice:not(:empty), #progress:not(:empty) { margin-bottom:1rem }
  #sign-in > p { max-width:none }
  #refresh-message:not(:empty) { margin-bottom:1rem; font-weight:600 }
  .task p { margin:.65em 0 }
  .task summary { padding:.75rem 0 }
  .task details { margin-top:.25rem }
  .task .eyebrow { text-transform:none }
  .task .panel > p:first-child { margin-top:0 }
  .key-change { padding:.35rem 0; margin-top:1rem; border-block:1px solid var(--line) }
  .server .waiting:not(:empty) { margin-top:.9rem }
  .server .waiting > p { max-width:none }
  .task .btn { margin:.25rem 0 }
  .task code, .comparison textarea { font:400 1rem/1.5 ui-monospace,monospace; color:var(--ink) }
  .task code { font-size:.9375rem }
  .copy code, #public-key, .fingerprint { display:block; white-space:pre-wrap; padding:.6rem; user-select:all; background:#f0f4f4 }
  .copy { display:flex; gap:.5rem; flex-wrap:wrap; align-items:center }
  .copy code { flex:1 1 34rem; min-width:0 }
  .copy span:empty { display:none }
  .key-actions { display:flex; align-items:center; gap:0 .75rem; flex-wrap:wrap }
  #show-key[open] { width:100% }
  #manual[open] > summary { padding-bottom:0 }
  #manual .key-line, #manual .command { display:block; margin:.5rem 0; padding:.5rem; background:white; user-select:all }
  .key-actions [role=status] { font-weight:bold }
  .task .alert { margin:.85rem 0; padding:.8rem 1rem }
  .key-change p:has(.fingerprint) { display:flex; gap:.25rem .75rem; align-items:center; flex-wrap:wrap }
  .key-change p:has(.fingerprint) strong { flex:0 1 9rem }
  .key-change .fingerprint { padding:.25rem .5rem; min-width:0 }
  #key-setup .alert + form .btn { background:#e6eeee; color:var(--link) }
  .comparison { margin:.75rem 0 }
  .comparison .key-type { margin-top:.4rem }
  .comparison li::marker { font-weight:bold }
  .comparison .manual { background:none; padding:.6rem; color:var(--link); text-decoration:underline; font-weight:500 }
  .comparison:has(.approval:not([hidden])) :is(.verify, .paste p, .paste:not([hidden]) ~ .manual) { display:none }
  #access .match:not(:empty) { padding:.6rem; background:#f0f4f4; border-left:4px solid }
  .comparison:has(.approval:not([hidden])) .match { color:#16593f }
  .comparison textarea { display:block; width:100%; resize:vertical; margin:.5rem 0 }
  .comparison textarea::placeholder { color:#666; opacity:1 }
  .comparison [role=status] { font-weight:bold }
  .comparison .confirm { display:block; padding:.75rem 0 }
  .task ol { padding-left:1.4em; line-height:1.65 }
  .task li { margin-bottom:.6rem }
  @media(max-width:725px) {
    .copy code, #access .fingerprint { padding:.4rem }
    .comparison textarea { min-height:9em; padding:.4rem }
    .task .alert { padding:.65rem }
  }
  """

accessScript :: Text
accessScript = """
  const root = document.getElementById('access');
  // Use bookmarkable views of the same observation. Opening a review
  // must not start another SSH check or select a different pending key.
  const overview = document.getElementById('overview');
  const notice = document.getElementById('refresh-message');
  function showTarget(focus) {
    const id = location.hash.slice(1);
    const target = document.getElementById(id);
    const screen = target?.matches('#access .task') ? target : overview;
    overview.hidden = screen !== overview;
    for (const task of root.querySelectorAll('.task')) task.hidden = task !== screen;
    const heading = screen.querySelector('h1');
    document.title = heading.textContent + ' · Hostenv';
    if (id.startsWith('server-') && !target) {
      notice.textContent = 'This server or its address has changed. Open Server identities to check the current list.';
      history.replaceState(null, '', '#overview');
    }
    if (focus || id) {
      heading.focus({preventScroll:true});
      window.scrollTo(0, 0);
      if (target && screen === overview && target !== overview && overview.contains(target)) {
        const action = target.querySelector('a, button');
        action?.focus({preventScroll:true});
        target.scrollIntoView({block:'nearest'});
      }
    }
  }
  window.addEventListener('hashchange', () => showTarget(true));
  showTarget(false);

  function comparison(form, match, message = '') {
    const reference = form.querySelector('.reference');
    if (reference) reference.hidden = !form.elements.namedItem('console').disabled && !message;
    form.querySelector('.match').textContent = message;
    form.querySelector('.approval').hidden = !match;
    const approve = form.querySelector('[type=submit]');
    if (approve) approve.disabled = !match;
  }
  root.addEventListener('input', event => {
    const form = event.target.closest('.comparison');
    if (!form) return;
    const manual = form.querySelector('[name=manual]');
    comparison(form, manual.checked);
  });
  root.addEventListener('click', async event => {
    const button = event.target.closest('button');
    if (!button) return;
    if (button.dataset.copy) {
      const source = document.getElementById(button.dataset.copy);
      const status = button.nextElementSibling;
      try {
        await navigator.clipboard.writeText(source.textContent);
        status.textContent = source.id === 'public-key' ? 'Public key copied.' : 'Copied.';
      } catch {
        if (source.id === 'public-key') document.getElementById('show-key').open = true;
        source.focus();
        window.getSelection().selectAllChildren(source);
        status.textContent = 'Copying was blocked. Copy the selected text.';
      }
      return;
    }
    const form = button.closest('.comparison');
    if (!form) return;
    const input = form.elements.namedItem('console');
    if (button.classList.contains('manual')) {
      input.disabled = !input.disabled;
      form.querySelector('.paste').hidden = input.disabled;
      form.querySelector('.verify').hidden = input.disabled;
      form.querySelector('.confirm').hidden = !input.disabled;
      form.querySelector('[name=manual]').checked = false;
      button.textContent = input.disabled ? 'Paste instead' : 'Can’t copy? Compare manually';
      comparison(form, false);
    }
    if (button.classList.contains('verify')) {
      const value = input.value.trim();
      const fields = value.split(/\\s+/);
      const line = fields.length >= 3 && /^\\d+$/.test(fields[0]) && /^\\((ED25519|RSA|ECDSA)\\)$/.test(fields.at(-1));
      const fingerprint = line ? fields[1] : value;
      if (/[\\r\\n]/.test(value) || value.split('SHA256:').length !== 2 || !/^SHA256:[A-Za-z0-9+/]{43}$/.test(fingerprint)) {
        comparison(form, false, 'Paste one complete SHA256 fingerprint or one line of console output.');
      } else if (fingerprint !== form.elements.namedItem('fingerprint').value) {
        comparison(form, false, 'Fingerprints do not match. Check the server, address and key type before comparing again.');
      } else {
        comparison(form, true, 'Fingerprints match');
        form.querySelector('.match').focus({preventScroll:true});
      }
      form.querySelector('.match').scrollIntoView({block:'nearest'});
    }
  });

  // Keep matching rows mounted so that refreshing another server cannot
  // change a comparison, its keyboard focus or its original expiry time.
  let lastSetup = document.getElementById('key-setup').innerHTML;
  function update(next) {
    function replace(old, fresh) {
      if (old.outerHTML === fresh.outerHTML) return;
      const focus = document.activeElement;
      let restore;
      if (focus === old) restore = fresh;
      else if (old.contains(focus)) {
        restore = [...fresh.querySelectorAll('button, a, summary')].find(item =>
          item.tagName === focus.tagName && item.getAttribute('href') === focus.getAttribute('href') &&
          (item.textContent === focus.textContent || (old.id === 'repository' && focus.tagName === 'BUTTON')));
      }
      old.replaceWith(fresh);
      restore?.focus({preventScroll:true});
    }
    for (const id of ['progress', 'sign-in', 'key-setup', 'retries', 'repository', 'server-list']) {
      const old = document.getElementById(id);
      const fresh = next.getElementById(id);
      if (!fresh) continue;
      if (id !== 'key-setup') {
        const previous = old.querySelectorAll('details');
        fresh.querySelectorAll('details').forEach((item, i) => {
          const prior = item.id ? document.getElementById(item.id) : previous[i];
          if (prior?.querySelector('summary').textContent === item.querySelector('summary').textContent) item.open = prior.open;
        });
      }
      if (id === 'key-setup') {
        if (lastSetup === fresh.innerHTML) continue;
        lastSetup = fresh.innerHTML;
        for (const selector of ['#manual', '#show-key']) {
          if (old.querySelector(selector)?.open && fresh.querySelector(selector)) {
            fresh.querySelector(selector).open = true;
          }
        }
      }
      replace(old, fresh);
    }
    const reviews = document.getElementById('server-reviews');
    let changed = false;
    for (const old of reviews.querySelectorAll('.server')) {
      if (next.getElementById(old.id)) continue;
      if (!old.hidden) changed = true;
      old.remove();
    }
    for (const row of [...next.getElementById('server-reviews').children]) {
      const old = document.getElementById(row.id);
      if (!old) reviews.append(row);
      else if (old.dataset.version !== row.dataset.version) {
        if (!old.hidden) changed = true;
        old.replaceWith(row);
      } else {
        const messages = row.querySelectorAll('.waiting');
        old.querySelectorAll('.waiting').forEach((message, i) => {
          const approve = messages[i].querySelector('[type=submit]');
          if (approve) approve.disabled = message.closest('.approval').hidden;
          replace(message, messages[i]);
        });
      }
    }
    if (changed) showTarget(true);
  }
  let timer;
  let request = 0;
  root.addEventListener('submit', event => {
    const action = event.target.elements.namedItem('action')?.value;
    if (action !== 'check' && action !== 'check-repository') return;
    event.preventDefault();
    clearTimeout(timer);
    refresh(new URLSearchParams(new FormData(event.target)), action === 'check-repository' ? event.target.getAttribute('action') : null);
  });
  async function refresh(body, repository) {
    const current = ++request;
    const check = repository && document.querySelector('#repository button');
    if (check) {
      check.dataset.label ||= check.textContent;
      check.textContent = 'Checking GitLab…';
    }
    else if (body) notice.textContent = 'Checking deployment access…';
    try {
      const response = await fetch(repository || root.dataset.path + (body ? '' : '?status'), {
        cache:'no-store', method:body ? 'POST' : 'GET', body
      });
      if (current !== request) return;
      const next = new DOMParser().parseFromString(await response.text(), 'text/html');
      if (!response.ok || !next.getElementById('access')) throw Error();
      if (current !== request) return;
      if (notice.dataset.offline) notice.textContent = '';
      delete notice.dataset.offline;
      if (body && !repository) notice.textContent = next.getElementById('notice').textContent;
      update(next);
      if (repository && document.getElementById('configuration-issue')) {
        location.hash = 'configuration-issue';
      }
    } catch {
      if (current !== request) return;
      notice.dataset.offline = 'yes';
      if (check) check.textContent = check.dataset.label;
      notice.textContent = 'Could not refresh access. Reload the page to check your session and try again.';
    }
    timer = setTimeout(refresh, 3000);
  }
  timer = setTimeout(refresh, 1500);
  """
