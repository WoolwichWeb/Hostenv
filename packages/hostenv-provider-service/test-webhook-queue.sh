#!/usr/bin/env bash
set -euo pipefail

service=$1
scratch=$(mktemp -d /tmp/hostenv-webhook.XXXXXX)
checkout=$scratch/checkout
mkdir -p "$scratch/bin" "$scratch/repository"
export WEBHOOK_TEST_DIR="$scratch"
export XDG_STATE_HOME="$scratch/local-state"

fail() {
  printf '%s\n' "$*" >&2
  cat "$scratch/service.log" "$scratch/nix.log" "$scratch/postgres.log" >&2
  exit 1
}

wait_for() {
  for ((attempt=0; attempt<150; attempt++)); do
    if "$@"; then return; fi
    sleep .1
  done
  fail "Timed out waiting for $*."
}

printf '#!%s\n' "$BASH" > "$scratch/bin/nix"
cat >> "$scratch/bin/nix" <<'MOCK'
set -euo pipefail
d=$WEBHOOK_TEST_DIR
printf '%s\n' "$*" >> "$d/nix.log"
test "$PWD" = "$d/checkout"
case " $* " in
  ' flake update --output-lock-file '*)
    cp "$d/lock-content" "$4" ;;
  *' eval '*)
    printf 'x86_64-linux\n' ;;
  *' build '*)
    printf '%s\n' "$d/candidate-plan.json" ;;
  *' -- plan ')
    cp "$d/candidate-plan.json" generated/plan.json ;;
  *' -- deploy --node node1 ')
    printf '%s\n' 'attempt' >> "$d/deployments"
    if [[ -e "$d/fail" ]]; then
      printf '%s\n' 'Deployment failed in the fixture.' >&2
      exit 1
    fi
    while [[ -e "$d/hold" ]]; do sleep .05; done ;;
  *' -- deploy --node node2 ')
    printf '%s\n' 'An earlier node failed in the fixture.' >&2
    exit 1 ;;
  *' -- deploy --node node3 ')
    printf '%s\n' 'The migration source is on another node. Run an unfiltered deploy.' >&2
    exit 3 ;;
  *' -- deploy --node node4 ')
    printf '%s\n' 'unexpected node4 deployment' >> "$d/deployments" ;;
  *) exit 9 ;;
esac
MOCK
chmod +x "$scratch/bin/nix"
export PATH="$scratch/bin:$PATH"

printf '{}\n' > "$scratch/repository/flake.nix"
printf 'original\n' > "$scratch/repository/flake.lock"
printf 'candidate\n' > "$scratch/lock-content"
git -C "$scratch/repository" init -q
git -C "$scratch/repository" add -- flake.nix flake.lock
git -C "$scratch/repository" -c user.name='Test' -c user.email='test@example.test' commit -qm 'Create provider fixture.'
git clone --quiet "$scratch/repository" "$checkout"
mkdir "$checkout/generated"
printf '%s\n' '{"environments":{"main":{"node":"node1","hostenv":{"organisation":"acme","project":"site","projectNameHash":"current-env"}},"manual":{"node":"node1","hostenv":{"organisation":"manual","project":"site","projectNameHash":"manual-env"}},"foreign":{"node":"node1","hostenv":{"organisation":"manual","project":"site","projectNameHash":"foreign-env"}}}}' > "$scratch/candidate-plan.json"
cp "$scratch/candidate-plan.json" "$checkout/generated/plan.json"
printf 'file-token\n' > "$scratch/secret"
touch "$scratch/deployments" "$scratch/nix.log" "$scratch/service.log"

initdb -D "$scratch/db" --no-locale -A trust > "$scratch/init.log"
pg_ctl -D "$scratch/db" -o "-h '' -k $scratch -c dynamic_shared_memory_type=mmap" -l "$scratch/postgres.log" -w start
service_pid=
peer_pid=
stop_service() {
  if [[ -n $service_pid ]]; then
    kill "$service_pid" 2>/dev/null || true
    wait "$service_pid" 2>/dev/null || true
    service_pid=
  fi
}
stop_peer() {
  if [[ -n $peer_pid ]]; then
    kill "$peer_pid" 2>/dev/null || true
    wait "$peer_pid" 2>/dev/null || true
    peer_pid=
  fi
}
trap 'rm -f "$scratch/hold"; stop_peer; stop_service; pg_ctl -D "$scratch/db" -m fast stop >/dev/null' EXIT
createdb -h "$scratch" hostenv_provider
db() { psql -X -qAt -h "$scratch" -d hostenv_provider -v ON_ERROR_STOP=1 "$@"; }
db -c "ALTER DATABASE hostenv_provider SET idle_in_transaction_session_timeout = '500ms'"

