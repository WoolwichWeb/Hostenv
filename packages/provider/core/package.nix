{ pkgs }:
pkgs.haskell.lib.dontHaddock (
  (import ../../../lib/haskell-packages.nix pkgs).callCabal2nix "hostenv-provider-core" ./. { }
)
