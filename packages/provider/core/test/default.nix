{ pkgs, documentationEnabled }:
let
  library = pkgs.callPackage ../package.nix { };
  ghc = ((import ../../../../lib/haskell-packages.nix pkgs).ghcWithPackages.override {
    installDocumentation = documentationEnabled;
  }) (p: [ library p.aeson p.text ]);
  check = name: file: pkgs.runCommand name { } ''
    ${ghc}/bin/runghc ${file}
    touch "$out"
  '';
in
{
  hostenv-provider-core = library;
  provider-cli-signing-targets = check "provider-cli-signing-targets" ./TestSigningTargets.hs;
  provider-cli-dns-transition = check "provider-cli-dns-transition" ./TestDnsTransition.hs;
  provider-cli-dns-backoff = check "provider-cli-dns-backoff" ./TestDnsBackoff.hs;
  provider-cli-environment-state = check "provider-cli-environment-state" ./TestEnvironmentState.hs;
  provider-cli-migration-handoff = check "provider-cli-migration-handoff" ./TestMigrationHandoff.hs;
}
