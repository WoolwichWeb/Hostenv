{ pkgs, hostenv, documentationEnabled }:
let
  service = pkgs.callPackage ../package.nix { };
  inherit (service) src;
  prefetch = pkgs.callPackage ../prefetch.nix { };
  operations = import ../../operations/test/fixture.nix { inherit pkgs; };
  haskellPackages = import ../../../../lib/haskell-packages.nix pkgs;
  core = pkgs.callPackage ../../core/package.nix { };
  ghc = (haskellPackages.ghcWithPackages.override {
    installDocumentation = documentationEnabled;
  }) (p: [ core (pkgs.callPackage ../../operations/package.nix { }) p.ram ] ++ map (name: p.${name}) service.haskellDeps);
  client = pkgs.callPackage ../../ui/test/client.nix { };
  databaseCheck = pkgs.runCommand "provider-database" {
    nativeBuildInputs = [ ghc pkgs.postgresql ];
  } ''
    export HOME="$TMPDIR"
    cp -R ${src} service
    chmod -R u+w service
    cd service
    mkdir "$out"
    HOSTENV_REPLAY_FIXTURE="$out" bash test/database/boundary.sh \
      ${../../core/Hostenv} ${../../operations/Hostenv} ${../../cli/cli.hs}
  '';
  tests = ./.;
  serviceCheck = {
    name, script ? "test-${name}.sh", fixtures,
    standaloneWorker ? false, withOperations ? false, browser ? false
  }:
    let
      suite = pkgs.lib.fileset.toSource {
        root = tests;
        fileset = pkgs.lib.fileset.unions (map (file: tests + "/${file}") (
          [ script "fixture.sh" "ssh.sh" "service-fixture.sql" "permission-fixture.sql" ] ++ fixtures
        ));
      };
    in
    pkgs.runCommand "provider-${name}" ({
      HOSTENV_TEST_NIX = "${pkgs.nix}/bin/nix";
      nativeBuildInputs = with pkgs; [ client curl git jq nodejs openssh openssl postgresql util-linux ];
    } // pkgs.lib.optionalAttrs browser {
      PLAYWRIGHT_CORE = pkgs.playwright-driver;
      CHROMIUM = "${pkgs.playwright-driver.components.chromium-headless-shell}/chrome-headless-shell-linux64/chrome-headless-shell";
      FONTCONFIG_FILE = pkgs.makeFontsConf { fontDirectories = [ pkgs.dejavu_fonts ]; };
    }) ''
      set -eu
      for tool in ghc runghc hostenv; do
        if command -v "$tool"; then
          echo "Remove $tool from the service test environment." >&2
          exit 1
        fi
      done
      # Limit the descriptors the evaluator has to close under strace.
      limit=$(ulimit -Sn)
      if [ "$limit" = unlimited ] || [ "$limit" -gt 512 ]; then ulimit -Sn 512; fi
      ${pkgs.strace}/bin/strace -f --seccomp-bpf -e execve -s 512 -o trace \
        bash ${suite}/${script} ${service}/bin/hostenv-provider-service ${pkgs.lib.optionalString withOperations (toString operations)}
      ${pkgs.lib.optionalString standaloneWorker ''
        grep -E 'execve\("${service}/bin/hostenv-provider-service".*"--worker"' trace
      ''}
      if grep -E 'execve\("[^"]*/(ghc|runghc|hostenv)"|#provider-cli"' trace; then
        echo "The service invoked a compiler or the provider CLI." >&2
        exit 1
      fi
      touch "$out"
    '';
