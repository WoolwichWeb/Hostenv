{ pkgs, makeHostenv, hostenv, documentationEnabled }:

# Fast/unit-style suites
(import ./restic.nix { inherit pkgs hostenv; })
  // (import ./deploy-rsync.nix { inherit pkgs makeHostenv; })
  // (import ./hostenv-assertions.nix { inherit pkgs makeHostenv; })
  // (import ./canonical-host.nix { inherit pkgs makeHostenv; })
  // (import ./cli-wrappers.nix { inherit pkgs makeHostenv; })
  // (import ./cli-command-names.nix { inherit pkgs makeHostenv; })
  // (import ./cli-flags.nix { inherit pkgs makeHostenv; })
  // (import ./cli-spinner.nix { inherit pkgs; })
  // (import ../../packages/provider/core/test { inherit pkgs documentationEnabled; })
  // (import ../../packages/provider/operations/test { inherit pkgs documentationEnabled; })
  // (import ../../packages/provider/cli/test { inherit pkgs documentationEnabled; })
  // (import ../../packages/provider/service/test { inherit pkgs hostenv documentationEnabled; })
  // (import ../../packages/provider/ui/test { inherit pkgs documentationEnabled; })
  // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux (import ../../packages/server-runtime/test {
    inherit pkgs;
    runtime = (hostenv.lib.hostenv.packagesFor pkgs).server-runtime;
  })
  // (import ./backups-repo-host.nix { inherit pkgs makeHostenv; })
  // (import ./mysql-backups.nix { inherit pkgs hostenv; })
  // (import ./mysql-programs.nix { inherit pkgs hostenv; })
  // (import ./drupal-composer-sources.nix { inherit pkgs hostenv; })
  // (import ./mysql-binlog-retention.nix { inherit pkgs hostenv; })
  // (import ./redis.nix { inherit pkgs hostenv; })
  // (import ./mysql-backups-dependency.nix { inherit pkgs makeHostenv; })
  // (import ./migrate-tags.nix { inherit pkgs makeHostenv; })
  // (import ./php-app-migrate.nix { inherit pkgs makeHostenv; })
  // (import ./required-secret-files.nix { inherit pkgs makeHostenv; })
  // (import ./packages.nix { inherit pkgs makeHostenv; })
  // (import ./openai-mcp-tunnel.nix { inherit pkgs makeHostenv; })
  // (import ./systemd-user-units.nix { inherit pkgs makeHostenv; })
