# `src` would be filled from pkgs.src by callPackage, instead of using ./.
{
  pkgs,
  sourceRoot ? ./.,
  documentationEnabled ? false,
  providerTack ? null,
  dnsTools ? pkgs.bind.dnsutils,
}:
let
  cliSource = if sourceRoot == ./. then pkgs.lib.fileset.toSource {
    root = ./.;
    fileset = pkgs.lib.fileset.unions [ ./cli.hs ./hostenv-provider-cli.cabal ];
  } else sourceRoot;
  raw = (import ../../../lib/haskell-packages.nix pkgs).callCabal2nix "hostenv-provider-cli" cliSource {
    hostenv-provider-operations = pkgs.callPackage ../operations/package.nix { };
    hostenv-provider-core = pkgs.callPackage ../core/package.nix { };
  };
  unwrapped =
    if documentationEnabled then
      raw
    else
      pkgs.haskell.lib.dontHaddock raw;
  runtimeInputs = [
    pkgs.jq
    dnsTools
    (pkgs.callPackage ../service/package.nix { })
    pkgs.curl
  ] ++ pkgs.lib.optional (providerTack != null) providerTack;
  fallbackTools = [ pkgs.git ] ++ pkgs.lib.optional (providerTack != null) pkgs.nix;
in
pkgs.writeShellApplication {
  name = "hostenv";
  inherit runtimeInputs;
  text = ''
    set -euo pipefail
    export PATH="$PATH:${pkgs.lib.makeBinPath fallbackTools}"
    exec ${unwrapped}/bin/hostenv "$@"
  '';
  derivationArgs.passthru = {
    src = sourceRoot;
    inherit unwrapped runtimeInputs;
  };
}
