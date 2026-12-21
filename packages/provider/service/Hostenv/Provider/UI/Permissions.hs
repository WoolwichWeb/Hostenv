{-# LANGUAGE OverloadedStrings, OverloadedRecordDot, NoFieldSelectors #-}

module Hostenv.Provider.UI.Permissions
  ( accessReview, AccessMode(..), approvalImpact, needsReview, needsSignIn, projectSummary, diagnostic
  ) where

import Control.Monad (when, forM_, unless)
import Data.List (groupBy, nub, sortOn)
import Data.Maybe (isJust, isNothing)
import Data.Int (Int64)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Database.PostgreSQL.Simple (Connection, query_)
import Lucid
import Lucid.Base (makeAttribute)
import Network.HTTP.Types.URI (renderSimpleQuery)
import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), uiPath)
import Hostenv.Provider.DB (ProjectRow(..), SessionInfo(..), User(..), repositoryChangesAllowed)
import Hostenv.Provider.RepositoryAccess (Entry(..), Grant(..), Review(..), identifier, label, scope)
import Hostenv.Provider.Sources (Pin(..), Use(..), Repository, host, path, address)

needsReview :: Review -> Bool
needsReview r = any (\e -> missing e || isJust e.problem) r.entries

diagnostic :: Text -> Html ()
diagnostic reason = when (T.any (== '\n') (T.stripEnd reason)) $
  details_ $ summary_ "Show technical details" >> pre_ (toHtml reason)

missing :: Entry -> Bool
missing e = isNothing e.grant && not e.anonymous

primary :: Entry -> Bool
primary e = any (\p -> p.project && e.use == Project p.name) e.pins

needsSignIn :: Grant -> Bool
needsSignIn g = isNothing g.retry && signInFailure g.failure

signInFailure :: Maybe Text -> Bool
signInFailure = maybe False $ \reason ->
  any (`T.isInfixOf` T.toLower reason) ["sign in again", "sign in to hostenv again"]

readable :: Entry -> Bool
readable e = isNothing e.problem && (e.anonymous || case e.grant of
  Just g -> isJust g.checked && isNothing g.failure
  Nothing -> False)

selectable :: Entry -> Bool
selectable e = missing e && isJust e.account && isJust e.sourceId && isNothing e.problem && isNothing e.pending

data Updates = Enabled | PreviousProject | UnknownProject | Off deriving Eq

updates :: [(ProjectRow,Bool)] -> Entry -> Updates
updates projects e = case [ (p.projectRepoId,active) | (p,active) <- projects,
    Project p.projectFlakeInput == e.use, p.projectRepoPath == path e.repo, p.projectGitHost == host e.repo ] of
  [(registered,active)]
    | Just current <- e.sourceId, current /= registered -> PreviousProject
    | active && e.anonymous && isNothing e.sourceId -> UnknownProject
    | active -> Enabled
  _ -> Off

automaticUpdates :: AppConfig -> [(ProjectRow,Bool)] -> Entry -> Html ()
automaticUpdates cfg projects e
  | state == Enabled = do
      strong_ "Enabled"
      unless (readable e) $ span_ [class_ "note"] "GitLab can notify Hostenv. Updates will wait for read access."
  | state == UnknownProject = do
      strong_ "Unconfirmed"
      span_ [class_ "note"] "Review repository access to check which GitLab project sends updates."
  | notElem (host e.repo) cfg.appGitlabHosts = "Unavailable"
  | otherwise = do
      strong_ "Off"
      when (state == PreviousProject) $
        span_ [class_ "note"] "The registration belongs to the previous GitLab project."
      let query = TE.decodeUtf8 (renderSimpleQuery True [("pin", TE.encodeUtf8 (label e.use))])
      a_ [href_ (uiPath cfg ("/register-project" <> query))] $
        if state == PreviousProject then "Set up updates for this project" else "Set up automatic updates"
  where state = updates projects e

