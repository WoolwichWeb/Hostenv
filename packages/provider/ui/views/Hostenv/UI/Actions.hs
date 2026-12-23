module Hostenv.UI.Actions where

import Data.Int (Int64)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Hostenv.Provider.Protocol.V1.Admin qualified as P
import Hostenv.Provider.Protocol.V1.Projects (address)
import Hostenv.UI.State
import Network.HTTP.Types.URI (renderSimpleQuery)
import Text.Read (readMaybe)

field :: Text -> Query -> Maybe Text
field name q = lookup name q >>= id

source :: Query -> P.Source
source q
  | flag "migration" = P.MigrationInputs
  | flag "branch" = P.Branch
  | flag "setup" = P.InitialInputs
  | otherwise = P.Checkout
  where flag k = any ((== k) . fst) q

identifier :: Text -> Bool
identifier key = T.length key == 64 && T.all (\c -> elem c ("0123456789abcdef" :: String)) key

number :: Maybe Text -> Maybe Int64
number = (>>= readMaybe . T.unpack)

inspect :: Route -> Query -> P.Action
inspect route q = case route of
  Setup -> P.GetConnection
  Migration -> P.GetMigration
  Permissions -> P.GetPermissions (source q)
  Register -> P.GetRegistration (fromMaybe "" (field "pin" q))
  Add -> P.ListProjects
  Servers -> P.GetServers mode (P.Receipt <$> field "saved" q <*> ((=="yes") <$> field "queued" q) <*> field "receipt" q)
  Workstations -> P.ListWorkstations
  _ -> P.GetOverview mode
  where mode = if elem ("status",Nothing) q then P.Cached else P.Refresh

decision :: Route -> Query -> Fields -> Either Text P.Action
decision route q fields = maybe (Left "Review the current values and choose an action again.") Right $ case route of
  Setup | action == Just "connect" -> Just P.ConnectRepository
  Migration -> Just (maybe P.PrepareMigration P.PublishMigration (get "tree"))
  Permissions -> do
    version <- get "version"
    let choice | Just key <- get "remove" = P.Remove key
               | Just key <- get "recheck" = P.Recheck key
               | otherwise = P.Allow [v | ("use",v) <- fields]
    pure (P.ChangePermissions (source q) (field "scope" q) version choice)
  Register -> P.RegisterProject <$> get "pin" <*> get "host" <*> get "repository"
              <*> pure ((,) <$> num "previous" <*> num "replacement")
  Add -> P.AddProject <$> num "repo_id" <*> pure (get "org") <*> pure (get "project")
             <*> pure (get "branch") <*> pure (get "approve")
  Workstations -> case action of
    Just "allow" -> P.GrantWorkstation <$> field "device" q
    Just "revoke" -> P.RevokeWorkstation <$> field "device" q
    _ -> Nothing
  DeploymentAction -> case action of
    Just "check-repository" -> Just P.CheckRepository
    Just "resume" -> P.ResumeRequest <$> get "request"
    Just "retry" -> case [v | ("scope",v) <- fields] of
      ["provider"] -> Just P.RetryProvider
      ["projects"] -> Just P.RetryProjects
      _ -> Nothing
    Just "retry-move" -> P.RetryMove <$> num "event" <*> num "generation"
    Just "dismiss-manual-notice" -> P.DismissNotice <$> num "event" <*> num "generation"
    Just "setup-provider-webhook" -> Just P.EnableWebhook
    _ -> Nothing
  Servers -> case action of
    Just "prepare-deployment-key" -> Just P.PrepareDeploymentKey
    Just "publish-deployment-key" -> P.PublishDeploymentKey <$> get "tree"
    Just "check" -> Just P.CheckServers
    Just "retry" -> Just P.RetryConnections
    Just "generate-identity" -> Just P.GenerateDeploymentKey
    Just "approve" -> do
      comparison <- case (get "manual",get "console") of
        (Just "confirmed",Nothing) -> Just P.ComparedManually
        (Nothing,Just value) -> Just (P.Console value)
        _ -> Nothing
      P.TrustHostKey <$> get "server" <*> get "review" <*> get "fingerprint" <*> pure comparison
    _ -> Nothing
  _ -> Nothing
  where
    action = get "action"
    get name = lookup name fields
    num = number . get

data Result = Open Text | Display Page

