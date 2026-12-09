{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}

module Hostenv.Provider.Migration.Flake (rewriteTemplate) where

import Control.Monad (guard)
import Data.Char (isSpace)
import Data.List (find, sortOn)
import Data.List.NonEmpty (NonEmpty(..))
import Data.Ord (Down(..))
import Data.Text (Text)
import qualified Data.Text as T
import Nix.Expr.Types (Binding(..), NKeyName(..), NSourcePos, SourcePos(..), toSourcePos, unPos)
import qualified Nix.Expr.Types.Annotated as Nix
import Nix.Parser (parseNixTextLoc)

rewriteTemplate :: Text -> Either Text Text
rewriteTemplate source =
  maybe (Left unsupported) Right $ do
    Nix.NSetAnn _ _ bindings <- either (const Nothing) Just (parseNixTextLoc source)
    NamedVar _ (Nix.Ann inputsSpan _) inputsStart <- findBinding "inputs" bindings
    NamedVar _ (Nix.NAbsAnn outputsSpan _ (Nix.NAppAnn _ _ moduleBody)) _ <- findBinding "outputs" bindings
    Nix.NSetAnn moduleSpan _ moduleBindings <- pure moduleBody
    let location (Nix.SrcSpan start end) = (offset start, offset end)
        offset = sourceOffset source
        (outputsStart, outputsEnd) = location outputsSpan
        (moduleStart, moduleEnd) = location moduleSpan
        header = slice outputsStart moduleStart source
    guard (T.filter (not . isSpace) header == "inputs@{flake-parts,hostenv,...}:flake-parts.lib.mkFlake{inheritinputs;}")
    inputsEnd <- endOfBinding (offset (Nix.getSpanEnd inputsSpan)) source
    let moduleText = slice moduleStart moduleEnd source
        body = applyEdits moduleText $ do
          NamedVar _ (Nix.NListAnn _ entries) _ <- maybe [] pure (findBinding "imports" moduleBindings)
          Nix.NSelectAnn span' Nothing (Nix.NSymAnn _ "hostenv") (StaticKey "flakeModules" :| [StaticKey "provider"]) <- entries
          let start = offset (Nix.getSpanBegin span') - moduleStart
              providerImport = "hostenv.flakeModules.provider"
          -- Hnix's selection span can extend through the next list item.
          guard (providerImport `T.isPrefixOf` T.drop start moduleText)
          pure (start, start + T.length providerImport, "")
        wrapper = T.unlines
          [ "{ self }:"
          , "    let pins = import ./.tack; in"
          , "    pins.hostenv.lib.provider.mkTackProvider {"
          , "      inherit self;"
          , "      tackDir = ./.tack;"
          , "      modules = ["
          , "        ({ inputs, ... }:"
          , "          let inherit (inputs) flake-parts hostenv; in"
          ] <> "          " <> body <> ")\n      ];\n    }"
    pure (applyEdits source [(offset inputsStart, inputsEnd, ""), (outputsStart, outputsEnd, wrapper)])
  where
    unsupported = "The flake does not have the outputs wrapper used by Hostenv's provider templates. Use --import-only and follow the manual migration in docs/provider-service-reference.md#migrate-manually."
    findBinding key = find (\binding -> case binding of
      NamedVar (StaticKey name :| []) _ _ -> name == key
      _ -> False)

-- Hnix positions count characters and use eight-column tab stops.
sourceOffset :: Text -> NSourcePos -> Int
sourceOffset text position =
  let SourcePos _ line column = toSourcePos position
      prefix = sum (map ((+ 1) . T.length) linesBefore)
      linesBefore = take (unPos line - 1) (T.splitOn "\n" text)
      rest = T.drop prefix text
      target = unPos column
      walk col count chars
        | col >= target = count
        | otherwise = case T.uncons chars of
            Nothing -> count
            Just (c, next) -> walk (if c == '\t' then col + 8 - (col - 1) `mod` 8 else col + 1) (count + 1) next
  in walk 1 prefix rest

endOfBinding :: Int -> Text -> Maybe Int
endOfBinding offset source = go (T.drop offset source)
  where
    go remaining = case T.uncons (T.dropWhile isSpace remaining) of
      Just (';', rest) -> Just (T.length source - T.length rest)
      Just ('#', rest) -> go (T.dropWhile (/= '\n') rest)
      Just ('/', rest) | Just comment <- T.stripPrefix "*" rest ->
        T.stripPrefix "*/" (snd (T.breakOn "*/" comment)) >>= go
      _ -> Nothing

slice :: Int -> Int -> Text -> Text
slice start end = T.take (end - start) . T.drop start

applyEdits :: Text -> [(Int, Int, Text)] -> Text
applyEdits source = foldl replace source . sortOn (Down . startAt)
  where
    startAt (start, _, _) = start
    replace text (start, end, replacement) = T.take start text <> replacement <> T.drop end text
