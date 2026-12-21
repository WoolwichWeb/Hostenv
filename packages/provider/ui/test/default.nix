{ pkgs, documentationEnabled }:
let
  providerCliPackage = pkgs.callPackage ../../cli/package.nix { inherit documentationEnabled; };
  # The wrapper puts dig first on PATH. Use the same DNS responses as
  # the command-line generation checks inside the networkless sandbox.
  browserCli = providerCliPackage.override {
    dnsTools = pkgs.writeShellScriptBin "dig" ''exec "$TEST_DIR/bin/dig" "$@"'';
  };
  operations = import ../../operations/test/fixture.nix { inherit pkgs; };
in
{
  provider-cli-browser = pkgs.runCommand "provider-cli-browser" {
    nativeBuildInputs = providerCliPackage.runtimeInputs ++ [ pkgs.git pkgs.nix pkgs.nodejs ];
    PLAYWRIGHT_CORE = pkgs.playwright-driver;
    CHROMIUM = "${pkgs.playwright-driver.components.chromium-headless-shell}/chrome-headless-shell-linux64/chrome-headless-shell";
    FONTCONFIG_FILE = pkgs.makeFontsConf { fontDirectories = [ pkgs.dejavu_fonts ]; };
  } ''
    bash ${../../cli/test/test-generations.sh} ${browserCli}/bin/hostenv ${operations} --browser-only ${./test-browser.cjs}
    echo ok > "$out"
  '';
}
