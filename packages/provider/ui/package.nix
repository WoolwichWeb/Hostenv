{ pkgs }:
let
  miso = builtins.getFlake "github:dmjio/miso/5e3d64c70251dace9eb5f78e1a49f3f4b448871a?narHash=sha256-RwGABvsgteX2qDOt%2FiGenYjLfH5d4nK%2F9P3kyP1AabE%3D";
  tools = import miso.inputs.nixpkgs {
    inherit (pkgs.stdenv.hostPlatform) system;
    overlays = [ miso.overlays.default ];
  };
  hs = tools.wasmPkgs.haskell.packages.ghc9141;
  core = hs.callCabal2nix "hostenv-provider-core" ../core { };
  app = hs.callCabal2nix "hostenv-ui" ./. {
    hostenv-provider-core = core;
    miso = hs.miso-aeson;
  };
  bundle = tools.wasmWebBundle {
    name = "hostenv-ui-wasm";
    drv = app;
    exeName = "hostenv-ui";
  };
  shim = pkgs.fetchurl {
    url = "https://registry.npmjs.org/@bjorn3/browser_wasi_shim/-/browser_wasi_shim-0.3.0.tgz";
    hash = "sha256-JByWcW2oRXnhBFRG9Pdvr2N7l7GYPtfp5ZC3Fmemwbc=";
  };
in
pkgs.runCommand "hostenv-ui" { nativeBuildInputs = [ pkgs.esbuild ]; } ''
  mkdir "$out"
  tar xf ${shim}
  cp ${bundle}/hostenv-ui.wasmexe/{hostenv-ui.wasm,ghc_wasm_jsffi.js} "$out"
  esbuild package/dist/index.js --bundle --format=esm --outfile="$out/wasi.js"
  cp ${./boot.js} "$out/boot.js"
  cp ${./projects.css} "$out/projects.css"
''
