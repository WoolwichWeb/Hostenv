{ tree }:
let
  root = builtins.getFlake ("path:" + tree);
  system = builtins.currentSystem;
  pkgs = root.inputs.nixpkgs.legacyPackages.${system};
  provider = root.outPath + "/packages/provider";
  haskell = import (root.outPath + "/lib/haskell-packages.nix") pkgs;
  service = pkgs.callPackage (provider + "/service/package.nix") { };
  core = pkgs.callPackage (provider + "/core/package.nix") { };
  operations = pkgs.callPackage (provider + "/operations/package.nix") { };
  compiler = (haskell.ghcWithPackages.override { installDocumentation = false; })
    (p: [ core operations p.ram ] ++ map (name: p.${name}) service.haskellDeps);
in
pkgs.runCommand "stage-4b-request" {
  nativeBuildInputs = [ compiler pkgs.postgresql pkgs.nodejs pkgs.git pkgs.jq ];
  UI = root.packages.${system}.hostenv-ui;
  PLAYWRIGHT_CORE = pkgs.playwright-driver;
  CHROMIUM = "${pkgs.playwright-driver.components.chromium-headless-shell}/chrome-headless-shell-linux64/chrome-headless-shell";
  FONTCONFIG_FILE = pkgs.makeFontsConf { fontDirectories = [ pkgs.dejavu_fonts ]; };
} ''
  set -euo pipefail
  export HOME="$TMPDIR"
  bash ${./.}/exercise.sh ${provider} | tee "$out"
''
