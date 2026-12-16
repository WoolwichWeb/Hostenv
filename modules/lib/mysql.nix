{ ... }:
{
  flake.lib.hostenv.mysql = {
    # Each application writes the snapshot ID only after restoring its data.
    # A previous restore or an existing database can cause activation to skip
    # that step. Keep any unprocessed snapshot in the plan for review.
    finishMigration = pkgs: ''
      if [ -f "$restore_plan" ]; then
        pending_snapshot="$(${pkgs.jq}/bin/jq -r --arg key "$restore_key" '.snapshots[$key] // empty' "$restore_plan")" || exit 1
        if [ -n "$pending_snapshot" ]; then
          if [ ! -s "$restore_marker" ] || [ "$(cat "$restore_marker")" != "$pending_snapshot" ]; then
            echo "Could not confirm the restore of $restore_key snapshot $pending_snapshot. Check the existing database and $restore_plan before retrying. See docs/provider-reference.md#moving-an-environment-to-another-node." >&2
            exit 1
          fi
          plan_tmp="$(mktemp "$restore_plan.XXXXXX")" || exit 1
          ${pkgs.jq}/bin/jq --arg key "$restore_key" 'del(.snapshots[$key]) | select(.snapshots | length > 0)' \
            "$restore_plan" > "$plan_tmp" || exit 1
          if [ -s "$plan_tmp" ]; then
            mv "$plan_tmp" "$restore_plan" || exit 1
          else
            rm -f "$restore_plan" "$plan_tmp" || exit 1
          fi
        fi
      fi
    '';

    mkPrograms =
      {
        lib,
        pkgs,
        package,
      }:
      let
        isMariaDB = lib.getName package == lib.getName pkgs.mariadb;
        program =
          mysqlName: mariadbName: lib.getExe' package (if isMariaDB then mariadbName else mysqlName);
      in
      {
        inherit isMariaDB;
        client = program "mysql" "mariadb";
        dump = program "mysqldump" "mariadb-dump";
        server = program "mysqld" "mariadbd";
        installDb = if isMariaDB then lib.getExe' package "mariadb-install-db" else null;
      };
  };
}
