{ pkgs, documentationEnabled }:
let
  library = pkgs.callPackage ../package.nix { };
  ghc = ((import ../../../../lib/haskell-packages.nix pkgs).ghcWithPackages.override {
    installDocumentation = documentationEnabled;
  }) (p: [ library p.aeson p.text p.async p.network ]);
  check = name: file: pkgs.runCommand name { } ''
    ${ghc}/bin/runghc ${file}
    touch "$out"
  '';
in
{
  hostenv-provider-operations = library;
  provider-cli-dns-observation-cache = check "provider-cli-dns-observation-cache" ./TestDnsObservationCache.hs;
  provider-cli-tls-readiness = check "provider-cli-tls-readiness" ./TestTlsReadiness.hs;
  provider-cli-deploy-verification = pkgs.runCommand "provider-cli-deploy-verification" {
    nativeBuildInputs = [ pkgs.curl ];
    __darwinAllowLocalNetworking = pkgs.stdenv.hostPlatform.isDarwin;
  } ''
    set -euo pipefail
    ${ghc}/bin/runghc ${./TestDeployVerification.hs}
    export CURL_HOME="$TMPDIR"
    printf '%s\n' location > "$CURL_HOME/.curlrc"
    ${ghc}/bin/runghc ${./TestDeployVerification.hs} loopback
    echo ok > "$out"
  '';
}
