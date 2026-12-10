#!/usr/bin/env bash
set -euo pipefail

service=$1
scratch=$(mktemp -d /tmp/hostenv-webhook.XXXXXX)
checkout=$scratch/checkout
mkdir -p "$scratch/bin" "$scratch/repository" "$scratch/home"
export HOME="$scratch/home"
export WEBHOOK_TEST_DIR="$scratch"
export XDG_STATE_HOME="$scratch/local-state"

fail() {
  printf '%s\n' "$*" >&2
  cat "$scratch/service.log" "$scratch/nix.log" "$scratch/postgres.log" "$scratch/gitlab.log" >&2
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
if [[ $* == 'eval --json --no-update-lock-file .#lib.provider.tackProjects' ]]; then
  if [[ -e "$d/tack-evaluation-failed" ]]; then
    printf 'Fixture Tack evaluation failed.\n' >&2
    exit 2
  fi
  cat "$d/tack-projects.json"
  exit
fi
case "$PWD" in
  "$d/checkout"|"$d/managed-checkout"|*/hostenv-provider-publication-*/checkout|*/deployment-key-*) ;;
  *) exit 9 ;;
esac
case " $* " in
  ' run .#hostenv-provider -- plan ')
    if [[ "$PWD" == */deployment-key-* ]]; then
      grep -Fq "\"$(cut -d' ' -f1,2 "$d/managed-state/deployment-ssh/id_ed25519.pub")\"" flake.nix
      if [[ ! -e "$d/omit-deployment-key" ]]; then
        jq --arg key "$(cut -d' ' -f1,2 "$d/managed-state/deployment-ssh/id_ed25519.pub")" \
          '.nodes.node1.provider.deployPublicKeys += [$key]' generated/plan.json > generated/next.json
        mv generated/next.json generated/plan.json
      fi
      exit
    fi
    test "$PWD" != "$d/checkout"
    jq '.environments.registration = {providerInput:"fixture__new", node:"node1", hostenv:{organisation:"fixture", project:"new"}}' \
      generated/plan.json > generated/next.json
    mv generated/next.json generated/plan.json
    git add -- generated/plan.json ;;
  ' run .#hostenv-provider -- plan --update-projects '*)
    test "$7" = --webhook-project
    test "$6" = "$8"
    test "$#" = 8
    case "$6" in
      acme__site) org=acme ;;
      manual__site) org=manual ;;
      *) exit 9 ;;
    esac
    if [[ -e "$d/missing-input" ]]; then
      printf 'Provider input %s is missing from flake.nix.\n' "$6" >&2
      exit 2
    fi
    if [[ -e "$d/removal" ]]; then
      printf '%s\n' 'The updated plan removes environments main. Run an unfiltered deploy after reviewing the removal.' >&2
      exit 3
    fi
    cp "$d/candidate-plan.json" generated/plan.json
    cp "$d/lock-content" .tack/pins.lock.json
    if [[ "$PWD" == */hostenv-provider-publication-*/checkout ]]; then
      git add -- generated/plan.json .tack/pins.lock.json
    fi
    jq -c --arg org "$org" '[.environments[] | select(.hostenv.organisation == $org) | .node] | unique' generated/plan.json ;;
  *' -- deploy --node node1 '|*' -- deploy --environment main --expected-node node1 ')
    printf '%s\n' 'attempt' >> "$d/deployments"
    if [[ "$PWD" == "$d/managed-checkout" || "$PWD" == */hostenv-provider-publication-*/checkout ]]; then
      git rev-parse HEAD >> "$d/deployment-commits"
    fi
    if [[ -e "$d/offered-key.pub" ]] && ! grep -Fq "$(cut -d' ' -f2 < "$d/offered-key.pub")" "$HOME/.ssh/known_hosts" 2>/dev/null; then
      printf 'Host key verification failed.\n' >&2
      exit 1
    fi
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
printf '%s\n' '{}' > "$scratch/tack-projects.json"
chmod +x "$scratch/bin/nix"
export PATH="$scratch/bin:$PATH"

printf '{}\n' > "$scratch/repository/flake.nix"
mkdir "$scratch/repository/.tack"
printf '{}\n' > "$scratch/repository/.tack/default.nix"
printf '[inputs]\n' > "$scratch/repository/.tack/pins.toml"
printf '{}\n' > "$scratch/repository/.tack/pins.lock.json"
printf '#!%s\n' "$BASH" > "$scratch/bin/tack"
cat >> "$scratch/bin/tack" <<'MOCK'
set -euo pipefail
if [[ "$*" == 'update -- fixture__new' ]]; then
  jq '.fixture__new = {rev:"abc"}' .tack/pins.lock.json > .tack/update.json
  mv .tack/update.json .tack/pins.lock.json
else
  printf 'tack 2.0.0\n'
fi
MOCK
chmod +x "$scratch/bin/tack"
printf '%s\n' '{"root":"root","nodes":{"root":{"inputs":{"acme__site":"acme","manual__site":"manual"}}}}' > "$scratch/lock-content"
git -C "$scratch/repository" init -q
git -C "$scratch/repository" add -- flake.nix .tack
git -C "$scratch/repository" -c user.name='Test' -c user.email='test@example.test' commit -qm 'Create provider fixture.'
git clone --quiet "$scratch/repository" "$checkout"
mkdir "$checkout/generated"
printf '%s\n' '{"environments":{"main":{"node":"node1","hostenv":{"organisation":"acme","project":"site","projectNameHash":"current-env"}},"manual":{"node":"node1","hostenv":{"organisation":"manual","project":"site","projectNameHash":"manual-env"}},"foreign":{"node":"node1","hostenv":{"organisation":"manual","project":"site","projectNameHash":"foreign-env"}}}}' > "$scratch/candidate-plan.json"
touch "$scratch/deployments" "$scratch/nix.log" "$scratch/service.log"

initdb -D "$scratch/db" --no-locale -A trust > "$scratch/init.log"
pg_ctl -D "$scratch/db" -o "-h '' -k $scratch -c dynamic_shared_memory_type=mmap" -l "$scratch/postgres.log" -w start
service_pid=
worker_pid=
peer_pid=
gitlab_pid=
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
trap 'rm -f "$scratch/hold"; stop_peer; stop_service; if [[ -n $worker_pid ]]; then kill "$worker_pid" 2>/dev/null || true; wait "$worker_pid" 2>/dev/null || true; fi; if [[ -n $gitlab_pid ]]; then kill "$gitlab_pid" 2>/dev/null || true; fi; pg_ctl -D "$scratch/db" -m fast stop >/dev/null' EXIT

openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=localhost \
  -addext 'subjectAltName=DNS:localhost,IP:127.0.0.1' -keyout "$scratch/gitlab.key" -out "$scratch/gitlab.crt" >/dev/null 2>&1
