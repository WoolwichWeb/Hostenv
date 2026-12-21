{-# LANGUAGE DeriveAnyClass, PackageImports #-}
-- Read Tack's inputs and project locks without evaluating any Nix code.
module Hostenv.Provider.Sources
    ( Repository, repository, address, host, path, Use(..), Pin(..), Source(..)
    , inventory, declarations, declarationSet, repositories, readInventory, readDeclarations
    , isProjectSource, projectDependencies, readProjectLock
    ) where

import Control.Monad ((>=>), foldM, forM, forM_, unless, when)
import Control.Monad.Trans.Except (ExceptT(..), throwE)
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as K
import Data.Aeson.KeyMap qualified as KM
import "memory" Data.ByteArray.Encoding qualified as BAE
import Data.ByteString qualified as BS
import Data.Char (isAscii, isAlphaNum, isHexDigit)
import Data.Foldable (toList)
import Data.Map.Strict qualified as M
import Data.Maybe (fromMaybe, isJust)
import Data.Set qualified as S
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Network.HTTP.Types.URI (parseQueryText, urlDecode)
import Network.URI (URI(..), URIAuth(..), parseURI)
import GHC.Generics (Generic)
import System.Posix.Files (getSymbolicLinkStatus, isDirectory, isRegularFile, isSymbolicLink)
import System.FilePath ((</>), takeDirectory)
import System.IO.Error (isDoesNotExistError, tryIOError)
import Toml qualified

data Repository = Repository Text Text deriving (Eq, Ord, Show)
instance A.ToJSON Repository where
    toJSON (Repository h p) = A.toJSON (h,p)
instance A.FromJSON Repository where
    parseJSON value = do
        (h,p) <- A.parseJSON value
        if h == "file:" && "/" `T.isPrefixOf` p
            then pure (Repository h p)
            else either (fail . T.unpack) pure (repository h p)
host, path, address :: Repository -> Text
host (Repository h _) = h
path (Repository _ p) = p
address r = host r <> "/" <> path r

data Use = Provider | Project Text deriving (Eq, Ord, Show, Generic, A.ToJSON, A.FromJSON)
data Source = GitLab | Git | Local | Public Text deriving (Eq, Show, Generic, A.ToJSON, A.FromJSON)
data ProjectLock = ProjectLock
    { directory :: Text, followed :: S.Set Text, omitted :: S.Set Text, kept :: S.Set Text }
    deriving (Eq, Show, Generic, A.ToJSON, A.FromJSON)
data Pin = Pin
    { name :: Text, url :: Text, source :: Source, repo :: Repository
    , gitRef :: Maybe Text, project :: Bool, uses :: S.Set Use, revision :: Maybe Text, hash :: Maybe Text
    , projectLock :: Maybe ProjectLock
    } deriving (Eq, Show, Generic, A.ToJSON, A.FromJSON)

isProjectSource :: Pin -> Bool
isProjectSource pin = isJust pin.projectLock

repositories :: [Pin] -> M.Map Repository (M.Map Use [Pin])
repositories pins = M.fromListWith (M.unionWith (++))
    [(p.repo, M.singleton use [p]) | p <- pins, use <- S.toList p.uses]

repository :: Text -> Text -> Either Text Repository
repository h p = do
    let components = T.splitOn "/" p
        simple c = isAscii c && (isAlphaNum c || c `elem` ("._-" :: String))
        valid x = not (T.null x) && x /= "." && x /= ".." && T.all simple x
        (domain, port) = T.breakOn ":" h
    unless (valid domain && (T.null port || (T.length port > 1 && T.all (\c -> c >= '0' && c <= '9') (T.tail port)))
            && length components >= 2 && all valid components) $
        Left "Use a host and full repository path without credentials or relative components."
    pure (Repository (T.toLower h) p)

parseUrl :: Text -> Either Text (Source, Repository)
parseUrl url = do
    let (base, query) = T.breakOn "?" url
        params = parseQueryText (TE.encodeUtf8 query)
        named service domain suffix = case T.splitOn "/" suffix of
            owner:repo:_ -> do
                namespace <- either (const bad) pure (TE.decodeUtf8' (urlDecode False (TE.encodeUtf8 owner)))
                h <- case [v | ("host",v) <- params] of
                    [] -> pure domain
                    [Just value] -> pure value
                    _ -> bad
                r <- repository h (namespace <> "/" <> repo)
                when (service == GitLab) (checkArchive r)
                pure (service,r)
            _ -> bad
        bad = Left "Check the repository URL and its host in .tack/pins.toml."
    case () of
        _ | Just rest <- T.stripPrefix "gitlab:" base -> named GitLab "gitlab.com" rest
          | Just rest <- T.stripPrefix "github:" base -> named (Public "github") "github.com" rest
          | Just rest <- T.stripPrefix "git+file:///" base, not (T.null rest) ->
              pure (Local,Repository "file:" ("/" <> rest))
          | Just rest <- T.stripPrefix "git+https://" base ->
              let (h,suffix) = T.breakOn "/" rest
                  p = T.dropWhileEnd (== '/') (T.drop 1 suffix)
              in (Git,) <$> repository h (fromMaybe p (T.stripSuffix ".git" p))
          | otherwise -> bad

checkArchive :: Repository -> Either Text ()
checkArchive repo = when (":" `T.isInfixOf` host repo) $
    Left ("Nix cannot fetch a gitlab: archive on a non-standard HTTPS port. Use git+https://" <>
          address repo <> ".git and regenerate the lock.")

type Fields = M.Map Text (Toml.Position, Toml.Value' Toml.Position)

table :: (Toml.Position, Toml.Value' Toml.Position) -> Either Text Fields
table (_, Toml.Table' _ (Toml.MkTable fields)) = Right fields
table _ = Left "Expected a table in .tack/pins.toml."

field :: Text -> Fields -> Maybe Text
field key fields = do
    (_, Toml.Text' _ value) <- M.lookup key fields
    pure value

string :: Text -> A.Object -> Maybe Text
string key obj = do
    A.String value <- KM.lookup (K.fromText key) obj
    pure value

-- These inputs all have lock entries. Only repositories need access decisions.
data Input = RepositoryPin Pin | LocalTree Text Text Text | PublicTarball Text Text

publicArchive :: Text -> Bool
publicArchive url = case parseURI (T.unpack url) of
    Just URI{uriScheme="https:",uriAuthority=Just URIAuth{uriUserInfo="",uriRegName=domain}} ->
        not (null domain)
    _ -> False

otherNames :: [Input] -> [Text]
otherNames entries = [name | LocalTree name _ _ <- entries] <> [name | PublicTarball name _ <- entries]

declarations :: Text -> A.Object -> Either Text [Pin]
declarations manifest plan = fst <$> declarationSet manifest plan

declarationSet :: Text -> A.Object -> Either Text ([Pin],[Text])
declarationSet manifest plan = do
    entries <- declaredInputs manifest plan
    pure ([pin | RepositoryPin pin <- entries], otherNames entries)

inputNames :: Text -> Text -> Fields -> Either Text (S.Set Text)
inputNames location key fields = case M.lookup key fields of
    Nothing -> pure S.empty
    Just (_, Toml.List' _ values) -> S.fromList <$> traverse name values
    _ -> invalid
  where
    name (Toml.Text' _ value) | not (T.null value) = pure value
    name _ = invalid
    invalid = Left (".tack/pins.toml, " <> location <> "." <> key <> ". Supply a list of input names.")

-- The accepted plan links an environment to a project. A similarly named
-- pin is never sufficient evidence of that relationship.
declaredInputs :: Text -> A.Object -> Either Text [Input]
declaredInputs manifest plan = do
    Toml.MkTable root <- either (Left . ("Could not read .tack/pins.toml. " <>) . T.pack) Right (Toml.parse manifest)
    global <- maybe (pure M.empty) table (M.lookup "all_follow" root)
    unless (M.null global) $
        Left "Hostenv cannot determine repository permissions for [all_follow] in .tack/pins.toml. Replace the global rules and their exclusions with explicit follows on each affected pin and update the lock."
    tack <- maybe (pure M.empty) table (M.lookup "tack" root)
    omitted <- maybe (pure S.empty) (table >=> inputNames "omit_inputs" "names") (M.lookup "omit_inputs" root)
    inputs <- maybe (pure M.empty) table (M.lookup "inputs" root)
    groups <- maybe (pure M.empty) table (M.lookup "groups" root)
    entries <- fmap concat $ forM (M.toList inputs) $ \(name,value) -> do
        fields <- table value
        if M.member "url" fields || M.member "follows" fields
            then pure [(name, field "group" fields, fields)]
            else forM (M.toList fields) $ \(key,child) -> (key, Just name,) <$> table child
    unless (length entries == M.size (M.fromList [(n,()) | (n,_,_) <- entries])) $
        Left "Several groups define the same input in .tack/pins.toml. Give each pin a distinct name."
    pins <- forM entries $ \(name,group,fields) -> do
        defaults <- maybe (pure M.empty) table (group >>= (\g -> M.lookup g groups))
        let settings = fields `M.union` defaults
            invalid = Left (".tack/pins.toml, pin " <> name <> ". Set follows to a pin name or a table of pin names.")
        dependencies <- case M.lookup "follows" settings of
            Just (_, Toml.Text' _ target) -> pure (M.singleton "" target)
            Just (_, Toml.Table' _ (Toml.MkTable links)) -> traverse (\case
                (_, Toml.Text' _ target) -> pure target
                _ -> invalid) links
            Nothing -> pure M.empty
            _ -> invalid
        pure (name,(group,settings,dependencies))
    let projects = [n | (n,(Just "projects",_,_)) <- pins]
        graph = M.fromList [(n,map (T.takeWhile (/= '/')) (M.elems links)) | (n,(_,_,links)) <- pins]
        reachable seen n | S.member n seen = seen
                         | otherwise = foldl reachable (S.insert n seen) (M.findWithDefault [] n graph)
        environment n = do
            env <- T.stripPrefix "env-" n
            A.Object envs <- KM.lookup "environments" plan
            A.Object info <- KM.lookup (K.fromText env) envs
            project <- string "providerInput" info
            if project `elem` projects then Just (Project project) else Nothing
    forM_ (M.toList graph) $ \(n,links) -> forM_ links $ \target ->
        unless (M.member target graph) $ Left (".tack/pins.toml, pin " <> n <> ". Check the missing follows target " <> target <> ".")
    environments <- forM [n | (n,(Just "hostenv-environments",_,_)) <- pins] $ \n ->
        maybe (Left (".tack/pins.toml, pin " <> n <> ". Check providerInput for this environment in generated/plan.json."))
              (\owner -> Right (owner,n)) (environment n)
    -- An environment's dependencies belong to its project. Provider roots
    -- have their own closure, even when a project follows the same pin.
    let consumers = [(Project n,n) | n <- projects] <> environments
        projectUses = [(owner,reachable S.empty n) | (owner,n) <- consumers]
        usedByProjects = S.unions (map snd projectUses)
        roots = [n | (n,(g,_,_)) <- pins, g == Just "provider" ||
                     (g /= Just "projects" && g /= Just "hostenv-environments" &&
                       (S.notMember n usedByProjects || n `elem` ["hostenv","nixpkgs","flake-parts","deploy-rs","sops-nix"]))]
        uses = (Provider,foldl reachable S.empty roots) : projectUses
    fmap concat $ forM pins $ \(n,(group,settings,links)) -> do
        local <- inputNames n "omit_inputs" settings
        kept <- inputNames n "keep_inputs" settings
        let problem msg = Left (".tack/pins.toml, pin " <> n <> ". " <> msg)
            isProject = group `elem` [Just "projects", Just "hostenv-environments"]
            pinType = case field "type" settings of
                Just kind -> kind
                Nothing -> case M.lookup "flake" settings of
                    Just (_, Toml.Bool' _ False) -> "fetch"
                    Just (_, Toml.Bool' _ True) -> "flake"
                    _ -> fromMaybe "flake" (field "type" tack)
        case field "url" settings of
            Nothing | Just _ <- field "follows" settings -> pure []
                    | otherwise -> problem "Supply a repository URL."
            Just url | Just location <- T.stripPrefix "path:" url -> do
                let relative = fromMaybe location (T.stripPrefix "./" location)
                when (isProject || pinType /= "fetch" || any (`elem` ["",".",".."]) (T.splitOn "/" relative)) $
                    problem "Use a project-relative path with type = \"fetch\" for local files, or a locked Git repository for a flake."
                pure [LocalTree n url ("../" <> relative)]
            Just url | publicArchive url -> do
                when (isProject || pinType /= "fetch") $
                    problem "Use type = \"fetch\" for a public HTTPS archive. Use a Git repository for a project."
                pure [PublicTarball n url]
            Just url -> do
                (source,repo) <- either problem pure (parseUrl url)
                let owners = S.fromList [owner | (owner,closure) <- uses, S.member n closure]
                    overrides = S.fromList
                        [input | (key,target) <- M.toList links, not ("tack:" `T.isPrefixOf` key)
                        , let input = fromMaybe key (T.stripPrefix "flake:" key), target /= n <> "/" <> input]
                    lock | pinType == "flake" =
                             Just (ProjectLock (fromMaybe "." (field "dir" settings)) overrides (omitted <> local) kept)
                         | otherwise = Nothing
                pure [RepositoryPin (Pin n url source repo Nothing (group == Just "projects") owners Nothing Nothing lock)]

inventory :: Text -> A.Object -> A.Object -> Either Text [Pin]
inventory manifest plan lock = do
    entries <- declaredInputs manifest plan
    let pins = [p | RepositoryPin p <- entries]
        names = S.fromList (map (.name) pins <> otherNames entries)
        extras = filter (\key -> key /= "$declared" && S.notMember key names) (map K.toText (KM.keys lock))
    unless (null extras) $
        Left ("Extra pins in .tack/pins.lock.json. Compare " <> T.intercalate ", " extras <> " with .tack/pins.toml.")
    let locked n url = case (KM.lookup "$declared" lock, KM.lookup (K.fromText n) lock) of
            (Just (A.Object urls),Just (A.Object obj)) | string n urls == Just url -> Right obj
            _ -> Left ("Check pin " <> n <> " in .tack/pins.toml and update .tack/pins.lock.json.")
    forM_ entries $ \case
        RepositoryPin _ -> pure ()
        LocalTree n url expected -> do
            obj <- locked n url
            unless (string "type" obj == Just "path" && string "path" obj == Just expected) $
                Left ("Check the local path for " <> n <> " in .tack/pins.toml and update .tack/pins.lock.json.")
        PublicTarball n url -> do
            obj <- locked n url
            -- Tack can record an immutable download URL after a redirect.
            -- $declared records the original channel URL.
            unless (string "type" obj == Just "tarball" && maybe False publicArchive (string "url" obj)
                    && maybe False validHash (string "narHash" obj)) $
                Left ("Check the HTTPS archive and SHA-256 content hash for " <> n <> " in .tack/pins.lock.json against .tack/pins.toml.")
    forM pins $ \pin -> do
        let mismatch = Left ("Pin " <> pin.name <> " differs between .tack/pins.toml and .tack/pins.lock.json. Review its URL and update the lock.")
        obj <- locked pin.name pin.url
        let get k = maybe mismatch pure (string k obj)
        kind <- get "type"
        current <- case kind of
            "git" -> get "url" >>= parseUrl . ("git+" <>)
            _ -> do
                owner <- get "owner"
                repo <- get "repo"
                let domain = fromMaybe (kind <> ".com") (string "host" obj)
                (if kind == "gitlab" then GitLab else Public kind,) <$> repository domain (owner <> "/" <> repo)
        unless (current == (pin.source,pin.repo)) mismatch
        when (kind == "git" && string "url" obj /= Just (T.takeWhile (/= '?') (T.drop 4 pin.url))) mismatch
        when (kind == "git" && any (\k -> KM.lookup k obj == Just (A.Bool True)) ["submodules","lfs"]) $
            Left ("Pin " <> pin.name <> " in .tack/pins.lock.json needs additional downloads. Declare the repositories separately before granting access.")
        rev <- get "rev"
        hash <- get "narHash"
        unless (validRevision rev hash) $
            Left (".tack/pins.lock.json needs a revision and SHA-256 content hash for " <> pin.name <> ". Check the lock against the repository history.")
        let params = parseQueryText (TE.encodeUtf8 (snd (T.breakOn "?" pin.url)))
        case [v | ("rev",v) <- params] of
            [] -> pure ()
            [Just fixed] | T.toLower fixed == T.toLower rev -> pure ()
            _ -> Left ("Pin " <> pin.name <> " has a conflicting rev in .tack/pins.toml and .tack/pins.lock.json. Check the intended commit, then run tack update for this pin.")
        pure pin{revision = Just rev, hash = Just hash, gitRef = string "ref" obj}

readInput :: FilePath -> ExceptT Text IO BS.ByteString
readInput file = do
    let readChecked action = ExceptT $ either (Left . ("Could not read " <>) . T.pack . show) Right <$> tryIOError action
    parent <- readChecked (getSymbolicLinkStatus (takeDirectory file))
    status <- readChecked (getSymbolicLinkStatus file)
    when (isSymbolicLink parent || not (isRegularFile status)) $
        throwE ("Restore " <> T.pack file <> " as a regular file inside the provider checkout.")
    readChecked (BS.readFile file)

readJson :: FilePath -> ExceptT Text IO A.Object
readJson file = readInput file >>= either (throwE . (("Could not read " <> T.pack file <> ". ") <>) . T.pack) pure . A.eitherDecodeStrict'

readDeclarations :: FilePath -> ExceptT Text IO (Text, A.Object)
readDeclarations directory = do
    bytes <- readInput (directory </> ".tack/pins.toml")
    contents <- either (const (throwE "Save .tack/pins.toml as UTF-8 and check again.")) pure (TE.decodeUtf8' bytes)
    plan <- readJson (directory </> "generated/plan.json")
    pure (contents,plan)

readInventory :: FilePath -> ExceptT Text IO [Pin]
readInventory directory = do
    (contents,plan) <- readDeclarations directory
    lock <- readJson (directory </> ".tack/pins.lock.json")
    either throwE pure (inventory contents plan lock)

-- Only edges reachable from the root describe the project at this
-- revision. An array in flake.lock follows a path from the root. Its
-- target is already visited there, or replaced by a Tack input.
projectDependencies :: Pin -> A.Object -> Either Text [Pin]
projectDependencies pin lock = do
    settings <- maybe (Left "Expected a project pin.") pure pin.projectLock
    let issue msg = Left (pin.name <> " at " <> fromMaybe "" pin.revision <> ", flake.lock. " <> msg)
        object key obj = case KM.lookup (K.fromText key) obj of
            Just (A.Object fields) -> pure fields
            _ -> issue ("Check the missing or malformed " <> key <> " entry.")
    root <- maybe (issue "Check the root node.") pure (string "root" lock)
    nodes <- object "nodes" lock
    let matches key rules = any (\pattern -> S.member pattern rules) ["*",key,"flake:*","flake:" <> key]
        omitted key = matches key settings.omitted && not (matches key settings.kept)
        visit parent (seen,found) (key,edge)
            | parent == root && S.member (K.toText key) settings.followed = pure (seen,found)
            | omitted (K.toText key) = pure (seen,found)
            | otherwise = case edge of
                A.Array links | all isName (toList links) -> pure (seen,found)
                A.String child | S.member child seen -> pure (seen,found)
                               | otherwise -> do
                    node <- object child nodes
                    locked <- object "locked" node
                    let label = pin.name <> "." <> K.toText key
                    dependency <- case string "type" locked of
                        Just "gitlab" -> archive label locked
                        Just "git" -> clone label locked
                        Just _ -> pure []
                        Nothing -> issue ("Check the locked source type of " <> label <> ".")
                    let updated = (S.insert child seen,dependency <> found)
                    if KM.lookup "flake" node == Just (A.Bool False) then pure updated else walk child updated
                _ -> issue ("Check input " <> K.toText key <> " of node " <> parent <> ".")
        isName (A.String value) = not (T.null value)
        isName _ = False
        walk parent acc = do
            node <- object parent nodes
            case KM.lookup "inputs" node of
                Nothing -> pure acc
                Just (A.Object links) -> foldM (visit parent) acc (KM.toList links)
                _ -> issue ("Check inputs for node " <> parent <> ".")
        require label key obj = maybe (issue ("Check " <> key <> " for " <> label <> ".")) pure (string key obj)
        archive label obj = do
            owner <- require label "owner" obj
            name <- require label "repo" obj
            domain <- if KM.member "host" obj then require label "host" obj else pure "gitlab.com"
            let url = "gitlab:" <> T.replace "/" "%2F" owner <> "/" <> name <> "?host=" <> domain
            repo <- either (issue . ((label <> ". ") <>)) pure (repository domain (owner <> "/" <> name))
            either (issue . ((label <> ". ") <>)) pure (checkArchive repo)
            lockedPin label GitLab repo url obj
        clone label obj = do
            addr <- require label "url" obj
            if "file:///" `T.isPrefixOf` addr then pure [] else do
                let url = "git+" <> addr
                repo <- case parseUrl url of
                    Right (Git,r) | not ("?" `T.isInfixOf` addr) -> pure r
                    _ -> issue ("Use a git+https: clone address for " <> label <> " and regenerate the lock.")
                lockedPin label Git repo url obj
        lockedPin label source repo url obj = do
            rev <- require label "rev" obj
            hash <- require label "narHash" obj
            unless (validRevision rev hash) $
                issue ("Check the revision and SHA-256 content hash for " <> label <> ".")
            when (any (\k -> KM.lookup k obj == Just (A.Bool True)) ["submodules","lfs"]) $
                issue (label <> " needs additional downloads. Declare the repositories separately.")
            pure [Pin label url source repo (string "ref" obj) False pin.uses (Just rev) (Just hash) Nothing]
    reverse . snd <$> walk root (S.singleton root,[])

-- A project can have no lock when all inputs follow provider pins.
-- Inspect the fetched tree directly. Never follow a link out of it.
readProjectLock :: Pin -> FilePath -> ExceptT Text IO [Pin]
readProjectLock pin root = do
    settings <- maybe (throwE "Expected a project pin.") pure pin.projectLock
    let components = if settings.directory == "." then [] else T.splitOn "/" settings.directory
        invalid = throwE ("Check the flake directory for " <> pin.name <> " in .tack/pins.toml. Use a relative directory inside the project.")
        inspect file = ExceptT $ do
            result <- tryIOError (getSymbolicLinkStatus file)
            pure $ case result of
                Left err | isDoesNotExistError err -> Right Nothing
                         | otherwise -> Left ("Could not read " <> T.pack file <> ". " <> T.pack (show err))
                Right status -> Right (Just status)
        descend dir [] = do
            let file = dir </> "flake.lock"
            status <- inspect file
            case status of
                Nothing -> pure []
                Just _ -> readJson file >>= either throwE pure . projectDependencies pin
        descend dir (name:rest) = do
            when (name `elem` ["",".",".."] || T.any (=='\0') name) invalid
            let child = dir </> T.unpack name
            status <- inspect child
            case status of
                Just st | isDirectory st -> descend child rest
                Nothing -> pure []
                _ -> invalid
    descend root components

validRevision :: Text -> Text -> Bool
validRevision rev hash = T.length rev `elem` [40,64] && T.all isHexDigit rev && validHash hash

validHash :: Text -> Bool
validHash hash = case T.stripPrefix "sha256-" hash of
        Just encoded | T.length encoded == 44 ->
            case BAE.convertFromBase BAE.Base64 (TE.encodeUtf8 encoded) of
                Right bytes -> BS.length bytes == 32
                Left _ -> False
        _ -> False
