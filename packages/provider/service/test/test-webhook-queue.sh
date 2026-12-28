#!/usr/bin/env bash
set -euo pipefail
tests=$(dirname "${BASH_SOURCE[0]}")
source "$tests/fixture.sh"
# A worker reconnecting after a database restart has to fetch the branch,
# check its publisher and prepare the project before the next activation.
wait_attempts=450
operations=$2

createdb -h "$scratch" hostenv_provider
db() { fixture_psql -X -qAt -h "$scratch" -d hostenv_provider -v ON_ERROR_STOP=1 "$@"; }
db -c "ALTER DATABASE hostenv_provider SET idle_in_transaction_session_timeout = '500ms'"

queue_empty() { [[ $(db -c 'SELECT count(*) FROM webhook_events') == 0 ]]; }
queued_for_retry() { [[ $(db -c 'SELECT count(*) FROM webhook_events WHERE available_at > now()') == 1 ]]; }
elapse_retry() { db -c 'SELECT fixture.elapse_retry(false)'; }
retry_projects() {
  [[ $(http --cookie hostenv_session=admin --data 'csrf=csrf&action=retry&scope=projects' http://localhost/ui/deployment) == 302 ]] ||
    fail "The administrator could not retry the project deployments after correcting their inputs or restoring access."
}
deployments() { [[ $(wc -l < "$scratch/deployments") == "$1" ]]; }

mkdir "$scratch/snapshot"
git -C "$scratch/repository" archive HEAD | tar -x -C "$scratch/snapshot"
jq --arg dir "$scratch" '.dataDir = ($dir + "/snapshot") |
  .listenSocket = ($dir + "/snapshot.sock")' "$scratch/config.json" > "$scratch/snapshot.json"
snapshot_status=0
timeout 10 "$service" --config "$scratch/snapshot.json" > "$scratch/snapshot.log" 2>&1 || snapshot_status=$?
if [[ $snapshot_status != 1 ]] || ! grep -Fq 'not a git repository' "$scratch/snapshot.log" || [[ -e "$scratch/snapshot.sock" ]]; then
  cat "$scratch/snapshot.log" >&2
  fail "Expected startup to reject an exported provider directory and ask for a Git clone."
fi

expect_startup_error "$scratch/absent.json" "$scratch/absent.json" "$scratch/config-error.log"
jq --arg path "$scratch/missing-oauth" '.gitlabOAuthSecretsFile = $path' "$scratch/config.json" > "$scratch/missing-oauth.json"
expect_startup_error "$scratch/missing-oauth.json" "$scratch/missing-oauth" "$scratch/oauth-error.log"
expect_startup_error "$scratch/missing-oauth.json" 'client_id and client_secret' "$scratch/worker-error.log" --worker
jq --arg path "$scratch/absent" '.dbUri = ("host=" + $path + " password=private-marker")' "$scratch/config.json" > "$scratch/no-db.json"
expect_startup_error "$scratch/no-db.json" 'PostgreSQL' "$scratch/database-error.log"

expect_startup_error "$scratch/config.json" 'missing generated/plan.json' "$scratch/missing-plan.log"
[[ ! -e "$scratch/service.sock" && ! -e "$checkout/state.json" ]] ||
  fail "Startup without a plan opened the socket or created empty reservations."

if [[ ${3:-} == --requests-only || ${3:-} == --pwa-only ]]; then
  source "$tests/ssh.sh"
  mkdir -p "$HOME/.ssh"
  printf '[backend.test]:2222 %s\n' "$(cut -d' ' -f1,2 "$scratch/offered-key.pub")" > "$HOME/.ssh/known_hosts"
  cp "$scratch/later-key.pub" "$scratch/pending-key.pub"
  jq '.serviceProfile = "main"' "$scratch/config.json" > "$scratch/requests.json"
  mv "$scratch/requests.json" "$scratch/config.json"
  jq --slurpfile cfg "$scratch/config.json" '.nodes.node2 = {} |
    .environments.main.providerServiceRepository = ($cfg[0].repository | {url,branch})' "$scratch/candidate-plan.json" > "$scratch/two-servers"
  mv "$scratch/two-servers" "$scratch/candidate-plan.json"
fi
if [[ ${3:-} == --pwa-only ]]; then
  jq '.nodes.node2 = {} | .environments.manual.node = "node2" |
    .environments.manual.deploymentVerification = {enforce:true,checks:[{request:{virtualHost:"manual.hosting.test"},constraints:[{rule:"maxHttpStatus",value:299}]}]}' \
    "$scratch/candidate-plan.json" > "$scratch/two-servers"
  mv "$scratch/two-servers" "$scratch/candidate-plan.json"
elif [[ ${3:-} == --api-only ]]; then
  jq '.nodes.node2 = {}' "$scratch/candidate-plan.json" > "$scratch/two-servers"
  mv "$scratch/two-servers" "$scratch/candidate-plan.json"
fi
cp "$scratch/candidate-plan.json" "$checkout/generated/plan.json"
expect_startup_error "$scratch/config.json" 'missing state.json' "$scratch/missing-state.log"
printf '%s\n' '{"main":{"userName":"main","uid":2000,"virtualHosts":["main.hosting.test"]},"retired":{"userName":"retired","uid":2100,"virtualHosts":["retired.test"]}}' > "$checkout/state.json"
save_fixture_plan "Save the fixture plan."

ln -s "$checkout" "$scratch/unsafe-credentials"
jq --arg dir "$scratch" '.gitCredentialsFile = ($dir + "/unsafe-credentials/git-credentials")' \
  "$scratch/config.json" > "$scratch/unsafe.json"
expect_startup_error "$scratch/unsafe.json" 'The Git credentials and Git configuration must be outside the provider checkout' "$scratch/unsafe.log"
[[ ! -e "$checkout/git-credentials" ]] || fail "Startup wrote credentials inside the checkout."

touch "$scratch/external-credentials"
ln -s "$scratch/external-credentials" "$checkout/credential-link"
jq --arg path "$checkout/credential-link" '.gitCredentialsFile = $path' \
  "$scratch/config.json" > "$scratch/linked-credentials.json"
expect_startup_error "$scratch/linked-credentials.json" 'The Git credentials and Git configuration must be outside the provider checkout' "$scratch/linked-credentials.log"
[[ -L "$checkout/credential-link" ]] || fail "Startup replaced the credential symlink inside the checkout."
unlink "$checkout/credential-link"

if [[ ${3:-} == --requests-only || ${3:-} == --pwa-only ]]; then
  # The interactive test restarts the worker while the WebSocket stays open.
  echo first > "$scratch/worker-generation"
  jq --arg path "$scratch/worker-generation" '.workerGenerationFile=$path' "$scratch/config.json" > "$scratch/external-worker.json"
  mv "$scratch/external-worker.json" "$scratch/config.json"
fi
start_service
install_fixtures db

expect_checkout_rejection() {
  local config=$1 state_dir=$2 log=$3 exit_status=0
  XDG_STATE_HOME="$state_dir" timeout 10 "$service" --config "$config" > "$log" 2>&1 || exit_status=$?
  if [[ $exit_status != 1 ]] || ! grep -Fq 'The webhook queue belongs to a different checkout' "$log"; then
    cat "$log" >&2
    fail "Expected the service to reject a checkout that does not own the webhook queue."
  fi
}

jq --arg dir "$scratch" '.dataDir = ($dir + "/different-checkout") |
  .listenSocket = ($dir + "/different.sock")' "$scratch/config.json" > "$scratch/different.json"
git clone --quiet "$scratch/repository" "$scratch/different-checkout"
git -C "$scratch/different-checkout" remote set-url origin "$fixture_remote"
expect_checkout_rejection "$scratch/different.json" "$XDG_STATE_HOME" "$scratch/different.log"
[[ ! -e "$scratch/different.sock" && ! -e "$scratch/different-checkout/gitconfig" ]] ||
  fail "The rejected service opened its socket or prepared its checkout."

git -C "$scratch/different-checkout" rm -qr .tack
expect_checkout_rejection "$scratch/different.json" "$XDG_STATE_HOME" "$scratch/different-native.log"
[[ ! -e "$scratch/different.sock" ]] || fail "The rejected native checkout opened the migration UI."

jq --arg dir "$scratch" '.listenSocket = ($dir + "/other-installation.sock")' \
  "$scratch/config.json" > "$scratch/other-installation.json"
expect_checkout_rejection "$scratch/other-installation.json" "$scratch/other-state" "$scratch/other-installation.log"

ln -s "$checkout" "$scratch/checkout-alias"
jq --arg dir "$scratch" '.dataDir = ($dir + "/checkout-alias") |
  .listenSocket = ($dir + "/peer.sock")' "$scratch/config.json" > "$scratch/peer.json"
"$service" --config "$scratch/peer.json" >> "$scratch/service.log" 2>&1 &
peer_pid=$!
wait_for peer_ready

retry_address="project-$(printf '%048d' 2)"
db -v fixture_host="$gitlab_host" <<'SQL'
SELECT fixture.add_project('acme','site','gitlab.test',1,'https://gitlab.test/acme/site','acme/site','acme__site','project-' || lpad('1',48,'0'));
SELECT fixture.add_project('manual','site','gitlab.test',2,'https://gitlab.test/manual/site','manual/site','manual__site','project-' || lpad('2',48,'0'));
SELECT fixture.add_hook(id,'db-token') FROM projects;
SELECT fixture.add_user(:'fixture_host',42,'admin','Admin','admin');
SELECT fixture.add_user(:'fixture_host',43,'user','User','user');
INSERT INTO identity.sessions(session_key,user_id,csrf_token,expires_at) SELECT username,person,'csrf',now()+interval '1 day' FROM users;
SQL

[[ $(http --cookie hostenv_session=admin http://localhost/ui) == 200 ]] || fail "An admin could not restore their session."
[[ $(http --cookie hostenv_session=user http://localhost/ui) == 403 ]] || fail "A regular user could open the admin page."

db -v fixture_host="$gitlab_host" <<'SQL'
SELECT fixture.add_project('fixture','original',:'fixture_host',700,'https://'||:'fixture_host'||'/fixture/original.git',
  'fixture/original','fixture__original','project-'||lpad('7',48,'0'));
SELECT fixture.add_hook(id,'original-secret') FROM projects WHERE repo_id=700;
WITH connected AS (
  INSERT INTO identity.connections(account_id) SELECT id FROM identity.accounts WHERE username='admin' RETURNING id
), period AS (INSERT INTO identity.connection_periods(connection_id) SELECT id FROM connected)
INSERT INTO identity.credentials(connection_id,access_token,scopes)
  SELECT id,identity.pgp_sym_encrypt('fixture-token',current_setting('hostenv.credential_key')),'api read_repository' FROM connected;
INSERT INTO repository.provider_git_account(provider_id,provider_url,user_id)
  SELECT provider_id,provider_url,id FROM repository.configuration CROSS JOIN fixture.users WHERE username='admin';
SQL
install_health_fixture() {
real_curl=$(command -v curl)
printf '#!%s\n' "$BASH" > "$scratch/bin/curl"
cat >> "$scratch/bin/curl" <<'MOCK'
if [[ "$*" == *health.test* ]]; then
  if [[ -e "$WEBHOOK_TEST_DIR/failed-check" ]]; then echo "Health fixture unavailable" >&2; exit 7; fi
  printf 'ready\n__HOSTENV_PROVIDER_HTTP_STATUS__:200\n'
else
  exec "$WEBHOOK_TEST_DIR/http-client" "$@"
fi
MOCK
ln -s "$real_curl" "$scratch/http-client"
chmod +x "$scratch/bin/curl"
}
route_query="SELECT flake_input, webhook_address, secret FROM projects JOIN webhooks ON project_id = projects.id WHERE repo_id = 700"
if [[ ${3:-} == --pwa-only ]]; then
  stop_peer
  stop_service
  # After the worker and web service start, make the first web restart
  # lose a deadlock. The sequence survives the transaction rollback.
  db <<'SQL'
CREATE SEQUENCE startup_attempt;
ALTER FUNCTION handoff.require_catalogue() RENAME TO check_tables;
CREATE FUNCTION handoff.require_catalogue() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF nextval('fixture.startup_attempt') = 3 THEN
    RAISE EXCEPTION 'Simulated deadlock during provider startup' USING ERRCODE = '40P01';
  END IF;
  PERFORM handoff.check_tables();
END $$;
SQL
  real_curl=$(command -v curl)
  printf '#!%s\n' "$BASH" > "$scratch/bin/curl"
  cat >> "$scratch/bin/curl" <<'SH'
if [[ "$*" == *manual.hosting.test* ]]; then
  touch "$WEBHOOK_TEST_DIR/verifying"
  while [[ -e "$WEBHOOK_TEST_DIR/hold-check" ]]; do sleep .1; done
  if [[ -e "$WEBHOOK_TEST_DIR/unhealthy" ]]; then
    printf 'down\n__HOSTENV_PROVIDER_HTTP_STATUS__:503\n'
  else
    printf 'ready\n__HOSTENV_PROVIDER_HTTP_STATUS__:200\n'
  fi
  exit
fi
exec "$REAL_CURL" "$@"
SH
  chmod +x "$scratch/bin/curl"
  export REAL_CURL=$real_curl
  node "$tests/test-provider-api.cjs" "$scratch" --pwa-only
  [[ $(db -c "SELECT last_value >= 4 FROM startup_attempt") == t ]] ||
    fail "The service did not retry database setup after the simulated deadlock."
  exit
fi
if [[ ${3:-} == --requests-only ]]; then
  # The checkout alias has been checked. Stop its web process before
  # the recovery test replaces the database used by the main service.
  stop_peer
  install_health_fixture
  PROVIDER_WEB_PID="$service_pid" node "$tests/test-provider-api.cjs" "$scratch" --requests-only
  exit
fi
if [[ ${3:-} == --api-only ]]; then
  if [[ -n ${PROXIES:-} ]]; then
    bash "$tests/test-proxies.sh" "$scratch"
  else
    node "$tests/test-provider-api.cjs" "$scratch"
  fi
  exit
fi
original_route=$(db -c "$route_query")
[[ $(http --cookie hostenv_session=admin --data 'csrf=csrf&repo_id=700&org=fixture&project=reserved' http://localhost/ui/add-project) == 500 ]] &&
  grep -Fq 'already registered as fixture__original' "$scratch/response" ||
  fail "The registration allowed a second name for the same GitLab repository."
[[ $(db -c "$route_query") == "$original_route" ]] ||
  fail "Rejecting a second name changed the existing webhook route."
[[ $(http --cookie hostenv_session=admin --data 'csrf=csrf&repo_id=700&org=fixture&project=original' http://localhost/ui/add-project) == 500 ]] &&
  grep -Fq 'Tack already uses fixture__original for another repository' "$scratch/response" ||
  fail "The registration did not reject the unrelated Tack pin."
[[ $(db -c "$route_query") == "$original_route" ]] ||
  fail "Rejecting a registration changed the existing webhook route."
db -c "UPDATE repository.projects SET retired_at=now() WHERE flake_input='fixture__original'"

# A migrated project is visible and can be registered using its actual pin.
[[ $(http --cookie hostenv_session=admin http://localhost/ui) == 200 ]] &&
  grep -Fq 'imported__alias' "$scratch/response" &&
  grep -Fq 'data-label="Automatic updates"><strong>Off</strong>' "$scratch/response" ||
  fail "The imported project was missing from the project list."
register_url=http://localhost/ui/register-project
[[ $(http --cookie hostenv_session=user "$register_url?pin=imported__alias") == 403 ]] ||
  fail "A regular user could open the registration confirmation."
[[ $(http --cookie hostenv_session=admin "$register_url?pin=imported__alias") == 200 ]] &&
  grep -Fq 'fixture/subgroup/imported' "$scratch/response" ||
  fail "The registration confirmation did not show the repository from Tack."
[[ $(db -c 'SELECT count(*) FROM projects WHERE repo_id = 701') == 0 ]] ||
  fail "Opening the confirmation page registered the project."
form="pin=imported__alias&host=$gitlab_host&repository=fixture/subgroup/imported"
[[ $(http --cookie hostenv_session=admin --data "$form" "$register_url") == 403 ]] ||
  fail "An unconfirmed request passed the CSRF check."
[[ $(http --cookie hostenv_session=admin --data "csrf=csrf&$form-changed" "$register_url") == 500 ]] ||
  fail "A stale confirmation could register a different repository."
jq '.environments.imported = {providerInput: "imported__alias", node: "node1", hostenv: {organisation: "acme", project: "imported"}}' \
  "$checkout/generated/plan.json" > "$scratch/imported-plan.json"
jq -f "$scratch/complete.jq" "$scratch/imported-plan.json" > "$checkout/generated/plan.json"
cp "$checkout/generated/plan.json" "$scratch/imported-plan.json"
save_fixture_plan "Save the imported project."
cp "$checkout/.tack/pins.toml" "$scratch/imported-manifest"
cp "$checkout/.tack/pins.lock.json" "$scratch/imported-lock"
[[ $(http --cookie hostenv_session=admin --data "csrf=csrf&$form" "$register_url") == 200 ]] ||
  fail "The imported project could not be registered."
[[ $(db -c 'SELECT org, project, flake_input, webhook_id FROM projects JOIN webhooks ON project_id = projects.id WHERE repo_id = 701') == 'acme|imported|imported__alias|801' ]] ||
  fail "Registration did not preserve the pin and plan identity or save the GitLab webhook."
cmp "$checkout/.tack/pins.toml" "$scratch/imported-manifest" &&
  cmp "$checkout/.tack/pins.lock.json" "$scratch/imported-lock" &&
  cmp "$checkout/generated/plan.json" "$scratch/imported-plan.json" ||
  fail "Registration changed the accepted plan or Tack pins."
touch "$scratch/private-imported"
[[ $(http --cookie hostenv_session=admin http://localhost/ui/repository-access) == 200 ]] ||
  fail "Could not refresh the imported repository's access status."
touch "$scratch/watch-probes"
[[ $(http --cookie hostenv_session=admin http://localhost/ui) == 200 ]] &&
  grep -Fq 'data-label="Automatic updates"><strong>Enabled</strong>' "$scratch/response" &&
  grep -Fq 'Updates will wait for read access' "$scratch/response" &&
  grep -Fq 'data-label="Hostenv read access">Available' "$scratch/response" &&
  grep -Fq 'data-label="Automatic updates"><strong>Off</strong>' "$scratch/response" &&
  ! grep -Fq 'imported__alias' "$scratch/response" &&
  [[ ! -s $scratch/observed-probes ]] ||
  fail "Projects did not distinguish read access from automatic updates on the registered and unregistered projects."
rm "$scratch/private-imported" "$scratch/watch-probes"

token_delivery 401 "$address" wrong-token
token_delivery 404 current-env db-token
token_delivery 404 project-missing db-token
delivery 415 "$address" -H 'Content-Type: text/plain' -H 'X-Gitlab-Token: db-token'
queue_empty || fail "An unauthenticated or unsupported request entered the queue."

touch "$scratch/hold"
signature=$(printf '%s' '{ "test": 1 }' | openssl dgst -sha256 -hmac db-token -hex)
delivery 202 "$address" -H 'Content-Type: application/json' -H "X-Hub-Signature-256: sha256=${signature##* }"
wait_for deployments 1
[[ $(http --cookie hostenv_session=admin http://localhost/ui/deployments) == 200 ]] &&
  ! grep -Fq 'Project acme/site is queued.' "$scratch/response" ||
  fail "The active project appeared a second time as queued."
[[ $(db -c "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND state = 'idle in transaction'") == 0 ]] ||
  fail "The worker held an open transaction during deployment."
token_delivery 202 "$address" db-token
token_delivery 202 "$address" db-token
[[ $(db -c 'SELECT generation FROM webhook_events') == 3 ]] || fail "Deliveries during deployment did not coalesce."
[[ $(http --cookie hostenv_session=admin http://localhost/ui/deployments) == 200 &&
   $(grep -oF 'Project acme/site is queued.' "$scratch/response" | wc -l) == 1 ]] ||
  fail "The deployment overview lost the newer pushes or counted them twice."
rm "$scratch/hold"
wait_for queue_empty
deployments 2 || fail "The worker should make one follow-up deployment."
stop_peer

touch "$scratch/hold"
token_delivery 202 "$address" db-token
wait_for deployments 3
pg_ctl -D "$scratch/db" -m fast -w restart -l "$scratch/postgres.log"
lock_status=0
flock -n -E 75 "$checkout/.hostenv-provider-service.lock" true || lock_status=$?
[[ $lock_status == 75 ]] || fail "The checkout became available to another writer after PostgreSQL restarted."

rm "$scratch/hold"
wait_for queue_empty
deployments 3 || fail "The worker repeated a completed deployment after PostgreSQL restarted."

# Leave PostgreSQL down long enough for the running worker to reconnect.
pg_ctl -D "$scratch/db" -m fast -w stop
wait_for grep -Fq 'Could not process a saved delivery. Could not connect to the provider database.' "$scratch/service.log"
if grep -Eq 'private-marker|libpq|dbname=hostenv_provider' "$scratch/service.log"; then
  fail "A worker connection failure exposed PostgreSQL connection details."
fi
pg_ctl -D "$scratch/db" -o "-h '' -k $scratch -c dynamic_shared_memory_type=mmap" -l "$scratch/postgres.log" -w start

touch "$scratch/fail"
delivery 202 "$retry_address" -H 'Content-Type: application/octet-stream' -H 'X-Gitlab-Token: db-token'
wait_for queued_for_retry
stop_service
[[ $(db -c "SELECT count(*) FROM webhook_events JOIN projects ON projects.id = webhook_events.project_id WHERE projects.repo_id = 2") == 1 ]] ||
  fail "The failed delivery did not survive shutdown."
rm "$scratch/fail"
elapse_retry
start_service
wait_for queue_empty
deployments 5 || fail "The worker did not retry the saved delivery after restart."
credential_file="$scratch/private files/git-credentials"
[[ $(stat -c %a "$credential_file") == 600 && $(stat -c %a "$credential_file.config") == 600 && ! -e "$checkout/git-credentials" ]] ||
  fail "The generated Git credentials were missing, exposed or inside the checkout."
[[ ! -s "$credential_file" && ! -s "$credential_file.config" ]] ||
  fail "The service left a project credential available to evaluation."

# The baseline is valid. Only the newly updated project fails.
cp "$checkout/.tack/pins.lock.json" "$scratch/before-update.lock"
cp "$scratch/lock-content" "$scratch/valid-contents"
jq '.narHash = "invalid-content-hash"' "$scratch/valid-contents" > "$scratch/lock-content"
token_delivery 202 "$retry_address" db-token
wait_for queued_for_retry
[[ $(db -c "SELECT available_at='infinity' AND NOT waiting_for_access AND failure_details LIKE '%pins.lock.json%manual__site%' FROM webhook_events") == t ]] ||
  fail "A malformed project hash should identify the affected lock and wait for correction."
db -c "UPDATE webhook_events SET failure='A pin changed.'"
[[ $(http --cookie hostenv_session=admin http://localhost/ui/deployments) == 200 ]] &&
  grep -Fq 'Correct the provider pin' "$scratch/response" ||
  fail "The pin correction action depended on the wording of the deployment status."
cp "$scratch/valid-contents" "$scratch/lock-content"
touch "$scratch/tack-limited"
retry_projects
wait_for queued_for_retry
[[ $(db -c "SELECT isfinite(available_at) AND NOT waiting_for_access AND
     failure LIKE '%rate limited: GitLab%tack: 1 pin(s) failed to update%' FROM webhook_events") == t ]] ||
  fail "The worker missed Tack's rate limit on stdout, discarded stderr or failed to schedule a retry."
rm "$scratch/tack-limited"
touch "$scratch/tack-auth"
retry_projects
wait_for queued_for_retry
[[ $(db -c "SELECT available_at='infinity' AND waiting_for_access AND failure_details LIKE '%auth: GitLab refused access%' FROM webhook_events") == t ]] ||
  fail "Tack's archive authentication error did not hold the delivery for repository access."
rm "$scratch/tack-auth"
for code in 403 503; do
  echo "$code" > "$scratch/after-update"
  if [[ $code == 403 ]]; then
    token_delivery 202 "$retry_address" db-token
  else
    retry_projects
  fi
  wait_for queued_for_retry
  [[ $(db -c "SELECT failure LIKE '%HTTP error $code%' OR failure_details LIKE '%HTTP error $code%' FROM webhook_events") == t ]] ||
    fail "The failed project update omitted HTTP error $code."
  if [[ $code == 403 ]]; then
    [[ $(db -c "SELECT available_at='infinity' AND waiting_for_access AND access_scope IS NOT NULL FROM webhook_events") == t ]] ||
      fail "The worker should wait for access to the updated project."
    db -c "UPDATE webhook_events SET failure='Access blocked.'"
    [[ $(http --cookie hostenv_session=admin http://localhost/ui/deployments) == 200 ]] &&
      grep -Fq "scope=$(db -c 'SELECT access_scope FROM webhook_events')&deployments" "$scratch/response" ||
      fail "The repository access action depended on the wording of the deployment status."
  else
    [[ $(db -c 'SELECT isfinite(available_at) AND NOT waiting_for_access AND access_scope IS NULL FROM webhook_events') == t ]] ||
      fail "The updated project's temporary outage needs a timed retry."
  fi
  rm "$scratch/post-update-status"
done
cmp "$scratch/before-update.lock" "$checkout/.tack/pins.lock.json" && deployments 5 ||
  fail "A rejected update published new pins or reached activation."
retry_projects
wait_for queue_empty

# An external deployment failure (including status 3) never widens scope.
touch "$scratch/fail"
: > "$scratch/activated"
token_delivery 202 "$address" db-token
wait_for queued_for_retry
[[ $(cat "$scratch/activated") == '"node1"."main"' ]] ||
  fail "The failed profile request ran another deployment."
rm "$scratch/fail"
# A second push advances the event while the published revision still
# needs deployment. Pause the old revision without losing either push.
token_delivery 202 "$address" db-token
touch "$scratch/deny-private-pin"
before_block=$(wc -l < "$scratch/deployments")
retry_projects
wait_for queued_for_retry
[[ $(db -c "SELECT e.available_at='infinity' AND e.waiting_for_access AND e.generation>p.generation AND p.deploy_commit IS NOT NULL FROM webhook_events e JOIN provider_publication p ON p.event_id=e.id") == t ]] ||
  fail "A denied published revision did not pause with the newer delivery queued."
blocked_scope=$(db -c 'SELECT access_scope FROM webhook_events')
[[ -n $blocked_scope && $(http --cookie hostenv_session=admin http://localhost/ui/deployments) == 200 ]] &&
  grep -Fq "/repository-access?branch&scope=$blocked_scope" "$scratch/response" ||
  fail "The deployment status did not link to the affected repository use."
[[ $(http --cookie hostenv_session=admin "http://localhost/ui/repository-access?branch&scope=$blocked_scope") == 200 ]] &&
  grep -Fq 'fixture/acme__site' "$scratch/response" &&
  grep -Fq 'Deployments may start automatically' "$scratch/response" &&
  grep -Fq 'Allow read access to acme__site' "$scratch/response" &&
  ! grep -Fq 'fixture/manual__site' "$scratch/response" ||
  fail "The deployment link opened an unrelated use or lost the blocked project."
denied_attempts=$(db -c 'SELECT count(*) FROM provider_attempt')
sleep 2
[[ $(db -c 'SELECT count(*) FROM provider_attempt') == "$denied_attempts" ]] && deployments "$before_block" ||
  fail "The worker kept retrying a published revision while waiting for permission."
rm "$scratch/deny-private-pin"
touch "$scratch/bad-download-hash"
retry_projects
wait_for queued_for_retry
[[ $(db -c "SELECT e.available_at='infinity' AND NOT e.waiting_for_access AND e.access_scope IS NULL AND e.failure_details LIKE '%content hash%' AND e.generation>p.generation FROM webhook_events e JOIN provider_publication p ON p.event_id=e.id") == t ]] &&
  deployments "$before_block" ||
  fail "A published source with an incorrect hash did not wait for correction with both deliveries intact."
rm "$scratch/bad-download-hash"
retry_projects
wait_for queue_empty
deployments "$((before_block + 2))" ||
  fail "The worker did not finish the published deployment and process the newer push."

# Refuse the completion write after the worker has confirmed activation.
# A retry may retire the saved delivery without running the activation again.
db -c "ALTER TABLE deployment.attempt_inputs ADD CONSTRAINT refuse_completion CHECK(delivery_result IS NULL) NOT VALID"
: > "$scratch/activated"
token_delivery 202 "$address" db-token
wait_for grep -Fq 'Complete automatic deployment failed (23514)' "$scratch/service.log"
[[ $(cat "$scratch/activated") == '"node1"."main"' &&
   $(db -c 'SELECT count(*) FROM local.worker_runs WHERE stopped_at IS NULL') == 1 ]] ||
  fail "The rejected completion did not keep the activated delivery and its open claim."
touch "$scratch/installed"
db -c "ALTER TABLE deployment.attempt_inputs DROP CONSTRAINT refuse_completion"
wait_for queue_empty
rm "$scratch/installed"
[[ $(cat "$scratch/activated") == '"node1"."main"' ]] ||
  fail "The worker repeated an activation after PostgreSQL refused the delivery result."

source "$tests/test-project-inputs.sh"
cp "$checkout/.tack/pins.lock.json" "$scratch/accepted.lock"
touch "$scratch/missing-input"
: > "$scratch/nix.log"
token_delivery 202 "$address" db-token
wait_for queue_empty
grep -Fq 'Project acme__site is missing from the Tack projects group' "$scratch/service.log" ||
  fail "The worker did not report the missing project input."
! grep -Fq "#deploy-rs" "$scratch/nix.log" ||
  fail "The worker continued planning or deploying after finding that the project input was missing."
cmp "$scratch/accepted.lock" "$checkout/.tack/pins.lock.json" || fail "The worker published a lock for a missing project input."
# A later project must not displace a failure that occurred before publication.
touch "$scratch/plan-failure"
token_delivery 202 "$retry_address" db-token
wait_for queued_for_retry
token_delivery 202 "$address" db-token
other_project_finished() {
  [[ $(db -c "SELECT status LIKE 'Project acme/site%' FROM provider_project_deployment") == t &&
     $(db -c 'SELECT count(*) FROM webhook_events') == 1 ]]
}
wait_for other_project_finished
[[ $(http --cookie hostenv_session=admin http://localhost/ui/deployments) == 200 ]] &&
  grep -Fq 'Could not read the manual project in the fixture.' "$scratch/response" &&
  grep -Fq 'Retry deployment' "$scratch/response" ||
  fail "A later project hid the pending planning failure or its retry action."
[[ $(http --cookie hostenv_session=admin 'http://localhost/ui/deployments?retry') == 200 ]] &&
  grep -Fq 'name="scope" value="projects"' "$scratch/response" &&
  grep -Fq 'Back without changes' "$scratch/response" &&
  ! grep -Fq 'setup-provider-webhook' "$scratch/response" &&
  [[ $(http --cookie hostenv_session=admin --data 'csrf=csrf&action=retry' http://localhost/ui/deployment) == 400 ]] &&
  [[ $(http --cookie hostenv_session=admin --data 'csrf=csrf&action=retry&scope=projects&scope=provider' http://localhost/ui/deployment) == 400 ]] &&
  [[ $(http --cookie hostenv_session=admin --data 'csrf=csrf&action=retry&scope=provider' http://localhost/ui/deployment) == 409 ]] &&
  queued_for_retry ||
  fail "Reviewing a project retry or submitting an obsolete provider retry changed the project queue."
rm "$scratch/plan-failure"
[[ $(http --cookie hostenv_session=admin --data 'csrf=csrf&action=retry&scope=projects' http://localhost/ui/deployment) == 302 ]] ||
  fail "The administrator could not retry the earlier project failure."
wait_for queue_empty

rm "$scratch/missing-input"

# Both projects use one library. Only the first project can evaluate it.
db <<'SQL'
INSERT INTO repository.subscriptions(provider_id,webhook_id,consumer_id,event_type,ref,purpose,automatic)
 SELECT a.provider_id,a.webhook_id,b.consumer_id,'push','*','project',true
 FROM repository.subscriptions a CROSS JOIN repository.subscriptions b
 JOIN repository.consumers pc ON pc.id=b.consumer_id
 JOIN repository.projects pr ON pr.id=pc.project_id
 WHERE a.event_type='push' AND b.event_type='push' AND pr.flake_input='manual__site'
 AND a.webhook_id=(SELECT hook_id FROM webhooks w JOIN projects p ON p.id=w.project_id WHERE p.repo_id=1)
 AND a.valid_until IS NULL AND b.valid_until IS NULL;
SQL
touch "$scratch/plan-failure"
before_manual=$(jq -r .manual__site.rev "$checkout/.tack/pins.lock.json")
for attempt in 1 2; do
  delivery 202 "$address" -H 'Content-Type: application/json' -H 'X-Gitlab-Token: db-token' -H 'Idempotency-Key: shared-library'
done
shared_checks() {
  [[ $(db -c "SELECT count(*)=2 AND count(DISTINCT l.subscription_id)=2 AND count(o.outcome)=1
    AND bool_and(o.outcome='succeeded' OR EXISTS (SELECT FROM deployment.attempts a WHERE a.operation_id=o.id AND a.finished_at IS NOT NULL))
    FROM repository.deliveries d
    JOIN deployment.delivery_operations l ON l.delivery_id=d.id JOIN deployment.operations o ON o.id=l.operation_id
    WHERE d.external_delivery_id='shared-library' AND o.kind='deploy'") == t ]] && queued_for_retry
}
wait_for shared_checks
[[ $(jq -r .manual__site.rev "$checkout/.tack/pins.lock.json") == "$before_manual" &&
   $(db -c "SELECT failure LIKE '%manual%' OR failure_details LIKE '%manual%' FROM webhook_events") == t ]] ||
  fail "The shared delivery lost the failing project's previous revision or the reason for its retry."
rm "$scratch/plan-failure"
retry_projects
wait_for queue_empty
db -c "UPDATE repository.subscriptions s SET valid_until=clock_timestamp() FROM repository.consumers pc,repository.projects pr
 WHERE s.consumer_id=pc.id AND pr.id=pc.project_id AND pr.flake_input='manual__site'
 AND s.webhook_id=(SELECT hook_id FROM webhooks w JOIN projects p ON p.id=w.project_id WHERE p.repo_id=1)"
[[ $(db -c "SELECT count(*)=2 AND bool_and(o.outcome='succeeded') FROM repository.deliveries d
    JOIN deployment.delivery_operations l ON l.delivery_id=d.id JOIN deployment.operations o ON o.id=l.operation_id
    WHERE d.external_delivery_id='shared-library' AND o.kind='deploy'") == t ]] ||
  fail "The shared library delivery was lost or processed twice."
# The service keeps its process and accepted plan across a failed validation.
records="$checkout/.hostenv-provider"
selected="$records/provider-plan"
saved=$(readlink -f "$selected")
: > "$scratch/activated"
# Keep the request until an administrator restores the selected path.
mv "$saved" "$saved.offline"
token_delivery 202 "$address" db-token
profile_held() { [[ $(db -c 'SELECT waiting_for_cleanup FROM webhook_events') == t ]]; }
wait_for profile_held
[[ $(http --cookie hostenv_session=admin http://localhost/ui/deployments) == 200 &&
   ! -s "$scratch/activated" ]] &&
   grep -Fq "$saved" "$scratch/response" && grep -Fq 'Retry deployment' "$scratch/response" ||
  fail "The worker did not hold the delivery and show the lost profile to the administrator."
mv "$saved.offline" "$saved"
rm "$selected"
[[ $(http --cookie hostenv_session=admin --data 'csrf=csrf&action=retry&scope=projects' http://localhost/ui/deployment) == 302 ]] ||
  fail "The administrator could not resume the delivery after restoring the store path."
wait_for queue_empty
grep -Fxq "$saved" "$scratch/verified" || fail "The worker did not verify the restored generation before relinking it."
saved=$(readlink -f "$selected")
: > "$scratch/activated"
cp "$scratch/candidate-plan.json" "$scratch/valid-plan"
jq '.environments.main.deploymentVerification.enable = "invalid"' "$scratch/valid-plan" > "$scratch/candidate-plan.json"
token_delivery 202 "$address" db-token
wait_for queued_for_retry
[[ $(db -c "SELECT failure LIKE '%Validation failed%deploymentVerification%' FROM webhook_events") == t &&
   $(readlink -f "$selected") == "$saved" && ! -s "$scratch/activated" ]] ||
  fail "Failed validation changed the selection or did not report the health setting."
before_commit=$(git -C "$scratch/repository" rev-parse main)
touch "$scratch/truncate"
retry_projects
wait_for queued_for_retry
[[ $(git -C "$scratch/repository" rev-parse main) == "$before_commit" &&
   $(readlink -f "$selected") == "$saved" && ! -s "$scratch/activated" &&
   $(db -c "SELECT failure LIKE '%Validation failed%' FROM webhook_events") == t ]] ||
  fail "The worker accepted a truncated plan or failed to report the validation error."
rm "$scratch/truncate"
# A failed verification must leave the previous confirmation available.
install_health_fixture
jq '.environments.main.deploymentVerification.checks = [{request:{virtualHost:"health.test"}}]' "$scratch/valid-plan" > "$scratch/candidate-plan.json"
touch "$scratch/failed-check"
# Reconstruct the same typed history as the worker from the database.
worker_status() {
  db -c "SELECT event FROM provider_progress ORDER BY sequence" >"$scratch/worker.events"
  (cd "$checkout" && HOSTENV_TEST_EVENTS="$scratch/worker.events" "$operations" status)
}
main_result() { worker_status | jq -e '.attempts[] | select(.node=="node1" and .target=="main")'; }
confirmed=$(main_result | jq -er .confirmed)
retry_projects
wait_for queued_for_retry
main_result | jq -e --arg old "$confirmed" '.activated and .verification.tag=="ChecksFailed" and .confirmed==$old and .generation!=$old'  &&
  [[ $(db -c "SELECT failure LIKE '%Verification failed%Health fixture unavailable%' FROM webhook_events") == t &&
     $(cat "$scratch/activated") == '"node1"."main"' ]] ||
  fail "The failed health check lost the activation, the previous confirmation or the curl error."
# Replay the same two revisions locally, then reopen both installations
# with the library in a new process. The local command has no database.
stop_service
(
  git clone -q "$checkout" "$scratch/local-profile"
  cd "$scratch/local-profile"
  export LOCAL_PROFILE_TEST=1
  git checkout -q "$(cat "$confirmed/generated/provider-revision")"
  "$operations" adopt
  "$operations" server node1
  git restore --staged --worktree .
  git checkout -q "$(cat "$selected/generated/provider-revision")"
  cp generated/plan.json "$scratch/access-plan"
  "$operations" local-profile main node1 failed
  rm "$scratch/access-plan"
  "$operations" status >"$scratch/local-status"
)
pg_ctl -D "$scratch/db" -m fast -w restart -l "$scratch/postgres.log"
worker_status >"$scratch/worker-status"
jq -e '.attempts==[] and .outstanding==[]' "$scratch/local-status"
jq -e '.outstanding==[["node1","main"]] and .reservations.main.uid==2000 and
    .reservations.retired.virtualHosts==["retired.test"]' "$scratch/worker-status"
for installation in local worker; do
  jq -S '{acceptedPlan,reservations}' "$scratch/$installation-status" >"$scratch/$installation-result"
done
cmp "$scratch/local-result" "$scratch/worker-result"
for path in "$records" "$scratch/local-profile/.hostenv-provider"; do
  for unwanted in installation.json selected.json reservations.json results; do test ! -e "$path/$unwanted"; done
done
rm "$scratch/failed-check"
touch "$scratch/installed"
elapse_retry
start_service
wait_for queue_empty
rm "$scratch/installed"
[[ $(cat "$scratch/activated") == '"node1"."main"' ]] || fail "The retry repeated an installed activation."
kill -0 "$service_pid" && main_result | jq -e '.verification.tag=="ChecksPassed" and .confirmed==.generation and (.pending|not)'  ||
  fail "The same worker did not complete the next verification."
# Stop the worker either side of the remote effect. Repeat with the
# database refusing the corresponding event while the worker is running.
for boundary in before-switch after-switch DeploymentPlanned before after ActivationStarted Activated; do
  jq --arg boundary "$boundary" '.environments.main.fixtureRevision=$boundary' "$scratch/candidate-plan.json" >"$scratch/changed-plan"
  mv "$scratch/changed-plan" "$scratch/candidate-plan.json"
  : > "$scratch/activated"
  if [[ $boundary == before* || $boundary == after* ]]; then
    touch "$scratch/pause-$boundary"
    token_delivery 202 "$address" db-token
    wait_for test -e "$scratch/paused"
    kill -KILL "$service_pid"
    wait "$service_pid" || test "$?" = 137
    service_pid=
    if [[ $boundary == *-switch ]]; then
      intended=$(cat "$scratch/paused")
      rm "$scratch/pause-$boundary"
      pg_ctl -D "$scratch/db" -m fast -w restart -l "$scratch/postgres.log"
      db -c 'SELECT event FROM provider_progress ORDER BY sequence DESC LIMIT 1' |
        jq -e --arg store "$intended" '.tag=="DeploymentPlanned" and .contents[0]==$store and
          any(.contents[2][]; .serverName=="node1" and .profileName=="main")' ||
        fail "The worker switched without recording the intended generation and targets."
      if [[ $boundary == after-switch ]]; then
        main_result | jq -e --arg store "$intended" '.generation==$store and .pending and (.activated|not)'
      else
        main_result | jq -e --arg store "$intended" '.generation!=$store and (.pending|not)'
      fi
    fi
    rm -f "$scratch/pause-$boundary" "$scratch/paused"
  else
    before_selection=$(readlink -f "$selected")
    db -c "CREATE FUNCTION fail_recording() RETURNS trigger LANGUAGE plpgsql AS \$\$
      BEGIN IF NEW.tag = '$boundary' THEN RAISE EXCEPTION 'Fixture refused $boundary'; END IF; RETURN NEW; END; \$\$;
      CREATE TRIGGER fail_recording BEFORE INSERT ON deployment.progress FOR EACH ROW EXECUTE FUNCTION fail_recording();"
    token_delivery 202 "$address" db-token
    wait_for queued_for_retry
    [[ $(db -c "SELECT failure LIKE '%P0001%' FROM webhook_events") == t ]] || fail "Lost $boundary recording failure."
    if [[ $boundary == DeploymentPlanned ]]; then
      [[ $(readlink -f "$selected") == "$before_selection" ]] || fail "Recording failed after selection."
    fi
    stop_service
    db -c "DROP TRIGGER fail_recording ON deployment.progress; DROP FUNCTION fail_recording();"
    # Only the refused write scheduled a retry. A killed worker leaves an
    # open attempt for the restarted worker to reconcile.
    elapse_retry
  fi
  if [[ $boundary == after || $boundary == Activated ]]; then test -s "$scratch/activated"; else test ! -s "$scratch/activated"; fi
  original=$(db -c 'SELECT row_to_json(p) FROM provider_publication p')
  test -n "$original"
  touch "$scratch/fail-inspection"
  : > "$scratch/activated"
  start_service
  wait_for queued_for_retry
  [[ ! -s "$scratch/activated" && $(db -c 'SELECT row_to_json(p) FROM provider_publication p') == "$original" &&
     $(db -c "SELECT failure LIKE '%Inspection unavailable%' FROM webhook_events") == t ]] || fail "Retry changed services or lost the accepted request."
  rm "$scratch/fail-inspection"
  retry_projects
  wait_for queue_empty
  main_result | jq -e '.activated and .confirmed==.generation and (.pending|not)'
done
mv "$scratch/valid-plan" "$scratch/candidate-plan.json"
token_delivery 202 "$address" db-token
wait_for queue_empty
rm "$scratch/bin/curl"

# Store a later accepted revision without activating it, as another
# publisher would do while the request was waiting for review.
accept_fixture() {
  git -C "$checkout" add -- .tack/pins.lock.json generated/plan.json
  git -C "$checkout" -c user.name=Fixture -c user.email=fixture@example.test commit -qm "$1"
  git -C "$checkout" push -q "$scratch/repository" main
}
hold_retry() {
  : > "$scratch/activated"
  retry_projects
  wait_for queued_for_retry
  [[ ! -s "$scratch/activated" && $(db -c "SELECT failure LIKE '%$1%' FROM webhook_events") == t ]] ||
    fail "Expected a retry to stop before activation and identify $1. Hostenv recorded $(db -c 'SELECT failure, failure_details FROM webhook_events')"
}
# Supply a saved, authorised generation request at the worker boundary.
# A different store path must stay pending even at the same Git revision.
touch "$scratch/fail"
token_delivery 202 "$address" db-token
wait_for queued_for_retry
rm "$scratch/fail"
exact=$(readlink -f "$selected")
scope=$(db -c "SELECT jsonb_build_object('tag',scope) FROM provider_publication")
[[ $(jq -r '.tag' <<<"$scope") == OneProfile ]] || fail "Expected a single profile for the saved generation."
db -c "UPDATE provider_publication SET requested_generation = '$exact-other'"
hold_retry "$exact-other"
[[ $(db -c "SELECT jsonb_build_object('tag',scope) FROM provider_publication") == "$scope" ]] ||
  fail "The worker replaced the requested scope after the generation check failed."
stop_service
db -c "UPDATE provider_publication SET requested_generation = '$exact'"
elapse_retry
start_service
wait_for queue_empty
[[ $(cat "$scratch/activated") == '"node1"."main"' && $(readlink -f "$selected") == "$exact" ]] &&
  main_result | jq -e --arg path "$exact" '.generation==$path and .confirmed==$path'  ||
  fail "The worker changed the requested generation or profile after restart."

touch "$scratch/fail"
token_delivery 202 "$retry_address" db-token
wait_for queued_for_retry
rm "$scratch/fail"
saved_targets=$(db -c "SELECT jsonb_build_object('tag',scope) FROM provider_publication")
[[ $(jq -r '.tag' <<<"$saved_targets") == Servers ]] || fail "The two-profile project did not request its server."
if db -c "UPDATE provider_publication SET scope = 'UnknownRequest'" 2>"$scratch/rejected-target"; then
  fail "PostgreSQL accepted an edit to the authorised targets of a published deployment."
fi
[[ $(db -c "SELECT jsonb_build_object('tag',scope) FROM provider_publication") == "$saved_targets" ]] ||
  fail "The failed edit changed the queued deployment targets."
cp "$checkout/.tack/pins.lock.json" "$scratch/before-neighbour"
jq '.["env-main"].rev = ("e" * 40)' "$scratch/before-neighbour" > "$checkout/.tack/pins.lock.json"
accept_fixture "Accept another application revision on the same server."
stop_service
pending=$(db -c 'SELECT row_to_json(p) FROM provider_publication p')
(cd "$checkout" && "$operations" publish)
newer=$(readlink -f "$selected")
test "$(cat "$newer/generated/provider-revision")" = "$(git -C "$checkout" rev-parse HEAD)"
start_service
hold_retry "acme__site"
[[ $(readlink -f "$selected") == "$newer" && $(db -c 'SELECT row_to_json(p) FROM provider_publication p') == "$pending" ]] ||
  fail "Restarting the worker lost the selected revision or changed the original request."
cp "$scratch/before-neighbour" "$checkout/.tack/pins.lock.json"
accept_fixture "Restore the confirmed application revision."
retry_projects
wait_for queue_empty
grep -Fq '"node1"."system"' "$scratch/activated" ||
  fail "Restoring the neighbour's application did not allow the server retry."

touch "$scratch/fail"
token_delivery 202 "$address" db-token
wait_for queued_for_retry
rm "$scratch/fail"
cp "$checkout/generated/plan.json" "$scratch/before-profile-retry"
jq '.nodes.node1.nginx = "changed"' "$scratch/before-profile-retry" > "$checkout/generated/plan.json"
accept_fixture "Change the server settings only."
hold_retry "system configuration"
jq '.environments.main.requiredSecretFiles = ["app_key"]' "$scratch/before-profile-retry" > "$checkout/generated/plan.json"
accept_fixture "Change the required secret files only."
hold_retry "required secret files"
cp "$scratch/before-profile-retry" "$checkout/generated/plan.json"
accept_fixture "Restore the profile deployment requirements."
retry_projects
wait_for queue_empty
[[ $(cat "$scratch/activated") == '"node1"."main"' ]] || fail "The profile retry changed scope."

source "$tests/ssh.sh"
token_delivery 202 "$address" db-token
waiting_for_key() { [[ $(db -c 'SELECT waiting_for_host_key FROM webhook_events') == t ]]; }
wait_for waiting_for_key
[[ $(http --cookie hostenv_session=admin http://localhost/ui) == 200 ]] &&
  grep -Fq 'Set up deployment access' "$scratch/response" ||
  fail "The admin dashboard did not show that deployments were waiting for SSH access."
[[ $(http --cookie hostenv_session=admin "$keys_url") == 200 ]] &&
  grep -Fq "Preferred key type · </strong><code>ssh-ed25519</code>" "$scratch/response" &&
  grep -Fq '[backend.test]:2222' "$scratch/response" &&
  grep -Fq 'If all connections work, Hostenv will retry Project acme/site.' "$scratch/response" &&
  grep -Fq "<summary>Other host keys</summary>" "$scratch/response" &&
  grep -Fq 'Trust node1' "$scratch/response" ||
  fail "The page did not recommend the offered Ed25519 key ahead of the RSA key."
printf 'rsa-sha2-512,rsa-sha2-256,ssh-ed25519\n' > "$scratch/host-key-algorithms"
[[ $(http --cookie hostenv_session=admin "$keys_url") == 200 ]] &&
  grep -Fq "Preferred key type · </strong><code>ssh-rsa</code>" "$scratch/response" &&
  grep -Fq 'sudo ssh-keygen -lf /etc/ssh/ssh_host_rsa_key.pub' "$scratch/response" ||
  fail "The page did not follow the configured RSA SHA-2 preference."
read_review "$first"
[[ $(approve user csrf "$first") == 403 && $(approve admin wrong "$first") == 403 ]] &&
  [[ ! -e "$HOME/.ssh/known_hosts" ]] ||
  fail "Approval accepted a regular user or a mismatched CSRF token."
printf 'ssh-ed25519,rsa-sha2-512,rsa-sha2-256\n' > "$scratch/host-key-algorithms"
touch "$scratch/ssh-auth-fails"
[[ $(approve admin csrf "$first" "console=$rotated") == 409 &&
   $(approve admin csrf "$first" "console=${first%?}") == 409 &&
   $(approve admin csrf "$first" "console=$first $first") == 409 &&
   $(approve admin csrf "$first" "console=") == 409 &&
   $(approve admin csrf "$first" "") == 400 && ! -e "$HOME/.ssh/known_hosts" ]] && waiting_for_key ||
  fail "Expected the client to reject a missing comparison and the service to reject incorrect fingerprints. Check the trusted keys and the waiting deployment."
[[ $(approve admin csrf "$first" "console=$(ssh-keygen -lf "$scratch/first-key.pub")") == 200 ]] &&
  grep -Fq 'Identity verified. Sign-in refused' "$scratch/response" &&
  waiting_for_key &&
  grep -Fq 'Permission denied (publickey)' "$scratch/response" &&
  [[ $(stat -c %a "$HOME/.ssh/known_hosts") == 600 ]] ||
  fail "Approval failed to save a private key entry or resumed before SSH authentication worked."
deployment_key="$scratch/private files/deployment-ssh/id_ed25519"
generate_identity() {
  http --cookie "hostenv_session=$1" --data "csrf=$2&action=generate-identity" "$keys_url"
}
grep -Fq 'Generate deployment key' "$scratch/response" &&
  [[ $(generate_identity user csrf) == 403 && $(generate_identity admin wrong) == 403 ]] &&
  [[ ! -e "$deployment_key" ]] ||
  fail "The identity setup was missing or allowed an unauthorised request."
printf 'existing fixture identity\n' > "$HOME/.ssh/id_rsa"
[[ $(generate_identity admin csrf) == 409 ]] &&
  grep -Fq 'already has an SSH identity' "$scratch/response" &&
  [[ $(cat "$HOME/.ssh/id_rsa") == 'existing fixture identity' ]] &&
  [[ ! -e "$deployment_key" && ! -e "$HOME/.ssh/id_ed25519" ]] ||
  fail "Key setup ignored an existing configured deployment identity."
rm "$HOME/.ssh/id_rsa"
[[ $(generate_identity admin csrf) == 200 ]] &&
  [[ $(stat -c %a "$deployment_key") == 600 && $(stat -c %a "$(dirname "$deployment_key")") == 700 ]] &&
  [[ $(readlink "$HOME/.ssh/id_ed25519") == "$deployment_key" ]] &&
  [[ $(ssh-keygen -y -f "$HOME/.ssh/id_ed25519" | cut -d' ' -f1,2) == "$(cut -d' ' -f1,2 < "$deployment_key.pub")" ]] &&
  grep -Fq "$(cat "$deployment_key.pub")" "$scratch/response" &&
  grep -Fq 'Preview deployment key change' "$scratch/response" &&
  ! grep -Fq 'PRIVATE KEY' "$scratch/response" &&
  waiting_for_key ||
  fail "The provider did not create and display a private-state deployment identity while preserving the queue."
identity_before=$(cksum < "$deployment_key")
[[ $(generate_identity admin csrf) == 200 ]] &&
  [[ $(cksum < "$deployment_key") == "$identity_before" ]] ||
  fail "Repeated requests replaced the deployment key."
rm "$scratch/ssh-auth-fails"
printf 'other.test %s\n' "$(cut -d' ' -f1,2 < "$scratch/first-key.pub")" >> "$HOME/.ssh/known_hosts"
[[ $(http --cookie hostenv_session=admin --data 'csrf=csrf&action=retry' "$keys_url") == 200 ]] ||
  fail "The admin could not resume the verified deployment."
wait_for queue_empty
cp "$scratch/rotated-key.pub" "$scratch/offered-key.pub"
token_delivery 202 "$address" db-token
wait_for waiting_for_key
[[ $(http --cookie hostenv_session=admin "$keys_url") == 200 ]] &&
  grep -Fq "$first" "$scratch/response" && grep -Fq "$rotated" "$scratch/response" &&
  grep -Fq 'Replace trusted key for node1' "$scratch/response" ||
  fail "The admin could not compare the existing key with the rotated key."
read_review "$rotated"
saved_review=$review
cp "$HOME/.ssh/known_hosts" "$scratch/trust-before"
reject_review() {
  local before
  before=$(db -c 'SELECT row_to_json(e) FROM webhook_events e')
  [[ $(approve "$1" "$2" "$rotated") == "$3" ]] &&
    [[ $(db -c 'SELECT row_to_json(e) FROM webhook_events e') == "$before" ]] &&
    cmp "$HOME/.ssh/known_hosts" "$scratch/expected-trust" && waiting_for_key ||
    fail "Rejected review changed trust or resumed waiting work ($1, HTTP $3 expected)."
}
cp "$scratch/trust-before" "$scratch/expected-trust"
reject_review user csrf 403
reject_review admin '' 403
[[ $(http --cookie hostenv_session=admin --data "action=approve&server=$server&review=$review&manual=confirmed" \
      --data-urlencode "fingerprint=$rotated" "$keys_url") == 403 ]] &&
  cmp "$HOME/.ssh/known_hosts" "$scratch/expected-trust" && waiting_for_key ||
  fail "A form without a CSRF token changed the trusted key or released the queue."
# The old address is still in the deployed plan. It cannot authorise a
# changed destination in the waiting request.
db -c "UPDATE deployment.waiting_connections SET destination='deploy@replacement.test' WHERE hold_id IN (SELECT ssh_hold_id FROM webhook_events)"
reject_review admin csrf 409
db -c "UPDATE deployment.waiting_connections SET destination='deploy@backend.test' WHERE hold_id IN (SELECT ssh_hold_id FROM webhook_events)"
review=1.${saved_review#*.}
reject_review admin csrf 409
review=$saved_review
sed -i "s|$(cut -d' ' -f2 "$scratch/first-key.pub")|$(cut -d' ' -f2 "$scratch/later-key.pub")|g" "$HOME/.ssh/known_hosts"
cp "$HOME/.ssh/known_hosts" "$scratch/expected-trust"
reject_review admin csrf 409
cp "$scratch/trust-before" "$HOME/.ssh/known_hosts"
cp "$scratch/trust-before" "$scratch/expected-trust"
cp "$scratch/later-key.pub" "$scratch/offered-key.pub"
reject_review admin csrf 409
[[ $(http --cookie hostenv_session=admin "$keys_url") == 200 ]] || fail "Could not refresh a stale review."
read_review "$later"
[[ $(approve admin csrf "$later" manual=confirmed) == 200 ]] ||
  fail "The admin could not approve the current replacement key."
wait_for queue_empty
[[ $(ssh-keygen -F '[backend.test]:2222' -f "$HOME/.ssh/known_hosts" |
  ssh-keygen -lf - | cut -d' ' -f2) == "$later" ]] &&
  grep -Fq "other.test $(cut -d' ' -f1,2 < "$scratch/first-key.pub")" "$HOME/.ssh/known_hosts" ||
  fail "Rotation did not replace the previous trusted key."

# The module runs the queue out of process so its own deploy can restart HTTP.
stop_service
jq --arg generation "$scratch/worker-generation" '. + {workerGenerationFile:$generation, serviceProfile:"main"}' \
  "$scratch/config.json" > "$scratch/external-worker.json"
mv "$scratch/external-worker.json" "$scratch/config.json"
printf 'old\n' > "$scratch/worker-generation"
jq --slurpfile cfg "$scratch/config.json" '
  .environments.main.providerServiceRepository = ($cfg[0].repository | {url, branch}) |
  .environments.main.providerInput = "acme__site"' \
  "$scratch/candidate-plan.json" > "$scratch/self-plan.json"
cp "$scratch/self-plan.json" "$scratch/candidate-plan.json"
cp "$scratch/self-plan.json" "$checkout/generated/plan.json"
save_fixture_plan "Save the service environment."
"$service" --worker --config "$scratch/config.json" >> "$scratch/service.log" 2>&1 &
worker_pid=$!
start_service
: > "$scratch/nix.log"
touch "$scratch/hold"
token_delivery 202 "$address" db-token
wait_for grep -Fq '#"node1"."main"'  "$scratch/nix.log"
stop_service
printf 'new\n' > "$scratch/worker-generation.next"
mv "$scratch/worker-generation.next" "$scratch/worker-generation"
start_service
kill -0 "$worker_pid" || fail "The worker exited before the active deployment confirmed."
[[ $(http http://localhost/ui/login) == 200 ]] ||
  fail "The HTTP service could not start while the worker held the checkout lock."
rm "$scratch/hold"
wait_for queue_empty
wait "$worker_pid" || fail "The worker could not finish the delivery before picking up its new generation."
worker_pid=
[[ $(grep -Fc '#"node1"."main"'  "$scratch/nix.log") == 1 ]] &&
  ! grep -Fq '#"node1"."system"'  "$scratch/nix.log" ||
  fail "The service update deployed unrelated profiles or ran twice."

jq '.nodes.node1.services.nginx.virtualHosts["old.example.test"].locations["/"].return = "301 https://new.example.test$request_uri"' \
  "$scratch/self-plan.json" > "$scratch/candidate-plan.json"
: > "$scratch/nix.log"
"$service" --worker --config "$scratch/config.json" >> "$scratch/service.log" 2>&1 &
worker_pid=$!
token_delivery 202 "$address" db-token
wait_for queue_empty
grep -Fq '#"node1"."system"'  "$scratch/nix.log" &&
  grep -Fq '#"node1"."main"'  "$scratch/nix.log" ||
  fail "The service profile's redirect change did not deploy the node's nginx configuration."

jq '.environments.main.node = "node2"' "$scratch/self-plan.json" > "$scratch/candidate-plan.json"
cp "$checkout/generated/plan.json" "$scratch/plan-before-self-move"
: > "$scratch/nix.log"
token_delivery 202 "$address" db-token
wait_for queue_empty
[[ $(http --cookie hostenv_session=admin http://localhost/ui/deployments) == 200 ]] &&
  grep -Fq "Deploy this change from another machine" "$scratch/response" &&
  grep -Fq "moves the environment from node1 to node2" "$scratch/response" &&
  ! grep -Fq "#deploy-rs" "$scratch/nix.log" &&
  cmp "$scratch/plan-before-self-move" "$checkout/generated/plan.json" ||
  fail "The worker did not report the self-move before changing the plan or deploying."
cp "$scratch/plan-before-self-move" "$scratch/candidate-plan.json"
token_delivery 202 "project-$(printf '%048d' 2)" db-token
wait_for queue_empty
[[ $(http --cookie hostenv_session=admin http://localhost/ui/deployments) == 200 ]] &&
  grep -Fq "moves the environment from node1 to node2" "$scratch/response" ||
  fail "An unrelated project delivery erased the manual deployment notice."
IFS='|' read -r notice_event notice_generation < <(db -c 'SELECT event_id, generation FROM provider_project_manual_notice')
jq '.environments.main.node = "node3"' "$scratch/self-plan.json" > "$scratch/candidate-plan.json"
token_delivery 202 "$address" db-token
wait_for queue_empty
[[ $(http --cookie hostenv_session=admin http://localhost/ui/deployments) == 200 ]] &&
  grep -Fq "moves the environment from node1 to node2" "$scratch/response" &&
  grep -Fq "moves the environment from node1 to node3" "$scratch/response" ||
  fail "The newer manual deployment notice replaced an earlier notice for the same project."
[[ $(http --cookie hostenv_session=admin --data "csrf=csrf&action=dismiss-manual-notice&event=$notice_event&generation=$notice_generation" http://localhost/ui/deployment) == 302 &&
   $(db -c 'SELECT count(*) FROM provider_project_manual_notice') == 1 &&
   $(db -c 'SELECT details FROM provider_project_manual_notice') == *'from node1 to node3'* ]] ||
  fail "Dismissing one notice changed another notice for the same project."
cp "$scratch/plan-before-self-move" "$scratch/candidate-plan.json"
kill "$worker_pid"
wait "$worker_pid" 2>/dev/null || true
worker_pid=

stop_service

if [[ -n ${HOSTENV_TEST_NIX:-} && ! -e "$scratch/checked-evaluator-settings" ]]; then
  fail "The service did not exercise the evaluator with conflicting system credentials."
fi
echo "Provider webhook queue tests passed."