status :: Entry -> Text
status e
  | readable e = "Available"
  | isJust e.pending = "Approval pending"
  | e.retryDiscovery = "Temporarily unavailable"
  | Just g <- e.grant, isJust g.retry = "Waiting for GitLab"
  | maybe False needsSignIn e.grant || signInFailure e.problem = "Waiting for GitLab sign-in"
  | Just why <- e.problem = T.takeWhile (/= '\n') why
  | missing e = "Access required"
  | otherwise = "Check repository access"

displayName :: [Entry] -> Repository -> Text
displayName entries repo
  | any (\e -> path e.repo == path repo && host e.repo /= host repo) entries = address repo
  | otherwise = path repo

consumerTitle :: [Entry] -> Entry -> Text
consumerTitle entries e = case e.owner of
  Nothing -> label e.use
  Just owner ->
    let shared = any (\other -> other.owner == Just owner && other.use /= e.use) entries
    in displayName entries owner <> if shared then " · " <> label e.use else ""

projectSummary :: AppConfig -> [(ProjectRow,Bool)] -> Review -> Html ()
projectSummary cfg projects review = do
  let sites = filter primary review.entries
  unless (null sites) $ div_ [class_ "sheet"] $
    table_ [class_ "sites", makeAttribute "aria-label" "Website projects"] $ do
      thead_ $ tr_ $ do
        th_ [makeAttribute "scope" "col"] "Project"
        th_ [makeAttribute "scope" "col"] "Hostenv read access"
        th_ [makeAttribute "scope" "col"] "Automatic updates"
      tbody_ $ forM_ sites $ \e -> tr_ $ do
        let name = consumerTitle sites e
        th_ [makeAttribute "scope" "row"] (toHtml name)
        td_ [data_ "label" "Hostenv read access"] $ do
          toHtml (status e)
          unless (readable e) $
            a_ [href_ (uiPath cfg ("/repository-access?scope=" <> scope e.repo e.use)),
                makeAttribute "aria-label" ("Review access for " <> name)] "Review access"
        td_ [data_ "label" "Automatic updates"] (automaticUpdates cfg projects e)

data AccessMode = Overview | Single Text [Entry] | Reconnect Int64 | Bulk Text

-- A successful grant wakes all access checks. The worker still checks
-- each use before deployment. A job waiting for SSH needs a separate action.
data Impact = Impact { canChange :: Bool, paused :: Bool, waiting :: Int, ssh :: Int }

approvalImpact :: Connection -> IO Impact
approvalImpact db = do
  allowed <- repositoryChangesAllowed db
  rows <- query_ db
    "WITH jobs AS (SELECT waiting_for_access AS access, waiting_for_host_key AS ssh, waiting_for_cleanup AS paused FROM webhook_events \
    \UNION ALL SELECT retry_at='infinity' AND access_scope IS NOT NULL, pending_ssh IS NOT NULL, waiting_for_cleanup FROM provider_branch_deployment \
    \UNION ALL SELECT false, false, true FROM provider_request WHERE pause IS NOT NULL) \
    \SELECT EXISTS(SELECT FROM provider_queue_state WHERE state='open'), EXISTS(SELECT FROM jobs WHERE paused), \
    \count(*) FILTER (WHERE access AND NOT ssh), count(*) FILTER (WHERE ssh) FROM jobs"
  pure $ case rows of
    [(open,paused,waiting,ssh)] -> Impact allowed (not open || paused) waiting ssh
    _ -> Impact False True 0 0

consequences :: Impact -> Html ()
consequences impact = do
  if not impact.canChange || impact.paused then p_ "Deployments are paused. Check Deployments for the current hold."
  else if impact.waiting == 0 then p_ $ strong_ "No deployment is waiting for repository access."
  else p_ $ strong_ $ do
    if impact.waiting == 1 then "One deployment is waiting for repository access."
    else toHtml (T.pack (show impact.waiting) <> " deployments are waiting for repository access.")
    " Restoring access lets Hostenv check waiting work again. Deployments may start automatically once all checks pass."
  when (impact.ssh > 0) $ p_ "Work waiting for server sign-in stays on hold until Hostenv can connect."