jq -n --arg dir "$scratch" '{
  dataDir: ($dir + "/checkout"), flakeRoot: ".",
  listenSocket: ($dir + "/service.sock"), webhookSecretFile: ($dir + "/secret"), webhookSecretsDir: null,
  webhookHost: "hosting.test", uiBasePath: "/ui", uiBaseUrl: "https://hosting.test",
  dbUri: ("host=" + $dir + " dbname=hostenv_provider"), gitlabOAuthSecretsFile: null, gitlabHosts: [],
  gitConfigFile: ($dir + "/checkout/gitconfig"), gitCredentialsFile: ($dir + "/checkout/git-credentials"),
  flakeTemplate: "flake.template.nix"
}' > "$scratch/config.json"
http() { curl --silent --max-time 3 --unix-socket "$scratch/service.sock" --output "$scratch/response" --write-out '%{http_code}' "$@"; }
start_service() {
  "$service" --config "$scratch/config.json" >> "$scratch/service.log" 2>&1 &
  service_pid=$!
  wait_for service_ready
}
service_ready() {
  kill -0 "$service_pid" 2>/dev/null || fail "The provider service exited."
  [[ $(http http://localhost/ui/login) == 200 ]]
}
delivery() {
  local expected=$1 address=$2 actual
  shift 2
  actual=$(http --data-binary '{ "test": 1 }' "$@" "http://localhost/webhook/$address")
  [[ $actual == "$expected" ]] || fail "Expected HTTP $expected for $address, got $actual."
}
token_delivery() {
  delivery "$1" "$2" -H 'Content-Type: application/json; charset=utf-8' -H "X-Gitlab-Token: $3"
}
queue_empty() { [[ $(db -c 'SELECT count(*) FROM webhook_events') == 0 ]]; }
queued_for_retry() { [[ $(db -c 'SELECT count(*) FROM webhook_events WHERE available_at > now()') == 1 ]]; }
deployments() { [[ $(wc -l < "$scratch/deployments") == "$1" ]]; }

mkdir "$scratch/snapshot"
git -C "$scratch/repository" archive HEAD | tar -x -C "$scratch/snapshot"
jq --arg dir "$scratch" '.dataDir = ($dir + "/snapshot") |
  .listenSocket = ($dir + "/snapshot.sock")' "$scratch/config.json" > "$scratch/snapshot.json"
snapshot_status=0
timeout 10 "$service" --config "$scratch/snapshot.json" > "$scratch/snapshot.log" 2>&1 || snapshot_status=$?
if [[ $snapshot_status != 1 ]] || ! grep -Fq 'needs a Git clone' "$scratch/snapshot.log" || [[ -e "$scratch/snapshot.sock" ]]; then
  cat "$scratch/snapshot.log" >&2
  fail "Expected startup to reject an exported provider directory and ask for a Git clone."
fi

start_service

expect_checkout_rejection() {
  local config=$1 state_dir=$2 log=$3 exit_status=0
  XDG_STATE_HOME="$state_dir" timeout 10 "$service" --config "$config" > "$log" 2>&1 || exit_status=$?
  if [[ $exit_status != 1 ]] || ! grep -Fq 'The webhook queue belongs to checkout' "$log"; then
    cat "$log" >&2
    fail "Expected the service to reject a checkout that does not own the webhook queue."
  fi
}

jq --arg dir "$scratch" '.dataDir = ($dir + "/different-checkout") |
  .listenSocket = ($dir + "/different.sock")' "$scratch/config.json" > "$scratch/different.json"
git clone --quiet "$scratch/repository" "$scratch/different-checkout"
expect_checkout_rejection "$scratch/different.json" "$XDG_STATE_HOME" "$scratch/different.log"
[[ ! -e "$scratch/different.sock" && ! -e "$scratch/different-checkout/generated/state.json" ]] ||
  fail "The rejected service opened its socket or prepared its checkout."

jq --arg dir "$scratch" '.listenSocket = ($dir + "/other-installation.sock")' \
  "$scratch/config.json" > "$scratch/other-installation.json"
expect_checkout_rejection "$scratch/other-installation.json" "$scratch/other-state" "$scratch/other-installation.log"

ln -s "$checkout" "$scratch/checkout-alias"
jq --arg dir "$scratch" '.dataDir = ($dir + "/checkout-alias") |
  .listenSocket = ($dir + "/peer.sock")' "$scratch/config.json" > "$scratch/peer.json"
"$service" --config "$scratch/peer.json" >> "$scratch/service.log" 2>&1 &
peer_pid=$!
peer_ready() {
  kill -0 "$peer_pid" 2>/dev/null || fail "The second instance using the same checkout exited."
  [[ $(curl --silent --max-time 3 --unix-socket "$scratch/peer.sock" --output /dev/null \
    --write-out '%{http_code}' http://localhost/ui/login) == 200 ]]
}
wait_for peer_ready

db <<'SQL'
INSERT INTO projects (org, project, git_host, repo_id, repo_url, repo_path, flake_input, default_env_hash)
VALUES ('acme','site','gitlab.test',1,'https://gitlab.test/acme/site','acme/site','acme__site','removed-env'),
       ('manual','site','gitlab.test',2,'https://gitlab.test/manual/site','manual/site','manual__site','manual-env'),
       ('wrong','site','gitlab.test',3,'https://gitlab.test/wrong/site','wrong/site','wrong__site','foreign-env'),
       ('stable','site','gitlab.test',4,'https://gitlab.test/stable/site','stable/site','stable__site','project-stable');
INSERT INTO webhooks (project_id, secret) SELECT id, 'db-token' FROM projects WHERE repo_id = 1;
INSERT INTO users (gitlab_user_id, username, name, role) VALUES (42,'admin','Admin','admin'),(43,'user','User','user');
INSERT INTO sessions (id,user_id,csrf_token,expires_at) SELECT username,id,'csrf',now()+interval '1 day' FROM users;
SQL

[[ $(http --cookie hostenv_session=admin http://localhost/ui) == 200 ]] || fail "An admin could not restore their session."
[[ $(http --cookie hostenv_session=user http://localhost/ui) == 403 ]] || fail "A regular user could open the admin page."

token_delivery 401 removed-env file-token
token_delivery 401 project-stable file-token
token_delivery 404 project-missing db-token
token_delivery 404 foreign-env file-token
delivery 415 removed-env -H 'Content-Type: text/plain' -H 'X-Gitlab-Token: db-token'
queue_empty || fail "An unauthenticated or unsupported request entered the queue."

touch "$scratch/hold"
signature=$(printf '%s' '{ "test": 1 }' | openssl dgst -sha256 -hmac db-token -hex)
delivery 202 removed-env -H 'Content-Type: application/json' -H "X-Hub-Signature-256: sha256=${signature##* }"
wait_for deployments 1
[[ $(db -c "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND state = 'idle in transaction'") == 0 ]] ||
  fail "The worker held an open transaction during deployment."
token_delivery 202 removed-env db-token
token_delivery 202 current-env file-token
[[ $(db -c 'SELECT generation FROM webhook_events') == 3 ]] || fail "Deliveries during deployment did not coalesce."
rm "$scratch/hold"
wait_for queue_empty
deployments 2 || fail "The worker should make one follow-up deployment."
stop_peer

touch "$scratch/hold"
token_delivery 202 removed-env db-token
wait_for deployments 3
pg_ctl -D "$scratch/db" -m fast -w restart -l "$scratch/postgres.log"
lock_status=0
flock -n -E 75 "$checkout/.hostenv-provider-service.lock" true || lock_status=$?
[[ $lock_status == 75 ]] || fail "The checkout became available to another writer after PostgreSQL restarted."

rm "$scratch/hold"
wait_for queue_empty
deployments 3 || fail "The worker repeated a completed deployment after PostgreSQL restarted."

touch "$scratch/fail"
delivery 202 manual-env -H 'Content-Type: application/octet-stream' -H 'X-Gitlab-Token: file-token'
wait_for queued_for_retry
stop_service
[[ $(db -c "SELECT count(*) FROM webhook_events JOIN projects ON projects.id = webhook_events.project_id WHERE projects.repo_id = 2") == 1 ]] ||
  fail "The failed delivery did not survive shutdown."
rm "$scratch/fail"
db -c 'UPDATE webhook_events SET available_at = now()'
start_service
wait_for queue_empty
deployments 5 || fail "The worker did not retry the saved delivery after restart."
db -c "INSERT INTO webhooks (project_id, secret) SELECT id, 'new-db-token' FROM projects WHERE repo_id = 2"
token_delivery 401 manual-env file-token

jq '.environments += {
      extra: (.environments.main | .node = "node2"),
      move: (.environments.main | .node = "node3"),
      skipped: (.environments.main | .node = "node4")
    }' \
  "$checkout/generated/plan.json" > "$scratch/candidate-plan.json"
fleet_log_start=$(wc -l < "$scratch/service.log")
token_delivery 202 removed-env db-token
wait_for queue_empty
tail -n "+$((fleet_log_start + 1))" "$scratch/service.log" > "$scratch/fleet.log"
awk '
  /acme\/site on node1 succeeded/ { success = NR }
  /acme\/site on node2 failed/ { failure = NR }
  /An earlier node failed in the fixture/ { error = NR }
  /Deployment on node3 requires an unfiltered deploy/ { handoff = NR }
  /The migration source is on another node. Run an unfiltered deploy/ { guidance = NR }
  END { exit !(success && success < failure && failure < error && error < handoff && handoff < guidance) }
' "$scratch/fleet.log" ||
  fail "The worker did not log earlier node results and the CLI instructions in deployment order."
deployments 6 || fail "The worker continued to the next node after the fleet deployment refusal."

cp "$checkout/flake.lock" "$scratch/accepted.lock"
printf 'removal candidate\n' > "$scratch/lock-content"
jq 'del(.environments.main)' "$checkout/generated/plan.json" > "$scratch/candidate-plan.json"
token_delivery 202 removed-env db-token
wait_for queue_empty
deployments 6 || fail "Environment removal reached deployment."
cmp "$scratch/accepted.lock" "$checkout/flake.lock" || fail "The worker published a lock that removes an environment."
jq -e '.environments.main' "$checkout/generated/plan.json" >/dev/null
echo "Provider webhook queue tests passed."
