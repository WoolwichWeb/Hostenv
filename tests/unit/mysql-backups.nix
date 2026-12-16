{ pkgs, hostenv }:
let
  lib = pkgs.lib;
  support = import ../support { inherit pkgs lib; };
  asserts = support.asserts;
  mysqlModule = hostenv.lib.hostenv.modules.mysql;

  eval = support.evalWithBase {
    modules = [
      mysqlModule
      ({ ... }: {
        hostenv = {
          userName = "mysqltest";
          stateDir = "/state";
          runtimeRoot = "/run/hostenv";
          runtimeDir = "/run/hostenv/user/mysqltest";
        };
        services.mysql = {
          enable = true;
          user = "mysqltest";
          package = pkgs.mariadb;
          backups.enable = true;
        };
      })
    ];
  };

  scripts = eval.config.services.mysql.backups.scripts;
  ok = scripts.full != null && scripts.incremental != null && scripts.restore != null;

in
{
  mysql-migration-retry = pkgs.runCommand "mysql-migration-retry" { } ''
    set -eu
    restore_plan="$PWD/plan.json"
    restore_marker="$PWD/restored"
    restore_key=demo
    finish() {
      ${hostenv.lib.hostenv.mysql.finishMigration pkgs}
    }
    echo '{"snapshots":{"demo":"second","other":"third"}}' > "$restore_plan"
    cp "$restore_plan" original
    for previous in "" first; do
      printf '%s' "$previous" > "$restore_marker"
      if (finish); then
        echo "Activation accepted a new snapshot without restoring it." >&2
        exit 1
      fi
      cmp original "$restore_plan"
    done
    echo second > "$restore_marker"
    finish
    ${pkgs.jq}/bin/jq -e '.snapshots=={"other":"third"}' "$restore_plan"
    restore_key=other
    echo third > "$restore_marker"
    finish
    test ! -e "$restore_plan"
    finish
    touch "$out"
  '';

  mysql-backup-scripts = asserts.assertTrue "mysql-backup-scripts" ok
    "mysql backup scripts should be available when backups are enabled";
}
