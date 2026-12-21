{ pkgs, inputs }:
let
  lib = pkgs.lib;
  system = pkgs.stdenv.hostPlatform.system;
  expectedPlan = pkgs.writeText "provider-tooling-plan.json" "{}";
  expectedState = pkgs.writeText "provider-tooling-state.json" "{}";
  expectedFlake = pkgs.writeText "provider-tooling-flake.nix" "{}";
  projectRepo = {
    type = "git";
    url = "https://example.invalid/org/project.git";
  };
  providerCheckout = pkgs.linkFarm "provider-tooling-checkout" {
    "secrets/secrets.yaml" = pkgs.writeText "secrets.yaml" ''
      provider-test:
        backups_secret: fixture
    '';
    "flake.lock" = pkgs.writers.writeJSON "flake.lock" {
      root = "root";
      nodes.root.inputs.org__project = "project";
      nodes.project.original = projectRepo;
    };
  };

  keyPlan = {
    hostenvHostname = "hosting.example.test";
    deployUser = "deploy";
    cloudflare.enable = false;
    deploymentSettings = {
      nodeSystems = { one = system; two = system; };
      nodeModules = [ ];
      secretsFile = "secrets.yaml";
      sopsSecretKeys = { };
    };
    nodeConnections.one.hostname = "special.example.test";
    nodeConnections.two.sshOpts = [ "-p" "2202" ];
    environments.shop = {
      node = "one";
      uid = 1234;
      hostenv = { organisation = "example"; project = "shop"; userName = "shop"; };
    };
    nodes = lib.genAttrs [ "one" "two" ] (node: {
      provider.deployPublicKeys = [ ];
      users.users = lib.optionalAttrs (node == "one") { shop.uid = 1234; };
    });
  };
  keyProvider = (inputs.flake-parts.lib.mkFlake {
    inputs = inputs // {
      hostenv = inputs.self;
      self.outPath = pkgs.linkFarm "provider-key-check" {
        "generated/plan.json" = pkgs.writers.writeJSON "plan.json" keyPlan;
        "nodes/one/configuration.nix" = pkgs.writeText "one.nix" ''
          { inputs, ... }: { imports = [ inputs.parent.disko.nixosModules.disko ]; }
        '';
        "nodes/two/configuration.nix" = pkgs.writeText "two.nix" "{}";
      };
      example__shop = throw "Checking deployment keys tried to read the shop.";
    };
  } {
    imports = [ inputs.self.flakeModules.provider ];
    systems = [ system ];
    flake.disko.nixosModules.disko = { config, lib, ... }: {
      provider.deployPublicKeys = lib.mkIf
        (config.provider.plan.environments ? shop && config.users.users.shop.uid == 1234)
        (lib.mkForce [ "restricted key" ]);
    };
    provider = {
      hostenvHostname = "hosting.example.test";
      deployPublicKeys = [ "new key" ];
      nodeSystems = { one = system; two = system; };
      nodeFor.default = "one";
      nodeSshPorts.two = 2202;
      nodeAddresses.one = "special.example.test";
    };
  }).lib.provider;
  keys = keyProvider.deploymentKeys;
  deployment = keyProvider.deployOutputs (keyProvider.nodeSettings keyPlan // {
    inherit (inputs) nixpkgs deploy-rs;
    systems = [ system ];
    localSystem = system;
  });
  proposedKeys = deployment.lib.provider.deploymentKeys;

  evaluation = inputs.flake-parts.lib.evalFlakeModule {
    inputs = inputs // {
      self = inputs.self // { outPath = providerCheckout.outPath; };
      hostenv = inputs.self;
    };
  } {
    imports = [ inputs.self.flakeModules.provider ];
    systems = [ system ];
    provider = {
      hostenvHostname = "hosting.test";
      deployment.publisher = "service";
      secretsFile = "secrets/secrets.yaml";
    };

    flake.lib.provider = lib.mkForce (inputs.self.lib.provider // {
      plan = args:
        assert args.sopsSecretKeys == { "provider-test" = [ "backups_secret" ]; };
        assert args.pinSource.backend == "native";
        assert args.pinSource.projectSource "org__project" == projectRepo;
        {
          plan = expectedPlan;
          state = expectedState;
          flake = expectedFlake;
        };
    });
    perSystem = {
      provider.haskellDevPackages = lib.mkForce [ ];
      documentation.haskell = {
        dependencies.enable = false;
        haddock.enable = false;
      };
    };
  };
  perSystem = evaluation.config.allSystems.${system};
  providerPackage = perSystem.packages.provider-cli;
  tack = perSystem.packages.hostenv-provider-tack;
  tackEnv = lib.filter (entry: entry.name == "TACK_NIX_CONF_TOKENS") perSystem.devshells.default.env;
  defaultPackage = perSystem.packages.default;
  providerApp = perSystem.apps.provider-cli;
  defaultApp = perSystem.apps.default;
  toolingDerivations = [
    providerPackage
    defaultPackage
  ] ++ builtins.attrValues perSystem.provider.planPaths
    ++ perSystem.devshells.default.devshell.packages;
  toolingDerivationsEvaluate = lib.all
    (drv: lib.isDerivation drv && builtins.seq drv.drvPath true)
    toolingDerivations;
in
assert lib.assertMsg (
  keyProvider.deployment.publisher == "local"
  && evaluation.config.provider.deployment.publisher == "service"
) "The provider must deploy locally by default and honour its chosen publisher.";
assert lib.assertMsg (
  keys.nodes.one.provider.deployPublicKeys == [ "restricted key" ]
  && keys.nodes.two.provider.deployPublicKeys == [ "new key" ]
  && keys.nodeConnections.one.hostname == "special.example.test"
  && keys.nodeConnections.two.sshOpts == [ "-p" "2202" ]
) "Check the server key overrides and SSH destinations independently of private projects.";
assert lib.assertMsg (
  proposedKeys.nodes.one.provider.deployPublicKeys == [ "restricted key" ]
  && proposedKeys.nodes.two.provider.deployPublicKeys == [ ]
) "The proposed deployment must use the plan's own keys and apply each server's overrides.";
assert lib.assertMsg (
  perSystem.provider.planPaths.plan == expectedPlan
  && defaultPackage.outPath == providerPackage.outPath
  && defaultApp.program == providerApp.program
  && providerApp.program == "${providerPackage}/bin/hostenv"
  && builtins.elem providerPackage perSystem.devshells.default.devshell.packages
  && builtins.elem tack providerPackage.runtimeInputs
  && builtins.elem tack perSystem.devshells.default.devshell.packages
  && toolingDerivationsEvaluate
) "Provider tooling should evaluate its plan paths and include Tack in the CLI and development shell.";
pkgs.runCommand "provider-tooling-plan-paths-eval" { } ''
  enterProviderShell() {
    ${lib.concatMapStringsSep "\n" toString tackEnv}
    printenv TACK_NIX_CONF_TOKENS
  }
  unset TACK_NIX_CONF_TOKENS
  [[ $(enterProviderShell) == 1 ]] || {
    echo "The provider shell did not enable Nix credentials for Tack by default." >&2
    exit 1
  }
  export TACK_NIX_CONF_TOKENS=0
  [[ $(enterProviderShell) == 0 ]] || {
    echo "The provider shell overrode the operator's opt-out from Nix credentials for Tack." >&2
    exit 1
  }
  echo ok > "$out"
''
