{ pkgs }:
pkgs.runCommand "provider-operation-fixture" {
  nativeBuildInputs = [
    ((import ../../../../lib/haskell-packages.nix pkgs).ghcWithPackages (p: [
      (pkgs.callPackage ../package.nix { })
      (pkgs.callPackage ../../core/package.nix { })
      p.aeson
      p.async
      p.network
      p.text
    ]))
  ];
} ''
  ghc -i${./.} -outputdir "$TMPDIR" -o "$out" ${./.}/Spec.hs
''
