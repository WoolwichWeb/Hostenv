{-# LANGUAGE OverloadedRecordDot, OverloadedStrings, NoFieldSelectors, PackageImports #-}

module Hostenv.Provider.RepositoryAccess
  ( Review(..), Entry(..), Grant(..), Submission(..), review, summary, summaryFor, submit, label, identifier, scope
  , approveNewProject, registrationUpdate, deliveryUpdate, prepareSources, claimRetry, retryDue, retryMigration, fetchSources, fetchKeys, updateSources, migrateSources, migrationPins
  ) where

import Control.Exception (try)
import Control.Monad (forM, forM_, unless, void, when)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except (ExceptT(..), catchE, runExceptT, throwE, withExceptT)
import "cryptonite" Crypto.Hash (Digest, SHA256, hash)
import qualified Data.Aeson as A
import qualified Data.Aeson.KeyMap as KM
import qualified Data.ByteString.Lazy as BL
import Data.Int (Int64)
import Data.List (nub)
import qualified Data.Map.Strict as M
import Data.Maybe (isNothing, isJust, fromMaybe)
import Text.Read (readMaybe)
import qualified Data.Set as S
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Database.PostgreSQL.Simple (Only(..), (:.)(..), query, execute, Connection, withTransaction)
import Network.HTTP.Client (HttpException, Request(redirectCount,requestHeaders), httpLbs, parseRequest, responseBody, responseStatus)
import Network.HTTP.Types (statusCode)
import Network.HTTP.Types.URI (urlEncode)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)

import Hostenv.Provider.Command (commandErrorText, initialiseSubmodules)
import Hostenv.Provider.Config (AppConfig(..), ProviderRepository(..), appWorkDir)
import Hostenv.Provider.DB (SessionInfo(..), User(..), withDb, repositoryChangesAllowed, queuePausedMessage)
import qualified Hostenv.Provider.Events as E
import qualified Hostenv.Provider.Fetch as Fetch
import Hostenv.Provider.Gitlab (GitlabProject(..), accessGitlabConnection, requireManager)
import qualified Hostenv.Provider.Migration.Import as Migration
import Hostenv.Provider.ProjectUpdates (Planning, UpdatePins, run)
import Hostenv.Provider.Sources

data Grant = Grant { ownerAddress :: Text, ownerId :: Maybe Int64, connection :: Int, username :: Text, projectId :: Int64, checked :: Maybe Text, failure :: Maybe Text, retry :: Maybe Text }
  deriving (Eq, Show)
data Entry = Entry
  { repo :: Repository, use :: Use, pins :: [Pin], account :: Maybe Int
  , grant :: Maybe Grant, anonymous :: Bool, problem :: Maybe Text
  , owner :: Maybe Repository, sourceId :: Maybe Int64, consumerId :: Maybe Int64
  , pending :: Maybe Text, retryDiscovery :: Bool, deliveries :: [(Int64,Int64)] }
  deriving Show
type Waiting = [(Int64,Int64,Text)]
deliveryKey :: Int64 -> Int64 -> Text
deliveryKey event generation = "waiting:" <> digest (event,generation)

data Review = Review { version :: Text, entries :: [Entry], obsolete :: [Entry], revision :: Text, waiting :: Waiting } deriving Show

-- A newer push can arrive while the administrator or GitLab is answering.
-- At submission, hold these rows until the permission change commits.
waitingAccess :: Connection -> IO Waiting
waitingAccess db = query db
  "SELECT e.id,COALESCE(p.generation,e.generation),e.access_scope FROM webhook_events e \
  \LEFT JOIN provider_publication p ON p.event_id=e.id AND (p.deploy_commit IS NOT NULL OR p.generation=0) \
  \WHERE e.waiting_for_access AND e.access_scope IS NOT NULL ORDER BY e.id FOR SHARE OF e" ()


consumer :: Use -> Text
consumer Provider = ""
consumer (Project name) = name

label :: Use -> Text
label Provider = "Provider configuration"
label (Project name) = name

digest :: Show a => a -> Text
digest value = T.pack (show (hash (TE.encodeUtf8 (T.pack (show value))) :: Digest SHA256))

scope :: Repository -> Use -> Text
scope repo use = digest (repo,use)

identifier :: Entry -> Text
identifier e = T.intercalate "." [digest (e.repo,e.use,e.owner,e.account,e.pins,e.deliveries,if null e.pins then fmap (.ownerAddress) e.grant else Nothing,e.sourceId,e.consumerId),
  encode e.sourceId, encode e.consumerId]
  where encode = maybe "" (T.pack . show)

-- Restore only the expected IDs from the review. Neither ID can authorise
-- a read. The GitLab lookup must independently confirm both of them.
reviewed :: Entry -> Text -> Maybe Entry
reviewed e selection = case T.splitOn "." selection of
  [_,source,owner] ->
    let old = e{sourceId=readMaybe (T.unpack source),consumerId=readMaybe (T.unpack owner)}
    in if identifier old == selection then Just old else Nothing
  _ -> Nothing

ownerOf :: [Pin] -> Use -> Maybe Repository
ownerOf _ Provider = Nothing
ownerOf pins (Project name) = case [p.repo | p <- pins, p.project, p.name == name] of
  [repo] -> Just repo
  _ -> Nothing

permission :: AppConfig -> Connection -> Repository -> Use -> Text -> IO (Maybe Grant)
permission cfg db repo use ownerAddress = do
  rows <- query db
    "SELECT p.consumer_repo,NULLIF(p.consumer_id,0),t.id,u.username,p.repo_id,to_char(p.checked_at AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI UTC'),p.problem,to_char(p.retry_at AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI:SS UTC') \
    \FROM repository_permissions p JOIN gitlab_tokens t ON t.id=p.connection_id AND t.git_host=p.git_host AND t.project_id IS NULL \
    \JOIN users u ON u.id=t.user_id AND u.gitlab_host=t.git_host \
    \WHERE (p.provider_url,p.consumer,p.git_host,p.repo_path,p.consumer_repo)=(?,?,?,?,?)"
    (cfg.appRepository.url,consumer use,host repo,path repo,ownerAddress)
  pure $ case rows of
    [(owner,oid,key,user,project,checked,why,next)] -> Just (Grant owner oid key user project checked why next)
    _ -> Nothing