forUse :: AppConfig -> [Entry] -> Entry -> Text
forUse cfg entries e = case e.use of
  Provider -> "The hosting provider (" <> cfg.appRepository.projectPath <> ") only"
  Project _ -> "Project " <> consumerTitle entries e <> " only"

accessReview :: AppConfig -> SessionInfo -> Text -> [(ProjectRow,Bool)] -> Impact -> AccessMode -> Review -> Html ()
accessReview cfg sess suffix projects impact mode review = do
  let selected = filter (any selectable) rows
      hosts = nub [host e.repo | e <- review.entries, selectable e]
      projectRows = filter (any primary) rows
      others = filter (not . any primary) rows
      bulkBack = case mode of Bulk back -> Just back; _ -> Nothing
      bulk = isJust bulkBack
      allReady = not (null rows) && all readable review.entries
      signedIn = sess.sessionUser.userUsername
      account :: Entry -> Maybe (Int,Text,Text)
      account e = case e.grant of
        Just g -> Just (g.connection,g.username,host e.repo)
        Nothing -> (\key -> (key,signedIn,host e.repo)) <$> e.account
  unless impact.canChange $ p_ [class_ "alert"] $ do
    "Permission changes are paused while the provider service moves. "
    a_ [href_ (uiPath cfg "/deployments")] "Check the move on Deployments"
  let accounts = nub [a | e <- review.entries, Just a <- [account e]]
      affected a = [e | e <- review.entries, account e == Just a,
                        maybe False needsSignIn e.grant || (not e.retryDiscovery && signInFailure e.problem)]
      restore :: (Int,Text,Text) -> Html () -> Html ()
      restore a@(_,name,domain) back = do
        p_ "Sign in again with this account to restore its existing permissions. No new permissions will be granted."
        ul_ $ forM_ (affected a) $ \e -> li_ $ do
          toHtml (if primary e then consumerName e else displayName context e.repo)
          unless (primary e) $ toHtml (" · " <> consumerName e)
        consequences impact
        div_ [class_ "actions"] $ do
          when impact.canChange $ signIn domain ("Sign in again as " <> name)
          back
  case mode of
    Single _ _ -> pure ()
    Reconnect key -> do
      p_ [class_ "eyebrow"] "Repository access"
      let back = a_ [href_ (uiPath cfg "/")] "Back without changes"
      case [a | a@(n,_,_) <- accounts, fromIntegral n == key, not (null (affected a))] of
        [a@(_,name,domain)] -> do
          h1_ (toHtml ("Reconnect @" <> name <> " to " <> domain <> "?"))
          section_ [class_ "panel"] (restore a back)
        _ -> do
          h1_ "Check the GitLab connection"
          p_ "The permissions for this account have changed. Check Repository access for the current status."
          back
    _ -> do
      h1_ (if bulk then "Review all repositories" else "Repository access")
      forM_ accounts $ \a@(_,name,domain) -> do
        let expired = not (null (affected a))
        unless (bulk && not expired) $ section_ [class_ (if expired then "panel warning" else "panel")] $ do
          h2_ "GitLab account"
          p_ (toHtml ("@" <> name <> " on " <> domain))
          when expired (restore a mempty)
  let reconnecting = case mode of Reconnect _ -> True; _ -> False
  unless reconnecting $ do
    section_ [id_ "permissions", class_ (if bulk then "panel" else "inventory")] $ do
      when (bulk && allReady) $
        p_ [class_ "check-result"] $ strong_ "Hostenv can read all the repositories in this configuration."
      when (any (.retryDiscovery) review.entries) $
        p_ [id_ "retry-discovery"] "This page will check again in one minute. Review the repository when GitLab is available."
      form_ [id_ "permissions-form",method_ "post",action_ (uiPath cfg ("/repository-access" <> suffix))] $ do
        input_ [type_ "hidden",name_ "csrf",value_ sess.sessionCsrf]
        input_ [type_ "hidden",name_ "version",value_ review.version]
        case (mode,review.entries) of
          (Single back _,[e]) -> individual back e
          (Single _ _,_) -> p_ "This use has changed. Review the repositories again."
          (Overview,_) -> do
            let providers = filter (\e -> e.use == Provider) review.entries
                byProject = groupBy (\e f -> e.use == f.use) $
                  sortOn (\e -> (e.use, not (primary e))) (filter (\e -> e.use /= Provider) review.entries)
            when (null rows) $ p_ "There are no repositories in this configuration."
            overviewGroup "Provider configuration" providers
            forM_ byProject $ \group -> case group of
              [] -> pure ()
              e:_ -> overviewGroup (consumerName e) group
            details_ $ do
              summary_ "Provider revision and project names"
              code_ (toHtml review.revision)
              forM_ (filter primary review.entries) $ \e ->
                p_ $ code_ (toHtml (label e.use)) >> " · " >> toHtml (address e.repo)
          _ -> do
            when (impact.canChange && not (null selected)) $ do
              p_ $ do
                "Allow Hostenv to read the selected repositories using the GitLab account "
                strong_ (toHtml ("@" <> signedIn))
                " on "
                toHtml (T.intercalate ", " hosts)
                ". Hostenv renews access until you remove it under Repository access. Automatic updates stay unchanged."
              p_ [id_ "selection",makeAttribute "aria-live" "polite"] $ do
                strong_ $ toHtml (count (length selected) <> if length selected == 1 then " repository selected" else " repositories selected")
                toHtml (" · " <> T.intercalate ", " [address e.repo | e:_ <- selected])
              consequences impact
            details_ $ summary_ "Provider revision" >> code_ (toHtml review.revision)
            let groups = do
                  unless (null projectRows) $ h2_ "Provider projects"
                  mapM_ row projectRows
                  unless (null others) $ h2_ "Other repositories"
                  mapM_ row others
                  when (null rows) $ p_ "There are no repositories in this configuration."
            details_ ([open_ "" | null selected || suffix `elem` ["?all","?branch&all"]] <> [class_ "sources"]) $ do
              summary_ $ toHtml ("Show repositories (" <> count (length rows) <> ")")
              groups
            forM_ bulkBack $ \back -> div_ [class_ "actions"] $ do
              when (impact.canChange && not (null selected)) $ button_ [class_ "btn",type_ "submit",id_ "allow"] "Allow access"
              a_ [href_ (uiPath cfg back)] "Back without changes"
        unless (null review.obsolete) $ details_ $ do
          summary_ "Permissions outside this configuration"
          p_ "These permissions may belong to a different revision or an unfinished registration. Remove any that are no longer needed."
          forM_ review.obsolete $ \e -> forM_ e.grant $ \g -> article_ [class_ "card"] $ do
            strong_ (toHtml (address e.repo))
            p_ (toHtml (label e.use <> " · " <> g.ownerAddress <> " · " <> g.username))
            when impact.canChange $ button_ [class_ "btn subtle",type_ "submit",name_ "remove",value_ (identifier e)] "Remove access"
    script_ reviewScript
  where
    count :: Show a => a -> Text
    count = T.pack . show
    rows = groupBy (\a b -> a.repo == b.repo) review.entries
    signIn :: Text -> Text -> Html ()
    signIn domain title = a_ [href_ (uiPath cfg ("/oauth/gitlab/start?host=" <> domain))] (toHtml title)
    context = case mode of Single _ allEntries -> allEntries; _ -> review.entries
    consumerName = consumerTitle context
    overviewGroup :: Text -> [Entry] -> Html ()
    overviewGroup _ [] = pure ()
    overviewGroup title entries = section_ [class_ "panel"] $ do
      h2_ (toHtml title)
      forM_ entries $ \e -> do
        let name = if primary e then title else displayName context e.repo
            query = if suffix == "?branch" then "?branch&" else "?"
        div_ [class_ "row"] $ do
          div_ $ do
            h3_ $ if primary e then "Project repository" else toHtml name
            p_ $ do
              toHtml (status e)
              forM_ e.grant $ \g -> toHtml (" · @" <> g.username)
            forM_ e.pending $ \date -> p_ (toHtml ("Hostenv will retry at " <> date))
            forM_ (e.grant >>= (.retry)) $ \date -> p_ (toHtml ("Hostenv will retry at " <> date))
          let action = if e.anonymous then "View details" else "Review access"
          a_ [href_ (uiPath cfg ("/repository-access" <> query <> "scope=" <> scope e.repo e.use <> "&overview")),
              makeAttribute "aria-label" (action <> (if e.anonymous then " for " else " to ") <> name <> if primary e then "" else " for " <> title)]
            (toHtml action)
    pins :: Entry -> Html ()
    pins e = details_ $ do
      summary_ "Pins and revisions"
      p_ $ "Provider revision " >> code_ (toHtml review.revision)
      forM_ e.sourceId $ \ident -> p_ $ toHtml ("GitLab project ID " <> count ident)
      forM_ e.pins $ \pin -> p_ $ do
        code_ (toHtml pin.name)
        forM_ pin.revision $ \rev -> " · " >> code_ (toHtml rev)
    problems :: Entry -> Html ()
    problems e = do
      forM_ e.problem $ \why -> do
        when (not (signInFailure e.problem) && status e /= T.takeWhile (/= '\n') why) $
          p_ [class_ "alert"] (toHtml (T.takeWhile (/= '\n') why))
        when (Just why /= (e.grant >>= (.failure))) (diagnostic why)
      forM_ e.pending $ \date -> p_ (toHtml ("Access pending. Hostenv will retry at " <> date))
      forM_ e.grant $ \g -> do
        forM_ g.checked $ \date -> p_ (toHtml ("Last successful check · " <> date))
        forM_ g.failure $ \reason -> do
          unless (needsSignIn g) $ p_ [class_ "alert"] (toHtml (T.takeWhile (/= '\n') reason))
          forM_ g.retry $ \date -> p_ (toHtml ("Hostenv will retry at " <> date))
          details_ $ summary_ "Show technical details" >> pre_ (toHtml reason)
    individual :: Text -> Entry -> Html ()
    individual back e = do
      let name = displayName context e.repo
          short = snd (T.breakOnEnd "/" name)
          account = maybe sess.sessionUser.userUsername (.username) e.grant
          checking = "&check" `T.isInfixOf` suffix
          fact :: Text -> Text -> Html ()
          fact key value = div_ (dt_ (toHtml key) >> dd_ (toHtml value))
          title | not (selectable e) = name
                | checking = "Allow access to the server settings?"
                | otherwise = "Allow Hostenv to read " <> name <> "?"
      p_ [class_ "eyebrow"] (if checking then "Server configuration" else "Repository access")
      h1_ (toHtml title)
      div_ [class_ "panel"] $ do
        when checking $ p_ "Hostenv needs to read these settings to see which servers authorise its SSH deployment key. Server sign-in is checked separately."
        when (primary e && updates projects e == Enabled && not (readable e)) $
          p_ "GitLab can already notify Hostenv of changes. Hostenv needs read access to download them."
        dl_ $ do
          fact "Repository" (address e.repo)
          fact "For" (forUse cfg context e)
          unless (e.anonymous || (isNothing e.grant && isNothing e.account)) $ do
            fact "GitLab account" ("@" <> account <> " on " <> host e.repo)
            fact "Duration" "Hostenv renews access until you remove it under Repository access."
        unless (selectable e) $ p_ $ strong_ (toHtml (status e))
        problems e
        unless e.anonymous $ do
          div_ [class_ "inset"] $ do
            h2_ "What happens next"
            when (selectable e && checking) $ p_ "Hostenv will repeat the server configuration check automatically."
            when (selectable e && not checking) $ p_ "Hostenv will check whether it needs any further permissions. You can review each new request separately."
            when (isJust e.grant) $ p_ "Removing access withdraws this permission. Updates that depend on it may have to wait."
            p_ "Automatic updates and other permissions stay unchanged."
            consequences impact
        div_ [class_ "actions"] $ do
          when impact.canChange $ case e.grant of
            Just g -> do
              if needsSignIn g then signIn (host e.repo) ("Sign in again as " <> g.username)
              else button_ [class_ "btn",type_ "submit",name_ "recheck",value_ (identifier e)] "Check again"
              button_ [class_ "btn subtle",type_ "submit",name_ "remove",value_ (identifier e)] "Remove access"
            Nothing
              | e.anonymous -> pure ()
              | selectable e -> do
                  input_ [type_ "hidden",name_ "use",value_ (identifier e)]
                  button_ [class_ "btn",type_ "submit",id_ "allow"] (toHtml ("Allow read access to " <> short))
              | host e.repo `elem` cfg.appGitlabHosts && (isNothing e.account || signInFailure e.problem) -> signIn (host e.repo) ("Sign in to GitLab on " <> host e.repo)
              | otherwise -> pure ()
          a_ [href_ (uiPath cfg back)] "Back without changes"
      pins e
    row :: [Entry] -> Html ()
    row [] = pure ()
    row entries@(first:_) = article_ [class_ "card", data_ "repository" (address first.repo)] $ do
      let approved = length (filter (not . missing) entries)
      label_ $ do
        when (impact.canChange && length (filter selectable entries) > 1) $
          input_ [type_ "checkbox",class_ "select-all",checked_]
        strong_ (toHtml (address first.repo))
      when (approved > 0 && approved < length entries) $
        strong_ (toHtml ("Access granted for " <> count approved <> " of " <> count (length entries) <> " projects"))
      forM_ entries $ \e -> div_ $ do
        label_ $ do
          when (impact.canChange && selectable e) (input_ [type_ "checkbox",name_ "use",value_ (identifier e),checked_])
          toHtml (consumerName e)
          forM_ (filter (T.isInfixOf "." . (.name)) e.pins) $ \pin -> toHtml (" · " <> pin.name)
        " · "
        strong_ (toHtml (status e))
        forM_ e.grant $ \g -> toHtml (" · @" <> g.username)
        problems e
        when impact.canChange $ do
          when (isNothing e.account && missing e && host e.repo `elem` cfg.appGitlabHosts) $
            signIn (host e.repo) ("Sign in to GitLab on " <> host e.repo)
          forM_ e.grant $ \_ -> div_ [class_ "actions"] $ do
            button_ [class_ "btn subtle",type_ "submit",name_ "recheck",value_ (identifier e)] "Check again"
            button_ [class_ "btn subtle",type_ "submit",name_ "remove",value_ (identifier e)] "Remove access"
        pins e

