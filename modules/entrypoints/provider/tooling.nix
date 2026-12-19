{
  inputs,
  lib,
  config,
  ...
}:
let
  flakeParts = inputs.flake-parts.lib;
  cfg = config.provider;
  providerPlan = config.flake.lib.provider.plan;
  hostenvInputs = config.flake.lib.hostenvInputs;
  readYaml = config.flake.lib.hostenv.readYaml;
  packagesFor = config.flake.lib.hostenv.packagesFor;
  hostenvInput = hostenvInputs.requireInput {
    inherit inputs;
    name = "hostenv";
    context = "the provider tooling configuration";
  };
in
{
  options.perSystem = flakeParts.mkPerSystemOption (
    { lib, ... }: {
      options.provider.haskellDevPackages = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [
          "aeson"
          "aeson-pretty"
          "async"
          "containers"
          "text"
          "text-conversions"
          "bytestring"
          "hnix"
          "http-types"
          "network-uri"
          "optparse-applicative"
          "regex-tdfa"
          "temporary"
          "toml-parser"
          "turtle"
        ];
        description = "Haskell package names to include in the dev shell for provider tooling.";
      };

      options.provider.plannedEnvironments = lib.mkOption {
        type = lib.types.listOf lib.types.unspecified;
        internal = true;
      };

      options.provider.planPaths = lib.mkOption {
        type = lib.types.attrsOf lib.types.path;
        default = { };
        description = "Store paths for the outputs of provider planning.";
      };
    }
  );

  config = lib.mkIf cfg.enable {
    perSystem =
      {
        system,
        pkgs,
        config,
        ...
      }:
      let
        haskellPackages = import ../../../lib/haskell-packages.nix pkgs;
        providerHsDeps = p: map (name: p.${name}) config.provider.haskellDevPackages;
        providerGhc =
          (haskellPackages.ghcWithPackages.override {
            installDocumentation = config.documentation.haskell.dependencies.enable;
          })
            providerHsDeps;
        hostenvProviderCLI = (packagesFor pkgs).hostenv-provider.override {
          documentationEnabled = config.documentation.haskell.haddock.enable;
          providerTack = config.packages.hostenv-provider-tack;
        };
        hostenvProviderApp = {
          type = "app";
          program = "${hostenvProviderCLI}/bin/hostenv-provider";
          meta.description = "Hostenv provider CLI";
        };
        providerService = config.packages.hostenv-provider-service;

        # Extract secret names while generating the plan so node configuration
        # can resolve per-secret scope fallbacks without parsing YAML itself.
        sopsSecretKeys =
          let
            secretsPath = inputs.self + "/${cfg.secretsFile}";
            sopsKeys = if builtins.pathExists secretsPath then readYaml pkgs secretsPath else { };
          in
          pkgs.lib.mapAttrs (
            _: secrets: if builtins.isAttrs secrets then builtins.attrNames secrets else [ ]
          ) sopsKeys;

        providerGenerator = providerPlan {
          inputs = inputs // cfg.pinSource.projectInputs // { hostenv = hostenvInput; };
          lib = pkgs.lib;
          inherit pkgs system sopsSecretKeys;
          inherit (cfg)
            letsEncrypt deployPublicKeys deployUser nixSigning hostenvHostname
            nodeFor nodeSystems nodeStatus nodeAddresses nodeSshPorts nodeSshOpts
            nodeRemoteBuild nodeMagicRollback nodeAutoRollback nodeModules
            secretsFile cloudflare generatedFlake deploy serviceResolution cache
            pinSource;
        };
      in
      {
        packages.hostenv-provider = hostenvProviderCLI;
        packages.default = lib.mkDefault hostenvProviderCLI;
        apps.hostenv-provider = hostenvProviderApp;
        apps.default = lib.mkDefault hostenvProviderApp;
        apps.hostenv-provider-service = {
          type = "app";
          program = "${providerService}/bin/hostenv-provider-service";
          meta.description = "Hostenv provider service development app";
        };

        provider.plannedEnvironments = providerGenerator.environments;
        provider.planPaths = {
          inherit (providerGenerator) plan state flake;
        };

        # Add to dev packages for hostenv developers.
        hostenv.haskell.devPackages = lib.mkMerge [
          providerService.haskellDeps
          (lib.mkDefault ([ "haskell-language-server" ] ++ config.provider.haskellDevPackages))
        ];

        devshells.default = {
          devshell.packages = [
            hostenvProviderCLI
            config.packages.hostenv-provider-tack
            providerGhc
            providerService
            providerService.dev
            pkgs.sops
            pkgs.age
            pkgs.jq
            pkgs.bind
            pkgs.deploy-rs
            pkgs.postgresql
            haskellPackages.cabal-install
          ];
          env = [
            {
              name = "DEVSHELL_NO_MOTD";
              value = 1;
            }
            {
              name = "TACK_NIX_CONF_TOKENS";
              eval = "\${TACK_NIX_CONF_TOKENS-1}";
            }
          ];
        };
      };

    flake.lib.provider.planPaths = lib.genAttrs config.systems (
      system: config.allSystems.${system}.provider.planPaths
    );
  };
}
