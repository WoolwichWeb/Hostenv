{ pkgs, inputs }:
let
  lib = pkgs.lib;
  system = pkgs.stdenv.hostPlatform.system;

  downstreamInputs = {
    self = inputs.self;
    hostenv = inputs.self;
    inherit (inputs) nixpkgs flake-parts;
  };
  projectModules = [ {
    hostenv = {
      organisation = "test";
      project = "flake-api";
      hostenvHostname = "hosting.test";
      root = ./fixtures/flake-api;
    };
    environments.main = { enable = true; type = "production"; };
  } ];
  evaluation = inputs.flake-parts.lib.evalFlakeModule {
    inputs = downstreamInputs;
  } {
    imports = [
      inputs.self.flakeModules.project
      ./fixtures/flake-api/aspect.nix
    ];
    systems = [ system ];
    flake.modules.hostenv.api-fixture.apiFixture = [ "second" ];
    perSystem.hostenvProject.modules = projectModules;
  };
  outputs = evaluation.config.processedFlake;
  environment = evaluation.config.allSystems.${system}.hostenvProject.eval;
  fromExport = outputs.lib.hostenv.makeHostenv.${system} projectModules "main";
  exportedHostenv = lib.evalModules {
    class = "hostenv";
    modules = [ outputs.lib.hostenv.modules.api-fixture ];
  };
  exportedNixos = lib.evalModules {
    class = "nixos";
    modules = [ outputs.nixosModules.api-fixture ];
  };
  wrongClass = builtins.tryEval ((lib.evalModules {
    class = "nixos";
    modules = [ outputs.lib.hostenv.modules.api-fixture ];
  }).config.apiFixture);

  packages = inputs.self.lib.hostenv.packagesFor pkgs;
  providerOverrideSource = builtins.path {
    path = ../../packages/provider/cli;
    name = "hostenv-provider-override-source";
  };
  overriddenProvider = packages.provider.cli.override {
    sourceRoot = providerOverrideSource;
  };
  overriddenService = packages.provider.service.override {
    sourceRoot = ./fixtures/flake-api;
    haskellDeps = [ ];
    dependencyDocumentationEnabled = false;
  };
  serviceEnvironment = outputs.lib.hostenv.makeHostenv.${system} (projectModules ++ [ {
    services.hostenv-provider = {
      enable = true;
      repository = {
        url = "https://gitlab.com/example/provider.git";
        branch = "main";
        identity.host = "gitlab.com";
      };
      initialAdmin = { issuer = "https://gitlab.com"; username = "fixture-admin"; };
      package = overriddenService;
    };
  } ]) "main";
  moduleService = serviceEnvironment.config.services.hostenv-provider.package;
  names = [ "provider-cli" "hostenv-provider-service" "hostenv-runtime" "hostenv-ui" ];
  packageOutputsEvaluate = lib.all (name:
    lib.isDerivation inputs.self.packages.${system}.${name}
    && builtins.seq inputs.self.packages.${system}.${name}.drvPath true
  ) names;
  assertions = [
    { assertion = !(inputs.self ? modules) && !(inputs.self ? makeHostenv);
      message = "Hostenv must not expose the obsolete top-level outputs."; }
    { assertion = !(outputs ? modules) && !(outputs ? makeHostenv);
      message = "Downstream project outputs must also hide the internal registry."; }
    { assertion = inputs.self ? nixosModules && inputs.self.lib.hostenv ? modules;
      message = "Both public module classes must remain available."; }
    { assertion = lib.sort builtins.lessThan environment.config.apiFixture == [ "first" "second" ];
      message = "The default project evaluator must use locally composed modules."; }
    { assertion = lib.sort builtins.lessThan fromExport.config.apiFixture == [ "first" "second" ];
      message = "The public evaluator must retain downstream module contributions."; }
    { assertion = lib.sort builtins.lessThan exportedHostenv.config.apiFixture == [ "first" "second" ];
      message = "Exporting a Hostenv module must preserve merged definitions."; }
    { assertion = exportedNixos.config.apiFixture == [ "nixos" ] && !wrongClass.success;
      message = "Module exports must retain their class checks."; }
    { assertion = outputs.lib.hostenv.${system}.defaultEnvironment == "main"
        && outputs.lib.hostenv.${system}.environments.main.enable;
      message = "Project environment metadata must retain its existing public shape."; }
    { assertion = packageOutputsEvaluate;
      message = "All standalone software outputs must remain buildable derivations."; }
    { assertion = lib.all lib.isDerivation [
        packages.provider.cli
        packages.provider.core
        packages.provider.operations
        packages.provider.service
        packages.provider.ui
      ];
      message = "Check the five provider packages under packages/provider/ and their package.nix files."; }
    { assertion = packages.server-runtime.drvPath == inputs.self.packages.${system}.hostenv-runtime.drvPath;
      message = "The hostenv-runtime output must build the helpers from packages/server-runtime/."; }
    { assertion = inputs.self.apps.${system}.provider-cli.program
        == "${inputs.self.packages.${system}.provider-cli}/bin/hostenv";
      message = "The provider-cli app must run the packaged hostenv command."; }
    { assertion = packages.provider.cli.src == ../../packages/provider/cli
        && overriddenProvider.src == providerOverrideSource
        && overriddenService.src == ./fixtures/flake-api
        && overriddenService.haskellDeps == [ ];
      message = "Default sources must not resolve to pkgs.src; explicit source and dependency overrides must still work."; }
    { assertion = moduleService.drvPath == overriddenService.drvPath;
      message = "The provider service must use the package selected in its configuration."; }
  ];
  failures = map (item: item.message) (builtins.filter (item: !item.assertion) assertions);
in
assert lib.assertMsg (failures == [ ]) (lib.concatStringsSep "\n" failures);
pkgs.runCommand "hostenv-flake-api" { } ''
  set -euo pipefail
  ${moduleService}/bin/hostenv-provider-service > actual
  grep -Fx 'Hostenv package override fixture' actual
  touch "$out"
''
