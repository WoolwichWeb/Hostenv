module Hostenv.Provider.Registration (ensureProjectPin, renderProjectPin) where

import Control.Exception (onException)
import Control.Monad (unless, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (runExceptT, throwE, withExceptT)
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as K
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (fromMaybe, isJust, listToMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Hostenv.Provider.Events qualified as E
import Hostenv.Provider.ProjectUpdates qualified as Updates
import System.FilePath ((</>))

renderProjectPin :: Text -> Text -> Text
renderProjectPin name url = T.unlines
  [ ""
  , "[inputs." <> quote name <> "]"
  , "group = \"projects\""
  , "url = " <> quote url
  , "dir = \".hostenv\""
  , "follows = { hostenv = \"hostenv\", nixpkgs = \"nixpkgs\", flake-parts = \"flake-parts\", phps = \"phps\" }"
  ]
  where quote = TE.decodeUtf8 . BL.toStrict . A.encode

ensureProjectPin :: Updates.UpdatePins -> FilePath -> Text -> Text -> Text -> Text -> Maybe Text -> Updates.Planning ()
ensureProjectPin update workDir name host cloneUrl projectPath branch = ensure
  where
    manifest = workDir </> ".tack/pins.toml"
    lock = workDir </> ".tack/pins.lock.json"
    key = K.fromText name
    url = "git+" <> cloneUrl
    pinParameter field project = do
      A.String existing <- KM.lookup "url" project
      let query = T.takeWhile (/= '#') (T.drop 1 (snd (T.breakOn "?" existing)))
      listToMaybe [value | part <- T.splitOn "&" query, Just value <- [T.stripPrefix (field <> "=") part]]
    branchRef name = "refs/heads/" <> name
    qualifyPinRef ref
      | "refs/" `T.isPrefixOf` ref = ref
      | otherwise = branchRef ref
    repoPath = T.dropWhileEnd (== '/') . fromMaybeGitSuffix . T.takeWhile (/= '?')
    fromMaybeGitSuffix path = fromMaybe path (T.stripSuffix ".git" path)
    sameRepository project = case KM.lookup "source" project of
      Just (A.Object source) | KM.lookup "type" source == Just (A.String "gitlab") ->
        fromMaybe (A.String "gitlab.com") (KM.lookup "host" source) == A.String host
          && case (KM.lookup "owner" source, KM.lookup "repo" source) of
            (Just (A.String owner), Just (A.String repository)) -> owner <> "/" <> repository == projectPath
            _ -> False
      _ -> case KM.lookup "url" project of
        Just (A.String existing) -> repoPath existing == repoPath url
        _ -> False

    run tool args = Updates.run workDir tool (map T.unpack args)

    decode location = either (throwE . (("Could not read " <> location <> ". ") <>) . T.pack) pure . A.eitherDecode

    ensure = do
      selected <- maybe (throwE "Enter the branch containing the project's .hostenv directory. GitLab did not supply a default branch.")
        pure branch
      projects <- Updates.readTackProjects workDir
      newPin <- case KM.lookup key projects of
        Just (A.Object project)
          | sameRepository project -> do
              when (isJust (pinParameter "rev" project)) $
                throwE ("The Tack pin " <> name <> " fixes a commit with rev=. In .tack/pins.toml, remove rev= and set ref=" <>
                  branchRef selected <> ". Run tack update and regenerate the provider plan, then add the project again.")
              existingRef <- maybe
                (throwE ("The Tack pin " <> name <> " follows the repository default branch, which can change. Set ref=" <>
                  branchRef selected <> " in its URL in .tack/pins.toml. Run tack update and regenerate the provider plan, then add the project again."))
                pure (pinParameter "ref" project >>= nonempty)
              when (qualifyPinRef existingRef /= branchRef selected) $
                throwE "This project is already set up with a different configuration branch. Change its branch in .tack/pins.toml, regenerate the provider plan and add the project again with that branch."
              pure False
          | otherwise -> throwE ("Tack already uses " <> name <> " for another repository. Choose another project name or review .tack/pins.toml.")
        Just _ -> throwE ("Could not read the Tack project pin " <> name <> ". Review .tack/pins.toml.")
        Nothing -> pure True
      explicitUrl <- if newPin
        then do
          _ <- run "git" ["check-ref-format", branchRef selected]
          -- Tack reads ref values literally and uses these two characters as URL separators.
          when (T.any (`elem` ("&#" :: String)) selected) $
            throwE "Choose a branch whose name contains neither & nor #. Tack uses the branch name in the project URL."
          pure (url <> "?ref=" <> branchRef selected)
        else pure url
      lockBefore <- lift (BS.readFile lock)
      old <- decode ".tack/pins.lock.json" (BL.fromStrict lockBefore)
      unless (not newPin && locked old) $ do
        manifestBefore <- lift (BS.readFile manifest)
        let declarations = if newPin then manifestBefore <> TE.encodeUtf8 (renderProjectPin name explicitUrl) else manifestBefore
        let restore = BS.writeFile manifest manifestBefore >> BS.writeFile lock lockBefore
        prepared <- lift $ flip onException restore $ runExceptT $ do
          lift (BS.writeFile manifest declarations)
          withExceptT E.problemText (update workDir KM.empty [name])
          new <- lift (BL.readFile lock) >>= decode ".tack/pins.lock.json"
          unless (locked new) $
            throwE ("Tack did not lock " <> name <> ". Check access to the repository and retry.")
          currentDeclarations <- lift (BS.readFile manifest)
          unless (unrelated old == unrelated new && currentDeclarations == declarations) $
            throwE "Tack changed another pin or edited its declarations. Review .tack/pins.toml before registering the project."
          _ <- run "git" ["add", "--", ".tack/pins.toml", ".tack/pins.lock.json"]
          pure ()
        case prepared of
          Right () -> pure ()
          Left reason -> lift restore >> throwE reason

    nonempty value
      | T.null value = Nothing
      | otherwise = Just value

    locked pins = case KM.lookup key pins of
      Just (A.Object pin) | Just (A.String _) <- KM.lookup "rev" pin -> True
      _ -> False

    unrelated pins =
      let other = KM.delete key pins
      in maybe other (\declared -> KM.insert "$declared" (omitDeclared declared) other) (KM.lookup "$declared" other)
    omitDeclared (A.Object pins) = A.Object (KM.delete key pins)
    omitDeclared value = value
