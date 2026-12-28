#!/usr/bin/env bash
set -euo pipefail
suite=$1
tests=$(realpath "$(dirname "$0")/database")
unset PGSERVICE PGHOSTADDR PGPORT PGUSER
export PGHOST PGDATABASE=postgres
PGHOST=$(mktemp -d "${TMPDIR:-/tmp}/hostenv-ops.XXXXXX")
export PGDATA=$PGHOST/data
cleanup() {
  if [[ -f "$PGDATA/postmaster.pid" ]]; then
    pg_ctl -m fast -w stop || { cat "$PGHOST/log" >&2; exit 1; }
  fi
  rm -rf -- "$PGHOST"
}
trap cleanup EXIT
initdb --no-locale -E UTF8 -A trust > "$PGHOST/init.log"
pg_ctl -l "$PGHOST/log" -o "-h '' -k $PGHOST" -w start
db() { psql -XqAt -v ON_ERROR_STOP=1 "$@"; }
cd "$PGHOST"
createdb old
db -d old -c "CREATE SCHEMA local; CREATE TABLE local.schema_version(version integer); INSERT INTO local.schema_version VALUES(1)"
PGDATABASE=old "$suite" incompatible
[[ $(db -d old -c "SELECT version FROM local.schema_version") == 1 ]] || exit 1
createdb interrupted
db -d interrupted -c "CREATE SCHEMA handoff"
PGDATABASE=interrupted "$suite" failed-install
[[ $(db -d interrupted -c "SELECT to_regnamespace('identity') IS NULL") == t ]] || exit 1
createdb accounts
PGDATABASE=accounts timeout 45 "$suite" accounts
createdb priorities
PGDATABASE=priorities timeout 45 "$suite" install
db -d priorities -1 -f "$tests/fixture.sql"
PGDATABASE=priorities timeout 45 "$suite" priorities
# Observe real plan files and profile links. Only the Nix output lookup is stubbed.
createdb automatic
(
  export PGDATABASE=automatic
  timeout 45 "$suite" install
  db -1 -f "$tests/fixture.sql"
  createdb -T automatic retained
  mkdir automatic
  cd automatic
  mkdir -p bin generation/generated
  touch generation/state.json generation/generated/plan.json
  echo '"generated"' > generation/generated/entry-point.json
  ln -s "$PWD/generation" provider-plan-1-link
  ln -s provider-plan-1-link provider-plan
  printf '#!%s\n' "$BASH" >bin/nix
  cat >>bin/nix <<'NIX'
[[ $* == *"eval --raw "*".outPath" ]] || exit 1
echo /nix/store/fixture-automatic
NIX
  chmod +x bin/nix
  PATH="$PWD/bin:$PATH" timeout 60 "$suite" automatic
  cp -r generation move
  cp -r generation later
  PGDATABASE=retained PATH="$PWD/bin:$PATH" timeout 60 "$suite" retained "$tests/retained.sql"
)
timeout 45 "$suite" install
db -1 -f "$tests/fixture.sql"
timeout 45 "$suite" write
timeout 45 "$suite" read
timeout 120 "$suite" variants
db -f "$tests/relationships.sql"

# Restore into a new database, with intake and ownership paused before
# the data become visible. The owner must check the binding and epoch.
db -c "INSERT INTO local.webhook_queue_checkout(installation_id,checkout_path) VALUES('origin','/checkout')"
pg_dump -O -x -f backup.sql
createdb backup
db -d backup -1 -f backup.sql -c 'SELECT local.pause_restore()'
[[ $(db -d backup -c "SELECT state,mode FROM local.provider_queue_state CROSS JOIN local.authority") == 'closed|paused' ]] ||
  { echo "The backup resumed before ownership was checked." >&2; exit 1; }
inventory() {
  db -d "$1" -c "SELECT * FROM handoff.inventory() ORDER BY relation_name,key_digest" > "$1.rows"
}
inventory postgres
inventory backup
db -d backup -f "$tests/relationships.sql"
diff -u postgres.rows backup.rows
[[ $(db -d backup -c "SELECT local.resume_restore('origin','/checkout',2)") == f ]] ||
  { echo "The backup resumed with an incorrect ownership number." >&2; exit 1; }
before=$(db -d backup -c 'SELECT last_number FROM deployment.change_counters')
[[ $(db -d backup -c "SELECT local.resume_restore('origin','/checkout',1)") == t ]] ||
  { echo "The verified owner could not resume the backup." >&2; exit 1; }
[[ $(db -d backup -c 'SELECT last_number FROM deployment.change_counters') == $((before+1)) ]] ||
  { echo "Restoring the backup did not advance the counter exactly once." >&2; exit 1; }

PGDATABASE=backup timeout 45 "$suite" after-restore
db -1 -f "$tests/transfer.sql"
timeout 45 "$suite" export
createdb restored
PGDATABASE=restored "$suite" install
PGDATABASE=restored "$suite" reserve
db -d restored -c "ALTER TABLE identity.accounts ADD COLUMN unexpected text"
PGDATABASE=restored "$suite" mismatch
db -d restored -c 'ALTER TABLE identity.accounts DROP COLUMN unexpected'
# Exercise a lost reply with the original archive.
for attempt in 1 2; do PGDATABASE=restored timeout 45 "$suite" import; done
inventory postgres
inventory restored
diff -u postgres.rows restored.rows

pg_dump -O -x --schema=identity --schema=repository --schema=deployment --schema=handoff --data-only -Fc -f shared.dump
pg_restore --data-only -O -x -f shared.sql shared.dump
createdb destination
PGDATABASE=destination "$suite" install
db -d destination -c "INSERT INTO local.provider_handoff_destination(handoff_id,reviewed_commit) VALUES('copy',repeat('a',40));
  INSERT INTO local.provider_queue_state(state) VALUES('closed')"
restore() {
  db -d destination -1 -c "SELECT local.restore_tables(true)" -f shared.sql "$@" -c "SELECT local.restore_tables(false)"
}
if restore -c "UPDATE deployment.messages SET message='Changed during import'" >damage.log 2>&1 ||
    ! grep -q 'deployment.messages key .* differs' damage.log; then
  cat damage.log >&2
  echo "Expected the comparison to identify the changed message." >&2
  exit 1
fi
[[ $(db -d destination -c "SELECT NOT restored AND NOT EXISTS(SELECT FROM repository.providers) FROM local.provider_handoff_destination") == t ]] ||
  { echo "The failed import left a partial copy." >&2; exit 1; }
restore
inventory postgres
inventory destination
db -d destination -f "$tests/relationships.sql"
diff -u postgres.rows destination.rows
[[ $(db -d destination -c "SELECT mode FROM local.authority") == paused ]] ||
  { echo "The destination gained ownership during import." >&2; exit 1; }
timeout 45 "$suite" transfer
echo "Paused restore, ownership checks, rollback of a changed copy and data-only transfer passed."
if [[ -n ${HOSTENV_REPLAY_FIXTURE:-} ]]; then
  cp replies.json suffix.json "$HOSTENV_REPLAY_FIXTURE/"
fi
