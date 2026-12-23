{ inputs, lib, config, ... }:
let
  packagesFor = pkgs:
    pkgs.lib.filesystem.packagesFromDirectoryRecursive {
      inherit (pkgs) callPackage;
      directory = ../../packages;
    };
  tackPackage =
    system:
    let
      tack = inputs.hostenv.inputs.tack or inputs.tack;
    in
    tack.packages.${system}.default;
  providerEnabled = config.provider.enable;
in
{
  flake.lib.hostenv = { inherit packagesFor tackPackage; };

  perSystem = { pkgs, config, system, ... }:
    let
      tack = tackPackage system;
      service = (packagesFor pkgs).provider.service.override {
        dependencyDocumentationEnabled = config.documentation.haskell.dependencies.enable;
      };
    in
    lib.mkMerge [
      {
        packages.hostenv-provider-tack = tack;
      }
      (lib.mkIf (providerEnabled || !(inputs ? hostenv)) {
        apps.provider-cli = {
          type = "app";
          program = "${config.packages.provider-cli}/bin/hostenv";
          meta.description = "Hostenv provider CLI";
        };
      })
      (lib.mkIf (providerEnabled || (!(inputs ? hostenv) && pkgs.stdenv.hostPlatform.isLinux)) {
        packages.hostenv-provider-service = service;
      })
      (lib.mkIf (!(inputs ? hostenv)) {
        packages.provider-cli = (packagesFor pkgs).provider.cli.override {
          documentationEnabled = config.documentation.haskell.haddock.enable;
          providerTack = tack;
        };
      })
      (lib.mkIf (!(inputs ? hostenv) && pkgs.stdenv.hostPlatform.isLinux) {
        packages.hostenv-ui = (packagesFor pkgs).provider.ui;
        packages.hostenv-runtime = (packagesFor pkgs).server-runtime;
      })
    ];
}