export SSL_CERT_FILE="$scratch/gitlab.crt"
node - "$scratch" >"$scratch/gitlab.log" 2>&1 <<'JS' &
const fs = require('node:fs');
const https = require('node:https');
const { spawn } = require('node:child_process');
const dir = process.argv[2];
const server = https.createServer({
  key: fs.readFileSync(dir + '/gitlab.key'),
  cert: fs.readFileSync(dir + '/gitlab.crt'),
}, (req, res) => {
  const imported = { id: 701, path_with_namespace: 'fixture/subgroup/imported', name: 'Imported' };
  const original = { id: 700, path_with_namespace: 'fixture/original', name: 'Original' };
  const results = {
    'GET /api/v4/projects/1': { id: 1, path_with_namespace: 'acme/site', name: 'Site' },
    'GET /api/v4/projects/700': original,
    'GET /api/v4/projects/fixture%2Fsubgroup%2Fimported': imported,
    'POST /api/v4/projects/701/hooks': { id: 801, url: 'https://hosting.test/webhook/fixture' },
    'GET /api/v4/projects/702': { id: 702, path_with_namespace: 'fixture/new', name: 'New' },
    'POST /api/v4/projects/702/hooks': { id: 802, url: 'https://hosting.test/webhook/new' },
  };
  const request = req.method + ' ' + req.url;
  const result = results[request];
  console.log(request);
  const url = new URL(req.url, 'https://localhost');
  if (url.pathname.startsWith('/provider-origin/')) {
    if (req.headers.authorization !== 'Basic ' + Buffer.from('publisher:fixture-password').toString('base64')) {
      res.writeHead(401, { 'WWW-Authenticate': 'Basic realm="provider fixture"' }).end();
      return;
    }
    const git = spawn('git', ['http-backend'], { env: {
      ...process.env,
      GIT_PROJECT_ROOT: dir,
      GIT_HTTP_EXPORT_ALL: '1',
      PATH_INFO: url.pathname,
      QUERY_STRING: url.search.slice(1),
      REQUEST_METHOD: req.method,
      CONTENT_TYPE: req.headers['content-type'] || '',
      REMOTE_USER: 'publisher',
    }, stdio: ['pipe', 'pipe', 'inherit'] });
    req.pipe(git.stdin);
    let headers = Buffer.alloc(0);
    git.stdout.on('data', chunk => {
      if (res.headersSent) return res.write(chunk);
      headers = Buffer.concat([headers, chunk]);
      const end = headers.indexOf('\r\n\r\n');
      if (end === -1) return;
      for (const header of headers.subarray(0, end).toString().split('\r\n')) {
        const colon = header.indexOf(':');
        const name = header.slice(0, colon);
        const value = header.slice(colon + 1).trim();
        if (name.toLowerCase() === 'status') res.statusCode = parseInt(value, 10);
        else res.setHeader(name, value);
      }
      res.flushHeaders();
      res.write(headers.subarray(end + 4));
    });
    git.stdout.on('end', () => res.end());
  } else if (request === 'POST /oauth/token') {
    let body = '';
    req.on('data', chunk => { body += chunk; });
    req.on('end', () => {
      const code = new URLSearchParams(body).get('code');
      if (!['admin', 'user', 'renewed', 'renamed', 'reused'].includes(code)) return res.writeHead(400).end();
      res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({
        access_token: 'sign-in-' + code, token_type: 'Bearer', scope: 'api read_repository',
      }));
    });
  } else if (request === 'GET /api/v4/user' && /^Bearer sign-in-(admin|user|renewed|renamed|reused)$/.test(req.headers.authorization)) {
    const signIn = req.headers.authorization.slice('Bearer sign-in-'.length);
    const accounts = {
      admin: { id: 42, username: 'admin', name: 'Admin' },
      renewed: { id: 42, username: 'admin', name: 'Admin' },
      user: { id: 43, username: 'user', name: 'Admin' },
      renamed: { id: 42, username: 'renamed-admin', name: 'Admin' },
      reused: { id: 44, username: 'admin', name: 'Other User' },
    };
    res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify(accounts[signIn]));
  } else if (!['Bearer fixture-token', 'Bearer sign-in-admin'].includes(req.headers.authorization)) {
    res.writeHead(401).end();
  } else if (request === 'POST /api/v4/projects/702/hooks' && fs.existsSync(dir + '/reject-webhook')) {
    res.writeHead(403).end();
  } else if (result) {
    if (result.path_with_namespace) {
      result.http_url_to_repo = 'https://localhost:' + server.address().port + '/' + result.path_with_namespace + '.git';
    }
    res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify(result));
  } else {
    res.writeHead(404).end();
  }
});
server.listen(0, '127.0.0.1', () => console.log('port ' + server.address().port));
JS
gitlab_pid=$!
gitlab_listening() {
  gitlab_port=$(sed -n 's/^port //p' "$scratch/gitlab.log")
  [[ -n $gitlab_port ]]
}
wait_for gitlab_listening
gitlab_host="localhost:$gitlab_port"
jq -nc --arg host "$gitlab_host" '{
  fixture__original: { url: "git+https://gitlab.test/unrelated/project.git" },
  imported__alias: { source: { type: "gitlab", host: $host, owner: "fixture/subgroup", repo: "imported" } }
}' > "$scratch/tack-projects.json"
createdb -h "$scratch" hostenv_provider
db() { psql -X -qAt -h "$scratch" -d hostenv_provider -v ON_ERROR_STOP=1 "$@"; }
db -c "ALTER DATABASE hostenv_provider SET idle_in_transaction_session_timeout = '500ms'"

db <<'SQL'
CREATE TABLE projects (
  id SERIAL PRIMARY KEY, org TEXT NOT NULL, project TEXT NOT NULL,
  git_host TEXT NOT NULL, repo_id BIGINT NOT NULL, repo_url TEXT NOT NULL,
  repo_path TEXT NOT NULL, flake_input TEXT NOT NULL, default_env_hash TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(), updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (git_host, repo_id), UNIQUE (org, project)
);
CREATE TABLE webhook_events (
  id BIGSERIAL PRIMARY KEY, project_id INTEGER UNIQUE REFERENCES projects(id) ON DELETE CASCADE,
  legacy_org TEXT, legacy_project TEXT, generation BIGINT NOT NULL DEFAULT 1,
  available_at TIMESTAMPTZ NOT NULL DEFAULT now(), UNIQUE (legacy_org, legacy_project),
  CHECK ((project_id IS NOT NULL AND legacy_org IS NULL AND legacy_project IS NULL)
     OR (project_id IS NULL AND legacy_org IS NOT NULL AND legacy_project IS NOT NULL))
);
INSERT INTO projects (org, project, git_host, repo_id, repo_url, repo_path, flake_input, default_env_hash)
VALUES ('fixture','stable','gitlab.test',90,'https://gitlab.test/fixture/stable','fixture/stable','fixture__stable','project-' || lpad('9',48,'0')),
       ('fixture','old','gitlab.test',91,'https://gitlab.test/fixture/old','fixture/old','fixture__old','current-env');
INSERT INTO webhook_events (project_id, available_at) SELECT id, 'infinity' FROM projects;
INSERT INTO webhook_events (legacy_org, legacy_project, available_at) VALUES ('fixture','file','infinity');
SQL

jq -n --arg dir "$scratch" --arg gitlab "$gitlab_host" '{
  dataDir: ($dir + "/checkout"), flakeRoot: ".",
  listenSocket: ($dir + "/service.sock"),
  webhookHost: "hosting.test", uiBasePath: "/ui", uiBaseUrl: "https://hosting.test",
  dbUri: ("host=" + $dir + " dbname=hostenv_provider"), gitlabOAuthSecretsFile: null, gitlabHosts: [$gitlab],
  gitConfigFile: ($dir + "/private files/gitconfig"), gitCredentialsFile: ($dir + "/private files/git-credentials")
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

expect_startup_error() {
  local config=$1 message=$2 log=$3 status=0
  timeout 10 "$service" --config "$config" > "$log" 2>&1 || status=$?
  if [[ $status != 1 ]] || ! grep -Fq "$message" "$log"; then
    cat "$log" >&2
    fail "Expected the service to stop with: $message"
  fi
}
expect_startup_error "$scratch/config.json" 'The provider plan is missing' "$scratch/missing-plan.log"
[[ ! -e "$scratch/service.sock" && ! -e "$checkout/generated/state.json" ]] ||
  fail "Startup without a plan opened the socket or created empty reservations."
