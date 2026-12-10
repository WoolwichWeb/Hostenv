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

addDeploymentKey :: Text -> Text -> Either Text Text
addDeploymentKey key source = do
  (span', entries) <- maybe (Left manual) Right (locateList source)
  let start = sourceOffset source (Nix.getSpanBegin span')
      literal = "\"" <> keyValue key <> "\""
      (before, after) = T.splitAt (start + 1) source
  if any (isDeploymentKey key) entries
    then Left "This deployment key is already in provider.deployPublicKeys. Keep its existing entry and any SSH options. Apply the node configurations and check access again."
    else if T.take 1 (T.drop start source) == "["
      then Right (before <> insertLiteral literal after)
      else Left manual
  where
    manual = "Could not find a single literal provider.deployPublicKeys list in flake.nix. Add the displayed public key in the provider configuration, regenerate the plan and apply the node configurations."

insertLiteral :: Text -> Text -> Text
insertLiteral literal after
  | Just nextLine <- T.stripPrefix "\n" after =
      "\n" <> T.takeWhile (\c -> c == ' ' || c == '\t') nextLine <> literal <> after
  | otherwise = " " <> literal <> separator <> after
  where
    separator = if " " `T.isPrefixOf` after || "\t" `T.isPrefixOf` after then "" else " "

locateList :: Text -> Maybe (Nix.SrcSpan, [Text])
locateList source = do
  Nix.NSetAnn _ _ flake <- either (const Nothing) Just (parseNixTextLoc source)
  [Nix.NAbsAnn _ _ (Nix.NLetAnn _ _ (Nix.NAppAnn _ providerFunction (Nix.NSetAnn _ _ provider)))] <-
    pure (bindings ("outputs" :| []) flake)
  Nix.NSelectAnn _ Nothing (Nix.NSymAnn _ "pins") (StaticKey "hostenv" :| path) <- pure providerFunction
  guard (path == map StaticKey ["lib", "provider", "mkTackProvider"])
  [Nix.NListAnn _ modules] <- pure (bindings ("modules" :| []) provider)
  [Nix.NListAnn span' entries] <- pure $ concatMap moduleLists modules
  keys <- traverse literalKey entries
  pure (span', keys)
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
