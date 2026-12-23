#!/usr/bin/env bash
set -euo pipefail

# Run against a separate cluster so the race tests use real transactions.
schema=$1
tests=$(dirname "${BASH_SOURCE[0]}")
export PGHOST
PGHOST=$(mktemp -d "${TMPDIR:-/tmp}/hostenv-db.XXXXXX")
export PGDATABASE=postgres
initdb -D "$PGHOST/data" --no-locale -E UTF8 -A trust > "$PGHOST/init.log"
pg_ctl -D "$PGHOST/data" -l "$PGHOST/postgres.log" -o "-h '' -k $PGHOST" -w start
cleanup() {
  if ! pg_ctl -D "$PGHOST/data" -m fast -w stop; then
    cat "$PGHOST/postgres.log" >&2
    exit 1
  fi
  rm -rf "$PGHOST"
}
trap cleanup EXIT
db() { psql -XqAt -v ON_ERROR_STOP=1 "$@"; }
for file in "$schema"/001-*.sql; do db -1 -f "$file"; done
createdb submissions
for file in "$schema"/001-*.sql; do db -d submissions -1 -f "$file"; done
db -d submissions -f "$tests/requests.sql"
# Exercise the same four-schema data-only dump as a service handoff.
shared=(--schema=identity --schema=repository --schema=deployment --schema=handoff --no-owner --no-privileges)
pg_dump -d submissions "${shared[@]}" --data-only --format=custom -f "$PGHOST/shared"
pg_restore --data-only --no-owner --no-privileges -f "$PGHOST/restore.sql" "$PGHOST/shared"
createdb destination
for file in "$schema"/001-*.sql; do db -d destination -1 -f "$file"; done
db -d destination <<'SQL'
INSERT INTO local.schema_version VALUES(1);
INSERT INTO provider_handoff_destination(handoff_id,reviewed_commit) VALUES('move-1',repeat('a',40));
INSERT INTO provider_queue_state(state) VALUES('closed');
SQL
db -d destination -1 -c "SELECT local.restore_tables(true)" -f "$PGHOST/restore.sql" -c "SELECT local.restore_tables(false)"
[[ $(db -d destination -c "SELECT mode='paused' AND handoff.discrepancy('move-1') IS NULL AND NOT EXISTS(SELECT FROM local.worker_runs) AND NOT EXISTS(SELECT FROM local.transfer_credentials) FROM local.authority") == t ]] ||
  { echo 'The restored destination was active, had different records or gained local claims or credentials.' >&2; exit 1; }
for database in submissions destination; do
  db -d "$database" -f "$tests/compare-transfer.sql" > "$PGHOST/$database"
done
diff -u "$PGHOST/submissions" "$PGHOST/destination"
db -d submissions -c "UPDATE provider_handoff_source SET phase='published',staged=true; UPDATE provider_handoff_source SET phase='transferred'"
[[ $(db -d submissions -c "SELECT mode='retired' AND EXISTS(SELECT FROM local.transfer_credentials WHERE consumed_at IS NOT NULL) FROM local.authority") == t ]] ||
  { echo 'The old server retained its credential or failed to retire.' >&2; exit 1; }
db -d destination -c "UPDATE provider_handoff_destination SET receipt_received=true; UPDATE provider_handoff_destination SET owned=true; UPDATE provider_queue_state SET state='receiving'"
[[ $(db -d destination -c 'SELECT max(ownership_epoch) FROM handoff.receipts') == $(db -d submissions -c 'SELECT max(ownership_epoch) FROM handoff.receipts') ]] ||
  { echo 'The installations do not agree on the ownership number.' >&2; exit 1; }
db -d destination -c "UPDATE provider_handoff_destination SET retired=true; UPDATE provider_queue_state SET state='open'"
db -d destination -f "$tests/resumption.sql"
[[ $(db -d destination -c "SELECT deployment.transferred_pin(operation_id) FROM provider_request WHERE id='two'") == /nix/store/saved-hostenv-provider &&
   $(db -d destination -c "SELECT mode FROM local.authority") == active &&
   $(db -d destination -c "SELECT count(*) FROM deployment.claim_client() WHERE resuming") == 1 ]] ||
  { echo 'The new owner lost the published pin or failed to reclaim the initiating request.' >&2; exit 1; }