reviewScript :: Text
reviewScript = T.unlines
  [ "const form = document.querySelector('#permissions-form');"
  , "const retry = document.querySelector('#retry-discovery');"
  , "if (retry) {"
  , "  const timer = setTimeout(() => location.replace(form.action), 60000);"
  , "  const pause = () => {"
  , "    clearTimeout(timer);"
  , "    retry.textContent = 'Automatic refresh paused to keep your place. Reopen the review to check again.';"
  , "  };"
  , "  form.addEventListener('change', pause);"
  , "  document.addEventListener('focusin', pause);"
  , "}"
  , "const groups = Array.from(document.querySelectorAll('.sources article'));"
  , "for (const group of groups) {"
  , "  const all = group.querySelector('.select-all');"
  , "  if (!all) continue;"
  , "  const uses = Array.from(group.querySelectorAll('[name=use]'));"
  , "  all.onchange = () => uses.forEach(u => u.checked = all.checked);"
  , "  group.onchange = () => {"
  , "    all.checked = uses.every(u => u.checked);"
  , "    all.indeterminate = !all.checked && uses.some(u => u.checked);"
  , "  };"
  , "}"
  , "form.onchange = () => {"
  , "  const selected = groups.filter(g => g.querySelector('[name=use]:checked'));"
  , "  const n = selected.length;"
  , "  const label = document.querySelector('#selection');"
  , "  if (!label) return;"
  , "  label.querySelector('strong').textContent = n + (n === 1 ? ' repository selected' : ' repositories selected');"
  , "  const names = n ? ' · ' + selected.map(g => g.dataset.repository).join(', ') : '';"
  , "  label.replaceChildren(label.querySelector('strong'), names);"
  , "  const allow = document.querySelector('#allow');"
  , "  if (allow) allow.disabled = !n;"
  , "};"
  ]
