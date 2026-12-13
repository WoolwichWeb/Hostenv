{
  pkgs,
  # `src` would be filled from pkgs.src by callPackage.
  sourceRoot ? builtins.path {
    path = ./.;
    name = "hostenv-provider-service-src";
  },
  dependencyDocumentationEnabled ? true,
  haskellDeps ? [
    "aeson"
    "async"
    "bytestring"
    "containers"
    "cookie"
    "cryptonite"
    "filelock"
    "hnix"
    "http-client"
    "http-client-tls"
    "http-types"
    "lucid"
    "memory"
    "network"
    "network-uri"
    "postgresql-simple"
    "process"
    "servant"
    "servant-server"
    "temporary"
    "text"
    "time"
    "tls"
    "transformers"
    "typed-process"
    "unix"
    "wai"
    "warp"
  ],
}:
let
  ghc =
    ((import ../../lib/haskell-packages.nix pkgs).ghcWithPackages.override {
      installDocumentation = dependencyDocumentationEnabled;
    }) (p: map (name: p.${name}) haskellDeps);
  service = pkgs.writeShellScriptBin "hostenv-provider-service" ''
    exec ${ghc}/bin/runghc -i${sourceRoot} ${sourceRoot}/Main.hs "$@"
  '';
in
service.overrideAttrs (old: {
  passthru = (old.passthru or { }) // {
    src = sourceRoot;
    inherit haskellDeps ghc;
    dev = pkgs.callPackage ./dev.nix { inherit service; };
  };
})
