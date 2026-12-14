{ pkgs, documentationEnabled }:
let
  service = pkgs.callPackage ../../packages/hostenv-provider-service/package.nix { };
  inherit (service) src;
  haskellPackages = import ../../lib/haskell-packages.nix pkgs;
  rawServicePkg = haskellPackages.callCabal2nix "hostenv-provider-service" src { };
  servicePkg =
    if documentationEnabled then
      rawServicePkg
    else
      pkgs.haskell.lib.dontHaddock rawServicePkg;
  # Typecheck the runghc entry point with both ByteArray packages exposed.
  ghc = (service.override {
    dependencyDocumentationEnabled = documentationEnabled;
    haskellDeps = service.haskellDeps ++ [ "ram" ];
  }).ghc;
in
{
  hostenv-provider-service-build = servicePkg;
  hostenv-provider-service-tests = pkgs.runCommand "hostenv-provider-service-tests" { } ''
    set -euo pipefail
    ${ghc}/bin/ghc -fno-code -i${src} ${src}/Main.hs
    ${ghc}/bin/runghc -i${src} ${src}/Test.hs
    echo ok > $out
  '';
  provider-webhook-queue = pkgs.runCommand "provider-webhook-queue" ({
    nativeBuildInputs = with pkgs; [ curl git jq nodejs openssh openssl postgresql util-linux ];
  } // pkgs.lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
    PLAYWRIGHT_CORE = pkgs.playwright-driver;
    CHROMIUM = "${pkgs.playwright-driver.components.chromium-headless-shell}/chrome-headless-shell-linux64/chrome-headless-shell";
    FONTCONFIG_FILE = pkgs.makeFontsConf { fontDirectories = [ pkgs.dejavu_fonts ]; };
  }) ''
    bash ${src}/test-webhook-queue.sh ${servicePkg}/bin/hostenv-provider-service
    touch "$out"
  '';
}
