{ pkgs }:
pkgs.runCommand "provider-operation-fixture" {
  nativeBuildInputs = [
    ((import ../../../lib/haskell-packages.nix pkgs).ghcWithPackages (p: [
      (pkgs.callPackage ../package.nix { })
      p.aeson
      p.text
    ]))
  ];
} ''
  ghc -outputdir "$TMPDIR" -o "$out" ${./Spec.hs}
''
