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
  haskell = (import ../../lib/haskell-packages.nix pkgs).override {
    overrides = _: _: {
      hostenv-provider-core = pkgs.callPackage ../hostenv-provider-core/package.nix { };
    };
  };
  raw = haskell.callCabal2nix "hostenv-provider-service" sourceRoot { };
  service = pkgs.haskell.lib.justStaticExecutables raw;
in
service.overrideAttrs (old: {
  passthru = (old.passthru or { }) // {
    src = sourceRoot;
    inherit haskellDeps;
    dev = pkgs.callPackage ./dev.nix { inherit service; };
  };
})
