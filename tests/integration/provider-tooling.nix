{ pkgs, inputs }:
let
  lib = pkgs.lib;
  system = pkgs.stdenv.hostPlatform.system;
  asserts = import ../support/assert.nix { inherit pkgs lib; };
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
  providerPackage = perSystem.packages.hostenv-provider;
  tack = perSystem.packages.hostenv-provider-tack;
  defaultPackage = perSystem.packages.default;
  providerApp = perSystem.apps.hostenv-provider;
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
asserts.assertTrue "provider-tooling-plan-paths-eval" (
  perSystem.provider.planPaths.plan == expectedPlan
  && defaultPackage.outPath == providerPackage.outPath
  && defaultApp.program == providerApp.program
  && builtins.elem tack providerPackage.runtimeInputs
  && builtins.elem tack perSystem.devshells.default.devshell.packages
  && toolingDerivationsEvaluate
) "provider tooling should evaluate its plan paths and include Tack in the CLI and development shell"
