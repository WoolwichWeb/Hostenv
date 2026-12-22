{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}

module Hostenv.Provider.Migration.DeploymentKey (KeyState(..), keyState, addDeploymentKey) where

import Control.Monad (guard)
import qualified Data.Aeson as A
import GHC.Generics (Generic)
import Data.List.NonEmpty (NonEmpty(..))
import Data.Text (Text)
import qualified Data.Text as T
import Nix.Expr.Types (Antiquoted(..), Binding(..), NKeyName(..), NSourcePos, NString(..), SourcePos(..), VarName, toSourcePos, unPos)
import qualified Nix.Expr.Types.Annotated as Nix
import Nix.Parser (parseNixTextLoc)
import Nix.Utils (Path(..))
import System.FilePath (normalise, splitDirectories, takeExtension)

-- Nothing means the literal already contains the key, possibly with
-- restrictions. The caller can then report which servers omit it.
addDeploymentKey :: Text -> Text -> Either (Text, Maybe FilePath) (Maybe Text)
addDeploymentKey key source = do
  (span', entries) <- case keySetting source of
    Just (Nix.NListAnn span' items) | Just keys <- traverse literalKey items -> Right (span', keys)
    -- A direct import tells the operator where to look. Never edit the
    -- imported file or guess a path for a computed list.
    Just (Nix.NAppAnn _ (Nix.NSymAnn _ "import") (Nix.NLiteralPathAnn _ (Path path)))
      | take 2 path == "./", ".." `notElem` splitDirectories path, takeExtension path == ".nix" ->
        Left (manual, Just (normalise path))
    _ -> Left (manual, Nothing)
  let start = sourceOffset source (Nix.getSpanBegin span')
      literal = "\"" <> keyValue key <> "\""
      (before, after) = T.splitAt (start + 1) source
  if keyState key entries /= Missing
    then Right Nothing
    else if T.take 1 (T.drop start source) == "["
      then Right (Just (before <> insertLiteral literal after))
      else Left (manual, Nothing)
  where
    manual = "Could not find a single literal provider.deployPublicKeys list in flake.nix. Add the displayed public key in the provider configuration, regenerate the plan and apply the node configurations."

insertLiteral :: Text -> Text -> Text
insertLiteral literal after
  | Just nextLine <- T.stripPrefix "\n" after =
      "\n" <> T.takeWhile (\c -> c == ' ' || c == '\t') nextLine <> literal <> after
  | otherwise = " " <> literal <> separator <> after
  where
    separator = if " " `T.isPrefixOf` after || "\t" `T.isPrefixOf` after then "" else " "

keySetting :: Text -> Maybe Nix.NExprLoc
keySetting source = do
  Nix.NSetAnn _ _ flake <- either (const Nothing) Just (parseNixTextLoc source)
  [Nix.NAbsAnn _ _ (Nix.NLetAnn _ _ (Nix.NAppAnn _ providerFunction (Nix.NSetAnn _ _ provider)))] <-
    pure (bindings ("outputs" :| []) flake)
  Nix.NSelectAnn _ Nothing (Nix.NSymAnn _ "pins") (StaticKey "hostenv" :| path) <- pure providerFunction
  guard (path == map StaticKey ["lib", "provider", "mkTackProvider"])
  [Nix.NListAnn _ modules] <- pure (bindings ("modules" :| []) provider)
  [setting] <- pure $ concatMap moduleLists modules
  pure setting
  where
    moduleLists (Nix.NAbsAnn _ _ body) = moduleLists body
    moduleLists (Nix.NLetAnn _ _ body) = moduleLists body
    moduleLists (Nix.NSetAnn _ _ body) =
      bindings ("provider" :| ["deployPublicKeys"]) body
      <> concat [bindings ("deployPublicKeys" :| []) settings | Nix.NSetAnn _ _ settings <- bindings ("provider" :| []) body]
    moduleLists _ = []

bindings :: NonEmpty VarName -> [Binding Nix.NExprLoc] -> [Nix.NExprLoc]
bindings name bindings' = [value | NamedVar path value _ <- bindings', path == fmap StaticKey name]

literalKey :: Nix.NExprLoc -> Maybe Text
literalKey (Nix.NStrAnn _ (DoubleQuoted [Plain value])) = Just value
literalKey _ = Nothing

data KeyState = Missing | Configured | RestrictedKey [Text] | UnrestrictedDuplicate [Text]
  deriving (Eq, Generic, A.ToJSON, A.FromJSON)

keyState :: Text -> [Text] -> KeyState
keyState key entries =
  let options = [value | entry <- entries, Just value <- [deploymentKeyOptions key entry]]
  in case (options, any (hasDeploymentKey key) entries) of
    ([], False) -> Missing
    ([], True) -> Configured
    (_, False) -> RestrictedKey options
    (_, True) -> UnrestrictedDuplicate options

-- Only the first field may contain options. Preserve quoted arguments
-- exactly and ignore a matching key found in another entry’s comment.
deploymentKeyOptions :: Text -> Text -> Maybe Text
deploymentKeyOptions key entry = do
  let line = T.stripStart entry
      (options, rest) = T.splitAt (fieldLength False (T.unpack line)) line
  guard (not (T.isPrefixOf "#" line) && not (T.null options) && hasDeploymentKey key rest)
  pure options
  where
    fieldLength _ [] = 0
    fieldLength True ('\\':'"':xs) = 2 + fieldLength True xs
    fieldLength quoted ('"':xs) = 1 + fieldLength (not quoted) xs
    fieldLength False (' ':_) = 0
    fieldLength False ('\t':_) = 0
    fieldLength quoted (_:xs) = 1 + fieldLength quoted xs

hasDeploymentKey :: Text -> Text -> Bool
hasDeploymentKey key entry = keyValue key == keyValue entry

keyValue :: Text -> Text
keyValue = T.unwords . take 2 . T.words

-- Hnix positions count characters and use eight-column tab stops.
sourceOffset :: Text -> NSourcePos -> Int
sourceOffset source position = sum (map ((+ 1) . T.length) previous) + offset 1 0 characters
  where
    SourcePos _ line column = toSourcePos position
    (previous, remaining) = splitAt (unPos line - 1) (T.splitOn "\n" source)
    characters = T.unpack (mconcat (take 1 remaining))
    offset col count (c:cs) | col < unPos column =
      offset (if c == '\t' then col + 8 - (col - 1) `mod` 8 else col + 1) (count + 1) cs
    offset _ count _ = count
