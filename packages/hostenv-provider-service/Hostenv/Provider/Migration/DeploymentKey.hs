{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}

module Hostenv.Provider.Migration.DeploymentKey (addDeploymentKey, hasDeploymentKey, isDeploymentKey) where

import Control.Monad (guard)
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
  if any (isDeploymentKey key) entries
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

-- OpenSSH allows an options field before the key type and public key.
-- Treat any occurrence of the key pair as a match to avoid adding a second,
-- unrestricted entry when an existing entry has options.
isDeploymentKey :: Text -> Text -> Bool
isDeploymentKey key entry =
  let fields = T.words entry
      expected = take 2 (T.words key)
  in any (== expected) (zipWith (\a b -> [a, b]) fields (drop 1 fields))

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
