{-# LANGUAGE TypeApplications #-}

module Hostenv.Provider.Migration.Import (migrate, MigrationResult(..)) where

import Control.Exception (mask_, onException)
import Control.Monad (unless, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT(..), runExceptT, throwE)
import Control.Monad.Trans.Writer.Strict (WriterT(..), tell)
import qualified Data.Aeson as A
import qualified Data.Aeson.Key as Key
import qualified Data.Aeson.KeyMap as KeyMap
import qualified Data.ByteString.Lazy as BL
import qualified Data.Map.Strict as Map
import Data.Maybe (mapMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Data.Text.Encoding.Error as TE
import qualified Data.Text.IO as TIO
import Hostenv.Provider.Migration.Flake (rewriteTemplate)
import Network.HTTP.Types.URI (urlDecode)
import System.Directory (doesPathExist, pathIsSymbolicLink, renameDirectory, renameFile)
import System.Environment (getEnvironment)
import System.Exit (ExitCode(..))
import System.FilePath ((</>))
import System.IO.Error (isDoesNotExistError, tryIOError)
import System.IO.Temp (withSystemTempDirectory, withTempDirectory)
import System.Posix.Files (fileMode, getFileStatus, setFileMode)
import qualified System.Process.Typed as Proc
import qualified Toml

data MigrationResult = MigrationResult
  { migrationWarnings :: [Text]
  , migrationDiff :: Maybe Text
  } deriving (Eq, Show)

type Work = ExceptT Text (WriterT [Text] IO)

io :: IO a -> Work a
io action = ExceptT $ lift $ either (Left . T.pack . show) Right <$> tryIOError action

command :: FilePath -> String -> [String] -> Work Text
command directory tool args = do
  environment <- lift (lift getEnvironment)
  let scoped = case tool of
        "tack" -> ("TACK_DIR", directory </> ".tack") : filter ((/= "TACK_DIR") . fst) environment
        "git" -> filter ((`notElem` gitRepoVariables) . fst) environment
        _ -> environment
      process = Proc.setEnv scoped $ Proc.setWorkingDir directory $
        Proc.setStdin Proc.nullStream (Proc.proc tool args)
      description = T.pack (unwords (tool : args))
      decode = TE.decodeUtf8With TE.lenientDecode . BL.toStrict
  (status, stdout, stderr) <- io (Proc.readProcess process)
  case status of
    ExitSuccess -> do
      unless (BL.null stderr) (lift (tell [decode stderr]))
      pure (decode stdout)
    ExitFailure number ->
      throwE (description <> " exited with status " <> T.pack (show number) <> ".\n" <> decode stdout <> decode stderr)
  where
    gitRepoVariables =
      [ "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_PREFIX"
      , "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES"
      ]

migrate :: Bool -> Bool -> FilePath -> IO (Either Text MigrationResult, [Text])
migrate importOnly dryRun directory =
  runWriterT $ runExceptT $ do
    let flake = directory </> "flake.nix"
        tackDir = directory </> ".tack"
    exists <- io (doesPathExist tackDir)
    symlink <- isSymlink tackDir
    when (exists || symlink) $
      throwE "The checkout already has .tack. Review those pins before importing again."
    converted <- if importOnly then pure Nothing else do
      linked <- isSymlink flake
      when linked $
        throwE "flake.nix is a symbolic link. Replace it with a regular file, or use --import-only and edit the flake yourself."
      original <- io (TIO.readFile flake)
      rewritten <- either throwE pure (rewriteTemplate original)
      pure (Just (original, rewritten))
    native <- command directory "nix" ["eval", "--json", "--file", flake, "--apply", "f: f.inputs or {}"]
      >>= decodeJson @A.Object "the original flake inputs" . BL.fromStrict . TE.encodeUtf8
    let temporary = if dryRun then withSystemTempDirectory else withTempDirectory directory
    preview <- ExceptT $ WriterT $ temporary "hostenv-tack-" $ \staging ->
      runWriterT $ runExceptT $ do
        generatePins native staging
        if dryRun then Just <$> previewChanges converted staging else do
          case converted of
            Nothing -> io (renameDirectory (staging </> ".tack") tackDir)
            Just (original, rewritten) -> do
              let replacement = staging </> "flake.nix"
              mode <- io (fileMode <$> getFileStatus flake)
              io (TIO.writeFile replacement rewritten)
              io (setFileMode replacement mode)
              linked <- isSymlink flake
              current <- io (TIO.readFile flake)
              when (linked || current /= original) $
                throwE "flake.nix changed during migration. Review it and retry."
              io $ mask_ $ do
                renameDirectory (staging </> ".tack") tackDir
                renameFile replacement flake `onException` renameDirectory tackDir (staging </> ".tack")
          pure Nothing
    pure (MigrationResult (dependencyWarnings native) preview)
  where
    isSymlink path = do
      result <- lift (lift (tryIOError (pathIsSymbolicLink path)))
      case result of
        Left err | isDoesNotExistError err -> pure False
                 | otherwise -> throwE (T.pack (show err))
        Right linked -> pure linked

generatePins :: A.Object -> FilePath -> Work ()
generatePins native staging = do
  -- Tack needs the resolved input declarations, including relative imports that Nix evaluated in the original checkout.
  io (BL.writeFile (staging </> "inputs.json") (A.encode native))
  io (TIO.writeFile (staging </> "flake.nix") "{ inputs = builtins.fromJSON (builtins.readFile ./inputs.json); }\n")
  _ <- command staging "tack" ["init", "--convert"]
  let manifest = staging </> ".tack/pins.toml"
  contents <- io (TIO.readFile manifest)
  updated <- either throwE pure (normaliseManifest (map Key.toText (KeyMap.keys native)) contents)
  io (TIO.writeFile manifest updated)

previewChanges :: Maybe (Text, Text) -> FilePath -> Work Text
previewChanges converted staging = do
  let git args = command staging "git" (["-c", "core.autocrlf=false", "-c", "core.attributesFile=/dev/null"] <> args)
      stage paths = git (["add", "--force", "--"] <> paths)
      candidate = staging </> "flake.nix"
  _ <- git ["init", "--quiet", "--template="]
  paths <- case converted of
    Nothing -> pure [".tack"]
    Just (original, _) -> do
      io (TIO.writeFile candidate original)
      _ <- stage ["flake.nix"]
      pure ["flake.nix", ".tack"]
  baseline <- T.unpack . T.strip <$> git ["write-tree"]
  mapM_ (io . TIO.writeFile candidate . snd) converted
  _ <- stage paths
  git ["diff", "--cached", "--no-ext-diff", "--no-textconv", "--no-color", "--src-prefix=a/", "--dst-prefix=b/", baseline]

dependencyWarnings :: A.Object -> [Text]
dependencyWarnings native =
  [ "Tack could not import " <> T.intercalate "." [Key.toText name, "inputs", Key.toText child, Key.toText field]
      <> ". Review the dependency in .tack/pins.toml before deploying."
  | (name, A.Object input) <- KeyMap.toAscList native
  , Just (A.Object children) <- [KeyMap.lookup "inputs" input]
  , (child, A.Object override) <- KeyMap.toAscList children
  , field <- KeyMap.keys override
  , field /= "follows"
  ]

normaliseManifest :: [Text] -> Text -> Either Text Text
normaliseManifest native contents = do
  Toml.MkTable manifest <- either (Left . ("Could not read .tack/pins.toml. " <>) . T.pack) Right (Toml.parse contents)
  (position, pins) <- case Map.lookup "inputs" manifest of
    Just (position, Toml.Table' _ (Toml.MkTable pins)) -> Right (position, pins)
    _ -> Left "Tack did not produce an inputs table in .tack/pins.toml."
  let skipped = filter (`Map.notMember` pins) native
  unless (null skipped) $
    Left ("Tack could not import these inputs: " <> T.intercalate ", " skipped <> ". Give each source a URL or a top-level follows and retry.")
  updated <- Map.traverseWithKey normalisePin pins
  let table = Toml.Table' position (Toml.MkTable updated)
  -- Retain Tack's starter comments and empty sections before its inputs table.
  case T.breakOn "\n[inputs]\n" contents of
    (preamble, suffix)
      | Right (Toml.MkTable declarations) <- Toml.parse suffix
      , Map.keys declarations == ["inputs"] ->
      pure (preamble <> "\n\n" <> render (Map.singleton "inputs" (position, table)))
    _ -> pure (render (Map.insert "inputs" (position, table) manifest))
  where
    render = (<> "\n") . T.pack . show . Toml.prettyToml . Toml.MkTable

normalisePin :: Text -> (Toml.Position, Toml.Value' Toml.Position) -> Either Text (Toml.Position, Toml.Value' Toml.Position)
normalisePin name (position, Toml.Table' annotation (Toml.MkTable fields)) = do
  let project = "__" `T.isInfixOf` name
      defaultFollows = Map.fromList [(input, (position, Toml.Text' position input)) |
        input <- ["hostenv", "nixpkgs", "flake-parts", "phps"]]
      projectFields = case Map.lookup "follows" fields of
        Just (_, Toml.Table' _ (Toml.MkTable follows)) ->
          Map.insert "follows" (position, Toml.Table' position (Toml.MkTable (follows `Map.union` defaultFollows))) fields
        _ -> Map.insert "follows" (position, Toml.Table' position (Toml.MkTable defaultFollows)) fields
      grouped = Map.insert "group" (position, Toml.Text' position (if project then "projects" else "infrastructure")) $
        if project then projectFields else fields
  updated <- case Map.lookup "follows" fields of
    Just (_, Toml.Text' _ _) | project ->
      Left ("Project " <> name <> " follows another input. Give it its own Git URL and retry.")
    Just (_, Toml.Text' _ _) -> Right fields
    _ -> Right $ case Map.lookup "url" grouped of
      Just (urlPosition, Toml.Text' urlAnnotation url) ->
        let gitUrl = any (`T.isPrefixOf` url) ["git+", "git://"]
            (source, settings) = separateSettings (if gitUrl then ["dir", "submodules"] else ["dir"]) url
            withDirectory = maybe grouped (\dir -> Map.insert "dir" (position, Toml.Text' position dir) grouped) (lookup "dir" settings)
            withSubmodules = maybe withDirectory
              (\enabled -> Map.insert "submodules" (position, Toml.Bool' position (enabled == "1")) withDirectory)
              (lookup "submodules" settings)
         in Map.insert "url" (urlPosition, Toml.Text' urlAnnotation source) withSubmodules
      _ -> grouped
  pure (position, Toml.Table' annotation (Toml.MkTable updated))
normalisePin name _ = Left ("Tack did not produce a table for input " <> name <> ".")

separateSettings :: [Text] -> Text -> (Text, [(Text, Text)])
separateSettings names url =
  let (base, fragment) = T.breakOn "#" url
      (source, query) = T.breakOn "?" base
      fields = T.splitOn "&" (T.drop 1 query)
      setting field = case T.breakOn "=" field of
        (rawKey, value) | let key = decode rawKey, key `elem` names, not (T.null value) ->
          Just (key, decode (T.drop 1 value))
        _ -> Nothing
      decode = TE.decodeUtf8With TE.lenientDecode . urlDecode False . TE.encodeUtf8
      settings = mapMaybe setting fields
      remaining = T.intercalate "&" [field | field <- fields, setting field == Nothing]
   in if null settings then (url, [])
      else (source <> (if T.null remaining then "" else "?" <> remaining) <> fragment, settings)

decodeJson :: A.FromJSON a => Text -> BL.ByteString -> Work a
decodeJson description = either (throwE . (("Could not read " <> description <> ". ") <>) . T.pack) pure . A.eitherDecode