type ReadAccess = ExceptT (Bool,Text) IO

denied :: Text -> ReadAccess a
denied reason = throwE (False,reason)

-- Classify the combined Git, Nix or Tack diagnostic. A missing object, a
-- rejected credential or an unknown failure needs review.
classify :: Text -> (Bool,Text)
classify detail = (any (`T.isInfixOf` detail) transient,detail)
  where
    transient = ["Could not resolve host","Failed to connect","Connection timed out","Connection refused","rate limited:"]
      <> [prefix <> status | prefix <- ["HTTP ","HTTP error ","error: ","HTTP status "],
                             status <- ["429","500","502","503","504"]]

-- Always check the immutable project ID and a live repository read, even
-- when the Nix store already contains the requested revision.
lookupProject :: AppConfig -> Repository -> Maybe Int -> ReadAccess (Int64,Maybe Text)
lookupProject cfg repo account = do
  unless (host repo `elem` cfg.appGitlabHosts) $ denied ("Hostenv cannot sign in to " <> host repo <> ".")
  token <- traverse (\connection -> ExceptT $ withDb cfg $ \db -> accessGitlabConnection cfg db connection) account
  manager <- liftIO (requireManager cfg)
  let encoded = TE.decodeUtf8 (urlEncode False (TE.encodeUtf8 (path repo)))
  request <- liftIO (parseRequest (T.unpack ("https://" <> host repo <> "/api/v4/projects/" <> encoded)))
  result <- liftIO $ try (httpLbs request{redirectCount=0,requestHeaders=[("Authorization",TE.encodeUtf8 ("Bearer " <> value)) | Just value <- [token]]} manager)
  let outage detail = throwE (True,"GitLab is temporarily unavailable. " <> detail)
  response <- case result of
    Left e -> outage (connectionFailure e)
    Right value -> pure value
  let status = statusCode (responseStatus response)
      diagnostic = "HTTP " <> T.pack (show status)
  when (status >= 500 || status == 429) $ outage diagnostic
  when (status == 401) $ denied ("Sign in again on " <> host repo <> ". " <> diagnostic)
  unless (status == 200) $ denied ("Repository unavailable. Check the path and GitLab permissions, then check again. " <> diagnostic)
  project <- either (const (denied "GitLab returned unreadable project details. Check the GitLab host.")) pure
    (A.eitherDecode' (responseBody response) :: Either String GitlabProject)
  unless (project.glProjectPath == path repo && project.glProjectHttpUrl == "https://" <> address repo <> ".git"
          && project.glProjectId > 0) $
    denied "The GitLab path or clone address changed. Review the new repository."
  pure (project.glProjectId,token)
  where
    connectionFailure :: HttpException -> Text
    connectionFailure _ = "Could not contact " <> host repo <> " over HTTPS."

authorised :: AppConfig -> Repository -> Int -> Int64 -> ReadAccess Text
authorised cfg repo key expected = do
  (actual,credential) <- lookupProject cfg repo (Just key)
  unless (actual == expected) $
    denied "The GitLab project has changed. Review the replacement and remove any old permission."
  token <- maybe (denied stale) pure credential
  withExceptT classify (Fetch.probe repo [] (Just token))
  pure token

-- A library permission must still belong to this project, even if a
-- differently named pin or another project uses the very same library.
checkOwner :: AppConfig -> Repository -> Use -> Maybe Repository -> Maybe Int64 -> ReadAccess ()
checkOwner cfg repo use owner expected = case owner of
  Nothing -> unless (use == Provider) (denied stale)
  Just project | project == repo -> pure ()
               | host project `elem` cfg.appGitlabHosts -> do
      primary <- liftIO $ withDb cfg $ \db -> permission cfg db project use (address project)
      let account = [g.connection | Just g <- [primary], g.ownerAddress == address project, Just g.projectId == expected]
      (actual,_) <- lookupProject cfg project (case account of [key] -> Just key; _ -> Nothing)
      unless (Just actual == expected) $ denied ("The project using this source has changed. Review access for " <> address project <> ".")
  Just _ -> pure ()

migrationPins :: FilePath -> Planning [Pin]
migrationPins directory = do
  (result,_) <- liftIO (Migration.migrate True False directory)
  either throwE pure result
  (manifest,plan) <- readDeclarations directory
  either throwE pure (declarations manifest plan)

review :: AppConfig -> SessionInfo -> FilePath -> Bool -> Planning Review
review cfg sess = reviewInputs cfg sess.sessionUser.userId (Just sess)

-- Projects only shows recorded observations. Every real download checks
-- the repository again, irrespective of what was previously public.
probeKey :: Repository -> [Pin] -> Text
probeKey repo pins = "public:" <> digest (Fetch.probeAddresses repo pins)

probePublic :: AppConfig -> Repository -> [Pin] -> Planning ()
probePublic cfg repo pins = ExceptT $ do
  result <- runExceptT (Fetch.probe repo pins Nothing)
  unless (either (fst . classify) (const False) result) $
    saveDescriptions cfg (probeKey repo pins) (either (const False) (const True) result)
  pure result

summary :: AppConfig -> SessionInfo -> FilePath -> Planning Review
summary cfg sess = summaryFor cfg sess.sessionUser.userId

summaryFor :: AppConfig -> Int -> FilePath -> Planning Review
summaryFor cfg owner directory = reviewInputs cfg owner Nothing directory False

reviewInputs :: AppConfig -> Int -> Maybe SessionInfo -> FilePath -> Bool -> Planning Review
reviewInputs cfg user session directory migration = do
  let inspect = isJust session
  revision <- T.strip <$> run directory "git" ["rev-parse","HEAD"]
  committed <- if migration then ExceptT $ withSystemTempDirectory "hostenv-import" $ \tmp -> runExceptT $ do
      -- Convert only the declarations, preserving relative imports.
      root <- T.strip <$> run directory "git" ["rev-parse","--show-toplevel"]
      void $ run tmp "git" ["clone","--quiet","--no-local","--",T.unpack root,"."]
      void $ run tmp "git" ["remote","set-url","origin",T.unpack cfg.appRepository.url]
      void $ run tmp "git" ["checkout","--quiet","--detach",T.unpack revision]
      withExceptT commandErrorText (ExceptT (initialiseSubmodules cfg tmp))
      migrationPins (tmp </> cfg.appFlakeRoot)
    else readInventory directory
  registration <- case session of
    Just sess | not migration -> readDescriptions cfg (registrationKey cfg sess)
    _ -> pure Nothing
  let base = case registration of
        Just (at,pins) | at == revision -> nub (committed <> pins)
        _ -> committed
  saved <- ExceptT $ withDb cfg $ \db -> runExceptT $ do
    rows <- liftIO $ query db "SELECT git_host,repo_path,consumer,consumer_repo FROM repository_permissions WHERE provider_url=?" (Only cfg.appRepository.url)
    fmap M.fromList $ forM rows $ \(h,p,c,ownerPath) -> do
      let use = if T.null c then Provider else Project c
      repo <- either (throwE . ("Check the saved repository permission. " <>)) pure (repository h p)
      g <- liftIO $ permission cfg db repo use ownerPath
      pure ((repo,use,ownerPath),g)
  let ownerPath use = maybe "" address (ownerOf base use)
      known repo use = M.lookup (repo,use,ownerPath use) saved >>= id
  -- Only an approved or publicly readable project can reveal more uses.
  -- Review metadata never serves as proof of a successful download.
  -- The initial migration review has only declarations. Once Tack
  -- has locked them, use the preview's project revisions to show any
  -- further inputs required before it can generate a plan.
  projects <- if migration then fromMaybe [] <$> readDescriptions cfg (migrationKey revision base)
                           else pure (filter isProjectSource base)
  discovered <- forM projects $ \pin -> do
    cached <- readDescriptions cfg (digest pin)
    let problemKey = "discovery:" <> digest pin
    case cached of
      Just deps -> pure (pin,Right deps)
      -- Projects can report an unfinished check without downloading the
      -- source again. A successful inspection takes precedence above.
      Nothing | not inspect -> do
        failed <- readDescriptions cfg problemKey
        pure (pin,case failed of
          Just temporary -> Left (if temporary then Temporary else IncorrectPin,"")
          Nothing -> Right [])
      Nothing -> do
        result <- liftIO $ runExceptT $ do
          downloads <- resolve cfg base [pin]
          fmap concat $ forM downloads $ \(p,token) -> inspectProject cfg p token
        case result of
          Left (Temporary,_) -> liftIO (saveDescriptions cfg problemKey True)
          Left (IncorrectPin,_) -> liftIO (saveDescriptions cfg problemKey False)
          _ -> pure ()
        pure (pin,result)
  -- A project push may introduce a new input before the provider lock
  -- has been published. Include it only while that delivery is waiting.
  waiting <- liftIO (withDb cfg waitingAccess)
  pendingPins <- fmap concat $ forM waiting $ \(event,generation,_) -> do
    descriptions <- readDescriptions cfg (deliveryKey event generation)
    pure [((event,generation),p) | Just (owner,pins) <- [descriptions], p <- pins,
              use <- S.toList p.uses, ownerPath use == owner]
  let pins = nub (base <> concat [deps | (_,Right deps) <- discovered] <> map snd pendingPins)
      grouped = repositories pins
      currentUses = [(repo,use,ownerPath use) | (repo,uses) <- M.toList grouped, use <- M.keys uses]
      detached = [Entry repo use [] Nothing (Just g) False Nothing Nothing (Just g.projectId) g.ownerId Nothing False []
                 | ((repo,use,owner),Just g) <- M.toList saved, (repo,use,owner) `notElem` currentUses]
  raw <- fmap concat $ forM (M.toList grouped) $ \(repo,uses) -> do
    let supported = host repo `elem` cfg.appGitlabHosts
    (account,approvals) <- liftIO $ withDb cfg $ \db -> do
      ids <- query db "SELECT id FROM gitlab_tokens WHERE user_id=? AND git_host=? AND project_id IS NULL AND 'read_repository'=ANY(string_to_array(scopes,' '))"
        (user,host repo)
      pending <- query db "SELECT consumer,consumer_repo,to_char(retry_at AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI:SS UTC') FROM repository_approvals WHERE (provider_url,git_host,repo_path,revision)=(?,?,?,?)"
        (cfg.appRepository.url,host repo,path repo,revision)
      pure (case ids of [Only key] | supported -> Just key; _ -> Nothing,pending)
    let unapproved = concat [refs | (use,refs) <- M.toList uses, isNothing (known repo use)]
    probe <- if host repo == "file:" then pure (Right (Just True))
      else if null unapproved then pure (Right (Just False))
      else if inspect then liftIO $ runExceptT $ Just True <$ probePublic cfg repo unapproved
      else Right <$> readDescriptions cfg (probeKey repo unapproved)
    let public = probe == Right (Just True)
        outage = case probe of Left msg | fst (classify msg) -> Just msg; _ -> Nothing
    -- GitLab metadata identifies the proposed target. A successful metadata
    -- request alone never confirms that the connection can fetch it.
    -- A public project's webhook still belongs to a specific GitLab ID.
    -- Check it without borrowing a signed-in account for a public read.
    let identityAccount = if public then Nothing else account
        checkIdentity = supported && if public then any (.project) unapproved
                                              else isJust account && not (null unapproved)
        metadata = "identity:" <> digest (repo,identityAccount)
    proposed <- if not checkIdentity then pure (Right Nothing)
      else if not inspect then fromMaybe (Right Nothing) <$> readDescriptions cfg metadata
      else liftIO $ do
        result <- runExceptT (Just . fst <$> lookupProject cfg repo identityAccount)
        saveDescriptions cfg metadata result
        pure result
    let problem grant
          | probe == Right Nothing && isNothing grant = Just "Not checked yet"
          | Just msg <- outage = Just ("Could not check public access. Try again when the service recovers.\n" <> msg)
          | not (supported || public) = Just ("Hostenv cannot sign in to " <> host repo <> ". Check that the repository is public.")
          | not public, Left (_,reason) <- proposed = Just reason
          | otherwise = Nothing
    pure [Entry repo use refs account grant (public && isNothing grant) (problem grant) (ownerOf pins use)
          (maybe (either (const Nothing) id proposed) (Just . (.projectId)) grant) Nothing (lookup (consumer use,ownerPath use) [((c,o),d) | (c,o,d) <- approvals])
          (isJust outage || (not public && either fst (const False) proposed))
          [(event,generation) | (event,generation,target) <- waiting, target == scope repo use ||
            any (\pin -> elem ((event,generation),pin) pendingPins) refs]
         | (use,refs) <- M.toList uses, let grant = known repo use]
  let dependencies = nub [(owner,e.use) | inspect, e <- raw, not e.anonymous, Just owner <- [e.owner], owner /= e.repo]
  owners <- fmap M.fromList $ forM dependencies $ \(repo,use) -> do
    let approved = known repo use
    found <- if host repo `elem` cfg.appGitlabHosts
      then case [i | e <- raw,e.repo == repo,e.use == use,Just i <- [e.sourceId],isNothing approved] of
        [i] -> pure (Right (Just i))
        _ -> liftIO $ runExceptT (Just . fst <$> lookupProject cfg repo (fmap (.connection) approved))
      else pure (Right Nothing)
    pure ((repo,use),found)
  let identify :: Entry -> Entry
      identify e | e.anonymous = e
                 | Just repo <- e.owner, repo == e.repo = e{consumerId=e.sourceId}
                 | Just repo <- e.owner, Just result <- M.lookup (repo,e.use) owners = case result of
                      Left (temporary,why) -> e{problem=Just ("Check the project " <> address repo <> ". " <> why),retryDiscovery=temporary}
                      Right oid | Just g <- e.grant, g.ownerId /= oid ->
                        e{problem=Just "The project using this repository changed. Remove the old permission and review the replacement."}
                      Right oid -> e{consumerId=oid}
                 | otherwise = e
      report :: Entry -> Entry
      report e = case [(pin,kind,why) | (pin,Left (kind,why)) <- discovered,
                                       pin.repo == e.repo, S.member e.use pin.uses,
                                       e.anonymous || isJust e.grant, isNothing e.problem] of
        (pin,IncorrectPin,why):_ -> e{problem=Just ("Check the pinned commit and flake.lock for " <> pin.name <> ".\n" <> why)}
        (pin,Temporary,why):_ -> e{problem=Just ("Hostenv couldn’t read " <> pin.name <> ". Try again when the repository is available.\n" <> why),retryDiscovery=True}
        _ -> e
      entries = map (report . identify) raw
      version = digest (cfg.appRepository.url,cfg.appRepository.branch,revision,maybe "" (.sessionId) session,waiting,
                        [(e.repo,e.use,e.pins,e.account,fmap (\g -> (g.connection,g.projectId,g.ownerAddress,g.ownerId)) e.grant,e.anonymous) | e <- entries <> detached])
  pure (Review version entries detached revision waiting)

-- Both actions go through the same decision. Never take a repository,
-- account or consumer from submitted form fields.
data Action = Allow Int | Remove Grant | Recheck Grant
decide :: Entry -> Bool -> Either Text Action
decide entry remove = case (remove,entry.grant,entry.account) of
  (True,Just grant,_) -> Right (Remove grant)
  (False,Just g,_) -> Right (Recheck g)
  (False,Nothing,Just connection) | not entry.anonymous -> Right (Allow connection)
  _ -> Left stale

stale :: Text
stale = "Repository access has changed. Review the provider revision, repositories and account again."

data Submission = Submission { restored :: [Text], errors :: [Text] }

submit :: AppConfig -> SessionInfo -> Review -> Text -> Text -> [Text] -> Maybe Text -> Planning Submission
submit cfg sess current mode = submitWithIdentity mode cfg sess current

-- A new private project has no pin yet. The Add project form includes a
-- separate read decision and the GitLab identity of the selected project.
approveNewProject :: AppConfig -> SessionInfo -> Text -> Text -> Text -> GitlabProject -> Planning ()
approveNewProject cfg sess version input gitHost project = do
  current <- review cfg sess (appWorkDir cfg) False
  unless (current.version == version) (throwE stale)
  repo <- either throwE pure (repository gitHost project.glProjectPath)
  let use = Project input
  existing <- liftIO (withDb cfg (\db -> permission cfg db repo use (address repo)))
  when (isNothing existing) $ do
    public <- liftIO (runExceptT (probePublic cfg repo []))
    case public of
      Right () -> pure ()
      Left _ -> do
        accounts <- liftIO $ withDb cfg $ \db -> query db
          "SELECT id FROM gitlab_tokens WHERE user_id=? AND git_host=? AND project_id IS NULL AND 'read_repository'=ANY(string_to_array(scopes,' '))"
          (sess.sessionUser.userId,gitHost)
        key <- case accounts of
          [Only value] -> pure value
          _ -> throwE "Sign in to GitLab again and review the new project."
        let entry = Entry repo use [] (Just key) Nothing False Nothing (Just repo) (Just project.glProjectId) (Just project.glProjectId) Nothing False []
        result <- submitWithIdentity "registration" cfg sess current{entries=[entry]} version [identifier entry] Nothing
        unless (null result.errors) (throwE (T.unlines result.errors))

submitWithIdentity :: Text -> AppConfig -> SessionInfo -> Review -> Text -> [Text] -> Maybe Text -> Planning Submission
submitWithIdentity mode cfg sess current version selected remove = do
  let assignment :: Grant -> (Int,Int64,Text,Maybe Int64)
      assignment g = (g.connection,g.projectId,g.ownerAddress,g.ownerId)
      requested = maybe selected (:[]) remove
      candidates = case T.breakOn "scope=" mode of
        (_,value) | not (T.null value) -> [e | e <- current.entries,scope e.repo e.use == T.drop 6 value]
        _ -> current.entries <> [e | isJust remove,e <- current.obsolete]
      changes = [(e,old) | e <- candidates, value <- requested, Just old <- [reviewed e value],
                   isNothing e.grant || identifier e == value]
  unless (version == current.version && length changes == length requested && length (nub requested) == length requested && not (null changes)) $ throwE stale
  decisions <- either throwE pure (traverse (\(e,_) -> decide e (isJust remove)) changes)
  results <- forM (zip changes decisions) $ \((entry,old),action) -> do
    result <- liftIO $ runExceptT $ case action of
      Remove _ -> pure Nothing
      Recheck g -> do
        _ <- checkGrant cfg entry.repo entry.use entry.owner g
        pure Nothing
      Allow key -> do
        project <- maybe (denied (fromMaybe stale entry.problem)) pure old.sourceId
        _ <- authorised cfg entry.repo key project
        forM_ entry.owner $ \owner -> when (host owner `elem` cfg.appGitlabHosts) $ do
          unless (isJust old.consumerId && old.consumerId == entry.consumerId) $
            throwE (entry.retryDiscovery,fromMaybe "The consuming project has changed. Review access again." entry.problem)
        pure (Just (key,project))
    pure (old,result)
  let restored = [scope e.repo e.use | (e,Right _) <- results, isNothing remove]
      errors = [address e.repo <> " · " <> label e.use <> ". " <> reason | (e,Left (_,reason)) <- results]
  -- Recheck the session and every assignment after the network requests.
  ExceptT $ withDb cfg $ \db -> withTransaction db $ runExceptT $ do
    allowed <- liftIO (repositoryChangesAllowed db)
    unless allowed (throwE queuePausedMessage)
    waiting <- liftIO (waitingAccess db)
    unless (waiting == current.waiting) (throwE stale)
    valid <- liftIO $ query db "SELECT true FROM sessions s JOIN users u ON s.user_id=u.id WHERE s.id=? AND s.csrf_token=? AND s.expires_at>now() AND u.id=? AND u.role='admin' FOR SHARE"
      (sess.sessionId,sess.sessionCsrf,sess.sessionUser.userId)
    unless (valid == [Only True]) $ throwE "Sign in as an administrator and review access again."
    forM_ changes $ \(e,_) -> do
      let ownerPath = maybe (maybe "" address e.owner) (.ownerAddress) e.grant
      actual <- liftIO (permission cfg db e.repo e.use ownerPath)
      unless (fmap assignment actual == fmap assignment e.grant) $ throwE stale
      forM_ e.account $ \key -> do
        own <- liftIO $ query db "SELECT true FROM identity.gitlab_connections WHERE id=? AND user_id=? AND git_host=? FOR SHARE"
          (key,sess.sessionUser.userId,host e.repo)
        unless (own == [Only True]) $ throwE stale
    forM_ results $ \(e,result) -> liftIO $ do
      let ownerPath = maybe (maybe "" address e.owner) (.ownerAddress) e.grant
          ownerId = fromMaybe 0 (maybe e.consumerId (.ownerId) e.grant)
          fields = (cfg.appRepository.url,consumer e.use,host e.repo,path e.repo,ownerPath,ownerId)
      void $ execute db "DELETE FROM repository_approvals WHERE (provider_url,consumer,git_host,repo_path,consumer_repo,consumer_id)=(?,?,?,?,?,?)" fields
      case result of
        Left (True,_) | isNothing e.grant && isJust e.sourceId && mode /= "registration" -> void $ execute db
          "INSERT INTO repository_approvals (provider_url,consumer,git_host,repo_path,consumer_repo,consumer_id,session_id,selection,revision,mode,retry_at) VALUES (?,?,?,?,?,?,?,?,?,?,clock_timestamp()+interval '1 minute')"
          (fields :. (sess.sessionId,identifier e,current.revision,mode))
        Left _ -> pure ()
        Right Nothing | isNothing remove -> pure ()
        Right Nothing -> void $ execute db "DELETE FROM repository_permissions WHERE (provider_url,consumer,git_host,repo_path,consumer_repo,consumer_id)=(?,?,?,?,?,?)" fields
        Right (Just (key,project)) -> void $ execute db
          "INSERT INTO repository_permissions (provider_url,consumer,git_host,repo_path,consumer_repo,consumer_id,connection_id,repo_id,checked_at) VALUES (?,?,?,?,?,?,?,?,now())"
          (fields :. (key,project))
    unless (null restored) (liftIO (resume cfg db))
  pure (Submission restored errors)

-- A grant remains bound to its original account during a recheck.
checkGrant :: AppConfig -> Repository -> Use -> Maybe Repository -> Grant -> ReadAccess Text
checkGrant cfg repo use owner grant = ExceptT $ do
  result <- runExceptT $ do
    unless (grant.ownerAddress == maybe "" address owner) $ denied "The project using this repository changed. Review repository access again."
    checkOwner cfg repo use owner grant.ownerId
    authorised cfg repo grant.connection grant.projectId
  let (temporary,reason) = either (fmap Just) (const (False,Nothing)) result
  changed <- withDb cfg $ \db -> execute db
    "UPDATE repository_permissions SET problem=?, retry_at=CASE WHEN ? THEN clock_timestamp()+interval '1 minute' WHEN ?::text IS NULL THEN retry_at END, \
    \checked_at=CASE WHEN ?::text IS NULL THEN now() ELSE checked_at END \
    \WHERE (provider_url,consumer,git_host,repo_path,connection_id,repo_id,consumer_repo,consumer_id)=(?,?,?,?,?,?,?,?)"
    ((reason,temporary,reason,reason) :.
     (cfg.appRepository.url,consumer use,host repo,path repo,grant.connection,grant.projectId,grant.ownerAddress,fromMaybe 0 grant.ownerId))
  pure (if changed == 1 then result else Left (False,stale))

-- A successful read can come from an ordinary configuration check.
-- Clear its retry only in the transaction that wakes waiting work.
resume :: AppConfig -> Connection -> IO ()
resume cfg db = do
  void $ execute db "UPDATE repository_permissions SET retry_at=NULL WHERE provider_url=? AND problem IS NULL AND retry_at IS NOT NULL" (Only cfg.appRepository.url)
  void $ execute db "UPDATE provider_handoff_destination SET retirement_retry_at=NULL WHERE restored AND owned AND NOT retired" ()
  void $ execute db "UPDATE webhook_events SET available_at=now(),waiting_for_access=false WHERE waiting_for_access AND available_at='infinity'" ()
  void $ execute db "UPDATE provider_branch_deployment SET retry_at=now() WHERE retry_at='infinity' AND access_scope IS NOT NULL" ()

data Retry = Approval Text Text Text Text | Permission Text Text Text Text

-- Move the deadline before starting the isolated check. Even a killed
-- process leaves the next overdue repository at the front of the queue.
claimRetry :: AppConfig -> Bool -> IO (Maybe Retry)
claimRetry cfg migration = withDb cfg $ \db -> do
  pending <- query db
    "UPDATE repository_approvals SET retry_at=clock_timestamp()+interval '1 minute' \
    \WHERE (consumer,git_host,repo_path,consumer_repo,consumer_id,provider_url)=(SELECT consumer,git_host,repo_path,consumer_repo,consumer_id,provider_url FROM repository_approvals WHERE provider_url=? AND (mode=?)=? AND retry_at<=now() \
    \ORDER BY retry_at LIMIT 1 FOR UPDATE SKIP LOCKED) RETURNING session_id,selection,revision,mode"
    (cfg.appRepository.url,"?migration" :: Text,migration)
  case pending of
    [(sid,choice,revision,mode)] -> pure (Just (Approval sid choice revision mode))
    _ | migration -> pure Nothing
    _ -> do
      rows <- query db
        "UPDATE repository_permissions SET retry_at=clock_timestamp()+interval '1 minute' \
        \WHERE grant_id=(SELECT c.grant_id FROM repository.grant_checks c JOIN repository_permissions r USING(grant_id) WHERE c.provider_id=repository.provider() AND r.provider_url=? AND c.retry_at<=now() \
        \ORDER BY c.retry_at LIMIT 1 FOR UPDATE OF c SKIP LOCKED) RETURNING git_host,repo_path,consumer,consumer_repo"
        (Only cfg.appRepository.url)
      pure $ case rows of
        [(h,p,c,ownerPath)] -> Just (Permission h p c ownerPath)
        _ -> Nothing

-- Migration runs in the web service before either deployment worker
-- can use the checkout. Only retry decisions from the migration review.
retryMigration :: AppConfig -> IO Bool
retryMigration cfg = claimRetry cfg True >>= maybe (pure False) (retryDue cfg Nothing)

retryDue :: AppConfig -> Maybe ((FilePath -> Planning Review) -> Planning Review) -> Retry -> IO Bool
retryDue cfg branchReview (Approval sid choice revision mode) = do
  users <- withDb cfg $ \db -> query db
    "SELECT s.csrf_token,u.id,u.gitlab_user_id,u.username,u.name,u.role::text FROM sessions s JOIN users u ON s.user_id=u.id WHERE s.id=? AND s.expires_at>now() AND u.role='admin'"
    (Only (sid :: Text))
  let cancel = withDb cfg $ \db -> do
        void $ execute db "DELETE FROM repository_approvals WHERE provider_url=? AND session_id=? AND selection=?" (cfg.appRepository.url,sid,choice)
        pure False
  case users of
    [(csrf,uid,gid,user,name,role)] -> do
      let sess = SessionInfo sid csrf (User uid gid user name role)
          inspect dir = review cfg sess dir (mode == "?migration")
      result <- runExceptT $ case branchReview of
        Just inspectBranch | T.isPrefixOf "?branch" mode -> inspectBranch inspect
        _ -> inspect (appWorkDir cfg)
      case result of
        Left _ -> pure False
        Right current | current.revision == revision,
            [e] <- [e | e <- current.entries, isJust (reviewed e choice)], isNothing e.grant, not e.anonymous -> do
          completed <- runExceptT $ submit cfg sess current mode current.version [choice] Nothing
          case completed of
            Right (Submission _ []) -> pure (isJust branchReview || all (ready e) current.entries)
              where ready selected entry = entry.anonymous || isJust entry.grant || identifier selected == identifier entry
            Right _ -> pure False
            Left _ -> cancel
        _ -> cancel
    _ -> cancel
retryDue cfg _ (Permission h p c ownerPath) = case repository h p of
  Right repo -> do
    let use = if T.null c then Provider else Project c
    saved <- withDb cfg $ \db -> permission cfg db repo use ownerPath
    case saved of
      Just g -> do
        let (domain,suffix) = T.breakOn "/" g.ownerAddress
            owner = either (const Nothing) Just (repository domain (T.drop 1 suffix))
        result <- runExceptT (checkGrant cfg repo use owner g)
        case result of
          Right _ -> withDb cfg (\db -> withTransaction db (resume cfg db)) >> pure True
          Left _ -> pure False
      Nothing -> pure False
  Left _ -> pure False


data SourceFailure = NeedsPermission Text | Temporary | IncorrectPin
type Download = ExceptT (SourceFailure,Text) IO

resolve :: AppConfig -> [Pin] -> [Pin] -> Download [(Pin,Maybe Text)]
resolve cfg inventoryPins pins = fmap concat $ forM (M.toList (repositories pins)) $ \(repo,uses) -> do
  let need Provider = "Hostenv needs to read " <> address repo
      need (Project name) = name <> " needs " <> address repo
      context use (temporary,reason) =
        (if temporary then Temporary else NeedsPermission (scope repo use),
         need use <> ".\n" <> reason)
  grants <- liftIO $ withDb cfg $ \db -> traverse (\use -> permission cfg db repo use (maybe "" address (ownerOf inventoryPins use))) (M.keys uses)
  let accounts = nub [g.connection | Just g <- grants]
  when (length accounts > 1) $ throwE (NeedsPermission "","Cannot share the download of " <> address repo <> " between " <>
    T.intercalate ", " (map label (M.keys uses)) <> ". Check the accounts under Repository access.")
  case [(use,refs) | ((use,refs),Nothing) <- zip (M.toList uses) grants] of
    missing@((use,_):_) | host repo /= "file:" -> do
      let recovery msg | fst (classify msg) = context use (True,"The repository service is temporarily unavailable.\n" <> msg)
                       | elem (host repo) cfg.appGitlabHosts = context use (False,"Review repository access.\n" <> msg)
                       | otherwise = (IncorrectPin,"Hostenv cannot sign in to " <> host repo <> ". Check that " <> path repo <> " is public.\n" <> msg)
      withExceptT recovery (probePublic cfg repo (concatMap snd missing))
    _ -> pure ()
  tokens <- forM (zip (M.keys uses) grants) $ \(use,grant) -> case grant of
    Nothing -> pure Nothing
    Just g -> withExceptT (context use . fmap (("Account " <> g.username <> ". ") <>)) $
      Just <$> checkGrant cfg repo use (ownerOf inventoryPins use) g
  let token = case [value | Just value <- tokens] of value:_ -> Just value; [] -> Nothing
  pure [(p,token) | p <- nub (concat (M.elems uses))]

-- Saved descriptions are for display and review only.
saveDescriptions :: A.ToJSON a => AppConfig -> Text -> a -> IO ()
saveDescriptions cfg key inputs = withDb cfg $ \db -> void $ execute db
  "INSERT INTO repository_inputs(provider_url,source_key,inputs) VALUES (?,?,?::jsonb) \
  \ON CONFLICT(provider_id,provider_url,source_key) DO UPDATE SET inputs=excluded.inputs WHERE repository_inputs.inputs <> excluded.inputs"
  (cfg.appRepository.url,key,TE.decodeUtf8 (BL.toStrict (A.encode inputs)))

readDescriptions :: A.FromJSON a => AppConfig -> Text -> Planning (Maybe a)
readDescriptions cfg key = do
  rows <- liftIO $ withDb cfg $ \db -> query db
    "SELECT inputs::text FROM repository_inputs WHERE provider_url=? AND source_key=?" (cfg.appRepository.url,key)
  case rows of
    [Only value] -> either (throwE . ("Could not read the saved project inputs. " <>) . T.pack) (pure . Just)
      (A.eitherDecodeStrict' (TE.encodeUtf8 value))
    _ -> pure Nothing

downloadFailure :: Pin -> Text -> (SourceFailure,Text)
downloadFailure pin msg
  | fst (classify msg) = (Temporary,detail <> "The download failed temporarily.\n" <> msg)
  | "auth:" `elem` T.words msg ||
    any (\status -> any (\prefix -> T.isInfixOf (prefix <> status) msg) ["HTTP ","HTTP error ","error: ","HTTP status "]) ["401","403"] =
      let target = case S.toList pin.uses of [use] -> scope pin.repo use; _ -> ""
      in (NeedsPermission target,detail <> "Review access to " <> address pin.repo <> ".\n" <> msg)
  | otherwise = (IncorrectPin,detail <> "Check the lock against the repository history.\n" <> msg)
  where detail = pin.name <> maybe "" (" at " <>) pin.revision <> ". "

inspectProject :: AppConfig -> Pin -> Maybe Text -> Download [Pin]
inspectProject cfg pin token = do
  inputs <- withExceptT (downloadFailure pin) (Fetch.projectInputs pin token)
  liftIO (saveDescriptions cfg (digest pin) inputs)
  pure inputs

-- Resolve the project locks before evaluation and again after Tack changes a
-- pin. Check for account conflicts across declared and discovered uses.
preparePins :: AppConfig -> [Pin] -> Download ()
preparePins cfg = prepareWith cfg (const (pure ()))

prepareWith :: AppConfig -> ([Pin] -> IO ()) -> [Pin] -> Download ()
prepareWith cfg remember pins = do
  declared <- resolve cfg pins pins
  let projects = filter (isProjectSource . fst) declared
  inputs <- fmap (nub . concat) $ forM projects $ \(pin,token) -> inspectProject cfg pin token
  let allPins = pins <> inputs
      fetchAll = do
        downloads <- if null inputs then pure declared else resolve cfg allPins allPins
        forM_ downloads $ \(pin,token) -> when (not (isProjectSource pin) && isJust token) $
          withExceptT (downloadFailure pin) (Fetch.fetch pin token)
  catchE fetchAll $ \failure -> do
    case failure of
      (NeedsPermission _,_) -> liftIO (remember inputs)
      _ -> pure ()
    throwE failure

sourceProblem :: (SourceFailure,Text) -> E.Problem
sourceProblem (Temporary,msg) = E.Failure E.RepositoryAccess msg
sourceProblem (NeedsPermission target,msg) = E.AccessRequired target msg
sourceProblem (IncorrectPin,msg) = E.Failure E.SourcePin msg

fetchSources :: AppConfig -> FilePath -> Planning ()
fetchSources cfg directory = withExceptT E.problemText (prepareSources cfg directory)

prepareSources :: AppConfig -> FilePath -> ExceptT E.Problem IO ()
prepareSources cfg directory = do
  pins <- withExceptT (E.Failure E.SourcePin) (readInventory directory)
  withExceptT sourceProblem (preparePins cfg pins)

fetchKeys :: AppConfig -> FilePath -> ExceptT E.Problem IO ()
fetchKeys cfg directory = withExceptT sourceProblem $ do
  pins <- withExceptT (\why -> (IncorrectPin,why)) (readInventory directory)
  preparePins cfg [pin{uses=S.singleton Provider} | pin <- pins, S.member Provider pin.uses]

-- Registration has no webhook delivery until a plan has succeeded.
-- Keep the last attempted project's locked sources for this session.
-- The next attempt replaces the review and locks the project afresh.
registrationKey :: AppConfig -> SessionInfo -> Text
registrationKey cfg sess = "registration:" <> digest (cfg.appRepository.branch,sess.sessionId)

registrationUpdate :: AppConfig -> SessionInfo -> Text -> Planning UpdatePins
registrationUpdate cfg sess input = do
  revision <- T.strip <$> run (appWorkDir cfg) "git" ["rev-parse","HEAD"]
  let key = registrationKey cfg sess
      use = Project input
  liftIO $ withDb cfg $ \db -> void $ execute db
    "DELETE FROM repository_inputs WHERE provider_url=? AND source_key=?" (cfg.appRepository.url,key)
  pure $ \directory candidate names -> do
    locked <- refreshPins cfg directory candidate names
    let remember failure@(kind,_) = do
          case kind of
            NeedsPermission _ -> liftIO $ saveDescriptions cfg key
              (revision,[pin{uses=S.singleton use} | pin <- locked, S.member use pin.uses])
            _ -> pure ()
          throwE failure
    withExceptT sourceProblem (preparePins cfg locked `catchE` remember)

updateSources :: AppConfig -> UpdatePins
updateSources cfg = updateWith cfg (const (pure ()))

updateWith :: AppConfig -> ([Pin] -> IO ()) -> UpdatePins
updateWith cfg remember directory candidate names = do
  locked <- refreshPins cfg directory candidate names
  liftIO (remember locked)
  withExceptT sourceProblem (preparePins cfg locked)

deliveryUpdate :: AppConfig -> Int64 -> Int64 -> Text -> UpdatePins
deliveryUpdate cfg event generation input directory candidate names = do
  locked <- refreshPins cfg directory candidate names
  let use = Project input
      remember deps = forM_ (ownerOf locked use) $ \owner ->
        saveDescriptions cfg (deliveryKey event generation)
          (address owner,[pin{uses=S.singleton use} | pin <- deps, S.member use pin.uses])
  withExceptT sourceProblem (prepareWith cfg remember locked)

refreshPins :: AppConfig -> FilePath -> A.Object -> [Text] -> ExceptT E.Problem IO [Pin]
refreshPins cfg directory candidate names = do
  let invalid = E.Failure E.SourcePin
  (manifest,previous) <- withExceptT invalid (readDeclarations directory)
  let plan = if KM.null candidate then previous else candidate
  (pins,other) <- either (throwE . invalid) pure (declarationSet manifest plan)
  let selected = [p | p <- pins, elem p.name names]
      remaining = filter (`elem` names) other
  unless (length selected + length remaining == length names) $ throwE (invalid "Check the requested pins in .tack/pins.toml.")
  downloads <- withExceptT sourceProblem (resolve cfg pins selected)
  forM_ downloads $ \(pin,token) -> withExceptT (sourceProblem . downloadFailure pin) (Fetch.update directory pin token)
  forM_ remaining $ \name -> withExceptT invalid $ void (run directory "tack" ["update","--",T.unpack name])
  lock <- liftIO (A.eitherDecodeFileStrict' (directory </> ".tack/pins.lock.json"))
  parsed <- either (throwE . invalid . ("Could not read .tack/pins.lock.json. " <>) . T.pack) pure lock
  either (throwE . invalid) pure (inventory manifest plan parsed)

migrationKey :: Text -> [Pin] -> Text
migrationKey revision pins = "migration:" <> digest (revision,pins)

migrateSources :: AppConfig -> FilePath -> Planning UpdatePins
migrateSources cfg directory = do
  (manifest,plan) <- readDeclarations directory
  (pins,other) <- either throwE pure (declarationSet manifest plan)
  revision <- T.strip <$> run directory "git" ["rev-parse","HEAD"]
  -- Planning may add environment pins before it stops for a permission.
  -- The next review still starts from the original, unmigrated checkout.
  let remember = saveDescriptions cfg (migrationKey revision pins) . filter isProjectSource
      update = updateWith cfg remember
  withExceptT E.problemText (update directory plan (map (.name) pins <> other))
  pure update