in
{
  hostenv-provider-service-build = service;
  provider-database = databaseCheck;
  provider-database-operations = pkgs.runCommand "provider-database-operations" {
    nativeBuildInputs = [ ghc pkgs.nodejs pkgs.git pkgs.jq ];
    PLAYWRIGHT_CORE = pkgs.playwright-driver;
    CHROMIUM = "${pkgs.playwright-driver.components.chromium-headless-shell}/chrome-headless-shell-linux64/chrome-headless-shell";
    FONTCONFIG_FILE = pkgs.makeFontsConf { fontDirectories = [ pkgs.dejavu_fonts ]; };
    UI = pkgs.callPackage ../../ui/package.nix { };
  } ''
    export HOME="$TMPDIR"
    cp ${databaseCheck}/*.json .
    bash ${./database/clients.sh} ${../../../../docs/proposals/evidence/stage-4b} \
      ${../../operations/Hostenv/Provider/Client.hs} ${../../cli/cli.hs}
    touch "$out"
  '';
  provider-project-inputs = pkgs.runCommand "provider-project-inputs" {
    nativeBuildInputs = [
      (hostenv.lib.hostenv.tackPackage pkgs.stdenv.hostPlatform.system)
      pkgs.git pkgs.nix pkgs.openssl pkgs.python3
    ];
  } ''
    set -eu
    export HOME=$PWD XDG_CACHE_HOME=$PWD/cache
    export NIX_STORE_DIR=$PWD/store
    export NIX_REMOTE="local?store=$PWD/store&real=$PWD/store&state=$PWD/state&log=$PWD/log"
    export NIX_CONFIG='extra-experimental-features = nix-command flakes
    flake-registry =
    access-tokens ='
    cat > ProjectInputs.hs <<'HS'
    {-# LANGUAGE OverloadedStrings, OverloadedRecordDot #-}
    import Control.Monad (forM_, unless, when)
    import Control.Monad.Trans.Except (runExceptT, throwE)
    import qualified Data.Map.Strict as Map
    import qualified Data.Text as T
    import Hostenv.Provider.Fetch
    import Hostenv.Provider.Sources
    import System.Environment (getArgs)
    import System.Exit (die)
    main = do
      [mode] <- getArgs
      result <- runExceptT $ do
        pins <- readInventory "."
        deps <- concat <$> mapM (\p -> projectInputs p Nothing) (filter isProjectSource pins)
        let uses = [(path r,Map.keys entries) | (r,entries) <- Map.toList (repositories deps)]
            expected | mode == "provider" = [("example/shop-data",[Provider])]
                     | mode `elem` ["local","override"] = []
                     | otherwise = [("example/shop-data",[Project "shop"])]
        unless (uses == expected) (throwE ("Unexpected project dependencies " <> T.pack (show deps)))
        when (mode `notElem` ["inspect","provider"]) $
          forM_ (filter (not . isProjectSource) pins <> deps) $ \p -> fetch p (Just "fixture")
      either (die . T.unpack) pure result
    HS
    ${ghc}/bin/ghc -o inputs ProjectInputs.hs
    tack init
    python3 ${./provider-project-inputs.py} ${prefetch}/bin/hostenv-prefetch
    touch "$out"
  '';
  hostenv-provider-service-tests = pkgs.runCommand "hostenv-provider-service-tests" { } ''
    set -euo pipefail
    test -x ${service}/bin/hostenv-provider-service
    test -s ${databaseCheck}/replies.json
    ${ghc}/bin/runghc -i${src} ${./Spec.hs}
    # Ask the packaged helper which credentials it would use, without
    # contacting a remote repository. The caller and system both disagree.
    mkdir -p bin system
    echo 'access-tokens = gitlab.example.test/fixture/site=OAuth2:SYSTEM gitlab.example.test=OAuth2:GLOBAL' > system/nix.conf
    cat >bin/hostenv-prefetch <<'SH'
    #!${pkgs.runtimeShell}
    set -eu
    export NIX_CONF_DIR="$testSystem"
    effective=$(${prefetch}/bin/hostenv-prefetch config show access-tokens)
    if [[ ''${effective// /} != gitlab.example.test/fixture/site=OAuth2:APPROVED ]]; then
      echo 'Nix did not select only the approved account.' >&2
      exit 1
    fi
    echo '{"hash":"fixture","locked":{"rev":"revision"},"storePath":"/fixture/site"}'
    SH
    substituteInPlace bin/hostenv-prefetch --replace-fail '$testSystem' "$PWD/system"
    chmod +x bin/hostenv-prefetch
    cat > TestFetch.hs <<'HS'
    {-# LANGUAGE OverloadedStrings #-}
    import Control.Monad.Trans.Except (runExceptT)
    import Hostenv.Provider.Fetch
    import Hostenv.Provider.Sources
    main = do
      Right repo <- pure (repository "gitlab.example.test" "fixture/site")
      let pin = Pin "site" "" GitLab repo Nothing True mempty (Just "revision") (Just "fixture") Nothing
      result <- runExceptT (fetch pin (Just "APPROVED"))
      either (fail . show) pure result
    HS
    PATH="$PWD/bin:$PATH" NIX_CONFIG='access-tokens = gitlab.example.test=OAuth2:USER' \
      NIX_USER_CONF_FILES="$PWD/system/nix.conf" ${ghc}/bin/runghc TestFetch.hs
    echo ok > $out
  '';
  provider-service-api = pkgs.runCommand "provider-service-api" {
    HOSTENV_TEST_CLI = "${(pkgs.callPackage ../../cli/package.nix { }).unwrapped}/bin/hostenv";
    PROXIES = import ./proxies.nix { inherit pkgs hostenv; };
    HOSTENV_TEST_NIX = "${pkgs.nix}/bin/nix";
    nativeBuildInputs = with pkgs; [ client curl git jq nodejs openssh openssl postgresql util-linux ];
    PLAYWRIGHT_CORE = pkgs.playwright-driver;
  } ''
    # Node raises its soft descriptor limit to the hard limit. Keep both
    # bounded for the worker it restarts between deployment steps.
    ulimit -n 512
    bash ${./.}/test-webhook-queue.sh ${service}/bin/hostenv-provider-service ${operations} --api-only
    env -u PROXIES bash ${./.}/test-webhook-queue.sh ${service}/bin/hostenv-provider-service ${operations} --requests-only
    touch "$out"
  '';
  provider-webhook-queue = serviceCheck {
    name = "webhook-queue";
    fixtures = [ "test-project-inputs.sh" ];
    standaloneWorker = true;
    withOperations = true;
  };
  provider-publication = serviceCheck {
    name = "publication";
    fixtures = [ "provider.sh" "worker.sh" "access.sh" "comparison.sh" "test-worker-status.sh" ];
    withOperations = true;
  };
  provider-handoff = serviceCheck {
    name = "handoff";
    fixtures = [ "provider.sh" "worker.sh" "access.sh" ];
    standaloneWorker = true;
  };
  provider-repository-access = serviceCheck {
    name = "repository-access";
    fixtures = [ "provider.sh" ];
    standaloneWorker = true;
  };
  provider-repository-status = serviceCheck {
    name = "repository-status";
    script = "test-deployment-access.sh";
    fixtures = [ "provider.sh" "access.sh" "comparison.sh" "test-repository-status.sh" ];
  };
} // pkgs.lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
  provider-service-pwa = pkgs.runCommand "provider-service-pwa" {
    HOSTENV_TEST_NIX = "${pkgs.nix}/bin/nix";
    HOSTENV_UI = pkgs.callPackage ../../ui/package.nix { };
    nativeBuildInputs = with pkgs; [ client curl git jq nodejs openssh openssl postgresql util-linux ];
    PLAYWRIGHT_CORE = pkgs.playwright-driver;
    CHROMIUM = "${pkgs.playwright-driver.components.chromium-headless-shell}/chrome-headless-shell-linux64/chrome-headless-shell";
    FONTCONFIG_FILE = pkgs.makeFontsConf { fontDirectories = [ pkgs.dejavu_fonts ]; };
  } ''
    ulimit -n 512
    bash ${./.}/test-webhook-queue.sh ${service}/bin/hostenv-provider-service ${operations} --pwa-only
    touch "$out"
  '';
  provider-service-migration = serviceCheck {
    name = "service-migration";
    fixtures = [ "provider.sh" "test-browser-setup.cjs" "browser-proxy.cjs" ];
    browser = true;
  };
  provider-service-browser = serviceCheck {
    name = "service-browser";
    fixtures = [ "provider.sh" "access.sh" "test-deployment-access.cjs" "test-browser-setup.cjs" "browser-proxy.cjs" ];
    browser = true;
  };
}
