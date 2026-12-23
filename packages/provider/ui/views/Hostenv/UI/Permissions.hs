{-# LANGUAGE OverloadedStrings, OverloadedRecordDot, NoFieldSelectors #-}

module Hostenv.UI.Permissions
  ( accessReview, AccessMode(..), needsReview, needsSignIn, projectSummary, diagnostic
  ) where

import Control.Monad (when, forM_, unless)
import Data.List (groupBy, nub, sortOn)
import Data.Maybe (isJust, isNothing)
import Data.Int (Int64)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Hostenv.Provider.Protocol.V1.Admin hiding (Action(..), Observation(..), ServerResult(..))
import Hostenv.Provider.Protocol.V1.Projects
import Hostenv.UI.State
import Hostenv.UI.Common
import Hostenv.UI.Elements
import Miso.Html.Element qualified as H
import Miso.Property (prop,key_)
import Miso.String (ms)
import Network.HTTP.Types.URI (renderSimpleQuery)

needsReview :: Review -> Bool
needsReview r = any (\e -> missing e || isJust e.problem) r.entries

diagnostic :: Text -> Content m a
diagnostic reason = when (T.any (== '\n') (T.stripEnd reason)) $
  element H.details_ [] $ element H.summary_ [] "Show technical details" >> element H.pre_ [] (toHtml reason)

selectable :: Entry -> Bool
selectable e = missing e && isJust e.account && isJust e.sourceId && isNothing e.problem && isNothing e.pending

automaticUpdates :: Context -> [(ProjectRow,Bool)] -> Entry -> Content m a
automaticUpdates cfg projects e
  | state == Enabled = do
      element H.strong_ [] "Enabled"
      unless (readable e) $ element H.span_ [class_ "note"] "GitLab can notify Hostenv. Updates will wait for read access."
  | state == UnknownProject = do
      element H.strong_ [] "Unconfirmed"
      element H.span_ [class_ "note"] "Review repository access to check which GitLab project sends updates."
  | notElem (host e.repo) cfg.appGitlabHosts = "Unavailable"
  | otherwise = do
      element H.strong_ [] "Off"
      when (state == PreviousProject) $
        element H.span_ [class_ "note"] "The registration belongs to the previous GitLab project."
      let query = TE.decodeUtf8 (renderSimpleQuery True [("pin", TE.encodeUtf8 (label e.use))])
      element H.a_ [href_ (uiPath cfg ("/register-project" <> query))] $
        if state == PreviousProject then "Set up updates for this project" else "Set up automatic updates"
  where state = updates projects e

consumerTitle :: [Entry] -> Entry -> Text
consumerTitle entries e = case e.owner of
  Nothing -> label e.use
  Just owner ->
    let shared = any (\other -> other.owner == Just owner && other.use /= e.use) entries
    in displayName entries owner <> if shared then " · " <> label e.use else ""

projectSummary :: Context -> [(ProjectRow,Bool)] -> Review -> Content m a
projectSummary cfg projects review = do
  let sites = filter primary review.entries
      other = [(p,active) | (p,active) <- projects,
                not (any (\e -> e.use == Project p.projectFlakeInput) sites)]
  unless (null sites && null other) $ element H.div_ [class_ "sheet"] $
    element H.table_ [class_ "sites", makeAttribute "aria-label" "Website projects"] $ do
      element H.thead_ [] $ element H.tr_ [] $ do
        element H.th_ [makeAttribute "scope" "col"] "Project"
        element H.th_ [makeAttribute "scope" "col"] "Hostenv read access"
        element H.th_ [makeAttribute "scope" "col"] "Automatic updates"
      element H.tbody_ [] $ do
        forM_ sites $ \e -> element H.tr_ [] $ do
          let name = consumerTitle sites e
          element H.th_ [makeAttribute "scope" "row"] (toHtml name)
          element H.td_ [data_ "label" "Hostenv read access"] $ do
            toHtml (status e)
            unless (readable e) $
              element H.a_ [href_ (uiPath cfg ("/repository-access?scope=" <> e.scope)),
                  makeAttribute "aria-label" ("Review access for " <> name)] "Review access"
          element H.td_ [data_ "label" "Automatic updates"] (automaticUpdates cfg projects e)
        forM_ other $ \(p,active) -> element H.tr_ [] $ do
          element H.th_ [makeAttribute "scope" "row"] (toHtml p.projectRepoPath)
          element H.td_ [data_ "label" "Hostenv read access"] "Registered in GitLab. Check the project pin on the provider branch."
          element H.td_ [data_ "label" "Automatic updates"] (if active then "Webhook registered" else "Off")

data AccessMode = OverviewAccess | Single Text [Entry] | Reconnect Int64 | Bulk Text

consequences :: Impact -> Content m a
consequences impact = do
  if not impact.canChange || impact.paused then element H.p_ [] "Deployments are paused. Check Deployments for the current hold."
  else if impact.waiting == 0 then element H.p_ [] $ element H.strong_ [] "No deployment is waiting for repository access."
  else element H.p_ [] $ element H.strong_ [] $ do
    if impact.waiting == 1 then "One deployment is waiting for repository access."
    else toHtml (T.pack (show impact.waiting) <> " deployments are waiting for repository access.")
    " Restoring access lets Hostenv check waiting work again. Deployments may start automatically once all checks pass."
  when (impact.ssh > 0) $ element H.p_ [] "Work waiting for server sign-in stays on hold until Hostenv can connect."

forUse :: Context -> [Entry] -> Entry -> Text
forUse cfg entries e = case e.use of
  Provider -> "The hosting provider (" <> cfg.appRepository.projectPath <> ") only"
  Project _ -> "Project " <> consumerTitle entries e <> " only"

accessReview :: Context -> Text -> [(ProjectRow,Bool)] -> Impact -> AccessMode -> Review -> Content m a
accessReview cfg suffix projects impact mode review = do
  let offered = filter (any selectable) rows
      names = [address e.repo | group@(e:_) <- offered, any chosen group]
      hosts = nub [host e.repo | e <- review.entries, selectable e]
      projectRows = filter (any primary) rows
      others = filter (not . any primary) rows
      bulkBack = case mode of Bulk back -> Just back; _ -> Nothing
      bulk = isJust bulkBack
      allReady = not (null rows) && all readable review.entries
      signedIn = cfg.signedIn
      account :: Entry -> Maybe (Int,Text,Text)
      account e = case e.grant of
        Just g -> Just (g.connection,g.username,host e.repo)
        Nothing -> (\key -> (key,signedIn,host e.repo)) <$> e.account
  unless impact.canChange $ element H.p_ [class_ "alert"] $ do
    "Permission changes are paused while the provider service moves. "
    element H.a_ [href_ (uiPath cfg "/deployments")] "Check the move on Deployments"
  let accounts = nub [a | e <- review.entries, Just a <- [account e]]
      affected a = [e | e <- review.entries, account e == Just a,
                        maybe False needsSignIn e.grant || (not e.retryDiscovery && signInFailure e.problem)]
      restore :: (Int,Text,Text) -> Content m a -> Content m a
      restore a@(_,name,domain) back = do
        element H.p_ [] "Sign in again with this account to restore its existing permissions. No new permissions will be granted."
        element H.ul_ [] $ forM_ (affected a) $ \e -> element H.li_ [] $ do
          toHtml (if primary e then consumerName e else displayName context e.repo)
          unless (primary e) $ toHtml (" · " <> consumerName e)
        consequences impact
        element H.div_ [class_ "actions"] $ do
          when impact.canChange $ signIn domain ("Sign in again as " <> name)
          back
  case mode of
    Single _ _ -> pure ()
    Reconnect key -> do
      element H.p_ [class_ "eyebrow"] "Repository access"
      let back = element H.a_ [href_ (uiPath cfg "/")] "Back without changes"
      case [a | a@(n,_,_) <- accounts, fromIntegral n == key, not (null (affected a))] of
        [a@(_,name,domain)] -> do
          element H.h1_ [] (toHtml ("Reconnect @" <> name <> " to " <> domain <> "?"))
          element H.section_ [class_ "panel"] (restore a back)
        _ -> do
          element H.h1_ [] "Check the GitLab connection"
          element H.p_ [] "The permissions for this account have changed. Check Repository access for the current status."
          back
    _ -> do
      element H.h1_ [] (if bulk then "Review all repositories" else "Repository access")
      forM_ accounts $ \a@(_,name,domain) -> do
        let expired = not (null (affected a))
        unless (bulk && not expired) $ element H.section_ [class_ (if expired then "panel warning" else "panel")] $ do
          element H.h2_ [] "GitLab account"
          element H.p_ [] (toHtml ("@" <> name <> " on " <> domain))
          when expired (restore a mempty)
  let reconnecting = case mode of Reconnect _ -> True; _ -> False
  unless reconnecting $ do
    element H.section_ [id_ "permissions", class_ (if bulk then "panel" else "inventory")] $ do
      when (bulk && allReady) $
        element H.p_ [class_ "check-result"] $ element H.strong_ [] "Hostenv can read all the repositories in this configuration."
      when (any (.retryDiscovery) review.entries) $
        element H.p_ [id_ "retry-discovery"] $ if cfg.controls.paused then "Automatic refresh paused to keep your place. Reopen the review to check again." else "This page will check again in one minute. Review the repository when GitLab is available."
      element H.form_ [id_ "permissions-form",method_ "post",action_ (uiPath cfg ("/repository-access" <> suffix))] $ do
        input_ [type_ "hidden",name_ "version",value_ review.version]
        case (mode,review.entries) of
          (Single back _,[e]) -> individual back e
          (Single _ _,_) -> element H.p_ [] "This use has changed. Review the repositories again."
          (OverviewAccess,_) -> do
            let providers = filter (\e -> e.use == Provider) review.entries
                byProject = groupBy (\e f -> e.use == f.use) $
                  sortOn (\e -> (e.use, not (primary e))) (filter (\e -> e.use /= Provider) review.entries)
            when (null rows) $ element H.p_ [] "There are no repositories in this configuration."
            overviewGroup "Provider configuration" providers
            forM_ byProject $ \group -> case group of
              [] -> pure ()
              e:_ -> overviewGroup (consumerName e) group
            element H.details_ [] $ do
              element H.summary_ [] "Provider revision and project names"
              element H.code_ [] (toHtml review.revision)
              forM_ (filter primary review.entries) $ \e ->
                element H.p_ [] $ element H.code_ [] (toHtml (label e.use)) >> " · " >> toHtml (address e.repo)
          _ -> do
            when (impact.canChange && not (null offered)) $ do
              element H.p_ [] $ do
                "Allow Hostenv to read the selected repositories using the GitLab account "
                element H.strong_ [] (toHtml ("@" <> signedIn))
                " on "
                toHtml (T.intercalate ", " hosts)
                ". Hostenv renews access until you remove it under Repository access. Automatic updates stay unchanged."
              element H.p_ [id_ "selection",makeAttribute "aria-live" "polite"] $ do
                element H.strong_ [] $ toHtml (count (length names) <> if length names == 1 then " repository selected" else " repositories selected")
                unless (null names) (toHtml (" · " <> T.intercalate ", " names))
              consequences impact
            element H.details_ [] $ element H.summary_ [] "Provider revision" >> element H.code_ [] (toHtml review.revision)
            let groups = do
                  unless (null projectRows) $ element H.h2_ [] "Provider projects"
                  mapM_ row projectRows
                  unless (null others) $ element H.h2_ [] "Other repositories"
                  mapM_ row others
                  when (null rows) $ element H.p_ [] "There are no repositories in this configuration."
            element H.details_ ([open_ "" | null offered || suffix `elem` ["?all","?branch&all"]] <> [class_ "sources"]) $ do
              element H.summary_ [] $ toHtml ("Show repositories (" <> count (length rows) <> ")")
              groups
            forM_ bulkBack $ \back -> element H.div_ [class_ "actions"] $ do
              when (impact.canChange && not (null offered)) $ element H.button_ [class_ "btn",type_ "submit",id_ "allow",prop "disabled" (null names || not cfg.controls.enabled)] "Allow access"
              element H.a_ [href_ (uiPath cfg back)] "Back without changes"
        unless (null review.obsolete) $ element H.details_ [] $ do
          element H.summary_ [] "Permissions outside this configuration"
          element H.p_ [] "These permissions may belong to a different revision or an unfinished registration. Remove any that are no longer needed."
          forM_ review.obsolete $ \e -> forM_ e.grant $ \g -> element H.article_ [class_ "card"] $ do
            element H.strong_ [] (toHtml (address e.repo))
            element H.p_ [] (toHtml (label e.use <> " · " <> g.ownerAddress <> " · " <> g.username))
            when impact.canChange $ element H.button_ [prop "disabled" (not cfg.controls.enabled), class_ "btn subtle",type_ "submit",name_ "remove",value_ (e.identifier)] "Remove access"
  where
    count :: Show a => a -> Text
    count = T.pack . show
    chosen e = selectable e && maybe True (elem e.identifier) cfg.controls.selection
    rows = groupBy (\a b -> a.repo == b.repo) review.entries
    signIn :: Text -> Text -> Content m a
    signIn domain title = element H.a_ [href_ (uiPath cfg ("/oauth/gitlab/start?host=" <> domain))] (toHtml title)
    context = case mode of Single _ allEntries -> allEntries; _ -> review.entries
    consumerName = consumerTitle context
    overviewGroup :: Text -> [Entry] -> Content m a
    overviewGroup _ [] = pure ()
    overviewGroup title entries = element H.section_ [class_ "panel"] $ do
      element H.h2_ [] (toHtml title)
      forM_ entries $ \e -> do
        let name = if primary e then title else displayName context e.repo
            query = if suffix == "?branch" then "?branch&" else "?"
        element H.div_ [class_ "row"] $ do
          element H.div_ [] $ do
            element H.h3_ [] $ if primary e then "Project repository" else toHtml name
            element H.p_ [] $ do
              toHtml (status e)
              forM_ e.grant $ \g -> toHtml (" · @" <> g.username)
            forM_ e.pending $ \date -> element H.p_ [] (toHtml ("Hostenv will retry at " <> date))
            forM_ (e.grant >>= (.retry)) $ \date -> element H.p_ [] (toHtml ("Hostenv will retry at " <> date))
          let action = if e.anonymous then "View details" else "Review access"
          element H.a_ [href_ (uiPath cfg ("/repository-access" <> query <> "scope=" <> e.scope <> "&overview")),
              makeAttribute "aria-label" (action <> (if e.anonymous then " for " else " to ") <> name <> if primary e then "" else " for " <> title)]
            (toHtml action)
    pins :: Entry -> Content m a
    pins e = element H.details_ [] $ do
      element H.summary_ [] "Pins and revisions"
      element H.p_ [] $ "Provider revision " >> element H.code_ [] (toHtml review.revision)
      forM_ e.sourceId $ \ident -> element H.p_ [] $ toHtml ("GitLab project ID " <> count ident)
      forM_ e.pins $ \pin -> element H.p_ [] $ do
        element H.code_ [] (toHtml pin.name)
        forM_ pin.revision $ \rev -> " · " >> element H.code_ [] (toHtml rev)
    problems :: Entry -> Content m a
    problems e = do
      forM_ e.problem $ \why -> do
        when (not (signInFailure e.problem) && status e /= T.takeWhile (/= '\n') why) $
          element H.p_ [class_ "alert"] (toHtml (T.takeWhile (/= '\n') why))
        when (Just why /= (e.grant >>= (.failure))) (diagnostic why)
      forM_ e.pending $ \date -> element H.p_ [] (toHtml ("Access pending. Hostenv will retry at " <> date))
      forM_ e.grant $ \g -> do
        forM_ g.checked $ \date -> element H.p_ [] (toHtml ("Last successful check · " <> date))
        forM_ g.failure $ \reason -> do
          unless (needsSignIn g) $ element H.p_ [class_ "alert"] (toHtml (T.takeWhile (/= '\n') reason))
          forM_ g.retry $ \date -> element H.p_ [] (toHtml ("Hostenv will retry at " <> date))
          element H.details_ [] $ element H.summary_ [] "Show technical details" >> element H.pre_ [] (toHtml reason)
    individual :: Text -> Entry -> Content m a
    individual back e = do
      let name = displayName context e.repo
          short = snd (T.breakOnEnd "/" name)
          account = maybe cfg.signedIn (.username) e.grant
          checking = "&check" `T.isInfixOf` suffix
          fact :: Text -> Text -> Content m a
          fact key value = element H.div_ [] (element H.dt_ [] (toHtml key) >> element H.dd_ [] (toHtml value))
          title | not (selectable e) = name
                | checking = "Allow access to the server settings?"
                | otherwise = "Allow Hostenv to read " <> name <> "?"
      element H.p_ [class_ "eyebrow"] (if checking then "Server configuration" else "Repository access")
      element H.h1_ [] (toHtml title)
      element H.div_ [class_ "panel"] $ do
        when checking $ element H.p_ [] "Hostenv needs to read these settings to see which servers authorise its SSH deployment key. Server sign-in is checked separately."
        when (primary e && updates projects e == Enabled && not (readable e)) $
          element H.p_ [] "GitLab can already notify Hostenv of changes. Hostenv needs read access to download them."
        element H.dl_ [] $ do
          fact "Repository" (address e.repo)
          fact "For" (forUse cfg context e)
          unless (e.anonymous || (isNothing e.grant && isNothing e.account)) $ do
            fact "GitLab account" ("@" <> account <> " on " <> host e.repo)
            fact "Duration" "Hostenv renews access until you remove it under Repository access."
        unless (selectable e) $ element H.p_ [] $ element H.strong_ [] (toHtml (status e))
        problems e
        unless e.anonymous $ do
          element H.div_ [class_ "inset"] $ do
            element H.h2_ [] "What happens next"
            when (selectable e && checking) $ element H.p_ [] "Hostenv will repeat the server configuration check automatically."
            when (selectable e && not checking) $ element H.p_ [] "Hostenv will check whether it needs any further permissions. You can review each new request separately."
            when (isJust e.grant) $ element H.p_ [] "Removing access withdraws this permission. Updates that depend on it may have to wait."
            element H.p_ [] "Automatic updates and other permissions stay unchanged."
            consequences impact
        element H.div_ [class_ "actions"] $ do
          when impact.canChange $ case e.grant of
            Just g -> do
              if needsSignIn g then signIn (host e.repo) ("Sign in again as " <> g.username)
              else element H.button_ [prop "disabled" (not cfg.controls.enabled), class_ "btn",type_ "submit",name_ "recheck",value_ (e.identifier)] "Check again"
              element H.button_ [prop "disabled" (not cfg.controls.enabled), class_ "btn subtle",type_ "submit",name_ "remove",value_ (e.identifier)] "Remove access"
            Nothing
              | e.anonymous -> pure ()
              | selectable e -> do
                  input_ [type_ "hidden",name_ "use",value_ (e.identifier)]
                  element H.button_ [class_ "btn",type_ "submit",id_ "allow",prop "disabled" (not cfg.controls.enabled)] (toHtml ("Allow read access to " <> short))
              | host e.repo `elem` cfg.appGitlabHosts && (isNothing e.account || signInFailure e.problem) -> signIn (host e.repo) ("Sign in to GitLab on " <> host e.repo)
              | otherwise -> pure ()
          element H.a_ [href_ (uiPath cfg back)] "Back without changes"
      pins e
    row :: [Entry] -> Content m a
    row [] = pure ()
    row entries@(first:_) = element H.article_ [class_ "card", data_ "repository" (address first.repo)] $ do
      let approved = length (filter (not . missing) entries)
          choices = map chosen (filter selectable entries)
      element H.label_ [] $ do
        when (impact.canChange && length choices > 1) $
          input_ [type_ "checkbox",class_ "select-all",prop "checked" (and choices),
                  prop "indeterminate" (or choices && not (and choices))]
        element H.strong_ [] (toHtml (address first.repo))
      when (approved > 0 && approved < length entries) $
        element H.strong_ [] (toHtml ("Access granted for " <> count approved <> " of " <> count (length entries) <> " projects"))
      forM_ entries $ \e -> element H.div_ [] $ do
        element H.label_ [] $ do
          when (impact.canChange && selectable e) (input_ [type_ "checkbox",name_ "use",value_ e.identifier,prop "checked" (chosen e)])
          toHtml (consumerName e)
          forM_ (filter (T.isInfixOf "." . (.name)) e.pins) $ \pin -> toHtml (" · " <> pin.name)
        " · "
        element H.strong_ [] (toHtml (status e))
        forM_ e.grant $ \g -> toHtml (" · @" <> g.username)
        problems e
        when impact.canChange $ do
          when (isNothing e.account && missing e && host e.repo `elem` cfg.appGitlabHosts) $
            signIn (host e.repo) ("Sign in to GitLab on " <> host e.repo)
          forM_ e.grant $ \_ -> element H.div_ [class_ "actions"] $ do
            element H.button_ [prop "disabled" (not cfg.controls.enabled), class_ "btn subtle",type_ "submit",name_ "recheck",value_ (e.identifier)] "Check again"
            element H.button_ [prop "disabled" (not cfg.controls.enabled), class_ "btn subtle",type_ "submit",name_ "remove",value_ (e.identifier)] "Remove access"
        pins e
