{ pkgs, documentationEnabled }:
let
  service = pkgs.callPackage ../../packages/hostenv-provider-service/package.nix { };
  inherit (service) src;
  operations = import ../../packages/hostenv-provider-core/test/fixture.nix { inherit pkgs; };
  haskellPackages = import ../../lib/haskell-packages.nix pkgs;
  core = pkgs.callPackage ../../packages/hostenv-provider-core/package.nix { };
  ghc = (haskellPackages.ghcWithPackages.override {
    installDocumentation = documentationEnabled;
  }) (p: [ core p.ram ] ++ map (name: p.${name}) service.haskellDeps);
in
{
  hostenv-provider-core = core;
  hostenv-provider-service-build = service;
  hostenv-provider-service-tests = pkgs.runCommand "hostenv-provider-service-tests" { } ''
    set -euo pipefail
    ${ghc}/bin/ghc -fno-code -i${src} ${src}/Main.hs
    ${ghc}/bin/runghc -i${src} ${src}/Test.hs
    echo ok > $out
  '';
  provider-webhook-queue = pkgs.runCommand "provider-webhook-queue" ({
    nativeBuildInputs = with pkgs; [ curl git jq nodejs openssh openssl postgresql util-linux ];
  } // pkgs.lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
    PLAYWRIGHT_CORE = pkgs.playwright-driver;
    CHROMIUM = "${pkgs.playwright-driver.components.chromium-headless-shell}/chrome-headless-shell-linux64/chrome-headless-shell";
    FONTCONFIG_FILE = pkgs.makeFontsConf { fontDirectories = [ pkgs.dejavu_fonts ]; };
  }) ''
    set -eu
    for tool in ghc runghc hostenv-provider; do
      if command -v "$tool"; then
        echo "Remove $tool from the service test environment." >&2
        exit 1
      fi
    done
    # The process library closes each possible descriptor before starting
    # the evaluator. Under strace a million close calls can stall the fixture.
    limit=$(ulimit -Sn)
    if [ "$limit" = unlimited ] || [ "$limit" -gt 4096 ]; then ulimit -Sn 4096; fi
    ${pkgs.strace}/bin/strace -f --seccomp-bpf -e execve -s 512 -o trace bash ${src}/test-webhook-queue.sh ${service}/bin/hostenv-provider-service ${operations}
    grep -E 'execve\("${service}/bin/hostenv-provider-service".*"--worker"' trace
    if grep -E 'execve\("[^"]*/(ghc|runghc|hostenv-provider)"|#hostenv-provider"' trace; then
      echo "The service invoked a compiler or the provider CLI." >&2
      exit 1
    fi
    touch "$out"
  '';
}
