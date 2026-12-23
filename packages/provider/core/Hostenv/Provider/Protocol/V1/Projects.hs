module Hostenv.Provider.Protocol.V1.Projects where

import Data.Maybe (isJust, isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Hostenv.Provider.Protocol.V1.Admin

label :: Use -> Text
label Provider = "Provider configuration"
label (Project name) = name

address, host, path :: Repository -> Text
host (Repository h _) = h
path (Repository _ p) = p
address repo = host repo <> "/" <> path repo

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

data Updates = Enabled | PreviousProject | UnknownProject | Off deriving Eq

updates :: [(ProjectRow,Bool)] -> Entry -> Updates
updates projects e = case [ (p.projectRepoId,active) | (p,active) <- projects,
    Project p.projectFlakeInput == e.use, p.projectRepoPath == path e.repo, p.projectGitHost == host e.repo ] of
  [(registered,active)]
    | Just current <- e.sourceId, current /= registered -> PreviousProject
    | active && e.anonymous && isNothing e.sourceId -> UnknownProject
    | active -> Enabled
  _ -> Off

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

-- Saved rows use the same project identity and permission checks as the
-- dashboard. Keep account details and repository diagnostics online.
savedProjects :: [Text] -> [(ProjectRow,Bool)] -> Maybe Review -> [Text]
savedProjects hosts projects inventory =
    [label e.use <> "  " <> displayName sites e.repo <> "  " <> safeStatus e <> "  " <> registration e | e <- sites] <>
    [p.projectFlakeInput <> "  " <> p.projectRepoPath <> "  Check the project pin  " <>
       (if linked then "Webhook registered" else "No webhook") | (p,linked) <- projects,
       not (any (\e -> e.use == Project p.projectFlakeInput && path e.repo == p.projectRepoPath) sites)]
  where
    sites = maybe [] (filter primary . (.entries)) inventory
    safeStatus e | isJust e.problem && not (e.retryDiscovery || signInFailure e.problem) = "Check repository access"
                 | otherwise = status e
    registration e = case updates projects e of
      Enabled -> "Automatic updates"
      UnknownProject -> "Automatic updates unconfirmed"
      _ | host e.repo `notElem` hosts -> "Automatic updates unavailable"
      PreviousProject -> "Previous project registered"
      Off -> "No webhook"