[[ $(db -c "SELECT repo_id FROM webhook_events JOIN projects ON projects.id = webhook_events.project_id WHERE webhook_address = 'project-' || lpad('9',48,'0')") == 90 &&
   $(db -c 'SELECT count(*) FROM webhook_events') == 1 ]] ||
  fail "Removing legacy URLs did not preserve the pending project-address delivery."
db -c 'DELETE FROM projects WHERE repo_id IN (90, 91)'
cp "$scratch/candidate-plan.json" "$checkout/generated/plan.json"
expect_startup_error "$scratch/config.json" 'The provider state is missing' "$scratch/missing-state.log"
printf '{}\n' > "$checkout/generated/state.json"

touch "$scratch/tack-evaluation-failed"
expect_startup_error "$scratch/config.json" 'Fixture Tack evaluation failed.' "$scratch/tack-evaluation.log"
[[ ! -e "$scratch/service.sock" ]] || fail "A failed Tack evaluation opened the migration UI."
rm "$scratch/tack-evaluation-failed"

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
cp -R "$checkout/generated" "$scratch/different-checkout/generated"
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
peer_ready() {
  kill -0 "$peer_pid" 2>/dev/null || fail "The second instance using the same checkout exited."
  [[ $(curl --silent --max-time 3 --unix-socket "$scratch/peer.sock" --output /dev/null \
    --write-out '%{http_code}' http://localhost/ui/login) == 200 ]]
}
wait_for peer_ready

address="project-$(printf '%048d' 1)"
retry_address="project-$(printf '%048d' 2)"
db <<'SQL'
INSERT INTO projects (org, project, git_host, repo_id, repo_url, repo_path, flake_input, webhook_address)
VALUES ('acme','site','gitlab.test',1,'https://gitlab.test/acme/site','acme/site','acme__site','project-' || lpad('1',48,'0')),
       ('manual','site','gitlab.test',2,'https://gitlab.test/manual/site','manual/site','manual__site','project-' || lpad('2',48,'0'));
INSERT INTO webhooks (project_id, secret) SELECT id, 'db-token' FROM projects;
INSERT INTO gitlab_tokens (project_id, git_host, token, scopes)
SELECT id, 'gitlab.test', 'fixture-oauth-token', 'read_repository' FROM projects WHERE repo_id = 1;
INSERT INTO users (gitlab_user_id, username, name, role) VALUES (42,'admin','Admin','admin'),(43,'user','User','user');
INSERT INTO sessions (id,user_id,csrf_token,expires_at) SELECT username,id,'csrf',now()+interval '1 day' FROM users;
SQL

[[ $(http --cookie hostenv_session=admin http://localhost/ui) == 200 ]] || fail "An admin could not restore their session."
[[ $(http --cookie hostenv_session=user http://localhost/ui) == 403 ]] || fail "A regular user could open the admin page."

db -v fixture_host="$gitlab_host" <<'SQL'
INSERT INTO projects (org, project, git_host, repo_id, repo_url, repo_path, flake_input, webhook_address)
VALUES ('fixture', 'original', :'fixture_host', 700, 'https://' || :'fixture_host' || '/fixture/original.git',
        'fixture/original', 'fixture__original', 'project-' || lpad('7',48,'0'));
INSERT INTO webhooks (project_id, secret) SELECT id, 'original-secret' FROM projects WHERE repo_id = 700;
INSERT INTO gitlab_tokens (user_id, git_host, token, scopes)
SELECT id, :'fixture_host', 'fixture-token', 'api read_repository' FROM users WHERE username = 'admin';
SQL
route_query="SELECT flake_input, webhook_address, secret FROM projects JOIN webhooks ON project_id = projects.id WHERE repo_id = 700"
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
db -c 'DELETE FROM projects WHERE repo_id = 700'

# A migrated project is visible and can be registered using its actual pin.
[[ $(http --cookie hostenv_session=admin http://localhost/ui) == 200 ]] &&
  grep -Fq 'imported__alias' "$scratch/response" &&
  grep -Fq 'Not registered' "$scratch/response" ||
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
cp "$scratch/imported-plan.json" "$checkout/generated/plan.json"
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
[[ $(http --cookie hostenv_session=admin http://localhost/ui) == 200 ]] &&
  grep -Fq '<td>Enabled</td>' "$scratch/response" &&
  [[ $(grep -o '<code>imported__alias</code>' "$scratch/response" | wc -l) == 1 ]] ||
  fail "The registered project was duplicated or did not show automatic updates as enabled."

token_delivery 401 "$address" wrong-token
token_delivery 404 current-env db-token
token_delivery 404 project-missing db-token
delivery 415 "$address" -H 'Content-Type: text/plain' -H 'X-Gitlab-Token: db-token'
queue_empty || fail "An unauthenticated or unsupported request entered the queue."

touch "$scratch/hold"
signature=$(printf '%s' '{ "test": 1 }' | openssl dgst -sha256 -hmac db-token -hex)
delivery 202 "$address" -H 'Content-Type: application/json' -H "X-Hub-Signature-256: sha256=${signature##* }"
wait_for deployments 1
[[ $(db -c "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND state = 'idle in transaction'") == 0 ]] ||
  fail "The worker held an open transaction during deployment."
token_delivery 202 "$address" db-token
token_delivery 202 "$address" db-token
[[ $(db -c 'SELECT generation FROM webhook_events') == 3 ]] || fail "Deliveries during deployment did not coalesce."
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

touch "$scratch/fail"
delivery 202 "$retry_address" -H 'Content-Type: application/octet-stream' -H 'X-Gitlab-Token: db-token'
wait_for queued_for_retry
stop_service
[[ $(db -c "SELECT count(*) FROM webhook_events JOIN projects ON projects.id = webhook_events.project_id WHERE projects.repo_id = 2") == 1 ]] ||
  fail "The failed delivery did not survive shutdown."
rm "$scratch/fail"
db -c 'UPDATE webhook_events SET available_at = now()'
start_service
wait_for queue_empty
deployments 5 || fail "The worker did not retry the saved delivery after restart."
credential_file="$scratch/private files/git-credentials"
[[ $(stat -c %a "$credential_file") == 600 && $(stat -c %a "$credential_file.config") == 600 && ! -e "$checkout/git-credentials" ]] ||
  fail "The generated Git credentials were missing, exposed or inside the checkout."
if ! printf 'protocol=https\nhost=gitlab.test\npath=acme/site\n\n' |
  GIT_CONFIG_GLOBAL="$scratch/private files/gitconfig" GIT_TERMINAL_PROMPT=0 git credential fill |
  grep -Fxq 'password=fixture-oauth-token'; then
  fail "Git could not read the generated OAuth credential outside the checkout."
fi

jq '.environments += {
      extra: (.environments.main | .node = "node2"),
      move: (.environments.main | .node = "node3"),
      skipped: (.environments.main | .node = "node4")
    }' \
  "$checkout/generated/plan.json" > "$scratch/candidate-plan.json"
fleet_log_start=$(wc -l < "$scratch/service.log")
token_delivery 202 "$address" db-token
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

cp "$checkout/.tack/pins.lock.json" "$scratch/accepted.lock"
jq '.fixture = "removal candidate"' "$scratch/accepted.lock" > "$scratch/lock-content"
touch "$scratch/removal"
token_delivery 202 "$address" db-token
wait_for queue_empty
deployments 6 || fail "Environment removal reached deployment."
cmp "$scratch/accepted.lock" "$checkout/.tack/pins.lock.json" || fail "The worker published a lock that removes an environment."
jq -e '.environments.main' "$checkout/generated/plan.json" >/dev/null

rm "$scratch/removal"
touch "$scratch/missing-input"
: > "$scratch/nix.log"
token_delivery 202 "$address" db-token
wait_for queue_empty
grep -Fq 'Provider input acme__site is missing from flake.nix' "$scratch/service.log" ||
  fail "The worker did not report the missing project input."
[[ $(wc -l < "$scratch/nix.log") == 1 ]] ||
  fail "The worker continued planning or deploying after finding that the project input was missing."
cmp "$scratch/accepted.lock" "$checkout/.tack/pins.lock.json" || fail "The worker published a lock for a missing project input."
# Exercise the approval flow against a local SSH fixture and the real queue.
rm "$scratch/missing-input"
ssh-keygen -q -t ed25519 -N "" -f "$scratch/first-key"
ssh-keygen -q -t ed25519 -N "" -f "$scratch/rotated-key"
ssh-keygen -q -t ed25519 -N "" -f "$scratch/later-key"
ssh-keygen -q -t rsa -b 2048 -N "" -f "$scratch/rsa-key"
cp "$scratch/first-key.pub" "$scratch/offered-key.pub"
printf 'ssh-ed25519,rsa-sha2-512,rsa-sha2-256\n' > "$scratch/host-key-algorithms"
printf '#!%s\n' "$BASH" > "$scratch/bin/ssh"
cat >> "$scratch/bin/ssh" <<'MOCK'
if [[ $1 == -G ]]; then
  printf 'hostname backend.test\nport 2222\nuserknownhostsfile %s/.ssh/known_hosts\n' "$HOME"
  printf 'identityfile ~/.ssh/id_rsa\nidentityfile ~/.ssh/id_ed25519\n'
  printf 'hostkeyalgorithms %s\n' "$(cat "$WEBHOOK_TEST_DIR/host-key-algorithms")"
elif ! grep -Fq "$(cut -d' ' -f2 < "$WEBHOOK_TEST_DIR/offered-key.pub")" "$HOME/.ssh/known_hosts" 2>/dev/null; then
  if [[ -e "$HOME/.ssh/known_hosts" ]]; then printf "REMOTE HOST IDENTIFICATION HAS CHANGED\n" >&2; fi
  printf 'Host key verification failed.\n' >&2
  exit 255
elif [[ -e "$WEBHOOK_TEST_DIR/ssh-auth-fails" ]]; then
  printf 'Permission denied (publickey).\n' >&2
  exit 255
fi
MOCK
printf '#!%s\n' "$BASH" > "$scratch/bin/ssh-keyscan"
cat >> "$scratch/bin/ssh-keyscan" <<'MOCK'
test "$*" = '-T 4 -p 2222 backend.test' || exit 1
while read -r kind raw comment; do
  printf '[backend.test]:2222 %s %s\n' "$kind" "$raw"
done < <(cat "$WEBHOOK_TEST_DIR/rsa-key.pub" "$WEBHOOK_TEST_DIR/offered-key.pub")
MOCK
chmod +x "$scratch/bin/ssh" "$scratch/bin/ssh-keyscan"
jq '. + {hostenvHostname:"hosting.test", nodes:{node1:{provider:{deployPublicKeys:["ssh-ed25519 existing-operator"]}}}, nodeConnections:{node1:{hostname:"backend.test",sshOpts:["-p","2222"]}}}
  | .environments |= with_entries(select(.value.node == "node1"))' \
  "$scratch/candidate-plan.json" > "$scratch/ssh-plan"
cp "$scratch/ssh-plan" "$scratch/candidate-plan.json"
token_delivery 202 "$address" db-token
waiting_for_key() { [[ $(db -c 'SELECT waiting_for_host_key FROM webhook_events') == t ]]; }
wait_for waiting_for_key
[[ $(http --cookie hostenv_session=admin http://localhost/ui) == 200 ]] &&
  grep -Fq 'Review SSH host keys' "$scratch/response" ||
  fail "The admin dashboard did not show that deployments were waiting for SSH access."
keys_url=http://localhost/ui/host-keys
first=$(ssh-keygen -lf "$scratch/first-key.pub" | cut -d' ' -f2)
rsa=$(ssh-keygen -lf "$scratch/rsa-key.pub" | cut -d' ' -f2)
rotated=$(ssh-keygen -lf "$scratch/rotated-key.pub" | cut -d' ' -f2)
later=$(ssh-keygen -lf "$scratch/later-key.pub" | cut -d' ' -f2)
approve() {
  local session=$1 csrf=$2 old=$3 proposed=$4
  http --cookie "hostenv_session=$session" --data-urlencode "csrf=$csrf" \
    --data 'action=approve&node=node1' --data-urlencode 'address=[backend.test]:2222' \
    --data-urlencode "previous=$old" --data-urlencode "fingerprint=$proposed" "$keys_url"
}
[[ $(http --cookie hostenv_session=admin "$keys_url") == 200 ]] &&
  grep -Fq "<strong>Recommended</strong><code>ssh-ed25519 $first</code>" "$scratch/response" &&
  grep -Fq "<summary>Other host keys</summary>" "$scratch/response" &&
  grep -Fq 'Trust this key and retry' "$scratch/response" ||
  fail "The page did not recommend the offered Ed25519 key ahead of the RSA key."
printf 'rsa-sha2-512,rsa-sha2-256,ssh-ed25519\n' > "$scratch/host-key-algorithms"
[[ $(http --cookie hostenv_session=admin "$keys_url") == 200 ]] &&
  grep -Fq "<strong>Recommended</strong><code>ssh-rsa $rsa</code>" "$scratch/response" ||
  fail "The page did not follow the configured RSA SHA-2 preference."
[[ $(approve user csrf "" "$first") == 403 && $(approve admin wrong "" "$first") == 403 ]] &&
  [[ ! -e "$HOME/.ssh/known_hosts" ]] ||
  fail "Approval accepted a regular user or a mismatched CSRF token."
printf 'ssh-ed25519,rsa-sha2-512,rsa-sha2-256\n' > "$scratch/host-key-algorithms"
touch "$scratch/ssh-auth-fails"
[[ $(approve admin csrf "" "$first") == 200 ]] &&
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
[[ $(generate_identity admin csrf) == 200 ]] &&
  grep -Fq 'already has an SSH identity' "$scratch/response" &&
  [[ ! -e "$deployment_key" && ! -e "$HOME/.ssh/id_ed25519" ]] ||
  fail "Key setup ignored an existing configured deployment identity."
rm "$HOME/.ssh/id_rsa"
[[ $(generate_identity admin csrf) == 200 ]] &&
  [[ $(stat -c %a "$deployment_key") == 600 && $(stat -c %a "$(dirname "$deployment_key")") == 700 ]] &&
  [[ $(readlink "$HOME/.ssh/id_ed25519") == "$deployment_key" ]] &&
  [[ $(ssh-keygen -y -f "$HOME/.ssh/id_ed25519" | cut -d' ' -f1,2) == "$(cut -d' ' -f1,2 < "$deployment_key.pub")" ]] &&
  grep -Fq "$(cat "$deployment_key.pub")" "$scratch/response" &&
  grep -Fq 'provider.deployPublicKeys' "$scratch/response" &&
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
  grep -Fq 'Replace trusted key and retry' "$scratch/response" ||
  fail "The admin could not compare the existing key with the rotated key."
cp "$scratch/later-key.pub" "$scratch/offered-key.pub"
[[ $(approve admin csrf "$first" "$rotated") == 200 ]] &&
  grep -Fq 'keys changed since you opened this page' "$scratch/response" &&
  waiting_for_key ||
  fail "An approval for a stale fingerprint resumed deployment."
[[ $(approve admin csrf "$first" "$later") == 200 ]] ||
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
jq '.environments.main.providerInput = "acme__site"' \
  "$scratch/candidate-plan.json" > "$scratch/self-plan.json"
cp "$scratch/self-plan.json" "$scratch/candidate-plan.json"
cp "$scratch/self-plan.json" "$checkout/generated/plan.json"
"$service" --worker --config "$scratch/config.json" >> "$scratch/service.log" 2>&1 &
worker_pid=$!
start_service
: > "$scratch/nix.log"
touch "$scratch/hold"
token_delivery 202 "$address" db-token
wait_for grep -Fxq 'run .#hostenv-provider -- deploy --environment main --expected-node node1' "$scratch/nix.log"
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
[[ $(grep -c -- '-- deploy --environment main --expected-node node1' "$scratch/nix.log") == 1 ]] &&
  ! grep -Fq -- '-- deploy --node' "$scratch/nix.log" ||
  fail "The service update deployed unrelated profiles or ran twice."

stop_service
db -c 'CREATE DATABASE hostenv_managed'
printf 'client_id=fixture\nclient_secret=fixture\n' > "$scratch/oauth"
jq --arg dir "$scratch" --arg gitlab "$gitlab_host" --arg other "127.0.0.1:$gitlab_port" '
  .dataDir = ($dir + "/managed-checkout") |
  .dbUri = ("host=" + $dir + " dbname=hostenv_managed") |
  .gitlabOAuthSecretsFile = ($dir + "/oauth") |
  .gitlabHosts = [$gitlab, $other] |
  .gitConfigFile = ($dir + "/managed-state/gitconfig") |
  .gitCredentialsFile = ($dir + "/managed-state/git-credentials") |
  .workerGenerationFile = null |
  .repository = {url:"ssh://git@ssh-alias.test:443/example/provider.git", branch:"main", identity:{host:$gitlab, id:"1"}} |
  .initialAdmin = {issuer:("https://" + $gitlab), username:"Admin"}
' "$scratch/config.json" > "$scratch/managed.json"
mv "$scratch/managed.json" "$scratch/config.json"
jq 'del(.initialAdmin)' "$scratch/config.json" > "$scratch/invalid-admin.json"
expect_startup_error "$scratch/invalid-admin.json" 'Set initialAdmin to the GitLab account' "$scratch/invalid-admin.log"
jq '.gitlabOAuthSecretsFile = null' "$scratch/config.json" > "$scratch/invalid-admin.json"
expect_startup_error "$scratch/invalid-admin.json" 'Set gitlabOAuthSecretsFile to the GitLab OAuth secrets file' "$scratch/invalid-admin.log"
jq '.initialAdmin.issuer = "https://other.test"' "$scratch/config.json" > "$scratch/invalid-admin.json"
expect_startup_error "$scratch/invalid-admin.json" 'Set initialAdmin.issuer to the HTTPS origin' "$scratch/invalid-admin.log"
jq '.repository.identity.host = "https://gitlab.test"' "$scratch/config.json" > "$scratch/invalid-repository.json"
expect_startup_error "$scratch/invalid-repository.json" 'Set repository.identity.host to the Git service hostname' "$scratch/invalid-repository.log"
printf 'client_id=fixture\nclient_secret=\n' > "$scratch/empty-oauth"
jq --arg file "$scratch/empty-oauth" '.gitlabOAuthSecretsFile = $file' "$scratch/config.json" > "$scratch/invalid-admin.json"
expect_startup_error "$scratch/invalid-admin.json" 'Set client_id and client_secret' "$scratch/invalid-admin.log"
for invalid_username in '' '@admin' 'https://gitlab.test/admin' 'admin name'; do
  jq --arg username "$invalid_username" '.initialAdmin.username = $username' "$scratch/config.json" > "$scratch/invalid-admin.json"
  expect_startup_error "$scratch/invalid-admin.json" 'Set initialAdmin.username to the GitLab username without the @ prefix.' "$scratch/invalid-admin.log"
done
start_service
managed_db() { psql -h "$scratch" -d hostenv_managed -X -qAt -v ON_ERROR_STOP=1 "$@"; }
new_oauth_state() {
  local headers
  local start=http://localhost/ui/oauth/gitlab/start
  if [[ $# -eq 1 ]]; then start+="?host=$1"; fi
  headers=$(curl --silent --max-time 3 --unix-socket "$scratch/service.sock" --dump-header - \
    --output /dev/null "$start")
  sed -n 's/.*[?&]state=\([A-Za-z0-9]*\).*/\1/p' <<< "$headers"
}
callback=http://localhost/ui/oauth/gitlab/callback
user_state=$(new_oauth_state)
[[ -n "$user_state" && $(http "$callback?code=user&state=$user_state") == 302 ]] ||
  fail "The ordinary GitLab user could not sign in."
[[ $(managed_db -c 'SELECT count(*) FROM initial_admin_claim') == 0 ]] ||
  fail "An ordinary GitLab account with a matching display name claimed the initial administrator role."
other_state=$(new_oauth_state "127.0.0.1:$gitlab_port")
[[ -n "$other_state" && $(http "$callback?code=admin&state=$other_state") == 302 &&
   $(managed_db -c 'SELECT count(*) FROM initial_admin_claim') == 0 ]] ||
  fail "The same username at a different GitLab origin claimed administrator access."
first_state=$(new_oauth_state)
second_state=$(new_oauth_state)
http "$callback?code=admin&state=$first_state" > "$scratch/first-callback" &
first_callback=$!
http "$callback?code=admin&state=$second_state" > "$scratch/second-callback" &
second_callback=$!
wait "$first_callback" "$second_callback"
[[ $(cat "$scratch/first-callback") == 302 && $(cat "$scratch/second-callback") == 302 &&
   $(managed_db -c "SELECT count(*) FROM users WHERE role = 'admin'") == 1 &&
   $(managed_db -c 'SELECT count(*) FROM users WHERE gitlab_user_id = 42') == 2 &&
   $(managed_db -c 'SELECT count(*) FROM initial_admin_claim') == 1 &&
   $(http "$callback?code=admin&state=$first_state") == 400 ]] ||
  fail "Concurrent sign-ins did not grant one administrator with a single claim and single-use callbacks."
admin_session=$(managed_db -c "SELECT sessions.id FROM sessions JOIN users ON users.id=user_id WHERE role='admin' LIMIT 1")
user_session=$(managed_db -c "SELECT sessions.id FROM sessions JOIN users ON users.id=user_id WHERE role='user' LIMIT 1")
admin_csrf=$(managed_db -c "SELECT csrf_token FROM sessions WHERE id='$admin_session'")
setup_url=http://localhost/ui/setup
[[ $(http "$setup_url") == 302 && $(http --cookie "hostenv_session=$user_session" "$setup_url") == 403 ]] ||
  fail "Repository setup was accessible without an administrator session."
[[ $(http --cookie "hostenv_session=$admin_session" "$setup_url") == 200 ]] &&
  grep -Fq 'Connect provider repository' "$scratch/response" &&
  [[ ! -e "$scratch/managed-checkout" ]] ||
  fail "The service could not open repository setup before cloning."
[[ $(http --cookie "hostenv_session=$admin_session" --data 'csrf=wrong&action=generate-key' "$setup_url") == 403 ]] &&
  [[ ! -e "$scratch/managed-state/repository-ssh" ]] ||
  fail "Repository setup generated a key without a valid form token."
repository_key="$scratch/managed-state/repository-ssh/id_ed25519"
[[ $(http --cookie "hostenv_session=$admin_session" --data "csrf=$admin_csrf&action=generate-key" "$setup_url") == 302 ]] &&
  [[ $(stat -c %a "$repository_key") == 600 ]] &&
  [[ $(http --cookie "hostenv_session=$admin_session" "$setup_url") == 200 ]] &&
  grep -Fq "$(cat "$repository_key.pub")" "$scratch/response" &&
  ! grep -Fq 'PRIVATE KEY' "$scratch/response" ||
  fail "Repository setup did not display the public key from its separate private directory."

[[ $(http --cookie "hostenv_session=$admin_session" --data "csrf=$admin_csrf&action=connect" "$setup_url") == 409 ]] &&
  [[ ! -e "$scratch/managed-checkout" ]] ||
  fail "A failed repository connection left a partially installed checkout."

git init -q -b main "$scratch/provider-origin"
mkdir "$scratch/provider-origin/generated"
cp -r "$checkout/.tack" "$scratch/provider-origin/"
cat > "$scratch/provider-origin/flake.nix" <<'NIX'
{
  outputs = { self }:
    let pins = import ./.tack; in
    pins.hostenv.lib.provider.mkTackProvider {
      inherit self;
      modules = [{
        provider.deployPublicKeys = [
          "ssh-ed25519 existing-operator"
        ];
      }];
    };
}
NIX
cp "$checkout/generated/"{plan,state}.json "$scratch/provider-origin/generated/"
git -C "$scratch/provider-origin" add --force .
git -C "$scratch/provider-origin" -c user.email=fixture@example.test -c user.name=Fixture commit -qm 'Save a provider plan.'
git -C "$scratch/provider-origin" config receive.denyCurrentBranch updateInstead
mv "$scratch/bin/ssh" "$scratch/bin/ssh-node"
printf '#!%s\n' "$BASH" > "$scratch/bin/ssh"
cat >> "$scratch/bin/ssh" <<'MOCK'
set -euo pipefail
if [[ ${*: -1} == "git-upload-pack '/example/provider.git'" ]]; then
  case " $* " in
    *" -i $WEBHOOK_TEST_DIR/managed-state/repository-ssh/id_ed25519 "*) ;;
    *) exit 1 ;;
  esac
  exec git upload-pack "$WEBHOOK_TEST_DIR/provider-origin"
fi
if [[ ${*: -1} == "git-receive-pack '/example/provider.git'" ]]; then
  if [[ -e "$WEBHOOK_TEST_DIR/reject-push" ]]; then exit 1; fi
  exec git receive-pack "$WEBHOOK_TEST_DIR/provider-origin"
fi
exec "$WEBHOOK_TEST_DIR/bin/ssh-node" "$@"
MOCK
chmod +x "$scratch/bin/ssh"
rm "$HOME/.ssh/id_ed25519"
connection_redirect=$(curl --silent --max-time 10 --unix-socket "$scratch/service.sock" --output "$scratch/response" \
  --write-out '%{redirect_url}' --cookie "hostenv_session=$admin_session" \
  --data "csrf=$admin_csrf&action=connect" "$setup_url")
managed_key="$scratch/managed-state/deployment-ssh/id_ed25519"
[[ "$connection_redirect" == "$keys_url" ]] &&
  [[ $(git -C "$scratch/managed-checkout" rev-parse HEAD) == "$(git -C "$scratch/provider-origin" rev-parse HEAD)" ]] &&
  [[ $(readlink "$HOME/.ssh/id_ed25519") == "$managed_key" ]] &&
  [[ $(http --cookie "hostenv_session=$admin_session" "$keys_url") == 200 ]] &&
  grep -Fq "$(cut -d' ' -f1,2 "$managed_key.pub")" "$scratch/response" ||
  fail "Repository setup did not clone the provider, generate a deployment key and open SSH host keys."

git_origin() { git -C "$scratch/provider-origin" "$@"; }
commit_origin() { git_origin -c user.email=fixture@example.test -c user.name=Fixture commit -qam "$1"; }

key_action() {
  http --cookie "hostenv_session=$1" --data "csrf=$2&action=$3${4:-}" "$keys_url"
}
key_preview() {
  [[ $(http --cookie "hostenv_session=$admin_session" "$keys_url") == 200 ]] &&
    grep -Fq 'Commit and push deployment key' "$scratch/response"
}
key_page_shows() {
  [[ $(http --cookie "hostenv_session=$admin_session" "$keys_url") == 200 ]] &&
    grep -Fq "$1" "$scratch/response"
}
prepare_key() { [[ $(key_action "$admin_session" "$admin_csrf" prepare-deployment-key) == 302 ]]; }
preview_tree() { sed -n 's/.*name="tree" value="\([a-f0-9]*\)".*/\1/p' "$scratch/response"; }

cp "$scratch/provider-origin/flake.nix" "$scratch/original-key-flake"
sed -i '/"ssh-ed25519 existing-operator"/a\          "from=\\"restricted host\\" '"$(cut -d' ' -f1,2 "$managed_key.pub")"'"' "$scratch/provider-origin/flake.nix"
commit_origin 'Restrict the deployment key.'
restricted_base=$(git_origin rev-parse HEAD)
[[ $(key_action "$user_session" "$admin_csrf" prepare-deployment-key) == 403 &&
   $(key_action "$admin_session" wrong prepare-deployment-key) == 403 ]] &&
  prepare_key ||
  fail "Preparing a deployment key change did not require an authenticated administrator and form token."
wait_for key_page_shows 'Keep its existing entry and any SSH options.'
[[ $(git -C "$scratch/managed-checkout" rev-parse HEAD) == "$restricted_base" ]] &&
  ! grep -Fq 'Commit and push deployment key' "$scratch/response" ||
  fail "The preview ignored the restricted key on the latest provider branch."

cp "$scratch/original-key-flake" "$scratch/provider-origin/flake.nix"
commit_origin 'Restore the operator key list.'
touch "$scratch/omit-deployment-key"
prepare_key || fail "Could not prepare the deployment key with the simulated override."
wait_for key_page_shows 'The deployment key is missing from generated/plan.json for node1'
! grep -Fq 'Commit and push deployment key' "$scratch/response" ||
  fail "A deployment plan missing the service key was offered for publication."
rm "$scratch/omit-deployment-key"
prepare_key || fail "Could not prepare the deployment key after fixing the plan."
wait_for key_preview
key_tree=$(preview_tree)
printf '\n# Provider change made during review.\n' >> "$scratch/provider-origin/flake.nix"
commit_origin 'Update the provider during review.'
key_base=$(git_origin rev-parse HEAD)
[[ -n "$key_tree" && $(key_action "$admin_session" "$admin_csrf" publish-deployment-key '&tree=wrong') == 200 &&
   $(key_action "$admin_session" "$admin_csrf" publish-deployment-key "&tree=$key_tree") == 302 ]] ||
  fail "The deployment key change did not require approval of the exact preview."
wait_for key_page_shows 'The upstream branch has moved.'
[[ $(git_origin rev-parse HEAD) == "$key_base" ]] && prepare_key ||
  fail "Publishing a stale preview changed the branch or could not be retried."
wait_for key_preview
key_tree=$(preview_tree)
touch "$scratch/reject-push"
[[ -n "$key_tree" && $(key_action "$admin_session" "$admin_csrf" publish-deployment-key "&tree=$key_tree") == 302 ]] ||
  fail "Could not submit the refreshed deployment key preview."
wait_for key_page_shows 'Git did not confirm the push'
grep -q '<div class="alert">Git did not confirm the push.*Commit and push deployment key' "$scratch/response" &&
  [[ $(git_origin rev-parse HEAD) == "$key_base" ]] ||
  fail "The rejected push changed the branch or its error was hidden in the log."
rm "$scratch/reject-push"
[[ $(key_action "$admin_session" "$admin_csrf" publish-deployment-key "&tree=$key_tree") == 302 ]] ||
  fail "Could not retry publishing the reviewed deployment key."
key_published() {
  [[ $(http --cookie "hostenv_session=$admin_session" "$keys_url") == 200 ]] &&
    grep -Fq 'The deployment key was published' "$scratch/response"
}
wait_for key_published
[[ $(git -C "$scratch/managed-checkout" rev-parse HEAD) == "$(git -C "$scratch/provider-origin" rev-parse HEAD)" &&
   $(git -C "$scratch/provider-origin" rev-parse HEAD^) == "$key_base" ]] &&
  grep -Fq "$(cut -d' ' -f1,2 "$managed_key.pub")" "$scratch/provider-origin/flake.nix" &&
  grep -Fq 'ssh-ed25519 existing-operator' "$scratch/provider-origin/flake.nix" ||
  fail "Publishing the reviewed change did not add the deployment key alongside the existing key."

managed_db -v fixture_host="$gitlab_host" <<'SQL'
INSERT INTO projects (org, project, git_host, repo_id, repo_url, repo_path, flake_input, webhook_address)
VALUES ('acme','site',:'fixture_host',1,'https://' || :'fixture_host' || '/example/provider.git','example/provider','acme__site','project-' || lpad('1',48,'0'));
INSERT INTO webhooks (project_id, secret) SELECT id, 'db-token' FROM projects;
INSERT INTO gitlab_tokens (user_id, project_id, git_host, token, scopes)
SELECT users.id, projects.id, projects.git_host, 'registration-token', 'api read_repository'
FROM users JOIN projects ON users.gitlab_host = projects.git_host WHERE users.role = 'admin' AND projects.repo_id = 1;
SQL
managed_retry() { [[ $(managed_db -c 'SELECT count(*) FROM webhook_events WHERE available_at > now()') == 1 ]]; }
managed_pending() { [[ $(managed_db -c 'SELECT count(*) FROM provider_publication WHERE deploy_commit IS NULL') == 1 ]]; }
managed_empty() { [[ $(managed_db -c 'SELECT count(*) FROM webhook_events') == 0 ]]; }
resume_managed() { managed_db -c 'UPDATE webhook_events SET available_at = now()'; }
push_delivery() {
  local ref=$1 before=$2 after=$3
  [[ $(http -H 'X-Gitlab-Token: db-token' -H 'Content-Type: application/json' \
    --data "{\"ref\":\"$ref\",\"before\":\"$before\",\"after\":\"$after\"}" "http://localhost/webhook/$address") == 202 ]] ||
    fail "The provider rejected a push notification for $ref from $before to $after."
}
key_commit=$(git_origin rev-parse main)
[[ $(managed_db -c "SELECT count(*) FROM provider_published_push WHERE ref = 'refs/heads/main' AND before_commit = '$key_base' AND after_commit = '$key_commit'") == 1 ]] ||
  fail "Publishing the deployment key did not record its exact push transition."
push_delivery refs/heads/main "$key_base" "$key_commit"
managed_empty || fail "The deployment key push queued an automatic deployment."
base=$(git_origin rev-parse main)
printf '{"update":1}\n' > "$scratch/lock-content"
touch "$scratch/reject-push" "$scratch/fail"
token_delivery 202 "$address" db-token
wait_for managed_pending
wait_for managed_retry
proposal=$(managed_db -c 'SELECT proposed_commit FROM provider_publication')
[[ $(git_origin rev-parse main) == "$base" && ! -s "$scratch/deployment-commits" ]] ||
  fail "A rejected provider push changed the remote branch or reached deployment."
resume_managed
wait_for managed_retry
[[ $(managed_db -c 'SELECT proposed_commit FROM provider_publication') == "$proposal" ]] ||
  fail "The worker replaced a rejected proposal without a newer delivery."
# Model the remote accepting the push before the worker can record success.
# The worker must recover that publication even if another delivery arrives.
git_origin fetch -q "$scratch/managed-checkout" "refs/hostenv/proposals/$proposal"
git_origin merge --ff-only FETCH_HEAD
queued_generation=$(managed_db -c 'SELECT generation FROM webhook_events')
push_delivery refs/heads/main "$base" "$proposal"
[[ $(managed_db -c 'SELECT generation FROM webhook_events') == "$((queued_generation + 1))" ]] ||
  fail "The receiver suppressed a transition before the provider confirmed its push."
rm "$scratch/reject-push"
resume_managed
wait_for test -s "$scratch/deployment-commits"
wait_for managed_retry
[[ $(git_origin rev-parse main) == "$proposal" &&
   $(managed_db -c 'SELECT deploy_commit FROM provider_publication') == "$proposal" ]] ||
  fail "The worker did not recover the published revision before deployment."

renewal_state=$(new_oauth_state)
[[ $(http "$callback?code=renewed&state=$renewal_state") == 302 ]] ||
  fail "The GitLab account could not sign in to renew its deployment credential."
resume_managed
wait_for managed_retry
grep -Fxq "https://oauth2:sign-in-renewed@$gitlab_host/example/provider.git" "$scratch/managed-state/git-credentials" ||
  fail "The deployment retry did not use the credential from the project owner's latest sign-in."

manual_state=$(new_oauth_state)
[[ $(http "$callback?code=admin&state=$manual_state") == 302 ]] ||
  fail "The administrator could not sign in before renewing the existing registration."
publication_before=$(managed_db -c 'SELECT row_to_json(p) FROM provider_publication AS p')
[[ $(http --cookie "hostenv_session=$admin_session" --data "csrf=$admin_csrf&repo_id=1&org=acme&project=site" http://localhost/ui/add-project) == 200 ]] &&
  grep -Fq 'The GitLab credential was renewed' "$scratch/response" &&
  [[ $(managed_db -c "SELECT token FROM gitlab_tokens JOIN projects ON project_id=projects.id WHERE repo_id=1") == sign-in-admin &&
     $(managed_db -c 'SELECT row_to_json(p) FROM provider_publication AS p') == "$publication_before" ]] ||
  fail "Adding an existing project during deployment did not renew its stored credential or changed the saved deployment."

stop_service
git_origin -c user.name=Fixture -c user.email=fixture@example.test commit --allow-empty -qm 'Record an operator change.'
advanced=$(git_origin rev-parse main)
git -C "$scratch/managed-checkout" fetch -q "$scratch/provider-origin" main
git -C "$scratch/managed-checkout" merge --ff-only FETCH_HEAD
printf '{"update":2}\n' > "$scratch/lock-content"
rm "$scratch/fail"
attempts_before=$(wc -l < "$scratch/deployment-commits")
start_service
resume_managed
wait_for managed_empty
[[ $(git_origin rev-parse main) == "$advanced" &&
   $(git -C "$scratch/managed-checkout" rev-parse HEAD) == "$advanced" &&
   $(sort -u "$scratch/deployment-commits") == "$proposal" &&
   $(wc -l < "$scratch/deployment-commits") == "$((attempts_before + 1))" ]] ||
  fail "The restarted worker replanned or deployed a different revision."
attempts_before=$(wc -l < "$scratch/deployment-commits")
push_delivery refs/heads/main "$base" "$proposal"
managed_empty && [[ $(wc -l < "$scratch/deployment-commits") == "$attempts_before" ]] ||
  fail "The provider redeployed its own published commit."

printf '{"update":1}\n' > "$scratch/lock-content"
for ref in refs/heads/release refs/tags/v1 refs/heads/main; do
  # A different ref or a different previous tip makes this a separate push.
  before=$base
  if [[ $ref == refs/heads/main ]]; then before=$advanced; fi
  push_delivery "$ref" "$before" "$proposal"
  wait_for managed_empty
  attempts_before=$((attempts_before + 1))
  [[ $(wc -l < "$scratch/deployment-commits") == "$attempts_before" ]] ||
    fail "The provider suppressed a genuine push to $ref from $before."
done

printf '{"update":2}\n' > "$scratch/lock-content"
touch "$scratch/reject-push"
token_delivery 202 "$address" db-token
wait_for managed_retry
stale_proposal=$(managed_db -c 'SELECT proposed_commit FROM provider_publication')
git_origin -c user.name=Fixture -c user.email=fixture@example.test commit --allow-empty -qm 'Advance the branch during planning.'
new_parent=$(git_origin rev-parse main)
rm "$scratch/reject-push"
resume_managed
wait_for managed_retry
[[ $(managed_db -c 'SELECT count(*) FROM provider_publication') == 0 ]] ||
  fail "The provider kept a proposal based on the old branch tip."
resume_managed
wait_for managed_empty
proposal=$(git_origin rev-parse main)
[[ "$proposal" != "$stale_proposal" && $(git_origin rev-parse main^) == "$new_parent" ]] ||
  fail "The worker did not regenerate the proposal from the advanced branch."

printf '{"update":3}\n' > "$scratch/lock-content"
attempts_before=$(wc -l < "$scratch/deployment-commits")
touch "$scratch/fail"
token_delivery 202 "$address" db-token
wait_for managed_retry
published=$(git_origin rev-parse main)
[[ $(managed_db -c 'SELECT deploy_commit FROM provider_publication') == "$published" && "$published" != "$proposal" ]] ||
  fail "The worker did not publish and save the new revision before attempting deployment."

# A genuine delivery is waiting when the push notification for Hostenv's
# own commit arrives. Finishing the saved deployment must leave it queued.
push_delivery refs/heads/main "$advanced" "$new_parent"
generation=$(managed_db -c 'SELECT generation FROM webhook_events')
push_delivery refs/heads/main "$proposal" "$published"
[[ $(managed_db -c 'SELECT generation FROM webhook_events') == "$generation" ]] ||
  fail "A push notification for Hostenv's own commit changed the pending delivery."
rm "$scratch/fail"
resume_managed
wait_for managed_empty
[[ $(wc -l < "$scratch/deployment-commits") == "$((attempts_before + 3))" &&
   $(tail -n 3 "$scratch/deployment-commits" | sort -u) == "$published" ]] ||
  fail "Expected the failed deployment, its retry and one deployment for the genuine push."

before_registration=$(wc -l < "$scratch/deployment-commits")
add_managed_project() {
  http --cookie "hostenv_session=$admin_session" --data "csrf=$admin_csrf&repo_id=702&org=fixture&project=new" http://localhost/ui/add-project
}
touch "$scratch/reject-webhook"
[[ $(add_managed_project) == 500 ]] &&
  grep -Fq 'This attempt did not queue a provider update' "$scratch/response" &&
  grep -Fq 'GitLab could not create the project webhook' "$scratch/response" &&
  [[ $(managed_db -c 'SELECT count(*) FROM provider_publication') == 0 &&
     $(git_origin rev-parse main) == "$published" ]] &&
  managed_empty ||
  fail "A rejected GitLab webhook queued publication or failed to explain the partial registration."
rm "$scratch/reject-webhook"
[[ $(add_managed_project) == 200 ]] &&
  grep -Fq 'queued for publication' "$scratch/response" ||
  fail "Adding a project could not prepare and queue its provider update."
wait_for managed_empty
registered_plan=$(git_origin show main:generated/plan.json)
[[ $(jq -r '.environments.registration.providerInput' <<< "$registered_plan") == fixture__new &&
   $(git_origin rev-parse main^) == "$published" &&
   $(managed_db -c "SELECT webhook_id FROM webhooks JOIN projects ON project_id=projects.id WHERE repo_id=702") == 802 ]] ||
  fail "Project registration did not publish its pin and plan or register its webhook."
push_delivery refs/heads/main "$published" "$(git_origin rev-parse main)"
managed_empty && [[ $(wc -l < "$scratch/deployment-commits") == "$before_registration" ]] ||
  fail "Publication of a project registration unexpectedly deployed it."

reject_hook="$scratch/provider-origin/.git/hooks/pre-receive"
printf '#!%s\n' "$BASH" > "$reject_hook"
cat >> "$reject_hook" <<'HOOK'
while read -r _ revision _; do
  if git show "$revision:.tack/pins.lock.json" | grep -Fxq '{"rejected":true}'; then
    printf '%s\n' 'The fixture rejects this pin update.' >&2
    exit 1
  fi
done
exit 0
HOOK
chmod +x "$reject_hook"
before_rejection=$(git_origin rev-parse main)
printf '{"rejected":true}\n' > "$scratch/lock-content"
token_delivery 202 "$address" db-token
wait_for managed_pending
wait_for managed_retry
rejected=$(managed_db -c 'SELECT proposed_commit FROM provider_publication')
[[ $(git_origin rev-parse main) == "$before_rejection" ]] ||
  fail "The rejected update reached the published branch."
printf '{"corrected":true}\n' > "$scratch/lock-content"
token_delivery 202 "$address" db-token
resume_managed
wait_for managed_empty
corrected=$(git_origin rev-parse main)
[[ $(git_origin show main:.tack/pins.lock.json) == '{"corrected":true}' &&
   $(git_origin rev-parse main^) == "$before_rejection" &&
   $(tail -n 1 "$scratch/deployment-commits") == "$corrected" ]] &&
  ! git -C "$scratch/managed-checkout" show-ref --verify --quiet "refs/hostenv/proposals/$rejected" ||
  fail "The new delivery did not replace the rejected proposal and deploy the correction."

stop_service
mv "$scratch/managed-checkout" "$scratch/ssh-checkout"
https_repo="https://$gitlab_host/provider-origin"
git config --global "http.$https_repo.sslCAInfo" "$scratch/gitlab.crt"
git config --global "credential.$https_repo.helper" "store --file '$scratch/provider-credentials'"
printf 'https://publisher:fixture-password@%s\n' "$gitlab_host" > "$scratch/provider-credentials"
git_origin config http.receivepack true
managed_db -v url="$https_repo" <<'SQL'
UPDATE projects SET repo_url = :'url' WHERE repo_id = 1;
SQL
jq --arg remote "$https_repo" --arg generation "$scratch/worker-generation" '
  .repository.url = $remote | .workerGenerationFile = $generation
' "$scratch/config.json" > "$scratch/https.json"
mv "$scratch/https.json" "$scratch/config.json"
start_service
[[ $(http --cookie "hostenv_session=$admin_session" --data "csrf=$admin_csrf&action=connect" "$setup_url") == 302 ]] ||
  fail "Repository setup could not clone the private HTTPS provider with the service account's credential helper."
"$service" --worker --config "$scratch/config.json" >> "$scratch/service.log" 2>&1 &
worker_pid=$!
before_https=$(git_origin rev-parse main)
printf '{"update":4}\n' > "$scratch/lock-content"
token_delivery 202 "$address" db-token
wait_for managed_empty
[[ $(git_origin rev-parse main^) == "$before_https" &&
   $(tail -n 1 "$scratch/deployment-commits") == "$(git_origin rev-parse main)" ]] ||
  fail "The separate worker could not fetch and push the private HTTPS provider with the service account's credential helper."

renamed_state=$(new_oauth_state)
reused_state=$(new_oauth_state)
[[ $(http "$callback?code=renamed&state=$renamed_state") == 302 &&
   $(http "$callback?code=reused&state=$reused_state") == 302 &&
   $(managed_db -c "SELECT role FROM users WHERE username = 'renamed-admin' AND gitlab_user_id = 42") == admin &&
   $(managed_db -c "SELECT role FROM users WHERE username = 'admin' AND gitlab_user_id = 44") == user ]] ||
  fail "Reusing the initial username transferred administrator access away from the original account."

echo "Provider webhook queue, repository setup and publication tests passed."