echo 'Snapshot, transfer and recovery checks passed.'
db -f "$tests/database.sql"
# The two sessions see the same eligible work. Keep the winner's lock
# until the second connection has tried to claim the operation.
db -c "BEGIN; SELECT deployment.claim(provider_id) FROM local.authority; SELECT pg_sleep(1); COMMIT" >"$PGHOST/first" &
first=$!
db -c "BEGIN; SELECT deployment.claim(provider_id) FROM local.authority; SELECT pg_sleep(1); COMMIT" >"$PGHOST/second" &
second=$!
wait "$first"
wait "$second"
[[ $(db -c 'SELECT count(*) FROM local.worker_runs WHERE stopped_at IS NULL') == 1 &&
   $(db -c "SELECT count(*) FROM deployment.attempts JOIN deployment.client_requests USING (provider_id,operation_id) WHERE public_request_id='eligible' AND finished_at IS NULL") == 1 ]] ||
  { echo "Expected exactly one claim of the highest priority eligible operation." >&2; exit 1; }
echo "Concurrent worker claims passed."
db -f "$tests/scheduling.sql"
[[ $(db -c "WITH next AS MATERIALIZED (SELECT deployment.claim(provider_id) AS id FROM local.authority) SELECT id IS NOT NULL FROM next") == t &&
   $(db -c "SELECT priority FROM deployment.operations o JOIN deployment.attempts a ON o.id=a.operation_id WHERE finished_at IS NULL") == 30 ]] ||
  { echo 'A new worker missed the released prerequisite or ignored the higher priority retry time.' >&2; exit 1; }
db -c "UPDATE local.authority SET mode='paused'"
[[ -z $(db -c 'SELECT deployment.claim(provider_id) FROM local.authority') ]] ||
  { echo 'A paused installation claimed another operation.' >&2; exit 1; }
db -c "UPDATE local.authority SET mode='active'"

# Two administrators approve the current path while another submits a
# review of the same repository at its former path.
db -c "INSERT INTO repository.repository_paths(repository_id,path,valid_from,valid_until)
  SELECT repository_id,'example/former',valid_from-interval '1 day',valid_from
  FROM repository.repository_paths WHERE path='example/shop'"
grant_read() {
  db -c "BEGIN; INSERT INTO repository.access_grants(provider_id,consumer_id,repository_id,approved_path_id,connection_id,capability,granted_by)
    SELECT c.provider_id,c.id,p.repository_id,p.id,k.id,'read',m.user_id FROM repository.consumers c
    JOIN identity.provider_memberships m USING(provider_id) CROSS JOIN identity.connections k CROSS JOIN repository.repository_paths p
    WHERE p.path='$1'; SELECT pg_sleep(0.4); COMMIT"
}
grant_read example/shop >"$PGHOST/a" 2>&1 &
first=$!
grant_read example/shop >"$PGHOST/b" 2>&1 &
second=$!
grant_read example/former >"$PGHOST/former" 2>&1 &
former=$!
if wait "$former" || ! grep -q 'current repository path' "$PGHOST/former"; then
  cat "$PGHOST/former" >&2
  echo 'Expected the historical path to be refused during concurrent approvals.' >&2
  exit 1
fi
wins=0
for pid in "$first" "$second"; do if wait "$pid"; then wins=$((wins+1)); fi; done
[[ $wins == 1 ]] && grep -q current_grant "$PGHOST/a" "$PGHOST/b" ||
  { cat "$PGHOST/a" "$PGHOST/b" >&2; echo 'Expected precisely one open grant.' >&2; exit 1; }
db <<'SQL'
SELECT repository_id AS repo FROM repository.repository_paths WHERE path='example/shop' \gset
UPDATE repository.repository_paths SET valid_until=clock_timestamp() WHERE repository_id=:'repo' AND valid_until IS NULL;
INSERT INTO repository.repository_paths(repository_id,path) VALUES(:'repo','example/moved');
INSERT INTO repository.repositories(issuer_id,external_repository_id) SELECT issuer_id,'41' FROM repository.repositories
  WHERE id=:'repo' RETURNING id AS replacement \gset
INSERT INTO repository.repository_paths(repository_id,path) VALUES(:'replacement','example/shop');
SQL
[[ $(db -c 'SELECT count(*),count(revoked_at) FROM repository.access_grants') == '1|1' ]] ||
  { echo 'A renamed repository or its replacement inherited the old grant.' >&2; exit 1; }
db -f "$tests/reporting.sql"
