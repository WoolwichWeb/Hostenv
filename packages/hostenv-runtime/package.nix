{ pkgs }:
let
  raw = (import ../../lib/haskell-packages.nix pkgs).callPackage ./generated.nix { };
in
pkgs.haskell.lib.justStaticExecutables (pkgs.haskell.lib.dontHaddock raw)
