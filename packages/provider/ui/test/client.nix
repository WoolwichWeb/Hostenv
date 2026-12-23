{ pkgs }:
let
  hs = import ../../../../lib/haskell-packages.nix pkgs;
  miso = pkgs.haskell.lib.dontCheck (hs.callCabal2nix "miso" (import ../miso.nix).outPath { });
  core = pkgs.callPackage ../../core/package.nix { };
  ghc = hs.ghcWithPackages (p: [ core miso p.network p.websockets p.aeson p.http-types ]);
in
pkgs.runCommand "hostenv-test-client" { } ''
  mkdir -p "$out/bin"
  ${ghc}/bin/ghc -XGHC2021 -XOverloadedStrings -XOverloadedRecordDot -XDuplicateRecordFields \
    -XLambdaCase -XNoFieldSelectors -XRecordWildCards -XDeriveAnyClass \
    -i${../views} -outputdir build -o "$out/bin/admin-client" ${./AdminClient.hs}
''
