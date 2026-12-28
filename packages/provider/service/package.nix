{
  pkgs,
  # `src` would be filled from pkgs.src by callPackage.
  sourceRoot ? pkgs.lib.fileset.toSource {
    root = ./.;
    fileset = pkgs.lib.fileset.unions [
      ./hostenv-provider-service.cabal ./Main.hs ./Hostenv ./db ./test/Spec.hs ./test/test-database.sh ./test/database
    ];
  },
  ui ? pkgs.callPackage ../ui/package.nix { },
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
    "memory"
    "network"
    "network-uri"
    "postgresql-simple"
    "postgresql-libpq"
    "template-haskell"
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
    "uuid-types"
    "wai"
    "wai-websockets"
    "websockets"
    "wuss"
    "warp"
  ],
}:
let
  haskell = (import ../../../lib/haskell-packages.nix pkgs).override {
    overrides = _: _: {
      hostenv-provider-operations = pkgs.callPackage ../operations/package.nix { };
      hostenv-provider-core = pkgs.callPackage ../core/package.nix { };
    };
  };
  raw = haskell.callCabal2nix "hostenv-provider-service" sourceRoot { };
  prefetch = pkgs.callPackage ./prefetch.nix { };
  service = (pkgs.haskell.lib.justStaticExecutables raw).overrideAttrs (old: {
    preBuild = (old.preBuild or "") + ''
      bash test/database/check-source.sh Main.hs Hostenv
    '';
    # Compile the service serially so GHC links its modules in a consistent order.
    configureFlags = (old.configureFlags or [ ]) ++ [ "--ghc-option=-j1" ];
    nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ pkgs.makeWrapper ];
    nativeCheckInputs = (old.nativeCheckInputs or [ ]) ++ [ pkgs.postgresql ];
    postFixup = (old.postFixup or "") + ''
      wrapProgram "$out/bin/hostenv-provider-service" --prefix PATH : ${prefetch}/bin --set-default HOSTENV_UI ${ui}
    '';
  });
in
service.overrideAttrs (old: {
  passthru = (old.passthru or { }) // {
    src = sourceRoot;
    inherit haskellDeps;
    dev = pkgs.callPackage ./dev.nix { inherit service; };
  };
})
