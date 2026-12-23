{ pkgs, coreSource ? ../core }:
let
  miso = import ./miso.nix;
  tools = import miso.inputs.nixpkgs {
    inherit (pkgs.stdenv.hostPlatform) system;
    overlays = [ miso.overlays.default ];
  };
  hs = tools.wasmPkgs.haskell.packages.ghc9141;
  core = hs.callCabal2nix "hostenv-provider-core" coreSource { };
  app = hs.callCabal2nix "hostenv-ui" (pkgs.lib.fileset.toSource {
    root = ./.;
    fileset = pkgs.lib.fileset.unions [ ./Main.hs ./src ./views ./hostenv-ui.cabal ];
  }) {
    hostenv-provider-core = core;
    miso = hs.miso-aeson;
  };
  bundle = tools.wasmWebBundle {
    name = "hostenv-ui-wasm";
    drv = app;
    exeName = "hostenv-ui";
  };
  optimised = pkgs.runCommand "hostenv-ui.wasm" { } ''
    ${pkgs.binaryen}/bin/wasm-opt -Oz --strip-debug \
      ${bundle}/hostenv-ui.wasmexe/hostenv-ui.wasm -o "$out"
  '';
  shim = pkgs.fetchurl {
    url = "https://registry.npmjs.org/@bjorn3/browser_wasi_shim/-/browser_wasi_shim-0.3.0.tgz";
    hash = "sha256-JByWcW2oRXnhBFRG9Pdvr2N7l7GYPtfp5ZC3Fmemwbc=";
  };
in
pkgs.runCommand "hostenv-ui" {
  nativeBuildInputs = [ pkgs.esbuild pkgs.librsvg pkgs.jq ];
} ''
  mkdir "$out"
  tar xf ${shim}
  cp ${bundle}/hostenv-ui.wasmexe/ghc_wasm_jsffi.js .
  esbuild package/dist/index.js --bundle --format=esm --outfile=wasi.js
  cp ${./boot.js} boot.js
  esbuild boot.js --bundle --minify --format=esm --outfile=app.min.js
  publish() {
    local name="$(sha256sum "$1" | cut -d' ' -f1).$2"
    cp "$1" "$out/$name"
    gzip -9n < "$1" > "$out/$name.gz"
    echo "$name"
  }
  for size in 192 512; do
    rsvg-convert -w "$size" -h "$size" ${./icon.svg} > "$size.png"
  done
  cp ${./index.html} "$out/index.html"
  cp ${./sw.js} "$out/sw.js"
  jq -n --arg wasm "$(publish ${optimised} wasm)" --arg script "$(publish app.min.js js)" \
    --arg style "$(publish ${./projects.css} css)" --arg small "$(publish 192.png png)" \
    --arg large "$(publish 512.png png)" \
    '{protocol:1, wasm:$wasm,script:$script,style:$style,small:$small,large:$large}' > "$out/release.json"
''