-- The originating review determines which task to return to. Several
-- different tasks can request the same change to repository permissions.
resolve :: Route -> Query -> Fields -> P.Observation -> Result
resolve route q fields observation = case observation of
  P.Status overviewData -> Display (Dashboard destination receipt overviewData)
  P.ConnectionState (P.Disconnected repo) | route == Setup -> Display (ConnectRepository repo Nothing)
                                        | otherwise -> Open "/setup"
  P.ConnectionState P.MigrationRequired -> Open "/migration"
  P.ConnectionState P.Operational -> Open "/"
  P.ConnectionFailed repo problem -> Display (ConnectRepository repo (Just problem))
  P.ConnectedRepository P.MigrationRequired review -> Open (if review then "/repository-access?migration" else "/migration")
  P.ConnectedRepository _ review -> Open (if review then "/repository-access?setup" else "/host-keys")
  P.MigrationState state -> Display (Migrate state)
  P.MigrationStarted -> Open "/migration"
  P.MigrationChanged state -> Display (Migrate state)
  P.ServerState outcome access identity change status ->
    Display (ServerAccess (notice <$> outcome) access identity change status)
  P.KeyPublicationStarted -> Open "/host-keys#authorise"
  P.Trusted (P.Receipt name queued proof) -> Open ("/host-keys" <> TE.decodeUtf8 (renderSimpleQuery True
      [("saved",TE.encodeUtf8 name),("queued",if queued then "yes" else "no"),("receipt",TE.encodeUtf8 proof)]))
  P.Permissions projects impact result errors
    | Just key <- field "saved" q, Right review <- result ->
        case [(address e.repo,why) | e <- review.entries, e.scope == key, Just _ <- [e.grant], Just why <- [e.problem]] of
          (repo,why):_ -> Display (SavedPermission suffix (Just repo) why)
          [] -> Open ("/repository-access" <> suffix)
    | otherwise -> Display (RepositoryAccess errors (flag "new") suffix back allUses bulk target
                             (num "connection") projects impact result)
  P.DiscoveryFailed reason -> Display (SavedPermission suffix Nothing reason)
  P.PermissionsChanged more incomplete
    | migrating -> Open "/migration"
    | Just key <- incomplete -> Open ("/repository-access" <> suffix <> (if T.null suffix then "?" else "&") <> "saved=" <> key)
    | otherwise -> Open (afterDecision (any ((=="remove") . fst) fields) more)
  P.Registration pin repo previous -> Display (RegisterProject pin repo previous)
  P.Repositories version repos -> Display (AddProject version repos)
  P.ProjectRegistered message -> Display (ProjectAdded message)
  P.ProjectRejected reason -> Display (ProjectFailed reason)
  P.RepositoryChecked required
    | lookup "return" fields == Just "access" -> Open "/host-keys?status#repository"
    | required -> Open "/#configuration-issue"
    | otherwise -> Open "/#repository"
  P.QueueUpdated -> Open "/deployments"
  P.Workstations grants
    | Just key <- field "device" q, not (identifier key) -> Display (Failed "Open the authorisation link printed by the CLI.")
    | otherwise -> Display (WorkstationAccess (field "device" q) grants)
  P.WorkstationGranted _ -> Display (WorkstationResult "Access granted. Repeat the command in your terminal.")
  P.WorkstationRevoked _ -> Display (WorkstationResult "Access revoked.")
  P.Rejected reason -> Display (Failed reason)
  P.Unavailable reason -> Display (Failed reason)
  where
    notice = \case
      P.AccessChecked -> Message "Deployment access checked."
      P.IdentityGenerated -> Message "Deployment key ready. Authorise the public key on your servers."
      P.Retried jobs -> Message (T.intercalate ", " jobs <> " queued for retry.")
      P.KeySaved name queued -> KeySaved name queued
      P.AccessFailed reason -> Message reason
    destination
      | route == ProjectsHome = if flag "checked" then ConfigurationResult else Projects
      | flag "automatic" = ReviewDeployment AutomaticDeployments
      | flag "retry" = ReviewDeployment RetryDeployment
      | Just event <- num "move" = ReviewDeployment (RetryMove event)
      | Just event <- num "notice", Just generation <- num "generation" = ReviewDeployment (DismissNotice event generation)
      | otherwise = Deployments
    num key = number (field key q)
    receipt = field "access" q >>= \key -> if identifier key then Just key else Nothing
    flag key = any ((==key) . fst) q
    migrating = source q == P.MigrationInputs
    setup = source q == P.InitialInputs
    branch = source q == P.Branch
    bulk = migrating || setup || flag "all"
    target | not (flag "scope") = Nothing
           | Just key <- field "scope" q, identifier key = Just key
           | otherwise = Just "invalid"
    overview = if branch then "?branch" else ""
    allUses = if branch then "?branch&all" else "?all"
    scoped key = (if branch then "?branch&" else "?") <> "scope=" <> key
    mode | Just key <- target = scoped key
         | migrating = "?migration"
         | setup = "?setup"
         | bulk = allUses
         | otherwise = overview
    suffix = mode <> T.concat ["&" <> k | Just _ <- [target],
                 k <- ["check","deployments","servers","overview"], flag k]
    back | migrating = "/migration"
         | flag "deployments" = "/deployments"
         | flag "servers" = "/host-keys"
         | flag "overview" || flag "all" = "/repository-access" <> overview
         | otherwise = "/"
    afterDecision removed more
      | removed = "/repository-access" <> overview
      | setup = if null more then "/host-keys" else "/repository-access?setup"
      | [key] <- more = "/repository-access" <> scoped key <> "&overview&new"
      | not (null more) = "/repository-access" <> (if branch then "?branch&new" else "?new")
      | Just key <- target, flag "check" = "/?checked&access=" <> key
      | Just key <- target, flag "deployments" = "/deployments?access=" <> key
      | flag "servers" = "/host-keys#authorise"
      | Just key <- target, not (flag "overview") = "/?access=" <> key
      | otherwise = "/repository-access" <> overview
