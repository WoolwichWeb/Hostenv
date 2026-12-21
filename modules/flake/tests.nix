{ inputs, lib, config, ... }:
let
  cfgTop = config;
in
{
  perSystem = { system, pkgs, ... }:
    lib.mkIf (!(inputs ? hostenv))
      (
        let
          makeHostenv = cfgTop.flake.lib.hostenv.makeHostenv.${system};
          envs = import ../../tests/environments.nix { inherit pkgs makeHostenv; };
          drupalRoot = import ../../tests/integration/drupal/source.nix { inherit pkgs; };
          handoffTest = renewTicket: import ../../tests/integration/provider-service-handoff-vm.nix {
            inherit pkgs renewTicket;
            inherit (inputs) deploy-rs;
            provider = (cfgTop.flake.lib.hostenv.packagesFor pkgs).provider.cli;
            service = (cfgTop.flake.lib.hostenv.packagesFor pkgs).provider.service;
            tack = cfgTop.flake.lib.hostenv.tackPackage system;
          };
          serviceEnv = import ../../tests/integration/systemd-services/environment.nix {
            inherit pkgs makeHostenv;
          };
        in
        {
          hostenvProject = {
            inherit makeHostenv;
            modules = [
              ../../tests/integration/drupal/hostenv.nix
              ({ ... }: {
                hostenv = {
                  organisation = "test";
                  project = "testproject";
                  hostenvHostname = "hosting.test";
                  root = drupalRoot;
                };
              })
            ];
            environmentName = "main";
          };

          checks = (import ../../tests {
            inherit pkgs envs makeHostenv inputs;
            documentationEnabled = false;
          }) // lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
            systemd-service-path = import ../../tests/integration/systemd-services/path-check.nix {
              inherit pkgs;
              env = serviceEnv;
            };
            postgresql-socket-permissions = import ../../tests/integration/systemd-services/postgresql-config.nix {
              inherit pkgs;
              env = serviceEnv;
            };
            endpoint-contracts = import ../../tests/integration/endpoints/contracts.nix {
              inherit pkgs makeHostenv;
            };
            private-network-contracts = import ../../tests/integration/private-network/contracts.nix {
              inherit pkgs makeHostenv;
            };
          };

          packages = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
            systemd-services-vm-test = import ../../tests/integration/systemd-services/vm-test.nix {
              inherit pkgs;
              env = serviceEnv;
              hostenvNixosModule = cfgTop.flake.modules.nixos.hostenv-top-level;
            };

            provider-acme-vm-test = import ../../tests/integration/provider-acme-vm.nix {
              inherit pkgs;
              inherit (inputs) deploy-rs;
              acmeModule = cfgTop.flake.modules.nixos.provider-acme;
              hostenvTopLevelModule = cfgTop.flake.modules.nixos.hostenv-top-level;
              guardAcmeActivation = cfgTop.flake.lib.provider.guardAcmeActivation;
            };

            drupal6-vm-test = import ../../tests/integration/drupal6/vm-test.nix {
              inherit pkgs;
              env = envs.drupal6;
              hostenvNixosModule = cfgTop.flake.modules.nixos.hostenv-top-level;
            };

            endpoints-vm-test = import ../../tests/integration/endpoints/vm-test.nix {
              inherit pkgs makeHostenv;
              hostenvNixosModule = cfgTop.flake.modules.nixos.hostenv-top-level;
            };

            gotenberg-vm-test = import ../../tests/integration/gotenberg/vm-test.nix {
              inherit pkgs;
              environments = [ envs.gotenbergA envs.gotenbergB envs.gotenbergWithoutNetworkNamespace ];
              hostenvNixosModule = cfgTop.flake.modules.nixos.hostenv-top-level;
            };

            laravel-syslog-vm-test = import ../../tests/integration/laravel/logging-vm-test.nix {
              inherit pkgs;
              env = envs.laravel11;
              hostenvNixosModule = cfgTop.flake.modules.nixos.hostenv-top-level;
            };

            # This is intentionally a package rather than a normal flake check:
            # it boots a controller plus two provider VMs and exercises the
            # destructive migration boundary through the real provider CLI.
            provider-migration-lifecycle-vm-test =
              import ../../tests/integration/provider-migration-vm.nix {
                inherit pkgs;
              };

            provider-tack-migration-vm-test = import ../../tests/integration/provider-tack-migration-vm.nix {
              inherit pkgs inputs;
              provider = (cfgTop.flake.lib.hostenv.packagesFor pkgs).provider.cli;
              service = (cfgTop.flake.lib.hostenv.packagesFor pkgs).provider.service;
              tack = cfgTop.flake.lib.hostenv.tackPackage system;
            };

            provider-service-handoff-vm-test = handoffTest false;
            provider-service-handoff-renewal-vm-test = handoffTest true;

            provider-independent-deploy-vm-test =
              import ../../tests/integration/provider-independent-deploy-vm.nix {
                inherit pkgs;
                inherit (inputs) deploy-rs;
                hostenvTopLevelModule = cfgTop.flake.modules.nixos.hostenv-top-level;
              };
          } // lib.optionalAttrs (system == "x86_64-linux") {
            provider-arm64-deploy-vm-test =
              import ../../tests/integration/provider-independent-deploy-vm.nix {
                inherit pkgs;
                inherit (inputs) deploy-rs;
                hostenvTopLevelModule = cfgTop.flake.modules.nixos.hostenv-top-level;
                targetPkgs = import inputs.nixpkgs { system = "aarch64-linux"; };
              };
          };
        }
      );
}
