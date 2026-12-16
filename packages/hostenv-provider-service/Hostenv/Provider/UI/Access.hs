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
import Hostenv.Provider.HostKeys
import Hostenv.Provider.Migration (ChangeState(..), KeyAdvice(..), Preview(..))
import Hostenv.Provider.RepositoryCheck (RepositoryStatus(..), KeyState(..), currentKeys)
import Hostenv.Provider.UI.Repository (repositoryPanel)
import Hostenv.Provider.UI.Views (page)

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

data AccessNotice = Message Text | KeySaved Text Text

hostKeysPage :: AppConfig -> Text -> (Text -> Text) -> Maybe AccessNotice -> Either Text Access
  -> Either Text DeploymentIdentity -> ChangeState -> RepositoryStatus -> Html ()
hostKeysPage cfg csrf sign message result identity change repository =
  page cfg "Set up deployment access" $ do
    style_ accessStyles
    div_ [class_ "header"] $ do
      h1_ "Set up deployment access"
      a_ [href_ (uiPath cfg "/")] "Back to projects"
    div_ [id_ "access", data_ "path" path] $ do
      div_ [id_ "notice", role_ "status"] $ forM_ message $ \notice -> case notice of
        Message text -> p_ (toHtml text)
        KeySaved name outcome -> do
          p_ [class_ "saved"] $ do
            strong_ (toHtml ("Hostenv saved the host key for " <> name <> "."))
            case pending of
              next:_ | firstTask == "identities" && priority next < 2 -> do
                " Next, "
                a_ [href_ ("#" <> serverId next)] $
                  toHtml ((if priority next == 0 then "review the changed key for " else "verify ") <> next.connection.node)
                "."
              _ -> pure ()
          unless (T.null outcome) (p_ (toHtml outcome))
      div_ [id_ "progress", role_ "status"] $ do
        forM_ problem $ \title -> h2_ (toHtml title)
        case change of
          Published warnings _ _ -> forM_ warnings $ \messageText ->
            warning "GitLab accepted the deployment key change" (p_ (toHtml messageText))
          _ -> pure ()
        when complete $ do
          h2_ "Deployment access verified"
          p_ "Hostenv can connect to every server."
          when (null jobs) $
            a_ [class_ "btn", href_ (uiPath cfg "/")] "View deployment status on Projects"
        unless openQueue $ p_ "Deployments are paused. Check the move on Projects before retrying."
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
      forM_ (either Just (const Nothing) result) $ \err -> warning "Could not check deployment access" (technical err)
      task "authorise" "1. Authorise Hostenv’s deployment key" keyStatus keyDone $ do
        div_ [id_ "key-setup"] $
          case identity of
            Left reason -> warning "Check the service account’s SSH identity" (technical reason)
            Right ExistingIdentity -> do
              p_ "Hostenv uses the service account’s existing SSH identity. If sign-in is refused, authorise its public key on the affected servers."
              instructions Nothing
            Right GenerateIdentity -> do
              p_ "Generate a public key to give Hostenv permission to sign in to your servers."
              action "generate-identity" Nothing "Generate deployment key"
            Right (ManagedIdentity key) -> keySetup key
      task "identities" "2. Verify server identities" verified (outstanding == 0 && not (null nodes)) $ do
        div_ [id_ "servers"] $ forM_ (zip [0 :: Int ..] pending) $ \(index, server) ->
          renderServer (index == 0) server
        details_ ([id_ "verified-servers"] <> [hidden_ "" | null known]) $ do
          summary_ $ toHtml ("Verified identities (" <> count (length known) <> ")")
          div_ [id_ "verified-list"] $ mapM_ (renderServer False) known
      task "checks" "3. Check deployment access" accessCount (complete && null jobs) $ do
        div_ [id_ "retries"] $ do
          unless (null refused) $ do
            p_ $ do
              strong_ "Identity verified. Sign-in refused. "
              if publishedKey
                then a_ [href_ "#authorise"] "View deployment instructions in step 1."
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
      repositoryPanel cfg csrf "access" result repository
    script_ accessScript
  where
    path = uiPath cfg "/host-keys"
    repo = cfg.appRepository
    nodes = sortOn priority (either (const []) (.servers) result)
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
          <> if null refused || outstanding > 0 then "" else " Sign-in refused. Check the deployment key in step 1."
    -- Publication recovery and the current key list are independent.
    publicationFailed = case change of
      ReadyToPublish _ _ (Just _) -> True
      SupersededPublication {} -> True
      _ -> False
    checked = currentKeys repository
    missing = [conn.node | (conn, Missing) <- checked]
    duplicates = [conn.node | (conn, UnrestrictedDuplicate _) <- checked]
    resolved = complete || any ((/= Missing) . snd) checked
    useComparison = not (null checked) && case change of
      _ | publicationFailed -> True
      Published {} -> True
      AwaitingPreview "" -> True
      AwaitingPreview _ -> resolved
      KeySetup {} -> resolved
      _ -> False
    -- A failed refresh cannot bring back instructions contradicted by
    -- the last successful comparison.
    needsRefresh = null checked && case (repository.lastCheckForInputs, change) of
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
      | useComparison && not (null missing) = "Add the key for " <> T.intercalate ", " missing <> "."
      | useComparison = "Key configured on GitLab"
      | needsRefresh = "Check for updates on GitLab."
      | complete && keyDone = "Access verified"
      | keyDone && onlyIdentitiesLeft = "Hostenv can connect to every server you’ve verified."
      | keyDone = "Configured · check sign-in"
      | otherwise = case change of
          Preparing -> "Preparing preview…"
          Publishing -> "Publishing…"
          KeySetup ManualSetup{} _ -> "Hostenv couldn’t add the key automatically."
          _ -> "Check authorisation"
    problem :: Maybe Text
    problem = case change of
      _ | publicationFailed -> Just "Check whether the deployment key was published."
      _ | useComparison -> Nothing
      KeySetup (Restricted _) _ -> Just "Review the existing SSH restrictions."
      KeySetup (Overridden _) _ -> Just "The plan still omits the deployment key."
      AwaitingPreview err | not (T.null err) -> Just "Hostenv couldn’t prepare the deployment key change."
      _ -> Nothing
    task :: Text -> Text -> Text -> Bool -> Html () -> Html ()
    task anchor title status done body = details_ ([id_ anchor, class_ "task", name_ "setup", data_ "done" (if done then "yes" else "no")] <> [open_ "" | not done && anchor == firstTask]) $ do
      summary_ $ do
        h2_ (toHtml title)
        span_ (toHtml status)
      body
    firstTask
      | not keyDone = "authorise"
      | outstanding > 0 = "identities"
      | otherwise = "checks"
    action :: Text -> Maybe Text -> Text -> Html ()
    action name tree label = form_ [method_ "post", action_ path] $ do
      hidden "csrf" csrf
      hidden "action" name
      mapM_ (hidden "tree") tree
      button_ [class_ "btn", type_ "submit"] (toHtml label)
    preview = action "prepare-deployment-key" Nothing
    keySetup :: Text -> Html ()
    keySetup key = do
      let manual = do
            div_ [class_ "key-actions"] $ do
              button_ [type_ "button", class_ "btn", data_ "copy" "public-key"] "Copy public key"
              span_ [role_ "status"] mempty
              details_ [id_ "show-key"] $ do
                summary_ "Show public key"
                code_ [id_ "public-key", tabindex_ "0"] (toHtml key)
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
        _ -> pure ()
      case change of
        _ | useComparison && not publishedKey -> do
          unless (null duplicates) $ p_ $ toHtml $
            "An unrestricted copy of this key can bypass the SSH options on " <> T.intercalate ", " duplicates <> ". Review both entries on GitLab."
          when (null missing && null duplicates) $
            p_ "GitLab already has the key for every server. If sign-in fails, check that you deployed this configuration and that SSH permits the deployment account."
          unless (null missing) $ do
            p_ $ do
              "On your workstation, add the public key to "
              code_ "provider.deployPublicKeys"
              " for "
              strong_ (toHtml (T.intercalate ", " missing))
              " only. Keep existing keys and their restrictions."
            manual
          when (not publicationFailed && length missing == length checked) $ preview "Preview deployment key change"
          p_ $ a_ [href_ "#repository"] "See the key and connection status for each server"
        KeySetup (ManualSetup reason file) output -> do
          section_ [class_ "manual-setup"] $ do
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
              a_ [href_ "#identities"] "open step 2"
              " to verify the servers. "
            "After pushing your changes, "
            a_ [href_ "#repository"] "check for updates"
            " to see which servers have the key on GitLab."
          p_ $ do
            "This page updates automatically. When Hostenv can connect to every server, you’ll see "
            strong_ "Deployment access verified"
            "."
          technical (reason <> "\n" <> output)
        KeySetup (Restricted names) output -> do
          details "Check the restrictions on this key" $ p_ $ toHtml $
            "The key has SSH options on " <> names <> ". Keep those restrictions. Check whether they allow Hostenv to sign in before making changes."
          technical output
          preview "Prepare again"
        KeySetup (Overridden names) output -> do
          details "Check which setting supplies the deployment keys" $ p_ $ toHtml $
            "The deployment key is missing from generated/plan.json for " <> names <> ". Check for an override of provider.deployPublicKeys. Keep its existing entry and any SSH options."
          technical output
          preview "Prepare again"
        KeySetup (AlreadyConfigured names) output -> do
          p_ (toHtml ("The plan already includes this key for " <> names <> ". Check sign-in below."))
          manual
          technical output
          preview "Prepare again"
        _ | needsRefresh -> p_ $ do
          "Hostenv couldn’t confirm the current deployment keys. "
          a_ [href_ "#repository"] "Check for updates"
          " before changing any keys."
        AwaitingPreview err -> do
          unless (T.null err) $ warning "Couldn’t prepare the deployment key change" $ do
            p_ "Check the command output below. If GitLab was unavailable, try the preview again."
            technical err
          when (T.null err) $ p_ "Hostenv needs permission to sign in to your servers. Preview how it would add its public key to your provider configuration."
          unless complete $ preview (if T.null err then "Preview deployment key change" else "Retry preview")
          manual
        Preparing -> working "Fetching the provider branch and checking the plan. The changes will appear here for review." >> manual
        ReadyToPublish {} -> manual
        SupersededPublication {} -> pure ()
        Publishing -> working "Publishing the reviewed change. Wait for confirmation before deploying." >> manual
        Published {} -> do
          if useComparison
            then p_ "GitLab already has the key for every server."
            else p_ "Hostenv published the key."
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
          _ | useComparison && not (null missing) -> do
            "Find the key list for " >> toHtml (T.intercalate ", " missing) >> " in your provider configuration. Add this line between the square brackets."
            forM_ key $ \value -> code_ [class_ "key-line"] (toHtml ("\"" <> value <> "\""))
          Published {} -> "Pull the commit that Hostenv published and check that it includes the key."
          KeySetup (AlreadyConfigured _) _ -> "Pull the latest changes. The key is already in the configuration."
          KeySetup (Restricted _) _ -> "Keep the existing key. Check whether the options before it allow Hostenv to connect."
          KeySetup (Overridden _) _ -> "Find the setting that replaces the key list on the affected servers and include the key there."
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
      unless publishedKey $ details_ $ do
        summary_ "Which servers need the key?"
        p_ (toHtml (T.intercalate ", " (if useComparison then missing else map (.connection.node) nodes)))
      a_ [href_ "https://gitlab.com/woolwichweb/hostenv/-/blob/main/docs/provider-reference.md#a-plan-or-deployment-failed"] "What to check if deployment fails"
    renderServer :: Bool -> Server -> Html ()
    renderServer expanded server = do
      let conn = server.connection
          name = conn.node
          affected = [job | job <- jobs, conn `elem` job.required]
          label = case server.trust of
            NeedsReview changed -> if changed then "Host key changed" else "Awaiting verification"
            Connected -> "Access verified"
            Refused _ -> "Identity verified. Sign-in refused"
            ConnectionProblem _ -> "Server unreachable"
            ReviewKey _ [] _ -> "Awaiting verification"
            ReviewKey {} -> "Host key changed"
          actionLabel :: Text
          actionLabel = case priority server of
            0 -> "Review changed key"
            1 -> "Verify identity"
            _ -> "View details"
          state = lookup conn checked
          changed = state == Nothing && any ((== name) . (.node) . fst) checked
          configured = maybe False (/= Missing) state
          version = case server.trust of
            Refused _ | changed -> label <> " · different connection"
            Refused _ | configured -> label <> " · configured"
            ReviewKey _ _ (preferred :| others) -> T.concat (map (reviewId jobs server) (preferred:others))
            _ -> label
      details_ ([id_ (serverId server), class_ "server", name_ "server", data_ "version" version] <> [open_ "" | expanded]) $ do
        summary_ $ do
          span_ $ strong_ (toHtml name) >> " · " >> toHtml server.address
          strong_ (toHtml label)
          span_ [class_ "row-action"] (toHtml actionLabel)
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
                _ -> a_ [href_ "#authorise"] "Authorise Hostenv’s deployment key" >> " in step 1."
            technical reason
          ConnectionProblem reason -> do
            p_ (toHtml ("Check the address and SSH service on " <> server.address <> "."))
            action "check" Nothing "Check deployment access"
            technical reason
          ReviewKey _ old (preferred :| others) -> do
            unless (null old) $ warning "Host key changed" $ do
              p_ $ do
                strong_ "Check why the key changed before continuing. "
                toHtml ("Another machine could be posing as " <> name <> ". If you can’t confirm a change such as a server rebuild, stop here.")
              forM_ old $ \key -> fingerprintBlock "Saved fingerprint" key.fingerprint
              fingerprintBlock "New fingerprint" preferred.fingerprint
            compareForm server old affected True preferred
            unless (null others) $ details_ $ do
              summary_ "Other host keys"
              mapM_ (compareForm server old affected False) others
        when (priority server >= 2) $ div_ [class_ "waiting"] $ forM_ affected $ \job -> p_ $ do
          toHtml (jobName job <> " needs this server.")
          when (length job.required > 1) $ do
            " "
            a_ [href_ "#checks"] "View all required servers."
        p_ (lastSignIn server)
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
        div_ [class_ "approval", hidden_ ""] $ do
          p_ $ toHtml $ if null old
            then "Once you trust " <> name <> ", Hostenv will save its key and try to connect."
            else "Hostenv will save the new key and try to connect to " <> name <> "."
          div_ [class_ "waiting"] $ forM_ (filter (readyAfter server.connection) affected) $ \job ->
            p_ $ do
              "If all connections work, Hostenv will retry "
              toHtml (case job.event of
                Nothing -> "the deployment from " <> repo.branch
                Just _ -> job.description)
              "."
          button_ [class_ "btn", type_ "submit", name_ "action", value_ "approve", disabled_ ""] (toHtml approve)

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
  #access a, .header a { color:#254b73; font-weight:600 }
  #access a.btn { color:white; margin-bottom:16px }
  .shell:has(#progress a.btn) .header a { display:none }
  #access .saved { background:#edf6ef; border-left:4px solid #16593f; padding:12px 16px }
  #access h2, #access h3 { margin:.5em 0 }
  #access h2 { font-size:1.2rem }
  #access p { margin:.65em 0 }
  #access pre { color:#20232b; background:#f4f4f0; overflow:auto; padding:12px }
  #access summary { padding:12px 0; cursor:pointer; font-weight:600 }
  .task { border-top:1px solid #d6d5cf; padding:4px 0 10px }
  .task > summary h2 { display:inline }
  .task > summary span { display:block; margin:4px 0 0 20px; font-weight:400 }
  #access .server { background:white; padding:0 14px; border:1px solid #deded9; border-radius:10px; margin:6px 0 }
  #access .server > summary { display:grid; gap:12px; grid-template-columns: 1.2fr 1fr auto; align-items:center; font-weight:400 }
  .server > summary .row-action { color:#254b73; font-weight:600; text-decoration:underline }
  #access .server[open] > summary { display:flex; align-items:baseline; border-bottom:1px solid #deded9 }
  .server[open] > summary::before { content:"▾" }
  .server[open] > summary > strong, .server[open] > summary .row-action { display:none }
  #access .btn { max-width:100%; margin:4px 0; font-family:inherit; font-size:1rem; white-space:normal; overflow-wrap:anywhere }
  #access code, .comparison textarea { font:400 1rem/1.5 ui-monospace,monospace; color:#1e1d1a }
  #access code { font-size:.9375rem }
  .copy code, #public-key, .fingerprint { display:block; white-space:pre-wrap; padding:10px; user-select:all }
  .copy { display:flex; gap:8px; flex-wrap:wrap; align-items:center }
  .copy code { flex:1 1 34rem; min-width:0 }
  .copy span:empty { display:none }
  #access .manual-setup { padding:8px 18px; background:#fcf7e9; border-left:4px solid #b47a25; border-radius:8px }
  #access .manual-setup p { line-height:1.5 }
  .key-actions { display:flex; align-items:center; gap:0 12px; flex-wrap:wrap }
  #show-key[open] { width:100% }
  #manual > summary, #show-key > summary { color:#254b73 }
  #access #manual[open] > summary { padding-bottom:0 }
  #manual .key-line, #manual .command { display:block; margin:8px 0; padding:8px; background:white; user-select:all }
  .key-actions [role=status] { font-weight:bold }
  #access .alert { padding:12px 16px; border-left:4px solid #9b1c1c }
  #access .alert p:has(.fingerprint) { display:flex; gap:4px 12px; align-items:center; flex-wrap:wrap; color:#1e1d1a }
  #access .alert p:has(.fingerprint) strong { flex:0 1 10rem }
  #access .alert .fingerprint { padding:4px 8px; min-width:0 }
  #key-setup .alert + form .btn { background:#e8e1d6; color:#2c2a25 }
  .comparison { margin:12px 0 }
  .comparison .key-type { margin-top:6px }
  .comparison li::marker { font-weight:bold }
  .comparison .manual { display:inline-block; background:none; border:none; text-align:left; padding:10px; color:#254b73; text-decoration:underline; font:inherit; cursor:pointer }
  .comparison:has(.approval:not([hidden])) :is(.verify, .paste p, .paste:not([hidden]) ~ .manual) { display:none }
  #access .match:not(:empty) { padding:10px; background:#f4f4f0; border-left:4px solid }
  .comparison:has(.approval:not([hidden])) .match { color:#16593f }
  .comparison textarea { display:block; width:100%; resize:vertical; padding:10px; margin:8px 0 }
  .comparison textarea::placeholder { color:#666; opacity:1 }
  .comparison [role=status] { font-weight:bold }
  .comparison .confirm { display:block; padding:12px 0 }
  #access ol { padding-left:1.4em; line-height:1.65 }
  #access li { margin-bottom:10px }
  :focus-visible { outline:3px solid #2256ac; outline-offset:2px }
  @media(max-width:650px) {
    #access .server > summary { display:flex; flex-direction:column; align-items:start; gap:4px }
    #access .server[open] > summary { flex-direction:row }
    .copy code, #access .fingerprint { padding:6px }
    .comparison textarea { min-height:9em; padding:6px }
  }
  """

accessScript :: Text
accessScript = """
  const root = document.getElementById('access');
  function showTarget() {
    const target = document.getElementById(location.hash.substring(1));
    if (!target || !root.contains(target)) return;
    if (target.closest('.server')) document.getElementById('identities').open = true;
    if (target.closest('#verified-servers')) document.getElementById('verified-servers').open = true;
    target.open = true;
    target.scrollIntoView();
  }
  window.addEventListener('hashchange', showTarget);
  root.addEventListener('click', event => {
    if (event.target.closest('a[href^="#"]')?.hash === location.hash) showTarget();
  });
  showTarget();

  function comparison(form, match, message = '') {
    const reference = form.querySelector('.reference');
    if (reference) reference.hidden = !form.elements.namedItem('console').disabled && !message;
    form.querySelector('.match').textContent = message;
    form.querySelector('.approval').hidden = !match;
    form.querySelector('[type=submit]').disabled = !match;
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
      if (old.outerHTML !== fresh.outerHTML) old.replaceWith(fresh);
    }
    for (const id of ['progress', 'key-setup', 'retries', 'repository']) {
      const old = document.getElementById(id);
      const fresh = next.getElementById(id);
      if (!fresh) continue;
      if (id === 'repository') {
        const previous = old.querySelectorAll('details');
        fresh.querySelectorAll('details').forEach((item, i) => {
          if (previous[i]?.querySelector('summary').textContent === item.querySelector('summary').textContent) item.open = previous[i].open;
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
    let changedTask = false;
    for (const task of root.querySelectorAll('.task')) {
      const fresh = next.getElementById(task.id);
      replace(task.querySelector('summary'), fresh.querySelector('summary'));
      if (task.dataset.done !== fresh.dataset.done) {
        changedTask = true;
        task.dataset.done = fresh.dataset.done;
        if (task.dataset.done === 'yes' && !task.contains(document.activeElement)) task.open = false;
      }
    }
    if (changedTask && !root.querySelector('.task[open]')) {
      const nextTask = next.querySelector('.task[open]');
      if (nextTask) document.getElementById(nextTask.id).open = true;
    }
    const verified = document.getElementById('verified-servers');
    const fresh = next.getElementById('verified-servers');
    verified.hidden = fresh.hidden;
    replace(verified.querySelector('summary'), fresh.querySelector('summary'));
    for (const old of root.querySelectorAll('.server')) {
      if (!next.getElementById(old.id)) {
        if (old.querySelector('.comparison') && old.open) {
          document.getElementById('notice').textContent = 'The list of servers or a destination changed. Compare the new address and fingerprint before approving.';
        }
        old.remove();
      }
    }
    for (const id of ['servers', 'verified-list']) {
      const servers = document.getElementById(id);
      let cursor = servers.firstElementChild;
      for (const row of [...next.getElementById(id).children]) {
        let old = document.getElementById(row.id);
        if (old && old.dataset.version === row.dataset.version) {
          const messages = row.querySelectorAll('.waiting');
          old.querySelectorAll('.waiting').forEach((message, i) => replace(message, messages[i]));
        } else {
          const selected = root.querySelector('.server[open]');
          if (selected) row.open = selected === old && id === 'servers';
          if (old) {
            old.replaceWith(row);
            if (cursor === old) cursor = row;
          }
          old = row;
        }
        if (old !== cursor) {
          if (old.parentNode === servers && servers.moveBefore) servers.moveBefore(old, cursor);
          else servers.insertBefore(old, cursor);
        }
        cursor = old.nextElementSibling;
      }
    }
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
    const notice = document.getElementById('notice');
    if (repository) document.querySelector('#repository button').textContent = 'Checking GitLab…';
    else if (body) notice.textContent = 'Checking deployment access…';
    try {
      const response = await fetch(repository || root.dataset.path + (body ? '' : '?status'), {
        cache:'no-store', method:body ? 'POST' : 'GET', body
      });
      if (current !== request) return;
      const next = new DOMParser().parseFromString(await response.text(), 'text/html');
      if (!response.ok || !next.getElementById('access')) throw Error();
      if (current !== request) return;
      update(next);
      if (body && !repository) notice.textContent = next.getElementById('notice').textContent;
      else if (notice.dataset.offline) notice.textContent = '';
      delete notice.dataset.offline;
    } catch {
      if (current !== request) return;
      notice.dataset.offline = 'yes';
      if (repository) document.querySelector('#repository button').textContent = 'Check for updates';
      notice.textContent = 'Could not refresh access. Reload the page to check your session and try again.';
    }
    timer = setTimeout(refresh, 3000);
  }
  timer = setTimeout(refresh, 1500);
  """
