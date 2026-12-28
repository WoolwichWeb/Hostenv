#!/usr/bin/env bash
# From the service directory, pass the database test executable and a
# new directory for PostgreSQL's query plans and the summary of each run.
set -euo pipefail
suite=$(realpath "$1")
mkdir "$2"
evidence=$(realpath "$2")
tests=$(realpath "$(dirname "$0")")
unset PGSERVICE PGHOSTADDR PGPORT PGUSER
export PGHOST PGDATABASE=postgres
PGHOST=$(mktemp -d -t hostenv-cost.XXXXXX)
export PGDATA=$PGHOST/data
cleanup() {
  if [[ -f "$PGDATA/postmaster.pid" ]]; then pg_ctl -m fast -w stop; fi
  rm -rf -- "$PGHOST"
}
trap cleanup EXIT
initdb --no-locale -E UTF8 -A trust > "$PGHOST/init.log"
cat >>"$PGDATA/postgresql.conf" <<'SETTINGS'
session_preload_libraries = 'auto_explain'
log_line_prefix = '%d %a '
log_min_duration_statement = 0
auto_explain.log_min_duration = 0
auto_explain.log_analyze = on
auto_explain.log_timing = off
auto_explain.log_buffers = on
auto_explain.log_nested_statements = on
SETTINGS
pg_ctl -l "$PGHOST/log" -o "-h '' -k $PGHOST" -w start
db() { psql -XqAt -v ON_ERROR_STOP=1 "$@"; }
createdb old
createdb current
git -C "$(git rev-parse --show-toplevel)" archive f39196f92960a9f35f528cba5c44c1505195e6c0:packages/provider/service/Hostenv/Provider/Database | tar -x -C "$PGHOST"
for file in "$PGHOST"/001-*.sql; do db -d old -1 -f "$file" > /dev/null; done
db -d old <<'SQL'
INSERT INTO local.schema_version(version) VALUES(1);
SELECT local.initialise('https://git.example.test/org/provider','main','git.example.test','node-a');
INSERT INTO users(gitlab_host,gitlab_user_id,name,username,role) VALUES ('git.example.test',1,'Operator','one','admin');
UPDATE local.authority SET mode='active';
INSERT INTO provider_worker(singleton) VALUES(true);
UPDATE provider_worker SET checked_at=now(),publisher='service',revision=repeat('a',40);
SQL
# Refusing the earlier release must leave its schema and records intact.
pg_dump --restrict-key=beforeSwitch -d old > "$PGHOST/before.sql"
PGDATABASE=old "$suite" incompatible
pg_dump --restrict-key=beforeSwitch -d old > "$PGHOST/after.sql"
cmp "$PGHOST/before.sql" "$PGHOST/after.sql"
PGDATABASE=current "$suite" install
db -d current -1 -f "$tests/fixture.sql"
for i in {1..20}; do
  db -d old -v key="cost-$i" -v num="$i" >> "$evidence/old.out" <<'SQL'
SET application_name='cost-submit';
SELECT deployment.submit(:'key',1,'https://git.example.test/org/provider','main',repeat('a',40),'{"tag":"Deploy","contents":[null,{"tag":"Environment","contents":["shop","node-a"]}]}',null);
SET application_name='cost-claim';
SELECT * FROM deployment.claim_client();
SELECT id AS run FROM provider_attempt WHERE request_id=:'key' \gset
SET application_name='cost-plan';
SELECT deployment.progress_event(:run,'{"tag":"DeploymentPlanned","contents":["/nix/store/provider",null,[{"serverName":"node-a","profileName":"shop"}]]}','["/nix/store/shop"]',null);
INSERT INTO provider_request_output(request,message) VALUES(:'key','Preparing to deploy /nix/store/provider');
SET application_name='cost-select';
SELECT deployment.progress_event(:run,'{"tag":"DeploymentStarted"}',null,:num);
INSERT INTO provider_request_output(request,message) VALUES(:'key','Selected the generation for deployment');
SET application_name='cost-activation';
SELECT deployment.progress_event(:run,'{"tag":"ActivationStarted","contents":{"serverName":"node-a","profileName":"shop"}}',null,null);
INSERT INTO provider_request_output(request,message) VALUES(:'key','Activating node-a.shop');
SET application_name='cost-activated';
SELECT deployment.progress_event(:run,'{"tag":"Activated","contents":{"serverName":"node-a","profileName":"shop"}}',null,null);
INSERT INTO provider_request_output(request,message) VALUES(:'key','Activated node-a.shop');
SET application_name='cost-verify';
SELECT deployment.progress_event(:run,'{"tag":"VerificationFinished","contents":[{"serverName":"node-a","profileName":"shop"},{"tag":"ChecksPassed"}]}',null,null);
INSERT INTO provider_request_output(request,message) VALUES(:'key','node-a.shop  Checks passed');
SET application_name='cost-confirm';
SELECT deployment.progress_event(:run,'{"tag":"TargetConfirmed","contents":{"serverName":"node-a","profileName":"shop"}}',null,null);
INSERT INTO provider_request_output(request,message) VALUES(:'key','Confirmed node-a.shop');
SET application_name='cost-finish';
UPDATE provider_request SET success=true,result='Done' WHERE id=:'key';
SET application_name='cost-follow';
SELECT sequence,message FROM provider_request_output WHERE request=:'key' ORDER BY sequence;
SELECT success,result FROM provider_request WHERE id=:'key';
SET application_name='cost-history';
SELECT sequence,event::text FROM provider_progress ORDER BY sequence;
SQL
done
PGDATABASE=current "$suite" measure
for database in old current; do
  counts=$(db -d "$database" -c 'SELECT (SELECT count(*) FROM deployment.progress),(SELECT count(*) FROM deployment.confirmations),(SELECT count(*) FROM deployment.request_results),(SELECT count(*) FROM deployment.messages)')
  [[ "$counts" == '120|20|20|120' ]] || { echo "$database recorded $counts. Expected 120 progress events, 20 confirmations 20 results and 120 messages." >&2; exit 1; }
  db -d "$database" -c "SELECT relname,pg_indexes_size(relid) FROM pg_stat_user_tables WHERE schemaname='deployment' ORDER BY relname" > "$evidence/$database.indexes"
done
db -d current > "$evidence/report-plans" <<'SQL'
ANALYZE;
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM deployment.eligible_operations LIMIT 1;
EXPLAIN (ANALYZE, BUFFERS) SELECT e.sequence_number,m.message FROM deployment.client_requests r
  JOIN deployment.events e USING(provider_id,operation_id)
  JOIN deployment.messages m ON (m.provider_id,m.event_id)=(e.provider_id,e.id)
  WHERE r.public_request_id='cost-20' AND e.sequence_number>2 ORDER BY e.sequence_number;
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM deployment.confirmed_profiles
  WHERE server_name='node-a' AND profile_name='shop';
SQL
pg_ctl -m fast -w stop
cp "$PGHOST/log" "$evidence/plans.log"
awk '$2 ~ /^cost-/ && $3 == "LOG:" && $4 == "duration:" && $7 == "statement:" && $8 != "SET" {
  key=$1 " " $2; calls[key]++; elapsed[key]+=$5
}
END {for (k in calls) print k,calls[k]/20,elapsed[k]/20}' "$evidence/plans.log" | sort > "$evidence/statements"
cat "$evidence/statements"
