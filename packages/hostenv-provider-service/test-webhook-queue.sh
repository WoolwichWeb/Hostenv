#!/usr/bin/env bash
set -euo pipefail

service=$1
operations=$2
scratch=$(mktemp -d /tmp/hostenv-webhook.XXXXXX)
checkout=$scratch/checkout
mkdir -p "$scratch/bin" "$scratch/repository" "$scratch/home"
export HOME="$scratch/home"
unset SSH_AUTH_SOCK
export WEBHOOK_TEST_DIR="$scratch"
export WEBHOOK_TEST_SERVICE="$service"
export XDG_STATE_HOME="$scratch/local-state"
mkdir "$scratch/nix-system"
echo 'access-tokens = gitlab.example.test/fixture/site=OAuth2:SYSTEM gitlab.example.test=OAuth2:GLOBAL' > "$scratch/nix-system/nix.conf"

fail() {
  printf '%s\n' "$*" >&2
  if [[ -f "$scratch/response" ]]; then cat "$scratch/response" >&2; fi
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

printf '#!%s\nd=%q\n' "$BASH" "$scratch" > "$scratch/bin/nix"
cat >> "$scratch/bin/nix" <<'MOCK'
set -euo pipefail
if [[ $* == '--option flake-registry  flake prefetch --json --refresh -- git+https://'* ]]; then
  rev=${!#}
  rev=${rev#*rev=}
  rev=${rev%%&*}
  [[ $rev =~ ^[a-f0-9]{40}$ ]] || exit 1
  dir=$d/project-inputs/$rev
  mkdir -p "$dir"
  marker=A
  if [[ -e $d/missing-project-revision && $* == *'/fixture/acme__site.git?'* ]]; then
    echo "Missing project object $rev <fixture> sign-in-admin"
    echo 'Cannot inspect the locked tree.' >&2
    exit 1
  fi
  if [[ $* == *'/fixture/shop-data.git?'* || $* == *'/fixture/museum-data.git?'* ]]; then
    grep -Fq 'Authorization: Basic ' "$GIT_CONFIG_GLOBAL" || exit 1
    echo "$rev" >> "$d/data-reads"
  fi
  if [[ -e $d/bad-download-hash && $* == *'/fixture/acme__site.git?'* ]]; then marker=B; fi
  jq -nc --arg rev "$rev" --arg dir "$dir" --arg marker "$marker" '{hash:("sha256-"+($marker*43)+"="),locked:{rev:$rev},storePath:$dir}'
  exit
fi
printf '%s\n' "$*" >> "$d/nix.log"
case "$*" in
  'run .#hostenv-provider '*) echo "Unexpected provider CLI" >&2; exit 99 ;;
esac
if [[ $1 == --extra-experimental-features ]]; then
  shift 2
  case "$*" in
    *'#lib.provider.pinBackend') echo tack ;;
    *'#lib.provider.tackProjects')
      if [[ -e $d/tack-evaluation-failed ]]; then
        echo 'Fixture Tack evaluation failed.' >&2
        exit 2
      fi
      if [[ -e $d/missing-input ]]; then
        jq 'del(.acme__site)' "$d/tack-projects.json"
      else
        cat "$d/tack-projects.json"
      fi ;;
    *'#lib.provider.tackPinDeclarations.'*) echo '{}' ;;
    *'builtins.currentSystem') echo x86_64-linux ;;
    'config show max-jobs') echo 2 ;;
    'hash file '*) sha256sum "${!#}" | cut -d' ' -f1 ;;
    'store add-path '*)
      store=$(mktemp -d "$d/store.XXXXXX")
      cp -R "${!#}/." "$store/"
      echo "$store" ;;
    *'#deploy.nodes --apply builtins.attrNames')
      {
        path=${5#path:}
        rm -f "${path%%\?*}/attempt"
        jq -c '.nodes | keys' "${path%%\?*}/generated/plan.json"
      } ;;
    *'.drvPath') echo checked ;;
    *'.outPath') echo /nix/store/expected ;;
    *'.state')
      jq --slurpfile plan generated/plan.json -f "$d/reservations.jq" state.json >.git/reservations
      echo "$PWD/.git/reservations" ;;
    *'.flake') echo "$PWD/flake.nix" ;;
    *'.plan'|*'#lib.provider.deploymentKeys')
      if [[ ! -e "$d/checked-evaluator-settings" && -n ${HOSTENV_TEST_NIX:-} ]]; then
        effective=$(NIX_CONF_DIR="$d/nix-system" "$HOSTENV_TEST_NIX" --extra-experimental-features nix-command config show access-tokens)
        [[ -z ${effective// /} ]] || { echo 'The evaluator retained a system access token.' >&2; exit 1; }
        touch "$d/checked-evaluator-settings"
      fi
      if [[ -e "$d/old-hostenv" && $* == *'#lib.provider.deploymentKeys' ]] ||
         [[ -e "$d/old-deployment-flake" && $* == *'./generated#lib.provider.deploymentKeys' ]]; then
        echo "The flake does not provide attribute 'lib.provider.deploymentKeys'." >&2
        exit 1
      fi
      # A Git flake can only import the file if it is tracked in this
      # snapshot. A checked-out submodule leaves only a Git link here.
      if [[ $* == *'#lib.provider.deploymentKeys' && -e .gitmodules ]]; then
        git ls-files --error-unmatch -- module/value >/dev/null && grep -Fxq pinned module/value ||
          { echo "The key check needs the pinned provider module in its snapshot." >&2; exit 1; }
      fi
      meta=$PWD/.git
      if [[ ! -f "$meta/base-plan" || $* == *"#lib.provider.deploymentKeys" ]]; then cp generated/plan.json "$meta/base-plan"; fi
      cp "$meta/base-plan" "$meta/evaluated"
      if [[ -e "$d/access-plan" ]]; then cp "$d/access-plan" "$meta/evaluated"; fi
      if [[ -e "$d/pause-comparison" ]] &&
         mv "$d/pause-comparison" "$d/comparing"; then
        echo "$PWD" > "$d/comparison-plan"
        printf '%s\n' "$GIT_CONFIG_GLOBAL" > "$d/comparison-gitconfig"
        while [[ -e "$d/comparing" ]]; do sleep .05; done
      fi
      if [[ -e keys.json ]]; then
        jq --slurpfile keys keys.json '.nodes |= with_entries(.value.provider.deployPublicKeys = $keys[0][.key])' \
          "$meta/evaluated" > "$meta/tmp"
        mv "$meta/tmp" "$meta/evaluated"
      fi
      if [[ -e "$meta/project" ]]; then
        jq --arg input "$(cat "$meta/project")" --slurpfile update "$d/candidate-plan.json" '
          . as $original | $update[0] as $new |
          .nodes = $new.nodes | .nodeConnections = ($new.nodeConnections // {}) |
          .environments = ((.environments | with_entries(select(.value.providerInput != $input))) +
            ($new.environments | with_entries(select(.value.providerInput == $input))))' "$meta/base-plan" > "$meta/evaluated"
        if [[ -e $d/project-fleet && ! -e $d/test-worker-handoff ]]; then
          jq '.nodes.node2.provider.deployPublicKeys = []' "$meta/evaluated" >"$meta/tmp" && mv "$meta/tmp" "$meta/evaluated"
        fi
      fi
      # Only the provider settings and plan generator read the edited
      # default. The deployment flake consumes the resulting plan as is.
      if [[ -f "$d/managed-state/deployment-ssh/id_ed25519.pub" && $* != *'./generated#lib.provider.deploymentKeys' ]]; then
        key=$(cut -d' ' -f1,2 "$d/managed-state/deployment-ssh/id_ed25519.pub")
        if grep -Fq "\"$key\"" flake.nix; then
          jq --arg key "$key" '.nodes.node1.provider.deployPublicKeys |= ((. + [$key]) | unique)' "$meta/evaluated" >"$meta/tmp" && mv "$meta/tmp" "$meta/evaluated"
        fi
      fi
      # A custom plan can omit the new key, or a server override can
      # remove it even when the plan contains the new default.
      if [[ -f "$d/omit-plan-key" && $* == *'.plan' ]] ||
         [[ -f "$d/omit-deployment-key" && $* == *'#lib.provider.deploymentKeys' ]]; then
        jq '.nodes.node1.provider.deployPublicKeys = []' "$meta/evaluated" > "$meta/tmp"
        mv "$meta/tmp" "$meta/evaluated"
      fi
      if grep -q 'fixture__new' .tack/pins.toml; then
        cp .tack/pins.toml "$d/registration-pins"
        jq '.environments.registration = {providerInput:"fixture__new", node:"node1", hostenv:{organisation:"fixture", project:"new"}}' "$meta/evaluated" >"$meta/tmp" && mv "$meta/tmp" "$meta/evaluated"
      fi
      jq -f "$d/complete.jq" "$meta/evaluated" >"$meta/output"
      if [[ -e $d/truncate ]]; then printf '{"nodes":' >"$meta/output"; fi
      if [[ $* == *'#lib.provider.deploymentKeys' ]]; then cat "$meta/output"; else echo "$meta/output"; fi ;;
    *) echo "Unexpected Nix operation $*" >&2; exit 9 ;;
  esac
  exit
fi
case "$*" in
  'eval '*'.drvPath'|'eval '*'#deploy.nodes --apply '*) echo checked ;;
  'run path:'*'#deploy-rs '*)
    path=${2#path:}; store=${path%%\?*}
    target=${!#}; target=${target##*#}
    if [[ -n ${LOCAL_PROFILE_TEST:-} ]]; then exit 0; fi
    pause_activation() {
      if [[ -e $d/pause-$1 ]]; then
        touch "$d/paused"
        while [[ -e $d/pause-$1 ]]; do sleep .05; done
        exit 1
      fi
    }
    pause_activation before
    echo "$target" >> "$d/activated"
    pause_activation after
    if [[ ! -e "$store/generated/provider-revision" ]]; then
      if [[ $target == '"node1"."system"' ]]; then
        touch "$d/retirement-started"
        while [[ ! -e "$d/allow-retirement" ]]; do sleep .05; done
        touch "$d/source-retired"
      elif [[ ! -e "$d/provision-handoff" ]]; then
        echo 'The fixture could not activate the destination.' >&2; exit 41
      fi
      exit 0
    fi
    revision=$(cat "$store/generated/provider-revision")
    if [[ "$target" == '"node1"."system"' || "$target" == '"node1"."main"' || "$target" == '"node1"."manual"' ]]; then
      if [[ -e "$store/attempt" ]]; then exit 0; fi
      touch "$store/attempt"
      if [[ -e "$d/abandoned-copy" ]]; then echo "$revision" >> "$d/incomplete-attempts"; fi
      if [[ -e "$d/managed-checkout" || -e "$d/imported-checkout" ]]; then
        if [[ -e "$d/project-fleet" || $(psql -h "$d" -d hostenv_managed -X -qAt -c "SELECT count(*) FROM provider_branch_deployment WHERE attempted_commit = '$revision'") == 1 ]]; then
        echo "$revision" >> "$d/fleet-deployment-commits"
        if [[ -e "$d/fail-fleet" ]]; then echo 'Fleet deployment failed in the fixture.' >&2; rm "$store/attempt"; exit 1; fi
        while [[ -e "$d/hold-fleet" ]]; do sleep .05; done
        if [[ -e "$d/provision-handoff" ]]; then
          test -e "$d/source-retired"
          test "$(jq -er .environments.preview.fixtureRevision "$store/generated/plan.json")" = after
          echo "$revision" >> "$d/handoff-deployment-commits"
          printf 'finished\n' > "$d/destination-generation"
        fi
      else
        echo attempt >>"$d/deployments"
        echo "$revision" >>"$d/deployment-commits"
        if [[ -e "$d/escalate-project" ]]; then rm "$store/attempt"; exit 3; fi
        if [[ -e "$d/fail" ]]; then rm "$store/attempt"; echo 'Deployment failed in the fixture.' >&2; exit 1; fi
        while [[ -e "$d/hold" ]]; do sleep .05; done
      fi
    else
      echo attempt >> "$d/deployments"
      if [[ -e "$d/fail" ]]; then rm "$store/attempt"; exit 1; fi
      while [[ -e "$d/hold" ]]; do sleep .05; done
    fi
    fi
    if [[ "$target" == '"node2"."system"' && -e "$d/node2-failure" ]]; then exit 3; fi ;;
  *) echo "Unexpected nix command $*" >&2; exit 9 ;;
esac
MOCK
for tool in nix-store nix-env ssh dig; do printf '#!%s\n' "$BASH" > "$scratch/bin/$tool"; done
cat >> "$scratch/bin/nix-store" <<'MOCK'
if [[ $1 == --verify-path ]]; then
  test -f "$2/state.json" && echo "$2" >>"$WEBHOOK_TEST_DIR/verified"
  exit $?
fi
ln -s "$2" "$4" || exit 1
MOCK
cat >> "$scratch/bin/nix-env" <<'MOCK'
set -eu
pause_switch() {
  local file=$WEBHOOK_TEST_DIR/pause-$1
  if [[ -e $file ]]; then
    echo "$2" >"$WEBHOOK_TEST_DIR/paused"
    while [[ -e $file ]]; do sleep .05; done
    exit 1
  fi
}
case $3 in
  --switch-generation) n=$4; test -L "$2-$n-link" ;;
  --set)
    pause_switch before-switch "$4"
    n=1
    while [[ -L $2-$n-link ]]; do ((n+=1)); done
    ln -s "$4" "$2-$n-link" ;;
  *) echo "Unexpected profile change $*" >&2; exit 1 ;;
esac
ln -sfn "$(basename "$2")-$n-link" "$2"
pause_switch after-switch "$4"
MOCK
cat > "$scratch/complete.jq" <<'JQ'
.hostenvHostname = "hosting.test" |
.projectInputs = ["acme__site","manual__site","fixture__new"] |
.nodes //= {node1:{}} |
.nodeRemoteBuild = {node1:true,node2:true,node3:true,node4:true} |
.environments |= with_entries(.key as $name |
  .value.providerInput //= (.value.hostenv.organisation + "__site") |
  .value.hostenv.userName = $name |
  .value.hostenv.runtimeDir = ("/run/" + $name) |
  .value.hostenv.hostname = ($name + ".hosting.test") |
  .value.uid = (2000 + (["main","preview","manual","foreign","imported","registration","extra","move","skipped"] | index($name) // 9))) |
reduce .environments[].node as $node (.; .nodes[$node] //= {})
JQ
# Reserve new accounts as the provider would and retain earlier allocations.
cat > "$scratch/reservations.jq" <<'JQ'
($plan[0].environments | map_values({uid,userName:.hostenv.userName,virtualHosts:[]})) + .
JQ
cat >> "$scratch/bin/dig" <<'MOCK'
d=$WEBHOOK_TEST_DIR
echo ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1'
case " $* " in
  *' NS '*) echo 'hosting.test. 60 IN NS ns1.hosting.test.' ;;
  *' renamed.hosting.test CNAME '*) echo 'renamed.hosting.test. 60 IN CNAME node1.hosting.test.' ;;
  *' hosting.test CNAME '*)
    node=node1
    if [[ -e $d/cutover-started && ! -e $d/dns-rolled-back ]]; then node=node2; fi
    echo "hosting.test. 60 IN CNAME $node.hosting.test." ;;
esac
MOCK
cat > "$scratch/ssh-core" <<'MOCK'
d=$WEBHOOK_TEST_DIR
if [[ $1 != -G && ${!#} != true && "$*" != *hostenv-provider-handoff* ]] || [[ $* == *--check-handoff-owner* || $* == *handoff-reservation.json* ]]; then
  script=$(cat)
  echo "$* $script" >> "$d/ssh-trace"
  case "$* $script" in
    *--check-handoff-owner*)
      touch "$d/cutover-started"
      while [[ ! -e "$d/allow-cutover" ]]; do sleep .05; done
      echo hosting.test ;;
    *handoff-reservation.json*) head -n1 <<< "$script" > "$d/destination-reservation.json" ;;
    *hostenv-check-profile*)
      if [[ -e "$d/fail-inspection" ]]; then echo 'Inspection unavailable' >&2; exit 255; fi
      if [[ -e "$d/installed" || $script == *hostenv-check-profile*system* ]]; then echo /nix/store/expected; else echo absent; fi ;;
    *'/etc/os-release'*) echo ID=nixos ;;
    *"'id' '-u'"*) echo 2000 ;;
    *"'getent' 'passwd'"*)
      if [[ -e $d/abandoned-copy && "$*" == *node2* ]]; then echo 'main:x:2000:100::/home/main:/bin/sh'; fi ;;
    *migration-handoffs*'sudo cat'*) exit 95 ;;
  esac
  exit 0
fi
MOCK
echo 'source "$WEBHOOK_TEST_DIR/ssh-core"' >>"$scratch/bin/ssh"
chmod +x "$scratch/bin/"*
printf '%s\n' '{}' > "$scratch/tack-projects.json"
chmod +x "$scratch/bin/nix"
export PATH="$scratch/bin:$PATH"

printf '{}\n' > "$scratch/repository/flake.nix"
mkdir "$scratch/repository/.tack"
printf '{}\n' > "$scratch/repository/.tack/default.nix"
printf '#!%s\nd=%q\n' "$BASH" "$scratch" > "$scratch/bin/tack"
cat >> "$scratch/bin/tack" <<'MOCK'
set -euo pipefail
if [[ $1 == update ]]; then cd "$TACK_DIR/.."; fi
if [[ "$*" == 'update -- fixture__new' ]]; then
  url=$(sed -n '/fixture\/new.git/{s/.*url = "//;s/"$//;p;}' .tack/pins.toml)
  jq --arg url "$url" '.fixture__new = (.acme__site | .rev=("f"*40) | .url=($url|split("?")[0]|ltrimstr("git+"))) | ."$declared".fixture__new=$url' .tack/pins.lock.json > .tack/update.json
  mv .tack/update.json .tack/pins.lock.json
elif [[ "$*" == 'update -- acme__site' || "$*" == 'update -- manual__site' ]]; then
  if [[ -e $d/tack-auth && $3 == manual__site ]]; then
    echo 'Failed to download the archive: auth: GitLab refused access'
    echo 'tack: 1 pin(s) failed to update' >&2; exit 1
  fi
  if [[ -e $d/tack-limited && $3 == manual__site ]]; then
    echo 'manual__site: rate limited: GitLab'
    echo 'tack: 1 pin(s) failed to update' >&2; exit 1
  fi
  if [[ -e "$d/plan-failure" && $3 == manual__site ]]; then
    echo 'Could not read the manual project in the fixture.' >&2; exit 1
  fi
  if [[ -f "$d/after-update" ]]; then mv "$d/after-update" "$d/post-update-status"; fi
  echo "$3" > .git/project
  jq --arg key "$3" --slurpfile change "$d/lock-content" '.[$key] = ((.[$key] | {type,url,rev,narHash}) + $change[0])' .tack/pins.lock.json > .git/new-lock
  mv .git/new-lock .tack/pins.lock.json
elif [[ "$*" == 'update -- env-'* ]]; then
  shift 2
  for name in "$@"; do
    jq --arg key "$name" '.[$key] //= .acme__site' .tack/pins.lock.json > .git/new-lock
    mv .git/new-lock .tack/pins.lock.json
  done
else
  printf 'tack 2.0.0\n'
fi
MOCK
chmod +x "$scratch/bin/tack"
printf '%s\n' '{"root":"root","nodes":{"root":{"inputs":{"acme__site":"acme","manual__site":"manual"}}}}' > "$scratch/lock-content"
git -C "$scratch/repository" init -qb main
git -C "$scratch/repository" add -- flake.nix .tack
git -C "$scratch/repository" -c user.name='Test' -c user.email='test@example.test' commit -qm 'Create provider fixture.'
git clone --quiet "$scratch/repository" "$checkout"
git -C "$scratch/repository" config receive.denyCurrentBranch updateInstead
save_fixture_plan() {
  jq -f "$scratch/complete.jq" "$checkout/generated/plan.json" > "$scratch/complete"
  mv "$scratch/complete" "$checkout/generated/plan.json"
  jq --slurpfile plan "$checkout/generated/plan.json" -f "$scratch/reservations.jq" \
    "$checkout/state.json" >"$scratch/reservations"
  mv "$scratch/reservations" "$checkout/state.json"
  git -C "$checkout" add -- generated state.json
  git -C "$checkout" -c user.name=Fixture -c user.email=fixture@example.test commit -qm "$1"
  git -C "$checkout" push -q "$scratch/repository" main
}
mkdir "$checkout/generated"
cp "$checkout/flake.nix" "$checkout/generated/flake.nix"
printf '%s\n' '{"environments":{"main":{"node":"node1","canonicalHost":"hosting.test","virtualHosts":{"hosting.test":{}},"hostenv":{"organisation":"acme","project":"site","projectNameHash":"current-env"}},"manual":{"node":"node1","hostenv":{"organisation":"manual","project":"site","projectNameHash":"manual-env"}},"foreign":{"node":"node1","hostenv":{"organisation":"manual","project":"site","projectNameHash":"foreign-env"}}}}' > "$scratch/candidate-plan.json"
jq -f "$scratch/complete.jq" "$scratch/candidate-plan.json" >"$scratch/complete"
mv "$scratch/complete" "$scratch/candidate-plan.json"
touch "$scratch/deployments" "$scratch/nix.log" "$scratch/service.log"

initdb -D "$scratch/db" --no-locale -A trust > "$scratch/init.log"
pg_ctl -D "$scratch/db" -o "-h '' -k $scratch -c dynamic_shared_memory_type=mmap" -l "$scratch/postgres.log" -w start
service_pid=
worker_pid=
destination_worker_pid=
peer_pid=
gitlab_pid=
stop_service() {
  if [[ -n $service_pid ]]; then
    local status=0
    kill -TERM "$service_pid" || status=$?
    wait "$service_pid" || status=$?
    service_pid=
    if (( status != 0 )) && [[ ${1:-} != cleanup ]]; then
      fail "Expected the HTTP service to exit successfully on SIGTERM, got status $status."
    fi
  fi
}
stop_peer() {
  if [[ -n $peer_pid ]]; then
    kill "$peer_pid" 2>/dev/null || true
    wait "$peer_pid" 2>/dev/null || true
    peer_pid=
  fi
}
trap 'rm -f "$scratch/hold" "$scratch/comparing" "$scratch/pause-before" "$scratch/pause-after"; stop_peer; stop_service cleanup; if [[ -n $worker_pid ]]; then kill "$worker_pid" 2>/dev/null || true; wait "$worker_pid" 2>/dev/null || true; fi; if [[ -n $destination_worker_pid ]]; then kill "$destination_worker_pid" 2>/dev/null || true; wait "$destination_worker_pid" 2>/dev/null || true; fi; if [[ -n $gitlab_pid ]]; then kill "$gitlab_pid" 2>/dev/null || true; fi; pg_ctl -D "$scratch/db" -m fast stop >/dev/null' EXIT

openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=localhost \
  -addext 'subjectAltName=DNS:localhost,IP:127.0.0.1' -keyout "$scratch/gitlab.key" -out "$scratch/gitlab.crt" >/dev/null 2>&1
export SSL_CERT_FILE="$scratch/gitlab.crt"
export GIT_SSL_CAINFO="$scratch/gitlab.crt"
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
    'GET /api/v4/projects/example%2Fprovider': {
      id: fs.existsSync(dir + '/replacement-provider-project') ? 904 : 1,
      path_with_namespace: 'example/provider', name: 'Provider',
    },
    'GET /api/v4/projects/1': { id: 1, path_with_namespace: 'acme/site', name: 'Site' },
    'GET /api/v4/projects/700': original,
    'GET /api/v4/projects/fixture%2Fsubgroup%2Fimported': imported,
    'GET /api/v4/projects/fixture%2Fenv-extra': { id: 727, path_with_namespace: 'fixture/env-extra', name: 'Settings' },
    'POST /api/v4/projects/701/hooks': { id: 801, url: 'https://hosting.test/webhook/fixture' },
    'POST /api/v4/projects/710/hooks': { id: 810, url: 'https://hosting.test/webhook/replacement' },
    'GET /api/v4/projects/702/hooks?per_page=100&page=1': [],
    'GET /api/v4/projects/1/hooks?per_page=100&page=1': [{ id: 803, url: 'https://hosting.test/webhook/provider' }],
    'GET /api/v4/projects/702': { id: 702, path_with_namespace: 'fixture/new', name: 'New' },
    'GET /api/v4/projects/fixture%2Fnew': { id: 702, path_with_namespace: 'fixture/new', name: 'New' },
    'POST /api/v4/projects/702/hooks': { id: 802, url: 'https://hosting.test/webhook/new' },
  };
  const request = req.method + ' ' + req.url;
  const result = results[request];
  console.log(request);
  const url = new URL(req.url, 'https://localhost');
  const paths = {
    '/example/provider.git': '/provider-origin',
    '/example/fixture.git': '/repository',
  };
  const root = Object.keys(paths).find(path => url.pathname.startsWith(path + '/'));
  if (root) {
    const provider = paths[root] === '/provider-origin';
    const requiredToken = dir + '/provider-required-token';
    const token = provider ? (fs.existsSync(requiredToken) ? fs.readFileSync(requiredToken, 'utf8').trim() : null) : 'fixture-token';
    const refreshed = dir + '/oauth-current-access';
    const accepted = token ? [token] : ['sign-in-admin', 'sign-in-renewed', 'sign-in-after-expiry',
      fs.existsSync(refreshed) ? fs.readFileSync(refreshed, 'utf8') : null].filter(Boolean);
    if (!accepted.some(value => req.headers.authorization === 'Basic ' + Buffer.from('oauth2:' + value).toString('base64'))) {
      res.writeHead(401, { 'WWW-Authenticate': 'Basic realm="provider fixture"' }).end();
      return;
    }
    if (provider && fs.existsSync(dir + '/preview-unavailable')) {
      const password = req.headers.authorization.slice(6);
      const token = Buffer.from(password,'base64').toString().slice(7);
      fs.writeFileSync(dir+'/preview-token',token+'\n'+password+'\n');
      return res.writeHead(503, {'Content-Type':'text/plain'}).end('Fixture unavailable '+token+' '+password);
    }
    if (provider && url.searchParams.get('service') === 'git-upload-pack')
      fs.appendFileSync(dir + '/provider-fetches', 'fetch\n');
    if (provider && url.pathname.endsWith('/git-receive-pack') && fs.existsSync(dir + '/reject-push'))
      return res.writeHead(500).end();
    const git = spawn('git', ['http-backend'], { env: {
      ...process.env,
      GIT_PROJECT_ROOT: dir,
      GIT_HTTP_EXPORT_ALL: '1',
      PATH_INFO: paths[root] + url.pathname.slice(root.length),
      QUERY_STRING: url.search.slice(1),
      REQUEST_METHOD: req.method,
      CONTENT_TYPE: req.headers['content-type'] || '',
      REMOTE_USER: 'oauth2',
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
      const fields = new URLSearchParams(body);
      if (fields.get('grant_type') === 'refresh_token') {
        const refreshPath = dir + '/oauth-current-refresh';
        const previous = fields.get('refresh_token');
        if (fields.get('redirect_uri') !== 'https://hosting.test/ui/oauth/gitlab/callback' ||
            !fs.existsSync(refreshPath) || previous !== fs.readFileSync(refreshPath, 'utf8')) {
          return res.writeHead(400).end(JSON.stringify({ error: 'invalid_grant' }));
        }
        if (fs.existsSync(dir + '/oauth-refresh-unavailable')) return res.writeHead(503).end();
        const serial = Number(previous.split('-').pop()) + 1;
        const refresh = 'fixture-refresh-' + serial;
        const access = 'fixture-access-' + serial;
        fs.appendFileSync(dir + '/oauth-refreshes', serial + '\n');
        fs.writeFileSync(refreshPath, refresh);
        fs.writeFileSync(dir + '/oauth-current-access', access);
        const reply = () => res.writeHead(200, { 'Content-Type': 'application/json' })
          .end(JSON.stringify({ access_token: access, refresh_token: refresh, expires_in: 7200 }));
        if (fs.existsSync(dir + '/slow-renewal')) return setTimeout(reply, 11000);
        return reply();
      }
      const code = fields.get('code');
      if (!['admin', 'user', 'renewed', 'renamed', 'reused', 'after-expiry', 'renewed-user'].includes(code)) return res.writeHead(400).end();
      res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({
        access_token: 'sign-in-' + code, token_type: 'Bearer', scope: 'api read_repository',
        refresh_token: 'fixture-refresh-0', expires_in: 7200,
      }));
    });
  } else if (request === 'GET /api/v4/user' && /^Bearer sign-in-(admin|user|renewed|renamed|reused|after-expiry|renewed-user)$/.test(req.headers.authorization)) {
    const signIn = req.headers.authorization.slice('Bearer sign-in-'.length);
    const accounts = {
      admin: { id: 42, username: 'admin', name: 'Admin' },
      'after-expiry': { id: 42, username: 'admin', name: 'Admin' },
      renewed: { id: 42, username: 'admin', name: 'Admin' },
      user: { id: 43, username: 'user', name: 'Admin' },
      'renewed-user': { id: 43, username: 'user', name: 'Admin' },
      renamed: { id: 42, username: 'renamed-admin', name: 'Admin' },
      reused: { id: 44, username: 'admin', name: 'Other User' },
    };
    res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify(accounts[signIn]));
  } else if (fs.existsSync(dir + '/test-webhook-renaming') && ['PUT /api/v4/projects/1/hooks/803', 'PUT /api/v4/projects/1/hooks/805'].includes(request)) {
    const providerHook = request.endsWith('/803');
    const token = req.headers.authorization;
    fs.appendFileSync(dir + '/webhook-renaming-attempts', request + '\n');
    if (token !== 'Bearer ' + (providerHook ? 'sign-in-after-expiry' : 'sign-in-renewed-user'))
      return res.writeHead(401).end();
    let body = '';
    req.on('data', chunk => { body += chunk; });
    req.on('end', () => {
      const params = new URLSearchParams(body);
      const expectedSecret = providerHook ? fs.readFileSync(dir + '/provider-webhook-token', 'utf8') : 'db-token';
      const hookUrl = params.get('url');
      if (params.size !== 2 || params.get('token') !== expectedSecret ||
          !(hookUrl.startsWith('https://renamed.hosting.test/webhook/') ||
            hookUrl.startsWith('https://latest.hosting.test/webhook/')))
        return res.writeHead(400).end();
      if (!providerHook && fs.existsSync(dir + '/reject-next-rename'))
        return res.writeHead(Number(fs.readFileSync(dir + '/reject-next-rename', 'utf8'))).end();
      if (!providerHook && fs.existsSync(dir + '/lose-rename-reply')) {
        fs.writeFileSync(dir + '/project-hook-address', hookUrl);
        return res.destroy();
      }
      res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({ id: providerHook ? 803 : 805, url: hookUrl }));
    });
  } else if (/^GET \/api\/v4\/projects\/fixture%2F(shop|museum)$/.test(request)) {
    const path = decodeURIComponent(request.split('/projects/')[1]);
    res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({
      id: path.endsWith('/shop') ? (fs.existsSync(dir + '/replace-shop') ? 721 : 720) : 722,
      path_with_namespace: path, name: 'Project',
      http_url_to_repo: 'https://localhost:' + server.address().port + '/' + path + '.git'
    }));
  } else if (!['Bearer fixture-token', 'Bearer sign-in-admin'].includes(req.headers.authorization) &&
      !(fs.existsSync(dir + '/oauth-current-access') &&
        req.headers.authorization === 'Bearer ' + fs.readFileSync(dir + '/oauth-current-access', 'utf8'))) {
    res.writeHead(401).end();
  } else if (['POST /api/v4/projects/1/hooks', 'PUT /api/v4/projects/1/hooks/803', 'POST /api/v4/projects/904/hooks'].includes(request)) {
    if (req.headers.authorization === 'Bearer fixture-token') return res.writeHead(403).end();
    let body = '';
    req.on('data', chunk => { body += chunk; });
    req.on('end', () => {
      const params = new URLSearchParams(body);
      const secret = params.get('token');
      const hookUrl = params.get('url');
      if (!/^[0-9a-f]{48}$/.test(secret) || !hookUrl.endsWith('/webhook/provider') ||
          params.get('push_events') !== 'true' || params.get('tag_push_events') !== 'false' ||
          params.get('enable_ssl_verification') !== 'true') return res.writeHead(400).end();
      fs.writeFileSync(dir + '/provider-webhook-token', secret);
      if (fs.existsSync(dir + '/lose-provider-hook')) return res.destroy();
      const hookId = request === 'POST /api/v4/projects/904/hooks' ? 804 : 803;
      res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({ id: hookId, url: hookUrl }));
    });
  } else if (request === 'POST /api/v4/projects/702/hooks' && fs.existsSync(dir + '/reject-webhook')) {
    res.writeHead(422, { 'Content-Type': 'application/json' })
      .end(JSON.stringify({ message: { url: ['is blocked by instance settings'] } }));
  } else if (req.method === 'POST' && result && result.url) {
    let body = '';
    req.on('data', chunk => { body += chunk; });
    req.on('end', () => {
      const url = new URLSearchParams(body).get('url');
      res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({ ...result, url }));
    });
  } else if (request === 'GET /api/v4/projects?membership=true&per_page=100&simple=true') {
    res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify([{
      ...original, default_branch: 'release', http_url_to_repo: 'https://localhost/fixture/original.git',
    }]));
  } else if (request === 'GET /api/v4/projects/example%2Fprovider' && fs.existsSync(dir + '/reject-provider-lookup')) {
    res.writeHead(404).end();
  } else if (request === 'GET /api/v4/projects/fixture%2Fmuseum-data') {
    res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({
      id: 726, path_with_namespace: 'fixture/museum-data', name: 'Catalogue',
      http_url_to_repo: 'https://localhost:' + server.address().port + '/fixture/museum-data.git'
    }));
  } else if (request === 'GET /api/v4/projects/fixture%2Fshop-data') {
    res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({
      id: fs.existsSync(dir + '/replace-data') ? 725 : 724, path_with_namespace: 'fixture/shop-data', name: 'Data',
      http_url_to_repo: 'https://localhost:' + server.address().port + '/fixture/shop-data.git'
    }));
  } else if (request === 'GET /api/v4/projects/fixture%2Fmanual__site') {
    if (fs.existsSync(dir + '/hide-manual')) return res.writeHead(404).end();
    res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({
      id: 723, path_with_namespace: 'fixture/manual__site', name: 'Manual',
      http_url_to_repo: 'https://localhost:' + server.address().port + '/fixture/manual__site.git'
    }));
  } else if (request === 'GET /api/v4/projects/fixture%2Facme__site') {
    if (fs.existsSync(dir + '/access-outage')) return res.writeHead(503).end();
    res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({
      id: fs.existsSync(dir + '/access-replaced') ? 710 : 709,
      path_with_namespace: 'fixture/acme__site', name: 'Shop',
      http_url_to_repo: 'https://localhost:' + server.address().port + '/fixture/acme__site.git'
    }));
  } else if (result) {
    if (result.path_with_namespace) {
      result.default_branch = 'main';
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
fixture_remote="https://$gitlab_host/example/fixture.git"
# The queue fixture simulates source repositories. Provider Git still
# goes over HTTPS. Use complete locks so the service can read the pins
# before the first evaluation.
real_git=$(command -v git)
printf '#!%s\nd=%q\nreal_git=%q\n' "$BASH" "$scratch" "$real_git" > "$scratch/bin/git"
cat >> "$scratch/bin/git" <<'MOCK'
if [[ $* == 'ls-remote -- https://'*'/fixture/'*'.git HEAD' ]]; then
  if [[ -e $d/watch-probes ]]; then echo "$3" >> "$d/observed-probes"; fi
  if [[ -e $d/pause-probe && $* == *'/fixture/env-extra.git HEAD' ]]; then
    mv "$d/pause-probe" "$d/probing"
    printf '%s\n' "$GIT_CONFIG_GLOBAL" "$NIX_USER_CONF_FILES" > "$d/probe-files"
    while [[ -e $d/probing ]]; do sleep .05; done
  fi
  if [[ -e $d/private-settings && $* == *'/fixture/env-extra.git HEAD' ]]; then
    grep -Fq "http \"$3\"" "$GIT_CONFIG_GLOBAL" && grep -Fq 'Authorization: Basic ' "$GIT_CONFIG_GLOBAL" || exit 1
  fi
  if [[ -e $d/temporary-source && $* == *'/fixture/env-extra.git HEAD' ]]; then
    echo 'HTTP error 503' >&2
    exit 1
  fi
  if [[ $* == *'/fixture/shop-data.git HEAD' || $* == *'/fixture/museum-data.git HEAD' || ( -e $d/private-shop && $* == *'/fixture/acme__site.git HEAD' ) || ( -e $d/private-registration && $* == *'/fixture/new.git HEAD' ) ]]; then
    grep -Fq 'Authorization: Basic ' "$GIT_CONFIG_GLOBAL" || exit 1
  fi
  if [[ -e $d/private-imported && $* == *'/fixture/subgroup/imported.git HEAD' ]]; then exit 1; fi
  if [[ -e $d/access-review && $* =~ /fixture/(acme__site|manual__site|subgroup/imported)\.git ]]; then
    grep -Fq "http \"$3\"" "$GIT_CONFIG_GLOBAL" && grep -Fq "Authorization: Basic " "$GIT_CONFIG_GLOBAL" || exit 1
    [[ $TACK_NIX_CONF_TOKENS == 0 && ! -v GITLAB_TOKEN ]] || exit 2
    [[ $("$real_git" config --get-urlmatch http.extraHeader "${3%.git}") == 'Authorization: Basic '* ]] || exit 3
    if "$real_git" config --get-urlmatch http.extraHeader "${3%.git}-copy" >/dev/null; then exit 4; fi
    grep -Fxq 'access-tokens = ' "$NIX_USER_CONF_FILES" || exit 5
    echo "$GIT_CONFIG_GLOBAL" >> "$d/download-configs"
    if [[ -e $d/fail-after-approval ]]; then touch "$d/preview-unavailable"; fi
  fi
  if [[ -f $d/post-update-status && $* == *'/fixture/manual__site.git HEAD' ]]; then
    echo "HTTP error $(cat "$d/post-update-status")" >&2
    exit 1
  fi
  if [[ -e $d/deny-private-pin && ! -e $d/allow-private-pin && $* == *'/fixture/acme__site.git HEAD' ]]; then
    echo 'Private repository returned HTTP 403 in the fixture.' >&2
    exit 1
  fi
  echo 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa HEAD'
  exit
fi
exec "$real_git" "$@"
MOCK
chmod +x "$scratch/bin/git"
manifest=$checkout/.tack/pins.toml
lock=$checkout/.tack/pins.lock.json
echo '{}' > "$lock"
# New projects follow the four standard inputs written by Registration.hs.
for pin in hostenv nixpkgs flake-parts phps imported__alias manual__site acme__site env-main env-manual env-imported env-foreign env-registration env-extra env-move env-skipped env-preview; do
  url="https://$gitlab_host/fixture/$pin.git"
  if [[ $pin == imported__alias ]]; then url="https://$gitlab_host/fixture/subgroup/imported.git"; fi
  group=infrastructure
  if [[ $pin == *__* ]]; then group=projects; fi
  printf '[inputs.%s.%s]\nurl = "git+%s"\n' "$group" "$pin" "$url" >> "$manifest"
  jq --arg name "$pin" --arg url "$url" '.[$name]={type:"git",url:$url,rev:("a"*40),narHash:("sha256-"+("A"*43)+"=")} | ."$declared"[$name]=("git+"+$url)' "$lock" > "$lock.tmp"
  mv "$lock.tmp" "$lock"
done
git -C "$checkout" add .tack
git -C "$checkout" -c user.name=Fixture -c user.email=fixture@example.test commit -qm 'Declare the fixture pins.'
git -C "$checkout" push -q origin main
git -C "$checkout" remote set-url origin "$fixture_remote"
git config --global "http.https://$gitlab_host/.sslCAInfo" "$scratch/gitlab.crt"
git -C "$scratch/repository" config http.receivepack true
jq -nc --arg host "$gitlab_host" '{
  acme__site: {url: ("git+https://" + $host + "/fixture/acme__site.git")},
  manual__site: {url: ("git+https://" + $host + "/fixture/manual__site.git")},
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

printf 'client_id=fixture\nclient_secret=fixture\n' > "$scratch/oauth"
jq -n --arg dir "$scratch" --arg gitlab "$gitlab_host" --arg remote "$fixture_remote" '{
  dataDir: ($dir + "/checkout"), flakeRoot: ".",
  listenSocket: ($dir + "/service.sock"),
  webhookHost: "hosting.test", uiBasePath: "/ui", uiBaseUrl: "https://hosting.test",
  dbUri: ("host=" + $dir + " dbname=hostenv_provider password=private-marker"), gitlabOAuthSecretsFile: ($dir + "/oauth"), gitlabHosts: [$gitlab],
  repository: {url:$remote, branch:"main", identity:{host:$gitlab}},
  initialAdmin: {issuer:("https://" + $gitlab), username:"Admin"},
  gitConfigFile: ($dir + "/private files/gitconfig"), gitCredentialsFile: ($dir + "/private files/git-credentials")
}' > "$scratch/config.json"
http() { curl --silent --max-time 15 --unix-socket "$scratch/service.sock" --output "$scratch/response" --write-out '%{http_code}' "$@"; }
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
if [[ $snapshot_status != 1 ]] || ! grep -Fq 'not a git repository' "$scratch/snapshot.log" || [[ -e "$scratch/snapshot.sock" ]]; then
  cat "$scratch/snapshot.log" >&2
  fail "Expected startup to reject an exported provider directory and ask for a Git clone."
fi

expect_startup_error() {
  local config=$1 message=$2 log=$3 status=0
  shift 3
  timeout 10 "$service" "$@" --config "$config" > "$log" 2>&1 || status=$?
  if [[ $status != 1 ]] || ! grep -Fq "$message" "$log" ||
      grep -Eq 'HasCallStack|CallStack|Uncaught exception|GHC[.]|private-marker' "$log"; then
    cat "$log" >&2
    fail "Expected the service to stop with: $message"
  fi
}
expect_startup_error "$scratch/absent.json" "$scratch/absent.json" "$scratch/config-error.log"
jq --arg path "$scratch/missing-oauth" '.gitlabOAuthSecretsFile = $path' "$scratch/config.json" > "$scratch/missing-oauth.json"
expect_startup_error "$scratch/missing-oauth.json" "$scratch/missing-oauth" "$scratch/oauth-error.log"
expect_startup_error "$scratch/missing-oauth.json" 'client_id and client_secret' "$scratch/worker-error.log" --worker
jq --arg path "$scratch/absent" '.dbUri = ("host=" + $path + " password=private-marker")' "$scratch/config.json" > "$scratch/no-db.json"
expect_startup_error "$scratch/no-db.json" 'PostgreSQL' "$scratch/database-error.log"

expect_startup_error "$scratch/config.json" 'missing generated/plan.json' "$scratch/missing-plan.log"
[[ ! -e "$scratch/service.sock" && ! -e "$checkout/state.json" ]] ||
  fail "Startup without a plan opened the socket or created empty reservations."
[[ $(db -c "SELECT repo_id FROM webhook_events JOIN projects ON projects.id = webhook_events.project_id WHERE webhook_address = 'project-' || lpad('9',48,'0')") == 90 &&
   $(db -c 'SELECT count(*) FROM webhook_events') == 1 ]] ||
  fail "Removing legacy URLs did not preserve the pending project-address delivery."
db -c 'DELETE FROM projects WHERE repo_id IN (90, 91)'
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
INSERT INTO provider_git_account (provider_url, user_id)
SELECT 'https://' || :'fixture_host' || '/example/fixture.git', id FROM users WHERE username = 'admin';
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
db -c 'UPDATE webhook_events SET available_at = now()'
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
db -c 'UPDATE webhook_events SET available_at=now()'
wait_for queued_for_retry
[[ $(db -c "SELECT isfinite(available_at) AND NOT waiting_for_access AND
     failure LIKE '%rate limited: GitLab%tack: 1 pin(s) failed to update%' FROM webhook_events") == t ]] ||
  fail "The worker missed Tack's rate limit on stdout, discarded stderr or failed to schedule a retry."
rm "$scratch/tack-limited"
touch "$scratch/tack-auth"
db -c 'UPDATE webhook_events SET available_at=now()'
wait_for queued_for_retry
[[ $(db -c "SELECT available_at='infinity' AND waiting_for_access AND failure_details LIKE '%auth: GitLab refused access%' FROM webhook_events") == t ]] ||
  fail "Tack's archive authentication error did not hold the delivery for repository access."
rm "$scratch/tack-auth"
for code in 403 503; do
  echo "$code" > "$scratch/after-update"
  if [[ $code == 403 ]]; then
    token_delivery 202 "$retry_address" db-token
  else
    db -c 'UPDATE webhook_events SET available_at=now()'
  fi
  wait_for queued_for_retry
  [[ $(db -c "SELECT failure LIKE '%HTTP error $code%' OR failure_details LIKE '%HTTP error $code%' FROM webhook_events") == t ]] ||
    fail "The failed project update omitted HTTP error $code."
  if [[ $code == 403 ]]; then
    [[ $(db -c "SELECT available_at='infinity' AND waiting_for_access AND access_scope IS NOT NULL FROM webhook_events") == t ]] ||
      fail "The worker should wait for access to the updated project."
    db -c "UPDATE webhook_events SET failure='Access blocked.'"
    [[ $(http --cookie hostenv_session=admin http://localhost/ui/deployments) == 200 ]] &&
      grep -Fq "scope=$(db -c 'SELECT access_scope FROM webhook_events')&amp;deployments" "$scratch/response" ||
      fail "The repository access action depended on the wording of the deployment status."
  else
    [[ $(db -c 'SELECT isfinite(available_at) AND NOT waiting_for_access AND access_scope IS NULL FROM webhook_events') == t ]] ||
      fail "The updated project's temporary outage needs a timed retry."
  fi
  rm "$scratch/post-update-status"
done
cmp "$scratch/before-update.lock" "$checkout/.tack/pins.lock.json" && deployments 5 ||
  fail "A rejected update published new pins or reached activation."
db -c 'UPDATE webhook_events SET available_at=now()'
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
db -c 'UPDATE webhook_events SET available_at=now()'
wait_for queued_for_retry
[[ $(db -c "SELECT e.available_at='infinity' AND e.waiting_for_access AND e.generation>p.generation AND p.deploy_commit IS NOT NULL FROM webhook_events e JOIN provider_publication p ON p.event_id=e.id") == t ]] ||
  fail "A denied published revision did not pause with the newer delivery queued."
blocked_scope=$(db -c 'SELECT access_scope FROM webhook_events')
[[ -n $blocked_scope && $(http --cookie hostenv_session=admin http://localhost/ui/deployments) == 200 ]] &&
  grep -Fq "/repository-access?branch&amp;scope=$blocked_scope" "$scratch/response" ||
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
db -c 'UPDATE webhook_events SET available_at=now()'
wait_for queued_for_retry
[[ $(db -c "SELECT e.available_at='infinity' AND NOT e.waiting_for_access AND e.access_scope IS NULL AND e.failure_details LIKE '%content hash%' AND e.generation>p.generation FROM webhook_events e JOIN provider_publication p ON p.event_id=e.id") == t ]] &&
  deployments "$before_block" ||
  fail "A published source with an incorrect hash did not wait for correction with both deliveries intact."
rm "$scratch/bad-download-hash"
[[ $(http --cookie hostenv_session=admin --data 'csrf=csrf&action=retry&scope=projects' http://localhost/ui/deployment) == 302 ]] ||
  fail "Could not retry the published deployment after restoring access."
wait_for queue_empty
deployments "$((before_block + 2))" ||
  fail "The worker did not finish the published deployment and process the newer push."

source "$(dirname "${BASH_SOURCE[0]}")/test-project-inputs.sh"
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
retry_now() { db -c 'UPDATE webhook_events SET available_at = now()'; }
before_commit=$(git -C "$scratch/repository" rev-parse main)
touch "$scratch/truncate"
retry_now
wait_for queued_for_retry
[[ $(git -C "$scratch/repository" rev-parse main) == "$before_commit" &&
   $(readlink -f "$selected") == "$saved" && ! -s "$scratch/activated" &&
   $(db -c "SELECT failure LIKE '%Validation failed%' FROM webhook_events") == t ]] ||
  fail "The worker accepted a truncated plan or failed to report the validation error."
rm "$scratch/truncate"
# A failed verification must leave the previous confirmation available.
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
jq '.environments.main.deploymentVerification.checks = [{request:{virtualHost:"health.test"}}]' "$scratch/valid-plan" > "$scratch/candidate-plan.json"
touch "$scratch/failed-check"
# Reconstruct the same typed history as the worker from the database.
worker_status() {
  db -c "SELECT event FROM provider_progress ORDER BY sequence" >"$scratch/worker.events"
  (cd "$checkout" && HOSTENV_TEST_EVENTS="$scratch/worker.events" "$operations" status)
}
main_result() { worker_status | jq -e '.attempts[] | select(.node=="node1" and .target=="main")'; }
confirmed=$(main_result | jq -er .confirmed)
retry_now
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
start_service
retry_now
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
      BEGIN IF NEW.event->>'tag' = '$boundary' THEN RAISE EXCEPTION 'Fixture refused $boundary'; END IF; RETURN NEW; END; \$\$;
      CREATE TRIGGER fail_recording BEFORE INSERT ON provider_progress FOR EACH ROW EXECUTE FUNCTION fail_recording();"
    token_delivery 202 "$address" db-token
    wait_for queued_for_retry
    [[ $(db -c "SELECT failure LIKE '%Fixture refused $boundary%' FROM webhook_events") == t ]] || fail "Lost $boundary recording failure."
    if [[ $boundary == DeploymentPlanned ]]; then
      [[ $(readlink -f "$selected") == "$before_selection" ]] || fail "Recording failed after selection."
    fi
    stop_service
    db -c "DROP TRIGGER fail_recording ON provider_progress; DROP FUNCTION fail_recording();"
  fi
  if [[ $boundary == after || $boundary == Activated ]]; then test -s "$scratch/activated"; else test ! -s "$scratch/activated"; fi
  original=$(db -c 'SELECT row_to_json(p) FROM provider_publication p')
  test -n "$original"
  touch "$scratch/fail-inspection"
  : > "$scratch/activated"
  start_service
  retry_now
  wait_for queued_for_retry
  [[ ! -s "$scratch/activated" && $(db -c 'SELECT row_to_json(p) FROM provider_publication p') == "$original" &&
     $(db -c "SELECT failure LIKE '%Inspection unavailable%' FROM webhook_events") == t ]] || fail "Retry changed services or lost the accepted request."
  rm "$scratch/fail-inspection"
  retry_now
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
  retry_now
  wait_for queued_for_retry
  [[ ! -s "$scratch/activated" && $(db -c "SELECT failure LIKE '%$1%' FROM webhook_events") == t ]] ||
    fail "The retry did not stop before activation and identify $1."
}
# Supply a saved, authorised generation request at the worker boundary.
# A different store path must stay pending even at the same Git revision.
touch "$scratch/fail"
token_delivery 202 "$address" db-token
wait_for queued_for_retry
rm "$scratch/fail"
exact=$(readlink -f "$selected")
scope=$(db -c 'SELECT targets FROM provider_publication')
[[ $(jq -r '.tag' <<<"$scope") == OneProfile ]] || fail "Expected a single profile for the saved generation."
db -c "UPDATE provider_publication SET requested_generation = '$exact-other'"
hold_retry "$exact-other"
[[ $(db -c 'SELECT targets FROM provider_publication') == "$scope" ]] ||
  fail "The worker replaced the requested scope after the generation check failed."
stop_service
db -c "UPDATE provider_publication SET requested_generation = '$exact'"
start_service
retry_now
wait_for queue_empty
[[ $(cat "$scratch/activated") == '"node1"."main"' && $(readlink -f "$selected") == "$exact" ]] &&
  main_result | jq -e --arg path "$exact" '.generation==$path and .confirmed==$path'  ||
  fail "The worker changed the requested generation or profile after restart."

touch "$scratch/fail"
token_delivery 202 "$retry_address" db-token
wait_for queued_for_retry
rm "$scratch/fail"
saved_targets=$(db -c 'SELECT targets FROM provider_publication')
[[ $(jq -r '.tag' <<<"$saved_targets") == Servers ]] || fail "The two-profile project did not request its server."
db -c "UPDATE provider_publication SET targets = jsonb_build_object('tag', 'UnknownRequest')"
hold_retry "saved request"
db -c "UPDATE provider_publication SET targets = '$saved_targets'"
cp "$checkout/.tack/pins.lock.json" "$scratch/before-neighbour"
jq '.["env-main"].rev = "unpublished-application"' "$scratch/before-neighbour" > "$checkout/.tack/pins.lock.json"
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
retry_now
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
retry_now
wait_for queue_empty
[[ $(cat "$scratch/activated") == '"node1"."main"' ]] || fail "The profile retry changed scope."

# Exercise the approval flow against a local SSH fixture and the real queue.
ssh-keygen -q -t ed25519 -N "" -f "$scratch/first-key"
ssh-keygen -q -t ed25519 -N "" -f "$scratch/rotated-key"
ssh-keygen -q -t ed25519 -N "" -f "$scratch/later-key"
ssh-keygen -q -t rsa -b 2048 -N "" -f "$scratch/rsa-key"
cp "$scratch/first-key.pub" "$scratch/offered-key.pub"
printf 'ssh-ed25519,rsa-sha2-512,rsa-sha2-256\n' > "$scratch/host-key-algorithms"
printf '#!%s\n' "$BASH" > "$scratch/bin/ssh"
cat >> "$scratch/bin/ssh" <<'MOCK'
if [[ ${!#} =~ hostenv-provider-handoff\ --install-handoff-credentials\ ([0-9a-f]+)\ ([0-9a-f]+) ]]; then
  [[ " $* " == *' deploy@handoff-node.test '* ]] || exit 2
  export HOME="$WEBHOOK_TEST_DIR/destination-home"
  exec "$WEBHOOK_TEST_SERVICE" --install-handoff-credentials "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" --config "$WEBHOOK_TEST_DIR/destination.json"
fi
if [[ -e "$WEBHOOK_TEST_DIR/test-worker-handoff" && "$*" != *"@wrong.test"* && ${!#} == true ]]; then
  exit 0
fi
if [[ ${!#} =~ hostenv-provider-handoff\ (--publish-handoff|--transfer-handoff)\ ([0-9a-f]+)\ ([0-9a-f]+)\ ([a-z0-9-]+) ]]; then
  [[ " $* " == *" $(cat "$WEBHOOK_TEST_DIR/handoff-source-address") "* ]] || exit 2
  if [[ ${BASH_REMATCH[1]} == --transfer-handoff && -e "$WEBHOOK_TEST_DIR/interrupt-before-takeover" ]]; then
    exit 255
  fi
  if [[ ${BASH_REMATCH[1]} == --transfer-handoff && -e "$WEBHOOK_TEST_DIR/lose-ownership-receipt" ]]; then
    "$WEBHOOK_TEST_SERVICE" "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}" --config "$WEBHOOK_TEST_DIR/handoff-source.json" >/dev/null || exit $?
    exit 255
  fi
  exec "$WEBHOOK_TEST_SERVICE" "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}" --config "$WEBHOOK_TEST_DIR/handoff-source.json"
fi
if [[ ${!#} =~ hostenv-provider-handoff\ (--restore-handoff-snapshot|--import-handoff-checkout)\ ([0-9a-f]+)\ ([0-9a-f]+) ]]; then
  [[ " $* " == *' deploy@handoff-node.test '* ]] || exit 2
  exec "$WEBHOOK_TEST_SERVICE" "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" --config "$WEBHOOK_TEST_DIR/destination.json"
fi
if [[ ${!#} =~ hostenv-provider-handoff\ --restore-private-handoff-ticket\ ([0-9a-f]+)\ ([0-9a-f]+) ]]; then
  [[ " $* " == *' deploy@handoff-node.test '* ]] || exit 2
  exec "$WEBHOOK_TEST_SERVICE" --restore-private-handoff-ticket "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" --config "$WEBHOOK_TEST_DIR/destination.json"
fi
if [[ ${!#} == *'hostenv-provider-handoff --finish-handoff-delivery'* ]]; then
  [[ " $* " == *' deploy@handoff-node.test '* ]] || exit 2
  if [[ -e "$WEBHOOK_TEST_DIR/interrupt-finish" ]]; then
    echo 'Final confirmation interrupted.' >&2
    exit 255
  fi
  exec "$WEBHOOK_TEST_SERVICE" --finish-handoff-delivery --config "$WEBHOOK_TEST_DIR/destination.json"
fi
if [[ ${!#} == *'hostenv-provider-handoff --receive-handoff-delivery'* ]]; then
  [[ " $* " == *' deploy@handoff-node.test '* ]] || exit 2
  "$WEBHOOK_TEST_SERVICE" --receive-handoff-delivery --config "$WEBHOOK_TEST_DIR/destination.json" || exit $?
  if [[ -e "$WEBHOOK_TEST_DIR/lose-delivery-receipt" ]]; then
    rm "$WEBHOOK_TEST_DIR/lose-delivery-receipt"
    exit 255
  fi
  exit 0
fi
if [[ "$*" == *"@node3.hosting.test"* && -e "$WEBHOOK_TEST_DIR/deny-node3" && $1 != -G ]]; then
  echo 'Permission denied (publickey).' >&2
  exit 255
fi
if [[ "$*" != *"@discovery.test"* && ! -e "$WEBHOOK_TEST_DIR/offered-key.pub" ]] || [[ -e "$WEBHOOK_TEST_DIR/test-worker-handoff" ]]; then
  source "$WEBHOOK_TEST_DIR/ssh-core"
fi
host=backend.test
for arg in "$@"; do
  case "$arg" in
    *@*.access.test|*@pending.test|*@discovery.test|*@wrong.test) host=${arg#*@} ;;
  esac
done
if [[ $1 == -G ]]; then
  printf 'hostname %s\nport 2222\nuserknownhostsfile %s/.ssh/known_hosts\n' "$host" "$HOME"
  printf 'identityfile ~/.ssh/id_rsa\nidentityfile ~/.ssh/id_ed25519\n'
  printf 'hostkeyalgorithms %s\n' "$(cat "$WEBHOOK_TEST_DIR/host-key-algorithms")"
elif [[ "$host" == *.access.test ]]; then
  echo "$host" >> "$WEBHOOK_TEST_DIR/checks"
  if [[ -e "$WEBHOOK_TEST_DIR/offline-$host" ]]; then
    echo 'Connection timed out' >&2
    exit 255
  fi
  if ! grep -Fq "[$host]:2222 $(cut -d' ' -f1,2 "$WEBHOOK_TEST_DIR/first-key.pub")" "$HOME/.ssh/known_hosts"; then
    if grep -Fq "[$host]:2222 " "$HOME/.ssh/known_hosts"; then echo 'REMOTE HOST IDENTIFICATION HAS CHANGED' >&2; fi
    echo 'Host key verification failed.' >&2
    exit 255
  fi
  if [[ ! -e "$WEBHOOK_TEST_DIR/allow-$host" ]]; then
    echo 'Permission denied (publickey).' >&2
    exit 255
  fi
elif [[ "$host" != backend.test ]] && ! grep -Fq "[$host]:2222 $(cut -d' ' -f1,2 < "$WEBHOOK_TEST_DIR/pending-key.pub")" "$HOME/.ssh/known_hosts" 2>/dev/null; then
  printf 'Host key verification failed.\n' >&2
  exit 255
elif ! grep -Fq "$(cut -d' ' -f2 < "$WEBHOOK_TEST_DIR/offered-key.pub")" "$HOME/.ssh/known_hosts" 2>/dev/null; then
  if [[ -e "$HOME/.ssh/known_hosts" ]]; then printf "REMOTE HOST IDENTIFICATION HAS CHANGED\n" >&2; fi
  printf 'Host key verification failed.\n' >&2
  exit 255
elif [[ -e "$WEBHOOK_TEST_DIR/ssh-auth-fails" ]]; then
  printf 'Permission denied (publickey).\n' >&2
  exit 255
fi
source "$WEBHOOK_TEST_DIR/ssh-core"
MOCK
printf '#!%s\n' "$BASH" > "$scratch/bin/ssh-keyscan"
cat >> "$scratch/bin/ssh-keyscan" <<'MOCK'
case "$*" in
  '-T 4 -p 2222 -t ed25519,ecdsa,rsa backend.test') offered=offered-key ;;
  '-T 4 -p 2222 -t ed25519,ecdsa,rsa '*.access.test) offered=first-key ;;
  '-T 4 -p 2222 -t ed25519,ecdsa,rsa pending.test'|'-T 4 -p 2222 -t ed25519,ecdsa,rsa discovery.test'|'-T 4 -p 2222 -t ed25519,ecdsa,rsa wrong.test') offered=pending-key ;;
  *) exit 1 ;;
esac
while read -r kind raw comment; do
  printf '[%s]:2222 %s %s\n' "$7" "$kind" "$raw"
done < <(cat "$WEBHOOK_TEST_DIR/rsa-key.pub" "$WEBHOOK_TEST_DIR/$offered.pub")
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
  grep -Fq 'Set up deployment access' "$scratch/response" ||
  fail "The admin dashboard did not show that deployments were waiting for SSH access."
keys_url=http://localhost/ui/host-keys
first=$(ssh-keygen -lf "$scratch/first-key.pub" | cut -d' ' -f2)
rsa=$(ssh-keygen -lf "$scratch/rsa-key.pub" | cut -d' ' -f2)
rotated=$(ssh-keygen -lf "$scratch/rotated-key.pub" | cut -d' ' -f2)
later=$(ssh-keygen -lf "$scratch/later-key.pub" | cut -d' ' -f2)
read_review() {
  local pair
  pair=$(node - "$scratch/response" "$1" <<'JS'
const page = require('node:fs').readFileSync(process.argv[2], 'utf8');
for (const form of page.match(/<form [^>]*class="comparison">.*?<\/form>/gs) || []) {
  const value = name => form.match(new RegExp('name="' + name + '" value="([^"]+)"'))[1];
  if (value('fingerprint') === process.argv[3]) {
    console.log(value('server'), value('review'));
    process.exit(0);
  }
}
process.exit(1);
JS
  ) || fail "Could not find the review for $1."
  read -r server review <<< "$pair"
}
approve() {
  local session=$1 csrf=$2 proposed=$3
  http --location --max-redirs 1 --cookie "hostenv_session=$session" --data-urlencode "csrf=$csrf" \
    --data "action=approve&server=$server&review=$review" \
    --data-urlencode "fingerprint=$proposed" --data-urlencode "${4-console=$proposed}" "$keys_url"
}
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
   $(approve admin csrf "$first" "") == 409 && ! -e "$HOME/.ssh/known_hosts" ]] && waiting_for_key ||
  fail "An invalid console comparison approved the server or resumed the queue."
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
db -c "UPDATE webhook_events SET pending_ssh = jsonb_set(pending_ssh, '{0,1}', to_jsonb('deploy@replacement.test'::text))"
reject_review admin csrf 409
db -c "UPDATE webhook_events SET pending_ssh = jsonb_set(pending_ssh, '{0,1}', to_jsonb('deploy@backend.test'::text))"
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
# Only the test repositories use a local file URL for their submodule.
export GIT_ALLOW_PROTOCOL=file:https:http:ssh
db -c 'CREATE DATABASE hostenv_managed'
printf 'client_id=fixture\nclient_secret=fixture\n' > "$scratch/oauth"
jq --arg dir "$scratch" --arg gitlab "$gitlab_host" --arg other "127.0.0.1:$gitlab_port" '
  .dataDir = ($dir + "/managed-checkout") |
  .dbUri = ("host=" + $dir + " dbname=hostenv_managed") |
  .gitlabOAuthSecretsFile = ($dir + "/oauth") |
  .gitlabHosts = [$gitlab, $other] |
  .gitConfigFile = ($dir + "/managed-state/gitconfig") |
  .gitCredentialsFile = ($dir + "/managed-state/git-credentials") |
  .workerGenerationFile = ($dir + "/worker-generation") |
  .repository = {url:("https://" + $gitlab + "/example/provider.git"), branch:"main", identity:{host:$gitlab}} |
  .initialAdmin = {username:"Admin"}
' "$scratch/config.json" > "$scratch/managed.json"
mv "$scratch/managed.json" "$scratch/config.json"
mkdir -p "$scratch/managed-state"
printf '[user]\n  name = Fixture\n[credential]\n  helper = unrelated\n' > "$scratch/managed-state/gitconfig"
cp "$scratch/managed-state/gitconfig" "$scratch/original-gitconfig"
for repository_filter in 'del(.repository)' '.repository = null'; do
  jq "$repository_filter" "$scratch/config.json" > "$scratch/missing-repository.json"
  expect_startup_error "$scratch/missing-repository.json" 'Set repository to the provider Git URL' "$scratch/missing-repository.log"
done
jq 'del(.initialAdmin)' "$scratch/config.json" > "$scratch/invalid-admin.json"
expect_startup_error "$scratch/invalid-admin.json" 'Set initialAdmin to the GitLab account' "$scratch/invalid-admin.log"
jq '.gitlabOAuthSecretsFile = null' "$scratch/config.json" > "$scratch/invalid-admin.json"
expect_startup_error "$scratch/invalid-admin.json" 'Set gitlabOAuthSecretsFile to the GitLab OAuth secrets file' "$scratch/invalid-admin.log"
jq '.initialAdmin.issuer = ("https://" + .gitlabHosts[1])' "$scratch/config.json" > "$scratch/invalid-admin.json"
expect_startup_error "$scratch/invalid-admin.json" 'Set initialAdmin.issuer to the HTTPS origin of repository.identity.host.' "$scratch/invalid-admin.log"
jq '.repository.identity.host = "https://gitlab.test"' "$scratch/config.json" > "$scratch/invalid-repository.json"
expect_startup_error "$scratch/invalid-repository.json" 'Set repository.identity.host to the Git service hostname' "$scratch/invalid-repository.log"
printf 'client_id=fixture\nclient_secret=\n' > "$scratch/empty-oauth"
jq --arg file "$scratch/empty-oauth" '.gitlabOAuthSecretsFile = $file' "$scratch/config.json" > "$scratch/invalid-admin.json"
expect_startup_error "$scratch/invalid-admin.json" 'Set client_id and client_secret' "$scratch/invalid-admin.log"
for invalid_username in '' '@admin' 'https://gitlab.test/admin' 'admin name'; do
  jq --arg username "$invalid_username" '.initialAdmin.username = $username' "$scratch/config.json" > "$scratch/invalid-admin.json"
  expect_startup_error "$scratch/invalid-admin.json" 'Set initialAdmin.username to the GitLab username without the @ prefix.' "$scratch/invalid-admin.log"
done
managed_db() { psql -h "$scratch" -d hostenv_managed -X -qAt -v ON_ERROR_STOP=1 "$@"; }
new_oauth_state() {
  local headers
  local start=http://localhost/ui/oauth/gitlab/start
  if [[ -n ${1:-} ]]; then start+="?host=$1"; fi
  headers=$(curl --silent --max-time 3 --unix-socket "${2:-$scratch/service.sock}" --dump-header - \
    --output /dev/null "$start")
  if [[ ! $headers =~ [?\&]scope=([^\&[:space:]]+) ]] ||
     [[ ${BASH_REMATCH[1]//+/%20} != api%20read_repository ]]; then
    fail "GitLab sign-in did not request exactly api and read_repository."
  fi
  sed -n 's/.*[?&]state=\([A-Za-z0-9]*\).*/\1/p' <<< "$headers"
}
callback=http://localhost/ui/oauth/gitlab/callback
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=unrelated.test \
  -keyout "$scratch/unrelated.key" -out "$scratch/unrelated.crt" >/dev/null 2>&1
SSL_CERT_FILE="$scratch/unrelated.crt" start_service
untrusted_state=$(new_oauth_state)
[[ $(http "$callback?code=private-fixture-code&state=$untrusted_state") == 500 ]] &&
  grep -Fq 'trusted certificates on this server' "$scratch/response" &&
  ! grep -Eq 'private-fixture-code|client_secret|Try again shortly' "$scratch/response" ||
  fail "The failed TLS handshake did not explain the trust problem or contained OAuth request details."
stop_service
start_service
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
[[ $(http --cookie "hostenv_session=$admin_session" --data 'csrf=wrong&action=connect' "$setup_url") == 403 &&
   ! -e "$scratch/managed-checkout" ]] ||
  fail "Repository setup cloned without a valid form token."

[[ $(http --cookie "hostenv_session=$admin_session" --data "csrf=$admin_csrf&action=connect" "$setup_url") == 409 ]] &&
  [[ ! -e "$scratch/managed-checkout" ]] ||
  fail "A failed repository connection left a partially installed checkout."

git init -q -b main "$scratch/provider-origin"
mkdir "$scratch/provider-origin/generated"
cp "$checkout/generated/flake.nix" "$scratch/provider-origin/generated/flake.nix"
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
cp "$checkout/state.json" "$scratch/provider-origin/state.json"
jq --slurpfile cfg "$scratch/config.json" '.environments.main.providerServiceRepository = ($cfg[0].repository | {url, branch})' \
  "$checkout/generated/plan.json" > "$scratch/provider-origin/generated/plan.json"
cp "$scratch/provider-origin/generated/plan.json" "$scratch/candidate-plan.json"
# A service checkout and its temporary worktrees need the pinned source,
# even when the submodule branch has advanced since publication.
git init -q -b main "$scratch/provider-module"
echo pinned >"$scratch/provider-module/value"
git -C "$scratch/provider-module" add value
git -C "$scratch/provider-module" -c user.email=fixture@example.test -c user.name=Fixture commit -qm 'Pin a module.'
git -C "$scratch/provider-origin" -c protocol.file.allow=always submodule add -q "$scratch/provider-module" module
echo newer >"$scratch/provider-module/value"
git -C "$scratch/provider-module" -c user.email=fixture@example.test -c user.name=Fixture commit -qam 'Advance the module.'
git -C "$scratch/provider-origin" add --force .
git -C "$scratch/provider-origin" -c user.email=fixture@example.test -c user.name=Fixture commit -qm 'Save a provider plan.'
git -C "$scratch/provider-origin" config receive.denyCurrentBranch updateInstead
git -C "$scratch/provider-origin" config http.receivepack true
rm "$HOME/.ssh/id_ed25519"
connection_redirect=$(curl --silent --max-time 10 --unix-socket "$scratch/service.sock" --output "$scratch/response" \
  --write-out '%{redirect_url}' --cookie "hostenv_session=$admin_session" \
  --data "csrf=$admin_csrf&action=connect" "$setup_url")
grep -Fxq pinned "$scratch/managed-checkout/module/value" || fail "The initial checkout omitted the pinned module."
managed_key="$scratch/managed-state/deployment-ssh/id_ed25519"
[[ "$connection_redirect" == "$keys_url" ]] &&
  [[ $(git -C "$scratch/managed-checkout" rev-parse HEAD) == "$(git -C "$scratch/provider-origin" rev-parse HEAD)" ]] &&
  [[ $(readlink "$HOME/.ssh/id_ed25519") == "$managed_key" ]] &&
  [[ $(http --cookie "hostenv_session=$admin_session" "$keys_url") == 200 ]] &&
  grep -Fq "$(cut -d' ' -f1,2 "$managed_key.pub")" "$scratch/response" ||
  fail "Repository setup did not clone the provider, generate a deployment key and open Servers."

source "$(dirname "${BASH_SOURCE[0]}")/test-repository-access.sh"

deployment_url=http://localhost/ui/deployment
setup_provider_webhook() {
  # The worker holds the checkout lock while comparing and deploying the branch.
  http --show-error --max-time 30 --cookie "hostenv_session=$admin_session" \
    --data "csrf=$1&action=setup-provider-webhook" "$deployment_url"
}
[[ $(http --cookie "hostenv_session=$admin_session" 'http://localhost/ui/deployments?automatic') == 200 ]] &&
  grep -Fq 'Enable automatic deployments</button>' "$scratch/response" &&
  grep -Fq 'outstanding changes to all servers immediately' "$scratch/response" &&
  grep -Fq '/ui/host-keys#repository' "$scratch/response" &&
  [[ $(managed_db -c 'SELECT count(*) FROM webhooks WHERE provider_url IS NOT NULL') == 0 ]] ||
  fail "Before enabling automatic deployments, explain the immediate effect and offer a way to inspect the settings alone."
touch "$scratch/reject-provider-lookup"
[[ $(setup_provider_webhook wrong) == 403 &&
   $(setup_provider_webhook "$admin_csrf") == 409 ]] &&
  grep -Fq 'Could not look up example/provider' "$scratch/response" ||
  fail "Provider webhook setup did not report the failed lookup to the administrator."
rm "$scratch/reject-provider-lookup"
touch "$scratch/lose-provider-hook"
[[ $(setup_provider_webhook "$admin_csrf") == 409 &&
   $(managed_db -c "SELECT webhook_id IS NULL AND 'https://hosting.test/webhook/provider' = ANY(possible_webhook_urls) FROM webhooks WHERE provider_repo_id = '1'") == t ]] &&
  [[ $(http --cookie "hostenv_session=$admin_session" http://localhost/ui/deployments) == 200 ]] &&
  grep -Fq 'https://hosting.test/webhook/provider' "$scratch/response" ||
  fail "The service lost the possible provider webhook address after GitLab dropped its reply."
rm "$scratch/lose-provider-hook"
[[ $(setup_provider_webhook "$admin_csrf") == 302 &&
   $(grep -Fxc 'POST /api/v4/projects/1/hooks' "$scratch/gitlab.log") == 1 &&
   $(managed_db -c "SELECT webhook_id FROM webhooks WHERE provider_repo_id = '1'") == 803 ]] ||
  fail "Provider webhook setup did not find the project by path on the configured GitLab host."
provider_token=$(cat "$scratch/provider-webhook-token")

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
source "$(dirname "${BASH_SOURCE[0]}")/test-deployment-access.sh"
touch "$scratch/ssh-auth-fails"
sed -i '/"ssh-ed25519 existing-operator"/a\          "from=\\"restricted host\\" '"$(cut -d' ' -f1,2 "$managed_key.pub")"'"' "$scratch/provider-origin/flake.nix"
commit_origin 'Restrict the deployment key.'
key_checkout_base=$(git -C "$scratch/managed-checkout" rev-parse HEAD)
[[ $(key_action "$user_session" "$admin_csrf" prepare-deployment-key) == 403 &&
   $(key_action "$admin_session" wrong prepare-deployment-key) == 403 ]] &&
  prepare_key ||
  fail "Preparing a deployment key change did not require an authenticated administrator and form token."
wait_for key_page_shows 'Keep its existing entry and any SSH options.'
[[ $(git -C "$scratch/managed-checkout" rev-parse HEAD) == "$key_checkout_base" ]] &&
  ! grep -Fq 'Add this public key to' "$scratch/response" &&
  ! grep -Fq 'Commit and push deployment key' "$scratch/response" ||
  fail "The preview ignored the restricted key on the latest provider branch."

cp "$scratch/original-key-flake" "$scratch/provider-origin/flake.nix"
commit_origin 'Restore the operator key list.'
manual_key_available() {
  grep -Fq 'Copy public key' "$scratch/response" &&
    grep -Fq 'Show public key' "$scratch/response" &&
    grep -Fq "$(cut -d' ' -f1,2 "$managed_key.pub")" "$scratch/response" &&
    grep -Fq 'View manual setup instructions' "$scratch/response"
}
# A branch comparison repeats the provider check, but never generates or
# verifies the proposed plan.
touch "$scratch/old-hostenv"
prepare_key && wait_for key_page_shows 'The pinned Hostenv version lacks' ||
  fail "A missing provider key check did not block the preview."
rm "$scratch/old-hostenv"
[[ $(repository_post service access) == '302 '* ]] && key_page_shows 'Deployment key missing on node1.' &&
  ! grep -Fq 'The pinned Hostenv version lacks' "$scratch/response" ||
  fail "A successful provider check did not clear the earlier provider error."

# Only an edit should need the project, and a missing grant must lead to
# the relevant permission on the fetched branch, with Git's error retained.
touch "$scratch/private-shop"
prepare_key && wait_for key_page_shows 'The deployment key preview needs repository access' &&
  grep -Fq 'acme__site needs' "$scratch/response" &&
  grep -Fq 'git could not fetch' "$scratch/response" &&
  manual_key_available &&
  ! grep -Eq 'Retry preview|Commit and push deployment key' "$scratch/response" ||
  fail "The editable preview needs the access problem, permission link and manual setup."
review_link=$(grep -oE '/ui/repository-access\?branch&amp;scope=[0-9a-f]{64}&amp;servers' "$scratch/response" | head -1)
review=$(sed 's/&amp;/\&/g' <<< "$review_link")
[[ -n "$review" && $(http --cookie "hostenv_session=$admin_session" "http://localhost$review") == 200 ]] &&
  grep -Fq 'Allow read access to acme__site' "$scratch/response" ||
  fail "The preview did not link to the affected project permission."
[[ $(repository_post service access) == '302 '* ]] && key_page_shows 'Deployment key missing on node1.' &&
  grep -Fq 'git could not fetch' "$scratch/response" &&
  grep -Fq 'Prepare again' "$scratch/response" && manual_key_available ||
  fail "Checking the provider lost the project error or the option to prepare the change again."
# A working connection to the deployed server says nothing about the next plan.
rm "$scratch/ssh-auth-fails"
[[ $(key_action "$admin_session" "$admin_csrf" check) == 200 ]] &&
  grep -Fq 'Deployment access verified' "$scratch/response" &&
  grep -Fq "$review_link" "$scratch/response" && grep -Fq 'Prepare again' "$scratch/response" ||
  fail "Signing in to the current server lost the permission link or the option to retry the plan."
touch "$scratch/ssh-auth-fails"

jq --arg key "$(cut -d' ' -f1,2 "$managed_key.pub")" '
  .nodes.node1.provider.deployPublicKeys = ["restrict " + $key] |
  .nodes.node2.provider.deployPublicKeys = []' \
  "$scratch/provider-origin/generated/plan.json" > "$scratch/access-plan"
[[ $(repository_post service projects) == '302 '* ]] && key_page_shows 'Deployment key missing on node2.' &&
  grep -Fq 'node1</strong> · Key configured with restrictions' "$scratch/response" &&
  grep -Fq 'Find the key list for node2 in your provider configuration.' "$scratch/response" &&
  ! grep -Fq 'Open <code>flake.nix</code>' "$scratch/response" &&
  grep -Fq "$review_link" "$scratch/response" && grep -Fq 'Prepare again' "$scratch/response" ||
  fail "A partial correction must keep plan recovery available and limit manual edits to node2."
touch "$scratch/preview-unavailable"
[[ $(repository_post service access) == '302 '* ]] && key_page_shows 'Could not look up the branch on GitLab.' &&
  grep -Fq 'Hostenv couldn’t confirm the current deployment keys.' "$scratch/response" &&
  ! grep -Eq 'Which servers need the key|Find the key list for|Open <code>flake.nix</code>' "$scratch/response" &&
  grep -Fq "$review_link" "$scratch/response" && grep -Fq 'Prepare again' "$scratch/response" ||
  fail "A failed comparison must keep plan recovery available without recommending edits to unconfirmed servers."
rm "$scratch/preview-unavailable"
[[ $(repository_post service access) == '302 '* ]] && key_page_shows 'Find the key list for node2' &&
  grep -Fq "$review_link" "$scratch/response" ||
  fail "A fresh comparison did not restore the instructions for the missing key on node2."
rm "$scratch/access-plan" "$scratch/private-shop"
touch "$scratch/temporary-source"
prepare_key && wait_for key_page_shows 'Retry preview' &&
  grep -Fq 'HTTP error 503' "$scratch/response" &&
  ! grep -Fq 'The deployment key preview needs repository access' "$scratch/response" &&
  manual_key_available &&
  ! grep -Fq 'Commit and push deployment key' "$scratch/response" ||
  fail "A temporary repository failure needs the cause, retry action and manual setup."
rm "$scratch/temporary-source"
touch "$scratch/bad-download-hash"
prepare_key && wait_for key_page_shows 'Check the provider pins' &&
  grep -Fq 'content hash' "$scratch/response" && grep -Fq 'Prepare again' "$scratch/response" &&
  manual_key_available ||
  fail "An incorrect hash needs the pin error, a new preview and manual setup."
rm "$scratch/bad-download-hash"
touch "$scratch/old-deployment-flake"
prepare_key && wait_for key_page_shows 'The pinned Hostenv version lacks' &&
  grep -Fq 'Prepare again' "$scratch/response" && manual_key_available ||
  fail "A missing key check needs the pin update advice, a new preview and manual setup."
rm "$scratch/old-deployment-flake"
[[ $(repository_post service access) == '302 '* ]] && key_page_shows 'Deployment key missing on node1.' &&
  grep -Fq 'The pinned Hostenv version lacks' "$scratch/response" ||
  fail "Checking the provider dismissed the failed check of the proposed deployment."
jq --arg key "$(cut -d' ' -f1,2 "$managed_key.pub")" '.nodes[].provider.deployPublicKeys = [$key]' \
  "$scratch/provider-origin/generated/plan.json" > "$scratch/access-plan"
[[ $(repository_post service access) == '302 '* ]] && key_page_shows 'GitLab already has the key for every server.' &&
  ! grep -Fq 'The pinned Hostenv version lacks' "$scratch/response" ||
  fail "The preview error remained after every server listed the key."
rm "$scratch/access-plan"
for omission in omit-plan-key omit-deployment-key; do
  touch "$scratch/$omission"
  prepare_key && wait_for key_page_shows 'The deployment key is missing from the server configuration for node1' &&
    ! grep -Fq 'Commit and push deployment key' "$scratch/response" ||
    fail "The preview must block publication when node1 would lack the key ($omission)."
  rm "$scratch/$omission"
done

# A newer comparison can supersede a publishable preview while it evaluates.
editable_base=$(git_origin rev-parse main)
touch "$scratch/pause-comparison"
prepare_key || fail "Could not start the editable key preview."
wait_for test -f "$scratch/comparing"
sed -i '/"ssh-ed25519 existing-operator"/a\          "'"$(cut -d' ' -f1,2 "$managed_key.pub")"'"' "$scratch/provider-origin/flake.nix"
commit_origin 'Authorise the key during the preview.'
[[ $(repository_post service access) == '302 '* ]] || fail "Could not check the independently added key."
rm "$scratch/comparing"
wait_for preview_finished
grep -Fq 'GitLab already has the key for every server.' "$scratch/response" &&
  ! grep -Fq 'Commit and push deployment key' "$scratch/response" ||
  fail "A delayed preview offered to publish a key already present on GitLab."
git_origin reset -q --hard "$editable_base"

prepare_key || fail "Could not prepare the deployment key after fixing the plan."
wait_for key_preview
grep -Fq 'diff --git a/flake.nix b/flake.nix' "$scratch/response" &&
  grep -Fq 'diff --git a/generated/plan.json b/generated/plan.json' "$scratch/response" &&
  grep -Fq 'refs/heads/main' "$scratch/response" || fail "The review was missing the target branch or one of the diffs."
key_tree=$(preview_tree)
printf '\n# Provider change made during review.\n' >> "$scratch/provider-origin/flake.nix"
commit_origin 'Update the provider during review.'
key_base=$(git_origin rev-parse HEAD)
[[ -n "$key_tree" && $(key_action "$admin_session" "$admin_csrf" publish-deployment-key '&tree=wrong') == 409 &&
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
grep -Fq '<h3>Check the publication</h3><p>Git did not confirm the push' "$scratch/response" &&
  grep -Fq 'Commit and push deployment key' "$scratch/response" &&
  [[ $(git_origin rev-parse HEAD) == "$key_base" ]] ||
  fail "The rejected push changed the branch or its error was hidden in the log."
rm "$scratch/reject-push"
# An independent correction changes the instructions without dismissing
# the failed push or adding another copy of the restricted key.
access_plan 2
key_config "restrict $(cat "$managed_key.pub")" ''
[[ $(repository_post service projects) == '302 '* ]] && key_page_shows 'Check the publication' &&
  grep -Fq 'Add the key for node-2.' "$scratch/response" &&
  grep -Fq 'Find the key list for node-2 in your provider configuration' "$scratch/response" &&
  grep -Fq 'Key configured with restrictions' "$scratch/response" ||
  fail "A failed publication hid the partial correction or lost its recovery message."
key_config "restrict $(cat "$managed_key.pub")" "$(cat "$managed_key.pub")"
[[ $(repository_post service access) == '302 '* ]] && key_page_shows 'Check the publication' &&
  grep -Fq 'GitLab already has the key for every server.' "$scratch/response" &&
  grep -Fq 'Retry reviewed publication' "$scratch/response" &&
  ! grep -Fq 'Copy public key' "$scratch/response" ||
  fail "The failed publication offered to duplicate a key already present on every server."
rm "$scratch/access-plan"
git_origin reset -q --hard "$key_base"
[[ $(repository_post service access) == '302 '* ]] && key_page_shows 'Key missing' &&
  grep -Fq 'Check the publication' "$scratch/response" ||
  fail "The repository check lost the unresolved publication error."
[[ $(key_action "$admin_session" "$admin_csrf" publish-deployment-key "&tree=$key_tree") == 302 ]] ||
  fail "Could not retry publishing the reviewed deployment key."
key_published() {
  local published
  published=$(git_origin rev-parse HEAD) &&
    [[ $published != "$key_base" ]] &&
    key_page_shows "Published $published."
}
wait_for key_published
grep -Fq 'Historical result.' "$scratch/response" &&
  [[ $(http --cookie "hostenv_session=$admin_session" http://localhost/ui) == 200 ]] &&
  grep -Fq 'Historical result.' "$scratch/response" ||
  fail "Publishing the key left the pre-push comparison current."
[[ $(git -C "$scratch/managed-checkout" rev-parse HEAD) == "$key_checkout_base" &&
   $(git -C "$scratch/provider-origin" rev-parse HEAD^) == "$key_base" ]] &&
  grep -Fq "$(cut -d' ' -f1,2 "$managed_key.pub")" "$scratch/provider-origin/flake.nix" &&
  grep -Fq 'ssh-ed25519 existing-operator' "$scratch/provider-origin/flake.nix" ||
  fail "Publishing changed the worker baseline or failed to add the deployment key alongside the existing key."

# A later removal supersedes the publication instructions, even if the
# next lookup fails. Keep the publication log available for diagnosis.
published_key_commit=$(git_origin rev-parse HEAD)
git_origin checkout "$key_base" -- flake.nix generated/plan.json
commit_origin 'Remove the published deployment key.'
removed_key_commit=$(git_origin rev-parse HEAD)
[[ $(repository_post service projects) == '302 '* ]] &&
  key_page_shows 'Add the key for node1.' &&
  grep -Fq "Published $published_key_commit." "$scratch/response" &&
  ! grep -Fq 'Pull the change on your workstation' "$scratch/response" ||
  fail "A new comparison did not replace the publication instructions or lost the publication log."
touch "$scratch/preview-unavailable"
[[ $(repository_post service access) == '302 '* ]] && key_page_shows 'Historical result.' &&
  ! grep -Fq 'Pull the change on your workstation' "$scratch/response" ||
  fail "The failed lookup restored the superseded publication instructions."
rm "$scratch/preview-unavailable"

# Preparing again removes the reviewed checkout. If a newer check wins,
# keep the failed push visible without restoring its retry action.
prepare_key || fail "Could not prepare the removed key for publication again."
wait_for key_preview
discarded_tree=$(preview_tree)
touch "$scratch/reject-push"
[[ $(key_action "$admin_session" "$admin_csrf" publish-deployment-key "&tree=$discarded_tree") == 302 ]] ||
  fail "Could not submit the key for the simulated push rejection."
wait_for key_page_shows 'Git did not confirm the push'
rm "$scratch/reject-push"
touch "$scratch/pause-comparison" "$scratch/omit-deployment-key"
prepare_key || fail "Could not replace the failed publication preview."
wait_for test -f "$scratch/comparing"
[[ $(repository_post service access) == '302 '* ]] || fail "Could not check the branch during the replacement preview."
rm "$scratch/comparing"
wait_for preview_finished
rm "$scratch/omit-deployment-key"
grep -Fq 'Git did not confirm the push' "$scratch/response" &&
  grep -Fq 'Pushing the commit to the configured upstream.' "$scratch/response" &&
  grep -Fq 'Prepare again' "$scratch/response" &&
  ! grep -Fq 'value="publish-deployment-key"' "$scratch/response" &&
  [[ $(key_action "$admin_session" "$admin_csrf" publish-deployment-key "&tree=$discarded_tree") == 409 ]] ||
  fail "The superseded preview lost the publication error or log, or still allowed the discarded tree to be published."

# Reject just the status update after the push. Hostenv must still record
# its own commit, warn the operator and accept a fresh comparison.
prepare_key || fail "Could not prepare a fresh preview after discarding the old one."
wait_for key_preview
replacement_tree=$(preview_tree)
[[ $(repository_post service access) == '302 '* ]] && key_page_shows 'Key missing' ||
  fail "Could not check the branch before publishing the replacement key."
pause_comparison access
managed_db <<'SQL'
CREATE FUNCTION reject_invalidation() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'Fixture rejected comparison invalidation';
END $$;
CREATE TRIGGER reject_invalidation BEFORE UPDATE ON provider_repository_check
  FOR EACH ROW WHEN (NEW.historical) EXECUTE FUNCTION reject_invalidation();
SQL
[[ $(key_action "$admin_session" "$admin_csrf" publish-deployment-key "&tree=$replacement_tree") == 302 ]] ||
  fail "Could not submit the replacement key."
wait_for key_page_shows 'GitLab accepted the deployment key change'
replacement_commit=$(git_origin rev-parse HEAD)
[[ $(managed_db -c "SELECT count(*) FROM provider_published_push WHERE before_commit='$removed_key_commit' AND after_commit='$replacement_commit'") == 1 ]] &&
  grep -Fq 'The repository comparison may be out of date.' "$scratch/response" &&
  grep -Fq 'Historical result.' "$scratch/response" &&
  ! grep -Fq 'Commit and push deployment key' "$scratch/response" ||
  fail "A failed status update interrupted push recording or offered another push."
managed_db -c 'DROP TRIGGER reject_invalidation ON provider_repository_check; DROP FUNCTION reject_invalidation()'
rm "$scratch/comparing"
wait "$delayed_pid"
grep -q '^302 ' "$scratch/delayed-response" &&
  key_page_shows 'GitLab accepted the deployment key change' &&
  grep -Fq 'Historical result.' "$scratch/response" &&
  ! grep -Fq 'Add the key for node1.' "$scratch/response" &&
  [[ $(http --cookie "hostenv_session=$admin_session" http://localhost/ui) == 200 ]] &&
  grep -Fq 'Historical result.' "$scratch/response" ||
  fail "A check of the pre-push revision cleared the publication warning or became current."
[[ $(repository_post service access) == '302 '* ]] && key_page_shows 'GitLab already has the key for every server.' &&
  ! grep -Fq 'GitLab accepted the deployment key change' "$scratch/response" ||
  fail "Checking the published commit did not resolve the status warning."
grep -Fq 'View deployment instructions' "$scratch/response" &&
  grep -Fq 'Pull the commit that Hostenv published' "$scratch/response" &&
  grep -Fq 'plan --dry-run' "$scratch/response" &&
  grep -Fq 'nix run .#hostenv-provider -- deploy' "$scratch/response" &&
  ! grep -Eq 'Copy public key|Find the key list for|Which servers need the key' "$scratch/response" ||
  fail "With SSH sign-in refused, confirming the published key hid the deployment steps or offered to add it again."
git_origin reset -q --hard "$published_key_commit"

rm "$scratch/ssh-auth-fails"
# The repository setup tests run before starting the deployment worker.
stop_service
jq '.workerGenerationFile = null' "$scratch/config.json" > "$scratch/embedded.json"
mv "$scratch/embedded.json" "$scratch/config.json"
mkdir -p "$scratch/managed-checkout/secrets/signing"
printf 'fixture signing key\n' > "$scratch/managed-checkout/secrets/signing/secret.key"
printf '/secrets/signing/\n' >> "$scratch/managed-checkout/.git/info/exclude"
start_service

touch "$scratch/reject-provider-lookup"
[[ $(setup_provider_webhook "$admin_csrf") == 409 &&
   $(managed_db -c "SELECT provider_repo_id FROM webhooks WHERE provider_url IS NOT NULL") == 1 ]] ||
  fail "Repairing the provider webhook after a failed lookup changed its saved association."
rm "$scratch/reject-provider-lookup"
[[ $(setup_provider_webhook "$admin_csrf") == 302 &&
   $(cat "$scratch/provider-webhook-token") == "$provider_token" ]] &&
  grep -Fxq 'PUT /api/v4/projects/1/hooks/803' "$scratch/gitlab.log" ||
  fail "Refreshing the provider webhook did not update the existing hook with its saved token."

# A different GitLab project can take over the configured clone path.
touch "$scratch/replacement-provider-project"
[[ $(setup_provider_webhook "$admin_csrf") == 302 &&
   $(managed_db -c "SELECT provider_repo_id, webhook_id FROM webhooks WHERE provider_url IS NOT NULL") == '904|804' &&
   $(managed_db -c "SELECT provider_url IS NULL FROM webhooks WHERE provider_repo_id = '1'") == t ]] &&
  grep -Fxq 'POST /api/v4/projects/904/hooks' "$scratch/gitlab.log" ||
  fail "Repairing the provider webhook kept the mapping for the renamed GitLab project."
rm "$scratch/replacement-provider-project"
[[ $(setup_provider_webhook "$admin_csrf") == 302 &&
   $(cat "$scratch/provider-webhook-token") == "$provider_token" &&
   $(managed_db -c "SELECT provider_repo_id FROM webhooks WHERE provider_url IS NOT NULL") == 1 ]] ||
  fail "The fixture could not restore the original provider project and its webhook after the rename test."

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
branch_seen() {
  [[ $(managed_db -c 'SELECT seen_commit FROM provider_branch_deployment') == "$1" ]]
}
fleet_retry() {
  [[ $(managed_db -c "SELECT status FROM provider_branch_deployment") == "Fleet deployment failed" ]]
}
resume_managed() { managed_db -c 'UPDATE webhook_events SET available_at = now()'; }
push_delivery() {
  local ref=$1 before=$2 after=$3
  [[ $(http -H 'X-Gitlab-Token: db-token' -H 'Content-Type: application/json' \
    --data "{\"ref\":\"$ref\",\"before\":\"$before\",\"after\":\"$after\"}" "http://localhost/webhook/$address") == 202 ]] ||
    fail "The provider rejected a push notification for $ref from $before to $after."
}
provider_delivery() {
  local ref=$1 token=${2:-$provider_token} project_id=${3:-1}
  http -H "X-Gitlab-Token: $token" -H 'Content-Type: application/json' \
    --data "{\"object_kind\":\"push\",\"project_id\":$project_id,\"ref\":\"$ref\"}" "http://localhost/webhook/provider"
}
queue_provider_deployment() {
  [[ $(provider_delivery refs/heads/main) == 202 ]] ||
    fail "The service did not accept the provider branch webhook."
}
provider_queue_empty() {
  [[ $(managed_db -c 'SELECT retry_at IS NULL FROM provider_branch_deployment') == t ]]
}
key_commit=$(git_origin rev-parse main)
[[ $(managed_db -c "SELECT count(*) FROM provider_published_push WHERE ref = 'refs/heads/main' AND before_commit = '$key_base' AND after_commit = '$key_commit'") == 1 ]] ||
  fail "Publishing the deployment key did not record its exact push transition."
push_delivery refs/heads/main "$key_base" "$key_commit"
managed_empty || fail "The deployment key push queued an automatic deployment."
wait_for provider_queue_empty
[[ $(cat "$scratch/fleet-deployment-commits") == "$key_commit" &&
   $(git -C "$scratch/managed-checkout" rev-parse HEAD) == "$key_commit" ]] ||
  fail "Setting up the provider webhook did not deploy a branch change that had no webhook delivery."
: > "$scratch/fleet-deployment-commits"

expire_admin_oauth() {
  managed_db -c "UPDATE gitlab_tokens SET expires_at = now() - interval '1 week' WHERE id =
    (SELECT max(gitlab_tokens.id) FROM gitlab_tokens JOIN users ON user_id = users.id
     WHERE role = 'admin' AND project_id IS NULL)"
}
printf 'fixture-refresh-0' > "$scratch/oauth-current-refresh"
expire_admin_oauth
touch "$scratch/oauth-refresh-unavailable"
queue_provider_deployment
refresh_will_retry() {
  [[ $(managed_db -c "SELECT status = 'Could not check the provider branch' AND retry_at > now() FROM provider_branch_deployment") == t ]]
}
wait_for refresh_will_retry
[[ ! -e "$scratch/oauth-refreshes" ]] || fail "The fixture renewed a token during an outage."
rm "$scratch/oauth-refresh-unavailable"
queue_provider_deployment
wait_for provider_queue_empty
[[ $(cat "$scratch/oauth-refreshes") == 1 ]] ||
  fail "The branch worker did not renew the expired OAuth grant after GitLab recovered."

expire_admin_oauth
[[ $(setup_provider_webhook "$admin_csrf") == 302 ]] ||
  fail "Refreshing the webhook did not use the rotated OAuth grant."
wait_for provider_queue_empty
[[ $(cat "$scratch/oauth-refreshes") == $'1\n2' &&
   $(managed_db -c "SELECT expires_at > now() AND refresh_token = 'fixture-refresh-2' FROM gitlab_tokens WHERE token = 'fixture-access-2'") == t ]] ||
  fail "The Git and webhook requests did not share the replacement grant."
[[ $(http "$callback?code=admin&state=$(new_oauth_state)") == 302 ]] ||
  fail "Could not restore the fixture's sign-in for the following tests."

# Failure cannot grant permission to deploy the fleet.
touch "$scratch/escalate-project"
printf '{"escalated":true}\n' > "$scratch/lock-content"
token_delivery 202 "$address" db-token
wait_for managed_retry
scoped_revision=$(managed_db -c "SELECT deploy_commit FROM provider_publication WHERE targets->>'tag' = 'OneProfile'")
[[ -n "$scoped_revision" && ! -s "$scratch/fleet-deployment-commits" ]] ||
  fail "The worker widened the failed request."
rm "$scratch/escalate-project"
resume_managed
wait_for managed_empty
[[ $(tail -n 1 "$scratch/deployment-commits") == "$scoped_revision" && ! -s "$scratch/fleet-deployment-commits" ]] ||
  fail "The retry lost the original scope."
: > "$scratch/fleet-deployment-commits"
: > "$scratch/deployment-commits"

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
   $(managed_db -c "SELECT count(*) FROM provider_published_push WHERE after_commit='$proposal'") == 1 &&
   $(managed_db -c 'SELECT deploy_commit FROM provider_publication') == "$proposal" ]] ||
  fail "The worker did not recover the published revision before deployment."

renewal_state=$(new_oauth_state)
[[ $(http "$callback?code=renewed&state=$renewal_state") == 302 ]] ||
  fail "The GitLab account could not sign in to renew its deployment credential."
resume_managed
wait_for managed_retry
[[ ! -s "$scratch/managed-state/git-credentials" &&
   $(managed_db -c "SELECT count(*) FROM gitlab_tokens WHERE project_id IS NULL AND token='sign-in-renewed'") == 1 ]] ||
  fail "The deployment retry lost the renewed connection or exposed its credential."
manual_state=$(new_oauth_state)
[[ $(http "$callback?code=admin&state=$manual_state") == 302 ]] ||
  fail "The administrator could not sign in before checking the existing registration."
publication_before=$(managed_db -c 'SELECT row_to_json(p) FROM provider_publication AS p')
registration_owner='SELECT t.id,t.user_id FROM gitlab_tokens t JOIN projects p ON t.project_id=p.id WHERE p.repo_id=1'
owner_before=$(managed_db -c "$registration_owner")
[[ $(http --cookie "hostenv_session=$admin_session" --data "csrf=$admin_csrf&repo_id=1&org=acme&project=site" http://localhost/ui/add-project) == 500 ]] &&
  grep -Fq 'Registration and read access have not changed' "$scratch/response" &&
  grep -Fq 'Review repository access' "$scratch/response" &&
  [[ -n $owner_before && $(managed_db -c "$registration_owner") == "$owner_before" &&
     $(managed_db -c 'SELECT row_to_json(p) FROM provider_publication AS p') == "$publication_before" ]] ||
  fail "Adding an existing project during deployment should explain the hold and leave the saved deployment alone."

stop_service
advanced=$proposal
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
queue_provider_deployment
wait_for branch_seen "$new_parent"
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
# The retry and the newer push run in sequence. Wait for each delivery
# separately, even if the worker has already saved the newer publication.
saved_delivery_finished() {
  [[ $(managed_db -c "SELECT count(*) FROM provider_publication WHERE generation < $generation") == 0 ]]
}
wait_for saved_delivery_finished
wait_for managed_empty
[[ $(wc -l < "$scratch/deployment-commits") == "$((attempts_before + 3))" &&
   $(tail -n 3 "$scratch/deployment-commits" | sort -u) == "$published" ]] ||
  fail "Expected the failed deployment, its retry and one deployment for the genuine push."

before_registration=$(wc -l < "$scratch/deployment-commits")
[[ $(http --cookie "hostenv_session=$admin_session" http://localhost/ui/add-project) == 200 ]] &&
  grep -Fq 'name="branch" placeholder="Repository default branch"' "$scratch/response" ||
  fail "Project registration would submit a branch the operator did not choose."
add_managed_project() {
  local branch=deploy%2Fproduction
  if (($#)); then branch=$1; fi
  http --cookie "hostenv_session=$admin_session" --data "csrf=$admin_csrf&repo_id=702&org=fixture&project=new&branch=$branch" http://localhost/ui/add-project
}
cp "$scratch/tack-projects.json" "$scratch/tack-projects-before-pin"
jq --arg url "git+https://$gitlab_host/fixture/new.git?ref=refs/heads/deploy/production&rev=$published" \
  '.fixture__new = {url:$url}' "$scratch/tack-projects-before-pin" > "$scratch/tack-projects.json"
# Reject this registration before any pin changes. Preparing the same
# checkout twice would check every unrelated repository a second time.
: > "$scratch/observed-probes"
touch "$scratch/watch-probes"
[[ $(add_managed_project) == 500 ]] &&
  grep -Fq 'fixes a commit with rev=' "$scratch/response" &&
  managed_empty ||
  fail "Project registration accepted a fixed revision even though its ref matched the requested branch."
rm "$scratch/watch-probes"
[[ $(grep -Fc '/fixture/env-extra.git' "$scratch/observed-probes") == 1 ]] ||
  fail "Expected one check of env-extra before rejecting the fixed project revision."
jq --arg url "git+https://$gitlab_host/fixture/new.git" \
  '.fixture__new = {url:$url}' "$scratch/tack-projects-before-pin" > "$scratch/tack-projects.json"
[[ $(add_managed_project main) == 500 ]] &&
  grep -Fq 'Set ref=refs/heads/main' "$scratch/response" &&
  managed_empty ||
  fail "Registration accepted an implicit Tack branch or omitted the selected branch from the recovery instructions."
mv "$scratch/tack-projects-before-pin" "$scratch/tack-projects.json"
new_source="$scratch/project-inputs/$(printf 'f%.0s' {1..40})/.hostenv"
(
  # No project or delivery exists while the new project's lock is being reviewed.
  touch "$scratch/private-registration"
  mkdir -p "$new_source"
  jq -n --arg url "https://$gitlab_host/fixture/shop-data.git" '
    {root:"root",nodes:{root:{inputs:{catalogue:"catalogue"}},
      catalogue:{flake:false,locked:{type:"git",url:$url,rev:("4"*40),narHash:("sha256-"+("A"*43)+"=")}}}}' > "$new_source/flake.lock"
  [[ $(http --cookie "hostenv_session=$admin_session" http://localhost/ui/add-project) == 200 ]] ||
    fail "Could not review the new project."
  version=$(grep -o 'name="approve" value="[^"]*"' "$scratch/response" | cut -d'"' -f4)
  [[ $(add_managed_project "main&approve=$version") == 500 &&
     $(managed_db -c 'SELECT count(*) FROM projects WHERE repo_id=702') == 0 &&
     $(managed_db -c 'SELECT count(*) FROM repository_permissions WHERE repo_id=702') == 1 ]] &&
    grep -Fq 'fixture/shop-data' "$scratch/response" && managed_empty ||
    fail "The registration did not stop for its private dependency after the first approval."
  review_url=http://localhost/ui/repository-access?all
  read_access
  grep -Fq 'fixture__new.catalogue' "$scratch/response" ||
    fail "The temporary project lock did not survive for review."
  choice=$(grep -o 'name="use" value="[^"]*"' "$scratch/response" | cut -d'"' -f4)
  [[ $(review_access --data "$access_form&use=$choice") == 302 &&
     $(managed_db -c "SELECT consumer_id FROM repository_permissions WHERE repo_id=724 AND consumer='fixture__new'") == 702 ]] ||
    fail "The new project's dependency could not be approved before registration."
)
touch "$scratch/reject-webhook"
[[ $(add_managed_project "") == 500 ]] &&
  grep -Fq '?ref=refs/heads/main' "$scratch/registration-pins" &&
  grep -Fq 'This attempt did not queue a provider update' "$scratch/response" &&
  grep -Fq 'GitLab could not create the project webhook' "$scratch/response" &&
  grep -Fq 'is blocked by instance settings' "$scratch/response" &&
  ! grep -Fq 'sign in again' "$scratch/response" &&
  [[ $(managed_db -c 'SELECT count(*) FROM provider_publication') == 0 &&
     $(git_origin rev-parse main) == "$published" ]] &&
  managed_empty ||
  fail "A rejected GitLab webhook queued publication or failed to explain the partial registration."
rm "$scratch/reject-webhook"
touch "$scratch/reject-push"
activations() { managed_db -c "SELECT count(*) FROM provider_progress WHERE event->>'tag'='ActivationStarted'"; }
activations >"$scratch/before-registration"
registration_before=$(readlink -f "$scratch/managed-checkout/.hostenv-provider/provider-plan")
[[ $(add_managed_project) == 200 ]] &&
  grep -Fq 'queued for publication' "$scratch/response" ||
  fail "Adding a project could not prepare and queue its provider update."
wait_for managed_retry
[[ $(git_origin rev-parse main) == "$published" &&
   $(managed_db -c 'SELECT deploy_commit IS NULL FROM provider_publication') == t &&
   $(readlink -f "$scratch/managed-checkout/.hostenv-provider/provider-plan") == "$registration_before" ]] ||
  fail "An unconfirmed registration changed the accepted plan or lost its pending request."
rm "$scratch/reject-push"
resume_managed
wait_for managed_empty
grep -Fxq pinned "$scratch/managed-checkout/.hostenv-provider/provider-plan/module/value" ||
  fail "The generation prepared in the service worktree omitted the pinned module."
jq -e '.environments.registration.providerInput=="fixture__new"' "$scratch/managed-checkout/.hostenv-provider/provider-plan/generated/plan.json"
activations | cmp - "$scratch/before-registration"
registered_plan=$(git_origin show main:generated/plan.json)
git_origin show main:.tack/pins.toml | grep -Fq '?ref=refs/heads/deploy/production' ||
  fail "Project registration did not save the selected configuration branch."
[[ $(jq -r '.environments.registration.providerInput' <<< "$registered_plan") == fixture__new &&
   $(git_origin rev-parse main^) == "$published" &&
   $(managed_db -c "SELECT webhook_id FROM webhooks JOIN projects ON project_id=projects.id WHERE repo_id=702") == 802 ]] ||
  fail "Project registration did not publish its pin and plan or register its webhook."
push_delivery refs/heads/main "$published" "$(git_origin rev-parse main)"
managed_empty && [[ $(wc -l < "$scratch/deployment-commits") == "$before_registration" ]] ||
  fail "Publication of a project registration unexpectedly deployed it."
[[ $(http --cookie "hostenv_session=$admin_session" http://localhost/ui/deployments) == 200 ]] &&
  grep -Fq 'Project fixture/new was added to the provider repository.' "$scratch/response" ||
  fail "The Deployments page did not show that fixture/new was added."

# Return the fixture to a public project for the publication and SSH tests.
rm "$scratch/private-registration" "$new_source/flake.lock"
managed_db -c "DELETE FROM repository_permissions WHERE consumer='fixture__new'"

reject_hook="$scratch/provider-origin/.git/hooks/pre-receive"
printf '#!%s\n' "$BASH" > "$reject_hook"
cat >> "$reject_hook" <<'HOOK'
while read -r _ revision _; do
  if git show "$revision:.tack/pins.lock.json" | jq -e '.acme__site.rejected'; then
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
jq -e '.environments.registration.providerInput=="fixture__new"' "$scratch/managed-checkout/.hostenv-provider/provider-plan/generated/plan.json"
[[ $(git_origin show main:.tack/pins.lock.json | jq -c '.acme__site.corrected') == true &&
   $(git_origin rev-parse main^) == "$before_rejection" &&
   $(tail -n 1 "$scratch/deployment-commits") == "$corrected" ]] &&
  ! git -C "$scratch/managed-checkout" show-ref --verify --quiet "refs/hostenv/proposals/$rejected" ||
  fail "The new delivery did not replace the rejected proposal and deploy the correction."

queue_provider_deployment
wait_for branch_seen "$corrected"
[[ $(cat "$scratch/fleet-deployment-commits") == "$new_parent" ]] ||
  fail "The worker did not deploy the operator change before resuming project publication."
: > "$scratch/fleet-deployment-commits"

# Keeping the account on the same server does not keep the worker running.
git_origin show main:generated/plan.json | jq 'del(.environments.main.providerServiceRepository)' > "$scratch/provider-origin/generated/plan.json"
commit_origin "Disable the provider service without moving its environment."
queue_provider_deployment
wait_for provider_queue_empty
[[ ! -s "$scratch/fleet-deployment-commits" &&
   $(git -C "$scratch/managed-checkout" rev-parse HEAD) == "$corrected" &&
   $(managed_db -c 'SELECT seen_commit FROM provider_branch_deployment') == "$corrected" ]] &&
  [[ $(http --cookie "hostenv_session=$admin_session" http://localhost/ui/deployments) == 200 ]] &&
  grep -Fq 'Deploy this change from another machine' "$scratch/response" &&
  grep -Fq 'disables the provider service in main' "$scratch/response" ||
  fail "The fleet worker did not stop and explain how to disable the service from another machine."
for field in url branch; do
  git_origin show "$corrected:generated/plan.json" | jq --arg field "$field" '.environments.main.providerServiceRepository[$field] += "-changed"' > "$scratch/provider-origin/generated/plan.json"
  commit_origin "Change the provider repository $field."
  queue_provider_deployment
  wait_for provider_queue_empty
  [[ ! -s "$scratch/fleet-deployment-commits" &&
     $(managed_db -c "SELECT details FROM provider_branch_deployment") == *"repository.$field"* &&
     $(git -C "$scratch/managed-checkout" rev-parse HEAD) == "$corrected" ]] ||
    fail "An automatic fleet deployment accepted a different repository.$field."
done
git_origin restore --source="$corrected" -- generated/plan.json
commit_origin "Keep the provider service enabled."
queue_provider_deployment
wait_for branch_seen "$(git_origin rev-parse main)"
: > "$scratch/fleet-deployment-commits"

touch "$scratch/fail"
printf '{"fleet-recovery":true}\n' > "$scratch/lock-content"
token_delivery 202 "$address" db-token
wait_for managed_retry
failed_project=$(managed_db -c 'SELECT deploy_commit FROM provider_publication')
project_attempts=$(wc -l < "$scratch/deployment-commits")
touch "$scratch/fail-fleet"
jq '.fleet={uid:2444,userName:"fleet",virtualHosts:["fleet.test"]}' "$scratch/provider-origin/state.json" >"$scratch/with-fleet"
cp "$scratch/with-fleet" "$scratch/provider-origin/state.json"
commit_origin 'Reserve an account on the provider branch.'
failed_fleet=$(git_origin rev-parse main)
queue_provider_deployment
wait_for fleet_retry
[[ $(cat "$scratch/fleet-deployment-commits") == "$failed_fleet" &&
   $(git -C "$scratch/managed-checkout" rev-parse HEAD) == "$failed_project" &&
   $(managed_db -c 'SELECT deploy_commit FROM provider_publication') == "$failed_project" ]] ||
  fail "A failed fleet deployment changed the managed checkout, cleared the pending project deployment or tried the wrong revision."

managed_db -c 'SELECT event FROM provider_progress ORDER BY sequence' >"$scratch/managed.events"
(cd "$scratch/managed-checkout" && HOSTENV_TEST_EVENTS="$scratch/managed.events" "$operations" status) | jq -e --arg revision "$failed_fleet" '
  .providerCommit==$revision and .reservations.fleet.uid==2444 and
  (.outstanding|length)>0 and any(.attempts[]; .pending and (.activated|not))' ||
  fail "The failed fleet revision or its reserved account was lost before the checkout advanced."
jq -e 'has("fleet")|not' "$scratch/managed-checkout/state.json"

retry_url=http://localhost/ui/deployment
[[ $(http --cookie "hostenv_session=$admin_session" http://localhost/ui/deployments) == 200 ]] &&
  grep -Fq 'Retry deployment' "$scratch/response" &&
  grep -Fq "$failed_fleet" "$scratch/response" &&
  [[ $(http --cookie "hostenv_session=$admin_session" 'http://localhost/ui/deployments?retry') == 200 ]] &&
  grep -Fq 'name="scope" value="provider"' "$scratch/response" &&
  [[ $(http --cookie "hostenv_session=$admin_session" --data 'csrf=wrong&action=retry' "$retry_url") == 403 &&
     $(http --cookie "hostenv_session=$admin_session" --data "csrf=$admin_csrf&action=retry&scope=provider" "$retry_url") == 302 ]] ||
  fail "The provider page did not show the failed revision or protect the retry action."
fleet_attempts() { [[ $(wc -l < "$scratch/fleet-deployment-commits") == "$1" ]]; }
wait_for fleet_attempts 2
wait_for fleet_retry

stop_service
start_service
token_delivery 202 "$address" db-token
git_origin -c user.name=Fixture -c user.email=fixture@example.test commit --allow-empty -qm 'Correct the fleet plan.'
fixed_fleet=$(git_origin rev-parse main)
rm "$scratch/fail" "$scratch/fail-fleet"
queue_provider_deployment
wait_for branch_seen "$fixed_fleet"
wait_for managed_empty
[[ $(sed -n '3p' "$scratch/fleet-deployment-commits") == "$fixed_fleet" &&
   $(wc -l < "$scratch/fleet-deployment-commits") == 3 &&
   $(wc -l < "$scratch/deployment-commits") == "$((project_attempts + 1))" &&
   $(tail -n 1 "$scratch/deployment-commits") == "$fixed_fleet" &&
   $(managed_db -c 'SELECT count(*) FROM provider_publication') == 0 ]] ||
  fail "The corrected fleet deployment did not replace the failed retry and preserve the newer project delivery."

# A project plan requiring the fleet is published and deployed by its own
# delivery. A webhook for its publication must not deploy it again.
touch "$scratch/project-fleet"
printf '{"project-fleet":true}\n' > "$scratch/lock-content"
token_delivery 202 "$address" db-token
wait_for managed_empty
own_fleet=$(git_origin rev-parse main)
fleet_attempts 4 && [[ $(tail -n 1 "$scratch/fleet-deployment-commits") == "$own_fleet" ]] ||
  fail "The worker did not publish and deploy a project update that requested the fleet."
rm "$scratch/project-fleet"
stop_service
start_service
queue_provider_deployment
wait_for branch_seen "$own_fleet"
fleet_attempts 4 || fail "The provider webhook redeployed the worker's project publication."

# A staging branch can carry a change until the operator promotes it.
git_origin switch -qc staging
git_origin -c user.name=Fixture -c user.email=fixture@example.test commit --allow-empty -qm 'Stage a provider change.'
promotion=$(git_origin rev-parse staging)
git_origin switch -q main
git_origin merge --ff-only staging
fetches_before=$(wc -l < "$scratch/provider-fetches")
[[ $(provider_delivery refs/heads/main db-token) == 401 &&
   $(provider_delivery refs/heads/main "$provider_token" 2) == 400 &&
   $(provider_delivery refs/heads/staging) == 202 ]] ||
  fail "The provider webhook did not check the delivery token, GitLab project and branch."
sleep 6
branch_seen "$own_fleet" && fleet_attempts 4 &&
  [[ $(wc -l < "$scratch/provider-fetches") == "$fetches_before" ]] ||
  fail "The worker contacted GitLab without a delivery from the provider branch."
# The worker can still use the private key if the public file is missing.
mv "$managed_key.pub" "$scratch/hidden-key.pub"
queue_provider_deployment
wait_for branch_seen "$promotion"
mv "$scratch/hidden-key.pub" "$managed_key.pub"
[[ $(managed_db -c 'SELECT historical FROM provider_repository_check') == t ]] ||
  fail "The worker reported a current comparison despite the missing public key."
fleet_attempts 5 && [[ $(tail -n 1 "$scratch/fleet-deployment-commits") == "$promotion" ]] ||
  fail "The worker did not deploy the provider change promoted from staging."
# A stuck advisory evaluation must not prevent the worker from finishing.
touch "$scratch/pause-comparison"
managed_db -c "UPDATE provider_repository_check SET retry_at=now(),failure=NULL"
wait_for test -f "$scratch/comparing"
retry_timed_out() {
  [[ $(managed_db -c "SELECT failure->1->>'tag' FROM provider_repository_check") == CheckTimedOut ]]
}
wait_for retry_timed_out
[[ $(http --cookie "hostenv_session=$admin_session" "$keys_url") == 200 ]] &&
  grep -Fq 'The automatic check took too long.' "$scratch/response" &&
  grep -Fq 'Checking manually gives Hostenv more time.' "$scratch/response" &&
  ! grep -Fq 'won’t deploy changes' "$scratch/response" &&
  ! grep -Fq 'GitLab commit Hostenv tried to check' "$scratch/response" ||
  fail "A scheduled timeout lost its recovery step or attributed the failure to an unknown revision."
[[ ! -d $(cat "$scratch/comparison-plan") ]] ||
  fail "A scheduled retry left its checkout behind after timing out."
rm "$scratch/comparing"
touch "$scratch/pause-comparison"
queue_provider_deployment
wait_for test -f "$scratch/comparing"
wait_for provider_queue_empty
[[ -s $scratch/comparison-plan && ! -d $(cat "$scratch/comparison-plan") ]] ||
  fail "The timed-out comparison left its temporary provider source behind."
rm "$scratch/comparing"
[[ $(managed_db -c "SELECT failure->1->>'tag' FROM provider_repository_check") == CheckTimedOut ]] ||
  fail "The worker did not record that the key check timed out."
fleet_attempts 5 || fail "A redelivered provider webhook deployed the same revision again."

touch "$scratch/hold-fleet"
git_origin -c user.name=Fixture -c user.email=fixture@example.test commit --allow-empty -qm 'Start a fleet deployment.'
first_fleet=$(git_origin rev-parse main)
queue_provider_deployment
wait_for fleet_attempts 6
git_origin -c user.name=Fixture -c user.email=fixture@example.test commit --allow-empty -qm 'Advance the branch during deployment.'
next_fleet=$(git_origin rev-parse main)
touch "$scratch/pause-probe"
queue_provider_deployment
rm "$scratch/hold-fleet"
wait_for test -s "$scratch/probe-files"
mapfile -t probe_files < "$scratch/probe-files"
[[ ${#probe_files[@]} == 2 && -f ${probe_files[0]} && -f ${probe_files[1]} ]] ||
  fail "The source probe did not create both private configuration files."
for file in "${probe_files[@]}"; do wait_for test ! -e "$file"; done
rm "$scratch/probing"
wait_for branch_seen "$next_fleet"
check_timeout_visible() {
  [[ $(http --cookie "hostenv_session=$admin_session" "$1") == 200 ]] &&
    grep -Fq 'The automatic check took too long.' "$scratch/response" &&
    grep -Fq 'Check configuration again' "$scratch/response" &&
    grep -Fq "GitLab commit Hostenv tried to check · <code>$next_fleet</code>" "$scratch/response"
}
for url in http://localhost/ui "$keys_url"; do
  wait_for check_timeout_visible "$url"
done
[[ $(sed -n '6p' "$scratch/fleet-deployment-commits") == "$first_fleet" &&
   $(sed -n '7p' "$scratch/fleet-deployment-commits") == "$next_fleet" ]] ||
  fail "The worker lost a provider webhook received during a fleet deployment."

check_during_deployment
check_advisory_failures

# The pending destination belongs to the proposed revision only. Approval
# must work after a restart and resume that revision without a second push.
ssh-keygen -q -t ed25519 -N "" -f "$scratch/pending-key"
pending_fingerprint=$(ssh-keygen -lf "$scratch/pending-key.pub" | cut -d' ' -f2)
managed_base=$(git -C "$scratch/managed-checkout" rev-parse HEAD)
fleet_before=$(wc -l < "$scratch/fleet-deployment-commits")
jq '.nodeConnections.node1.hostname = "pending.test" | .nodes.node3 = {}' "$scratch/provider-origin/generated/plan.json" > "$scratch/pending-plan"
cp "$scratch/pending-plan" "$scratch/provider-origin/generated/plan.json"
jq -e '.retired.uid==2100 and .main.uid==2000' "$scratch/provider-origin/state.json"
commit_origin 'Change the deployment address.'
pending_commit=$(git_origin rev-parse main)
queue_provider_deployment
fleet_waiting() {
  [[ $(managed_db -c 'SELECT pending_ssh IS NOT NULL AND retry_at IS NULL FROM provider_branch_deployment') == t ]]
}
wait_for fleet_waiting
fleet_attempts "$fleet_before" &&
  [[ $(git -C "$scratch/managed-checkout" rev-parse HEAD) == "$managed_base" ]] ||
  fail "A fleet deployment ran or advanced the checkout before SSH approval."
stop_service
export HOSTENV_SIGNING_KEY_FILE=secrets/signing/alternate.key
mv "$scratch/managed-checkout/secrets/signing/secret.key" "$scratch/managed-checkout/$HOSTENV_SIGNING_KEY_FILE"
start_service
[[ $(http --cookie "hostenv_session=$admin_session" http://localhost/ui) == 200 ]] &&
  grep -Fq 'Set up deployment access' "$scratch/response" &&
  [[ $(http --cookie "hostenv_session=$admin_session" "$keys_url") == 200 ]] &&
  grep -Fq 'Hostenv needs SSH access to ' "$scratch/response" &&
  grep -Fq '[pending.test]:2222' "$scratch/response" &&
  grep -Fq "$pending_fingerprint" "$scratch/response" ||
  fail "The pending destination and its fingerprint were unavailable after restart."
read_review "$pending_fingerprint"
[[ $(approve "$admin_session" "$admin_csrf" "$pending_fingerprint") == 200 ]] ||
  fail "The administrator could not approve the pending fleet host key."
wait_for branch_seen "$pending_commit"
fleet_attempts "$((fleet_before + 1))" &&
  [[ $(git -C "$scratch/managed-checkout" rev-parse HEAD) == "$pending_commit" ]] ||
  fail "Approval did not resume the deployment with the configured signing key."

# Project deployments must keep discovery-only connections available for approval.
cp "$scratch/candidate-plan.json" "$scratch/plan-before-project-discovery"
jq '.nodes.node1.fixtureRevision = "discovery" |
    .environments.extra = {providerInput:"acme__site",node:"node2",hostenv:{organisation:"acme",project:"site"}} |
    .nodeConnections.discovery = {hostname:"discovery.test", sshOpts:["-p","2222"]}' \
  "$scratch/pending-plan" > "$scratch/candidate-plan.json"
touch "$scratch/project-discovery"
token_delivery 202 "$address" db-token
project_discovery_waiting() {
  [[ $(managed_db -c "SELECT waiting_for_host_key AND pending_ssh::text LIKE '%discovery.test%' FROM webhook_events") == t ]]
}
wait_for project_discovery_waiting
token_delivery 202 "$address" db-token
[[ $(managed_db -c "SELECT waiting_for_host_key AND deploy_commit IS NOT NULL AND e.generation > p.generation
  FROM webhook_events e JOIN provider_publication p ON e.id = p.event_id") == t ]] ||
  fail "A newer delivery displaced the SSH approval for an already published deployment."
# Keep the exact targets captured by the worker for the later database copy.
pending_connections=$(managed_db -c 'SELECT pending_ssh FROM webhook_events')
[[ $(managed_db -c "SELECT targets->>'tag' = 'Servers' FROM provider_publication") == t ]] ||
  fail "The SSH discovery fixture did not run a node-scoped deployment."
jq -e 'any(.[]; .[0]=="node3" and .[1]=="deploy@node3.hosting.test")' <<<"$pending_connections" &&
  [[ $(managed_db -c "SELECT NOT (targets->'contents' ? 'node3') FROM provider_publication") == t ]] ||
  fail "The worker must check SSH access to node3 without requesting its activation."
[[ $(http --cookie "hostenv_session=$admin_session" "$keys_url") == 200 ]] &&
  grep -Fq '[discovery.test]:2222' "$scratch/response" ||
  fail "The discovery connection that blocked the project deployment is missing from SSH host key review."
managed_db -c "INSERT INTO provider_cancelled_destination VALUES ('node2')"
touch "$scratch/abandoned-copy" "$scratch/deny-node3"
read_review "$pending_fingerprint"
[[ $(approve "$admin_session" "$admin_csrf" "$pending_fingerprint") == 200 ]] ||
  fail "The administrator could not approve the discovery host key."
project_discovery_waiting ||
  fail "Approving the discovery key released the project while node3 was unavailable."
[[ $(http --cookie "hostenv_session=$admin_session" --data "csrf=$admin_csrf&action=retry" "$keys_url") == 409 ]] &&
  ! grep -Fq 'value="retry"' "$scratch/response" && project_discovery_waiting ||
  fail "The service should refuse a retry until it can inspect the accounts on node3."
rm "$scratch/deny-node3"
[[ $(http --cookie "hostenv_session=$admin_session" --data "csrf=$admin_csrf&action=retry" "$keys_url") == 200 ]] ||
  fail "The administrator could not retry after restoring access to node3."
project_deferred() {
  [[ $(managed_db -c 'SELECT waiting_for_cleanup FROM webhook_events') == t ]]
}
wait_for project_deferred
deferred_commit=$(managed_db -c 'SELECT deploy_commit FROM provider_publication')
review_deferred() {
  [[ $(http --cookie "hostenv_session=$admin_session" http://localhost/ui/deployments) == 200 ]] &&
    grep -Fq 'Skipped node2' "$scratch/response" &&
    grep -Fq 'Review recovery instructions' "$scratch/response" &&
    grep -Fq 'Retry deployment' "$scratch/response" ||
    fail "Deployments omitted the cancelled destination, recovery guidance or retry action."
}
retry_deferred() {
  [[ $(http --cookie "hostenv_session=$admin_session" --data "csrf=$admin_csrf&action=retry&scope=$1" "$retry_url") == 302 ]] ||
    fail "The administrator could not resume the incomplete deployment."
}
review_deferred
stop_service
start_service
token_delivery 202 "$address" db-token
sleep 2
project_deferred && [[ ! -s "$scratch/incomplete-attempts" &&
    $(managed_db -c 'SELECT deploy_commit FROM provider_publication') == "$deferred_commit" ]] ||
  fail "Restart or redelivery retried the incomplete project or discarded its publication."
rm "$scratch/abandoned-copy"
retry_deferred projects
# Wait for the saved deployment and then the newer delivery queued behind it.
wait_for grep -Fxq "$deferred_commit" "$scratch/deployment-commits"
wait_for managed_empty
managed_db -c "DELETE FROM provider_cancelled_destination WHERE node = 'node2'"
rm "$scratch/project-discovery"
jq '.nodes.node2 = {} | .nodes.node3 = {}' "$scratch/plan-before-project-discovery" > "$scratch/candidate-plan.json"

mv "$scratch/managed-checkout/$HOSTENV_SIGNING_KEY_FILE" "$scratch/managed-checkout/secrets/signing/secret.key"
unset HOSTENV_SIGNING_KEY_FILE
stop_service
# Start the handoff tests with a source database from before preparation errors were stored.
managed_db -c 'ALTER TABLE provider_handoff_source DROP COLUMN preparation_error'
jq --arg generation "$scratch/worker-generation" '
  .workerGenerationFile = $generation
' "$scratch/config.json" > "$scratch/separate-worker.json"
mv "$scratch/separate-worker.json" "$scratch/config.json"
start_service
"$service" --worker --config "$scratch/config.json" >> "$scratch/service.log" 2>&1 &
worker_pid=$!
before_renewal=$(git_origin rev-parse main)
jq '.environments.preview = (.environments.main | del(.canonicalHost, .virtualHosts, .providerServiceRepository) | .fixtureRevision = "before")' \
  "$scratch/candidate-plan.json" > "$scratch/plan-with-preview"
mv "$scratch/plan-with-preview" "$scratch/candidate-plan.json"
printf 'sign-in-after-expiry\n' > "$scratch/provider-required-token"
printf '{"update":4}\n' > "$scratch/lock-content"
token_delivery 202 "$address" db-token
wait_for managed_retry
[[ $(git_origin rev-parse main) == "$before_renewal" ]] ||
  fail "Publication advanced the provider branch after GitLab rejected the expired OAuth token."
expiry_state=$(new_oauth_state)
[[ $(http "$callback?code=after-expiry&state=$expiry_state") == 302 ]] ||
  fail "The administrator could not renew access after the GitLab token expired."
# A failed fetch schedules a retry after 30 seconds. Check publication
# with the renewed account separately from the subsequent deployment.
deadline=$((SECONDS + 45))
while [[ $(git_origin rev-parse main) == "$before_renewal" ]]; do
  (( SECONDS < deadline )) || fail "The saved delivery did not publish after OAuth renewal."
  sleep .2
done
wait_for managed_empty
[[ $(git_origin rev-parse main^) == "$before_renewal" &&
   $(tail -n 1 "$scratch/deployment-commits") == "$(git_origin rev-parse main)" ]] ||
  fail "The running worker did not fetch and push with the renewed GitLab token."

# Both managed deployment paths allow an operator to change the canonical hostname.
cp "$scratch/candidate-plan.json" "$scratch/plan-before-hostname-change"
jq '.environments.main |= (.canonicalHost = "renamed.hosting.test" | .virtualHosts["renamed.hosting.test"] = {})' \
  "$scratch/plan-before-hostname-change" > "$scratch/candidate-plan.json"
printf '{"update":5}\n' > "$scratch/lock-content"
project_before=$(wc -l < "$scratch/deployment-commits")
token_delivery 202 "$address" db-token
wait_for managed_empty
[[ $(wc -l < "$scratch/deployment-commits") == "$((project_before + 1))" ]] &&
  [[ $(git_origin show main:generated/plan.json | jq -r '.environments.main.canonicalHost') == renamed.hosting.test ]] ||
  fail "The project delivery did not deploy the renamed provider service."

fleet_before=$(wc -l < "$scratch/fleet-deployment-commits")
git_origin show main:generated/plan.json | jq '.environments.main.canonicalHost = "hosting.test" | del(.environments.main.virtualHosts["renamed.hosting.test"])' > "$scratch/provider-origin/generated/plan.json"
commit_origin 'Restore the original canonical hostname.'
queue_provider_deployment
wait_for branch_seen "$(git_origin rev-parse main)"
fleet_attempts "$((fleet_before + 1))" ||
  fail "The provider branch push did not deploy the changed canonical hostname."
mv "$scratch/plan-before-hostname-change" "$scratch/candidate-plan.json"

# Start the service at the new address with one usable credential and one expired credential.
# The alias routing itself is exercised by the provider service module check.
kill "$worker_pid"
wait "$worker_pid" || true
worker_pid=
stop_service
cp "$scratch/config.json" "$scratch/config-before-webhook-rename"
jq '.webhookHost = "renamed.hosting.test"' "$scratch/config-before-webhook-rename" > "$scratch/config.json"
touch "$scratch/test-webhook-renaming"
managed_db -v url="https://hosting.test/webhook/$address" <<'SQL'
UPDATE webhooks SET webhook_url = :'url', webhook_id = '805' FROM projects
WHERE webhooks.project_id = projects.id AND projects.flake_input = 'acme__site';
UPDATE gitlab_tokens SET user_id = (SELECT id FROM users WHERE gitlab_user_id = 43)
FROM projects WHERE gitlab_tokens.project_id = projects.id AND projects.flake_input = 'acme__site';
SQL
start_service
"$service" --worker --config "$scratch/config.json" >> "$scratch/service.log" 2>&1 &
worker_pid=$!
hooks_partly_updated() {
  [[ $(managed_db -c "SELECT webhook_url FROM webhooks WHERE provider_url IS NOT NULL") == https://renamed.hosting.test/webhook/provider &&
     $(managed_db -c "SELECT update_error LIKE '%HTTP 401%' FROM webhooks WHERE webhook_id = '805'") == t ]]
}
wait_for hooks_partly_updated
[[ $(http --cookie "hostenv_session=$admin_session" http://localhost/ui/deployments) == 200 ]] &&
  grep -Fq 'Webhooks awaiting an address update' "$scratch/response" &&
  grep -Fq 'example/provider' "$scratch/response" &&
  grep -Fq "https://hosting.test/webhook/$address" "$scratch/response" &&
  grep -Fq 'HTTP 401' "$scratch/response" ||
  fail "Deployments did not show the repository, saved address and reason why the webhook is pending."

other_state=$(new_oauth_state)
[[ $(http "$callback?code=after-expiry&state=$other_state") == 302 ]] ||
  fail "The unrelated account could not sign in."
sleep 2
[[ $(grep -c 'hooks/805' "$scratch/webhook-renaming-attempts") == 1 ]] ||
  fail "Signing in with an unrelated account retried the pending project webhook."

# Restart the worker to check that pending state and credential renewal survive a restart.
kill "$worker_pid"
wait "$worker_pid" || true
worker_pid=
renewed_user_state=$(new_oauth_state)
[[ $(http "$callback?code=renewed-user&state=$renewed_user_state") == 302 ]] ||
  fail "The connected project account could not sign in again."
touch "$scratch/lose-rename-reply"
"$service" --worker --config "$scratch/config.json" >> "$scratch/service.log" 2>&1 &
worker_pid=$!
wait_for test -s "$scratch/project-hook-address"
[[ $(cat "$scratch/project-hook-address") == "https://renamed.hosting.test/webhook/$address" ]] ||
  fail "GitLab in the fixture did not apply the rename before losing its reply."
kill "$worker_pid"
wait "$worker_pid" || true
worker_pid=
stop_service
rm "$scratch/lose-rename-reply"
echo 503 > "$scratch/reject-next-rename"
jq '.webhookHost = "latest.hosting.test"' "$scratch/config-before-webhook-rename" > "$scratch/config.json"
start_service
"$service" --worker --config "$scratch/config.json" >> "$scratch/service.log" 2>&1 &
worker_pid=$!
latest_rename_rejected() {
  [[ $(managed_db -c "SELECT update_target LIKE 'https://latest.hosting.test/%' AND update_error LIKE '%HTTP $1%'
    AND (update_retry_at IS NOT NULL) = $2 FROM webhooks WHERE webhook_id = '805'") == t ]]
}
wait_for latest_rename_rejected 503 true
for code in 400 422 403; do
  echo "$code" > "$scratch/reject-next-rename"
  managed_db -c "UPDATE webhooks SET update_retry_at = now() WHERE webhook_id = '805'"
  wait_for latest_rename_rejected "$code" false
done
[[ $(managed_db -c "SELECT 'https://renamed.hosting.test/webhook/$address' = ANY (possible_webhook_urls) FROM webhooks WHERE webhook_id = '805'") == t ]] ||
  fail "Trying a third address discarded the unconfirmed address GitLab still uses."
rm "$scratch/reject-next-rename"
managed_db -c "UPDATE webhooks SET update_retry_at = now() WHERE webhook_id = '805'"
project_hook_updated() {
  [[ $(managed_db -c "SELECT webhook_url || ':' || (update_error IS NULL AND cardinality(possible_webhook_urls) = 0)::text FROM webhooks WHERE webhook_id = '805'") == "https://latest.hosting.test/webhook/$address:true" ]]
}
wait_for project_hook_updated
new_project_address=$(managed_db -c 'SELECT webhook_address FROM projects WHERE repo_id = 702')
[[ $(http --cookie "hostenv_session=$admin_session" http://localhost/ui/deployments) == 200 ]] &&
  ! grep -Fq "https://hosting.test/webhook/$address" "$scratch/response" &&
  grep -Fq "https://hosting.test/webhook/$new_project_address" "$scratch/response" ||
  fail "Deployments did not remove the updated webhook while keeping the other pending webhook visible."

kill "$worker_pid"
wait "$worker_pid" || true
worker_pid=
stop_service
mv "$scratch/config-before-webhook-rename" "$scratch/config.json"
rm "$scratch/test-webhook-renaming"
managed_db <<'SQL'
UPDATE webhooks SET webhook_url = replace(replace(webhook_url, 'renamed.hosting.test', 'hosting.test'), 'latest.hosting.test', 'hosting.test'),
  update_target = NULL, update_token_id = NULL, update_retry_at = NULL, update_error = NULL, possible_webhook_urls = '{}';
UPDATE gitlab_tokens SET user_id = (SELECT user_id FROM provider_git_account)
FROM projects WHERE gitlab_tokens.project_id = projects.id AND projects.flake_input = 'acme__site';
SQL
start_service
"$service" --worker --config "$scratch/config.json" >> "$scratch/service.log" 2>&1 &
worker_pid=$!

renamed_state=$(new_oauth_state)
reused_state=$(new_oauth_state)
[[ $(http "$callback?code=renamed&state=$renamed_state") == 302 &&
   $(http "$callback?code=reused&state=$reused_state") == 302 &&
   $(managed_db -c "SELECT role FROM users WHERE username = 'renamed-admin' AND gitlab_user_id = 42") == admin &&
   $(managed_db -c "SELECT role FROM users WHERE username = 'admin' AND gitlab_user_id = 44") == user ]] ||
  fail "Reusing the initial username transferred administrator access away from the original account."

# Exercise the intake states across separate web and worker restarts.
handoff_sign_in=$(new_oauth_state)
[[ $(http "$callback?code=after-expiry&state=$handoff_sign_in") == 302 ]] ||
  fail "The administrator could not refresh the GitLab token for the handoff."
kill "$worker_pid"
wait "$worker_pid" || true
worker_pid=
move_base=$(git -C "$scratch/managed-checkout" rev-parse HEAD)
jq -er '(.deployUser // "deploy") + "@" +
  (.nodeConnections.node1.hostname // ("node1." + .hostenvHostname))' \
  "$scratch/managed-checkout/generated/plan.json" > "$scratch/handoff-source-address"
git -C "$scratch/managed-checkout" worktree add -q --detach "$scratch/reviewed-move" "$move_base"
jq --slurpfile cfg "$scratch/config.json" '
  .environments.main.providerServiceRepository = ($cfg[0].repository | {url, branch}) |
  .environments.main.node = "node2" | .environments.preview.fixtureRevision = "after" | .nodes.node2 = .nodes.node1 |
  .nodeConnections.node2 = {hostname:"handoff-node.test"}' \
  "$scratch/reviewed-move/generated/plan.json" > "$scratch/reviewed-plan"
mv "$scratch/reviewed-plan" "$scratch/reviewed-move/generated/plan.json"
git -C "$scratch/reviewed-move" -c user.name=Fixture -c user.email=fixture@example.test \
  commit -qam 'Move the provider service to node2.'
reviewed_revision=$(git -C "$scratch/reviewed-move" rev-parse HEAD)
jq '.serviceProfile = "main"' "$scratch/config.json" > "$scratch/handoff-source.json"

for field in url branch; do
  jq --arg field "$field" '.environments.main.providerServiceRepository[$field] += "-changed"' \
    "$scratch/reviewed-move/generated/plan.json" > "$scratch/mismatched-plan"
  mv "$scratch/mismatched-plan" "$scratch/reviewed-move/generated/plan.json"
  git -C "$scratch/reviewed-move" -c user.name=Fixture -c user.email=fixture@example.test \
    commit -qam "Change the repository $field during the move."
  mismatch=$(git -C "$scratch/reviewed-move" rev-parse HEAD)
  if "$service" --begin-handoff "$move_base" "$mismatch" --config "$scratch/handoff-source.json" > "$scratch/handoff-error.log" 2>&1; then
    fail "The source accepted a change to repository.$field during the move."
  fi
  grep -Fq "repository.$field differs" "$scratch/handoff-error.log" &&
    [[ $(managed_db -c "SELECT state = 'open' AND NOT EXISTS (SELECT FROM provider_handoff_source) FROM provider_queue_state") == t ]] ||
    fail "The source did not report repository.$field before recording the move and pausing deployments."
  git -C "$scratch/reviewed-move" switch -q --detach "$reviewed_revision"
done

jq 'del(.environments.preview)' "$scratch/reviewed-move/generated/plan.json" > "$scratch/plan-without-preview"
mv "$scratch/plan-without-preview" "$scratch/reviewed-move/generated/plan.json"
git -C "$scratch/reviewed-move" -c user.name=Fixture -c user.email=fixture@example.test \
  commit -qam 'Remove the preview environment during the move.'
mixed_removal=$(git -C "$scratch/reviewed-move" rev-parse HEAD)
git -C "$scratch/reviewed-move" switch -q --detach "$reviewed_revision"
if "$service" --begin-handoff "$move_base" "$mixed_removal" --config "$scratch/handoff-source.json" > "$scratch/handoff-error.log" 2>&1; then
  fail "The service started a handoff that would remove another account on the old server."
fi
[[ $(managed_db -c 'SELECT state FROM provider_queue_state') == open ]] &&
  grep -Fq 'preview on node1' "$scratch/handoff-error.log" ||
  fail "The service did not leave deployments running and identify the account blocking the move."

# A project webhook must start the handoff before any push or normal deploy.
cp "$scratch/candidate-plan.json" "$scratch/previous-candidate-plan"
jq '.environments.main.canonicalHost = "renamed.hosting.test" |
    .environments.main.virtualHosts["renamed.hosting.test"] = {} |
    .environments.main.virtualHosts["hosting.test"].globalRedirect = "renamed.hosting.test"' \
  "$scratch/reviewed-move/generated/plan.json" > "$scratch/candidate-plan.json"
jq --arg path "$scratch/source-reservation.json" '.handoffReservationFile = $path' \
  "$scratch/handoff-source.json" > "$scratch/automatic-source.json"
touch "$scratch/test-worker-handoff" "$scratch/project-fleet"
"$service" --worker --config "$scratch/automatic-source.json" >> "$scratch/service.log" 2>&1 &
worker_pid=$!
mv "$scratch/candidate-plan.json" "$scratch/move-plan"
jq 'del(.environments.main.providerServiceRepository)' "$scratch/previous-candidate-plan" > "$scratch/candidate-plan.json"
: > "$scratch/nix.log"
token_delivery 202 "$address" db-token
wait_for managed_empty
[[ $(git_origin rev-parse main) == "$move_base" &&
   $(managed_db -c "SELECT count(*) FROM provider_project_manual_notice WHERE details LIKE '%disables the provider service in main%'") == 1 ]] &&
  ! grep -Fq "#deploy-rs" "$scratch/nix.log" ||
  fail "The handoff worker did not block a project update disabling its own service before publication and deployment."
for field in url branch; do
  jq --arg field "$field" '.environments.main.providerServiceRepository[$field] += "-changed"' "$scratch/previous-candidate-plan" > "$scratch/candidate-plan.json"
  token_delivery 202 "$address" db-token
  wait_for managed_empty
  [[ $(git_origin rev-parse main) == "$move_base" &&
     $(managed_db -c "SELECT count(*) FROM provider_project_manual_notice WHERE details LIKE '%repository.$field%'") == 1 ]] ||
    fail "The worker did not stop before publishing a change to repository.$field."
done
jq '.nodeConnections.node2.hostname = "wrong.test"' "$scratch/move-plan" > "$scratch/candidate-plan.json"
token_delivery 202 "$address" db-token
unpublished_ssh_wait() {
  [[ $(managed_db -c "SELECT waiting_for_host_key AND deploy_commit IS NULL AND pending_ssh::text LIKE '%wrong.test%'
    FROM webhook_events e JOIN provider_publication p ON e.id = p.event_id") == t ]]
}
wait_for unpublished_ssh_wait
# Correct the address without trusting the obsolete SSH key.
mv "$scratch/move-plan" "$scratch/candidate-plan.json"
token_delivery 202 "$address" db-token
wait_for managed_retry
overridden_revision=$(managed_db -c "SELECT proposed_commit FROM provider_publication")
[[ $(managed_db -c 'SELECT state FROM provider_queue_state') == open ]] &&
  [[ $(git_origin rev-parse main) == "$move_base" ]] &&
  grep -Fq 'stops serving GitLab webhooks at hosting.test' "$scratch/service.log" ||
  fail "A redirect of a registered webhook hostname did not block the move before deployments paused."
if "$service" --allow-dropped-webhook-hosts "$move_base" --config "$scratch/automatic-source.json"; then
  fail "The hostname override accepted the wrong revision."
fi
"$service" --allow-dropped-webhook-hosts "$overridden_revision" --config "$scratch/automatic-source.json"
worker_handoff_prepared() {
  [[ $(managed_db -c "SELECT phase = 'preparing' AND trigger_event IS NOT NULL AND trigger_generation IS NOT NULL AND preparation_error LIKE '%fixture could not activate%' FROM provider_handoff_source") == t ]]
}
wait_for worker_handoff_prepared
# A redelivery during preparation must survive cancellation without repeating the move.
token_delivery 202 "$address" db-token
[[ $(git_origin rev-parse main) == "$move_base" ]] &&
  [[ $(managed_db -c "
    SELECT state = 'buffering' AND proposed_commit = reviewed_commit AND deploy_commit IS NULL
      AND targets->>'tag' = 'WholeFleet'
    FROM provider_queue_state JOIN provider_handoff_source USING (singleton)
    JOIN provider_publication ON event_id = trigger_event AND generation = trigger_generation") == t ]] ||
  fail "The project worker published the move or lost its saved deployment while preparing the destination."
printf 'sign-in-renewed\n' > "$scratch/provider-required-token"
managed_db -c "UPDATE provider_handoff_source SET deadline = clock_timestamp() - interval '1 second'"
expired_handoff_token() {
  [[ $(managed_db -c "SELECT phase = 'preparing' AND state = 'buffering' AND operator_detail LIKE '%GitLab administrator account that connected%' FROM provider_handoff_source JOIN provider_queue_state USING (singleton)") == t ]]
}
wait_for expired_handoff_token

wrong_account_state=$(new_oauth_state)
wrong_host_state=$(new_oauth_state "127.0.0.1:$gitlab_port")
[[ $(http "$callback?code=reused&state=$wrong_account_state") == 409 &&
   $(http "$callback?code=renewed&state=$wrong_host_state") == 409 ]] ||
  fail "A different GitLab account or host could sign in while the handoff had paused deployments."
renewal_state=$(new_oauth_state)
[[ $(http "$callback?code=renewed&state=$renewal_state") == 302 ]] &&
  expired_handoff_token ||
  fail "The connected administrator could not renew the source token while deployments were paused."
managed_db -c 'UPDATE provider_handoff_source SET next_check_at = NULL'
worker_handoff_cancelled() {
  [[ $(managed_db -c "SELECT phase = 'cancelled' AND state = 'open' FROM provider_handoff_source JOIN provider_queue_state USING (singleton)") == t ]]
}
wait_for worker_handoff_cancelled
waiting_to_repeat_move() {
  [[ $(managed_db -c "SELECT generation = move_review_generation AND cancelled_destination = 'node2'
    AND NOT EXISTS (SELECT FROM provider_publication) FROM webhook_events") == t ]]
}
wait_for waiting_to_repeat_move
[[ $(http --cookie "hostenv_session=$admin_session" http://localhost/ui/deployments) == 200 ]] &&
  grep -Fq 'Retry move' "$scratch/response" ||
  fail "Deployments did not offer confirmation for the saved push after cancellation."
move_id=$(managed_db -c 'SELECT id FROM webhook_events WHERE generation = move_review_generation')
[[ $(http --cookie "hostenv_session=$admin_session" "http://localhost/ui/deployments?move=$move_id") == 200 ]] &&
  grep -Fq 'node2' "$scratch/response" && grep -Fq 'value="retry-move"' "$scratch/response" &&
  grep -Fq 'Back without changes' "$scratch/response" && waiting_to_repeat_move ||
  fail "Opening the move review lost the destination or resumed the saved push."
# A correction that no longer proposes the move must still reach the placement checks.
jq 'del(.environments.main.providerServiceRepository)' "$scratch/previous-candidate-plan" > "$scratch/candidate-plan.json"
token_delivery 202 "$address" db-token
wait_for managed_empty
[[ $(http --cookie "hostenv_session=$admin_session" http://localhost/ui/deployments) == 200 ]] &&
  grep -Fq 'Hostenv cancelled the move' "$scratch/response" &&
  grep -Fq 'The fixture could not activate the destination.' "$scratch/response" ||
  fail "Cancelling after an expiry check failed hid the original preparation error from the Deployments page."
rm "$scratch/provider-required-token"
kill "$worker_pid"
wait "$worker_pid" || true
worker_pid=
rm "$scratch/test-worker-handoff" "$scratch/project-fleet"
mv "$scratch/previous-candidate-plan" "$scratch/candidate-plan.json"

handoff_credentials="$scratch/handoff-private.json"
begin_move() {
  (umask 077; "$service" --begin-handoff "$move_base" "$reviewed_revision" "$@" \
    --config "$scratch/automatic-source.json" > "$handoff_credentials")
}
PGAPPNAME=handoff-test-queue-lock managed_db -c 'BEGIN; LOCK TABLE webhook_events IN SHARE MODE; SELECT pg_sleep(60); COMMIT' >/dev/null 2>&1 &
queue_lock_pid=$!
queue_lock_ready() {
  [[ $(managed_db -c "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'handoff-test-queue-lock' AND wait_event = 'PgSleep'") == 1 ]]
}
waiting_on_lock() {
  [[ $(managed_db -v "query_pattern=$1" <<'SQL'
SELECT count(*) FROM pg_stat_activity
WHERE pid <> pg_backend_pid() AND wait_event_type = 'Lock' AND query LIKE :'query_pattern';
SQL
  ) == 1 ]]
}
wait_for queue_lock_ready
token_delivery 202 "$address" db-token &
in_flight_pid=$!
wait_for waiting_on_lock 'WITH queued AS (INSERT INTO webhook_events%'
begin_move &
pause_pid=$!
wait_for waiting_on_lock 'SELECT state FROM provider_queue_state WHERE singleton FOR UPDATE'
managed_db -c "SELECT pg_cancel_backend(pid) FROM pg_stat_activity WHERE application_name = 'handoff-test-queue-lock'" >/dev/null
wait "$queue_lock_pid" || true
wait "$in_flight_pid"
wait "$pause_pid"
[[ $(stat -c '%a' "$scratch/source-reservation.json.source") == 600 ]] &&
  jq -e --slurpfile original "$handoff_credentials" '. == $original[0]' "$scratch/source-reservation.json.source" >/dev/null ||
  fail "Starting a manual move did not save the private source ticket for cutover."
handoff_id=$(jq -er '.handoff' "$handoff_credentials")
[[ $(git_origin rev-parse main) == "$move_base" ]] &&
  [[ $(git -C "$scratch/managed-checkout" rev-parse "refs/hostenv/handoffs/$handoff_id") == "$reviewed_revision" ]] &&
  [[ $(managed_db -c "SELECT source_node || '|' || destination_node || '|' || phase FROM provider_handoff_source") == 'node1|node2|preparing' ]] ||
  fail "The source did not preserve the reviewed move without publishing it."
[[ $(managed_db -c 'SELECT count(*) FROM webhook_events') == 1 ]] ||
  fail "The pause did not wait for a delivery already saving to the normal queue."

token_delivery 202 "$address" db-token
[[ $(provider_delivery refs/heads/main) == 202 ]] ||
  fail "The source rejected a provider push while buffering was active."
[[ $(managed_db -c 'SELECT count(*) FROM provider_delivery_buffer WHERE project_id IS NOT NULL') == 1 ]] &&
  [[ $(managed_db -c 'SELECT count(*) FROM provider_delivery_buffer WHERE project_id IS NULL') == 1 ]] &&
  [[ $(managed_db -c 'SELECT sum(generation) FROM webhook_events') == 1 ]] &&
  provider_queue_empty ||
  fail "The source did not buffer both project and provider pushes separately from the worker queue."

stop_service
start_service
token_delivery 202 "$address" db-token
[[ $(managed_db -c 'SELECT count(*) FROM provider_delivery_buffer') == 3 ]] ||
  fail "The web service did not keep buffering after a restart."
[[ $(http --cookie "hostenv_session=$admin_session" --data 'action=setup-provider-webhook' \
  --data-urlencode "csrf=$admin_csrf" http://localhost/ui/deployment) == 409 ]] &&
  grep -Fq 'Check the move notice on the Projects page' "$scratch/response" ||
  fail "The source did not pause changes to webhook settings."

"$service" --worker --config "$scratch/config.json" >> "$scratch/service.log" 2>&1 &
worker_pid=$!
sleep 2
kill -0 "$worker_pid" &&
  [[ $(managed_db -c 'SELECT count(*) FROM webhook_events WHERE available_at <= now() AND NOT waiting_for_host_key') == 1 ]] ||
  fail "The restarted worker did not leave the queued job ready for the eventual owner."

db -c 'CREATE DATABASE hostenv_destination'
git clone -q --local "$scratch/managed-checkout" "$scratch/destination-checkout"
git -C "$scratch/destination-checkout" remote set-url origin "$(git -C "$scratch/managed-checkout" remote get-url origin)"
git -C "$scratch/destination-checkout" merge --ff-only "$reviewed_revision"
git -C "$scratch/destination-checkout" -c protocol.file.allow=always submodule update --init --recursive
jq --arg dir "$scratch" '
  .dataDir = ($dir + "/destination-checkout") |
  .dbUri = ("host=" + $dir + " dbname=hostenv_destination") |
  .gitConfigFile = ($dir + "/destination-state/gitconfig") |
  .gitCredentialsFile = ($dir + "/destination-state/git-credentials") |
  .gitlabOAuthSecretsFile = ($dir + "/destination-state/gitlab-oauth") |
  .handoffReservationFile = ($dir + "/destination-reservation.json") |
  .handoffTicketFile = ($dir + "/destination-ticket.json") |
  .listenSocket = ($dir + "/destination.sock")
' "$scratch/config.json" > "$scratch/destination.json"
mkdir "$scratch/destination-home" "$scratch/destination-state"
install -m 0600 "$scratch/oauth" "$scratch/destination-state/gitlab-oauth"
managed_db -v "pending=$pending_connections" <<'SQL'
UPDATE webhook_events SET waiting_for_host_key = TRUE, pending_ssh = :'pending'::jsonb;
SQL
managed_db -c "UPDATE provider_branch_deployment SET retry_at = '2099-01-01 12:00:00+00', status = 'Fleet deployment failed'"
queued_commit=$(git -C "$scratch/managed-checkout" -c user.name=Fixture -c user.email=fixture@example.test \
  commit-tree "$move_base^{tree}" -p "$move_base" -m 'A queued unpublished update.')
managed_db -v "base=$move_base" -v "proposed=$queued_commit" -v "url=https://$gitlab_host/example/provider.git" <<'SQL'
INSERT INTO provider_publication (singleton, event_id, generation, provider_url, provider_branch, base_commit, proposed_commit, targets)
SELECT TRUE, id, generation, :'url', 'main', :'base', :'proposed', 'null'::jsonb FROM webhook_events;
SQL
archive="$scratch/handoff.dump"
mkdir "$scratch/snapshot-bin"
export WEBHOOK_TEST_PG_DUMP
WEBHOOK_TEST_PG_DUMP=$(command -v pg_dump)
printf '#!%s\n' "$BASH" > "$scratch/snapshot-bin/pg_dump"
cat >> "$scratch/snapshot-bin/pg_dump" <<'MOCK'
set -euo pipefail
if [[ " $* " == *' --schema-only '* ]]; then
  touch "$WEBHOOK_TEST_DIR/snapshot-started"
  for ((i=0; i<150; i++)); do
    [[ ! -e "$WEBHOOK_TEST_DIR/resume-snapshot" ]] || break
    sleep .1
  done
  test -e "$WEBHOOK_TEST_DIR/resume-snapshot"
fi
exec "$WEBHOOK_TEST_PG_DUMP" "$@"
MOCK
chmod +x "$scratch/snapshot-bin/pg_dump"
(umask 077; PATH="$scratch/snapshot-bin:$PATH" "$service" --write-handoff-snapshot "$handoff_id" "$reviewed_revision" \
  --config "$scratch/config.json" > "$archive") &
snapshot_pid=$!
wait_for test -e "$scratch/snapshot-started"
snapshot_protected=$(managed_db -c "SELECT NOT pg_try_advisory_xact_lock($((0x686f7374656e76)))")
touch "$scratch/resume-snapshot"
wait "$snapshot_pid"
[[ $snapshot_protected == t ]] ||
  fail "Schema setup could acquire the schema lock while the source was taking a database snapshot."

managed_db -c "UPDATE provider_queue_state SET state = 'closed'"
token_delivery 503 "$address" db-token
[[ $(provider_delivery refs/heads/main) == 503 ]] &&
  [[ $(managed_db -c 'SELECT count(*) FROM provider_delivery_buffer') == 3 ]] ||
  fail "Webhook intake changed the buffer after closing."

reserve_destination() {
  "$service" --reserve-handoff-destination "$handoff_id" "$reviewed_revision" --config "$1" < "$handoff_credentials"
}
write_destination_reservation() {
  (umask 077; jq '{handoff, revision, tokenHash, ownershipHash}' "$handoff_credentials" > "$scratch/destination-reservation.json")
}
if reserve_destination "$scratch/config.json" > "$scratch/reserve-source.log" 2>&1; then
  fail "The destination reservation took over an existing service database."
fi
write_destination_reservation
chmod 0644 "$scratch/destination-reservation.json"
expect_startup_error "$scratch/destination.json" 'owned by the service account and accessible only to that account' "$scratch/reserve-permissions.log"
chmod 0600 "$scratch/destination-reservation.json"
"$service" --config "$scratch/destination.json" >> "$scratch/service.log" 2>&1 &
peer_pid=$!
destination_closed() {
  kill -0 "$peer_pid" 2>/dev/null || fail "The reserved destination web service exited."
  [[ -S "$scratch/destination.sock" ]] &&
    [[ $(curl -s -o "$scratch/response" -w '%{http_code}' --unix-socket "$scratch/destination.sock" \
      -H 'Content-Type: application/json' --data '{}' http://localhost/webhook/provider) == 503 ]]
}
wait_for destination_closed
grep -Fq 'This server cannot accept webhooks while Hostenv moves the provider service.' "$scratch/response" ||
  fail "The new server's webhook response did not explain why it was paused."
reserve_destination "$scratch/destination.json"
destination_database=hostenv_destination
destination_db() { psql -h "$scratch" -d "$destination_database" -X -qAt -v ON_ERROR_STOP=1 "$@"; }
[[ $(destination_db -c 'SELECT state, handoff_id, reviewed_commit FROM provider_queue_state JOIN provider_handoff_destination USING (singleton)') == "closed|$handoff_id|$reviewed_revision" ]] ||
  fail "The destination startup replaced the saved handoff reservation."

restore_snapshot() {
  "$service" --restore-handoff-snapshot "$handoff_id" "$reviewed_revision" --config "$scratch/destination.json" < "$archive"
}
destination_db -c 'ALTER TABLE projects ADD COLUMN other_schema_column text'
if restore_snapshot > "$scratch/restore.log" 2>&1 ||
  ! grep -Fq 'same database structure' "$scratch/restore.log"; then
  cat "$scratch/restore.log" >&2
  fail "The restore did not reject a destination with a different schema."
fi
destination_db -c 'ALTER TABLE projects DROP COLUMN other_schema_column'
destination_db -c "INSERT INTO initial_admin_claim (singleton) VALUES (TRUE)"
if restore_snapshot > "$scratch/restore.log" 2>&1 ||
  ! grep -Fq 'already contains data' "$scratch/restore.log"; then
  cat "$scratch/restore.log" >&2
  fail "The restore did not reject a populated destination database."
fi
destination_db -c 'DELETE FROM initial_admin_claim'
if "$service" --restore-handoff-snapshot "$handoff_id" "$reviewed_revision" --config "$scratch/destination.json" \
  < <(head -c 500 "$archive") > "$scratch/restore.log" 2>&1; then
  fail "The destination accepted a truncated archive."
fi
[[ $(destination_db -c 'SELECT restored FROM provider_handoff_destination') == f ]] &&
  [[ $(destination_db -c 'SELECT count(*) FROM projects') == 0 ]] ||
  fail "The failed restore left imported data or marked the handoff as restored."
restore_snapshot
restore_snapshot
[[ $(destination_db -c "SELECT waiting_for_host_key AND generation = 1 FROM webhook_events") == t ]] &&
  [[ $(destination_db -c "SELECT retry_at = TIMESTAMPTZ '2099-01-01 12:00:00+00' FROM provider_branch_deployment") == t ]] &&
  [[ $(destination_db -c 'SELECT count(*) FROM webhook_events') == 1 ]] &&
  [[ $(destination_db -c "SELECT count(*) FROM projects JOIN webhooks ON projects.id = webhooks.project_id WHERE secret = 'db-token'") == 1 ]] ||
  fail "The destination lost the saved project registration, webhook, SSH approval or retry state."
[[ $(destination_db -c 'SELECT count(*) FROM provider_delivery_buffer') == 0 ]] &&
  [[ $(destination_db -c 'SELECT count(*) FROM provider_handoff_source') == 0 ]] &&
  [[ $(destination_db -c 'SELECT checkout_path FROM webhook_queue_checkout') == "$scratch/destination-checkout" ]] &&
  [[ $(destination_db -c "SELECT restored AND state = 'closed' FROM provider_handoff_destination JOIN provider_queue_state USING (singleton)") == t ]] &&
  destination_closed ||
  fail "The restore replaced local queue ownership, copied buffered deliveries or opened the destination."

callback_handoff() {
  jq -er '.token' "$handoff_credentials" | "$service" "$1" "$handoff_id" "$reviewed_revision" \
    node2 --config "$scratch/handoff-source.json"
}

managed_db -c "UPDATE provider_queue_state SET state = 'buffering'"
callback_handoff --stage-handoff-data
[[ $(git -C "$scratch/destination-checkout" rev-parse "refs/hostenv/handoff-commits/$handoff_id/$queued_commit") == "$queued_commit" ]] &&
  [[ $(destination_db -c 'SELECT proposed_commit FROM provider_publication') == "$queued_commit" ]] ||
  fail "The SSH transfer did not preserve an unpublished queued commit outside the handoff revision."
[[ $(curl -s -o "$scratch/response" -w '%{http_code}' --unix-socket "$scratch/destination.sock" \
      --cookie "hostenv_session=$admin_session" "$keys_url") == 200 ]] &&
  grep -Fq 'Hostenv needs SSH access to ' "$scratch/response" &&
  grep -Fq 'discovery · SSH access verified' "$scratch/response" ||
  fail "The destination could not review the discovery connection saved by the source worker."
managed_db -c 'DELETE FROM provider_publication'

# A competing revision leaves the prepared handoff unpublished.
git_origin -c user.name=Fixture -c user.email=fixture@example.test commit --allow-empty -qm 'Publish a competing revision.'
competing=$(git_origin rev-parse main)
if callback_handoff --publish-handoff > "$scratch/handoff-error.log" 2>&1 ||
  ! grep -Fq 'changed after Hostenv prepared the move' "$scratch/handoff-error.log"; then
  cat "$scratch/handoff-error.log" >&2
  fail "The source did not reject a readiness callback after the branch advanced."
fi
[[ $(git_origin rev-parse main) == "$competing" ]] ||
  fail "The handoff overwrote the competing branch update."

# A different revision needs explicit confirmation that the old server still owns the service.
managed_db -c "UPDATE provider_queue_state SET state = 'buffering'; UPDATE provider_handoff_source SET deadline = clock_timestamp() - interval '1 second'"
deadline_still_paused() {
  [[ $(managed_db -c "SELECT phase = 'preparing' AND state = 'buffering' AND operator_detail LIKE 'When time ran out, the latest commit on the provider branch was%' FROM provider_handoff_source JOIN provider_queue_state USING (singleton)") == t ]]
}
wait_for deadline_still_paused
kill "$worker_pid"
wait "$worker_pid" || true
worker_pid=
for field in url branch disabled; do
  git_origin show "$competing:generated/plan.json" |
    jq --arg field "$field" 'if $field == "disabled" then del(.environments.main.providerServiceRepository)
      else .environments.main.providerServiceRepository[$field] += "-changed" end' > "$scratch/provider-origin/generated/plan.json"
  commit_origin "Restore the source with incompatible settings ($field)."
  if "$service" --resume-restored-handoff-source "$handoff_id" "$(git_origin rev-parse main)" \
      --config "$scratch/automatic-source.json" > "$scratch/handoff-error.log" 2>&1; then
    fail "Recovery accepted incompatible provider settings ($field)."
  fi
  grep -Eq 'repository\.(url|branch) differs|missing providerServiceRepository' "$scratch/handoff-error.log" &&
    deadline_still_paused && [[ $(managed_db -c 'SELECT token_hash IS NOT NULL FROM provider_handoff_source') == t ]] ||
    fail "Recovery did not retain the paused move and its ticket after rejecting $field."
done
git_origin restore --source="$competing" -- generated/plan.json
commit_origin "Restore the original service repository."
competing=$(git_origin rev-parse main)
"$service" --resume-restored-handoff-source "$handoff_id" "$competing" --config "$scratch/automatic-source.json"
move_base=$competing
: > "$scratch/incomplete-attempts"
touch "$scratch/abandoned-copy"
"$service" --worker --config "$scratch/automatic-source.json" >> "$scratch/service.log" 2>&1 &
worker_pid=$!
handoff_cancelled() {
  [[ $(managed_db -c "SELECT phase = 'cancelled' AND state = 'open' AND token_hash IS NULL FROM provider_handoff_source JOIN provider_queue_state USING (singleton)") == t ]]
}
wait_for handoff_cancelled
[[ $(managed_db -c 'SELECT node FROM provider_cancelled_destination') == node2 ]] ||
  fail "The old server did not protect the cancelled copy before reopening deployments."
[[ $(managed_db -c 'SELECT generation = 3 AND waiting_for_host_key FROM webhook_events') == t ]] &&
  [[ $(managed_db -c 'SELECT count(*) FROM provider_delivery_buffer') == 0 ]] &&
  [[ $(http --cookie "hostenv_session=$admin_session" http://localhost/ui/deployments) == 200 ]] &&
  grep -Fq 'The old server has resumed deployments and kept the GitLab notifications it saved' "$scratch/response" &&
  grep -Fq 'provider-service-reference.md#recover-a-provider-service-handoff' "$scratch/response" ||
  fail "Cancellation did not replay accepted deliveries or show the administrator how to retry."
if callback_handoff --publish-handoff > "$scratch/handoff-error.log" 2>&1; then
  fail "The source accepted readiness with a cancelled handoff token."
fi
destination_closed || fail "Cancellation reopened the destination's intake."

fleet_deferred() {
  [[ $(managed_db -c "SELECT waiting_for_cleanup AND attempted_commit = '$move_base' AND seen_commit <> '$move_base' FROM provider_branch_deployment") == t ]]
}
wait_for fleet_deferred
review_deferred
queue_provider_deployment
sleep 2
fleet_deferred && [[ $(cat "$scratch/incomplete-attempts") == "$move_base" &&
    $(git -C "$scratch/managed-checkout" rev-parse HEAD) != "$move_base" ]] ||
  fail "A new delivery retried the deferred fleet or advanced the checkout before manual recovery."
rm "$scratch/abandoned-copy"
retry_deferred provider
wait_for branch_seen "$move_base"
wait_for provider_queue_empty
[[ $(cat "$scratch/incomplete-attempts") == "$move_base" ]] && ! grep -Fq '"node2"."main"' "$scratch/activated" ||
  fail "The recovery deployment did not exclude the abandoned copy on node2."
kill "$worker_pid"
wait "$worker_pid" || true
worker_pid=
stop_peer
destination_database=hostenv_destination_retry
db -c 'CREATE DATABASE hostenv_destination_retry'
jq --arg db "host=$scratch dbname=$destination_database" --arg checkout "$scratch/imported-checkout" \
  '.dbUri = $db | .dataDir = $checkout' \
  "$scratch/destination.json" > "$scratch/destination-retry.json"
mv "$scratch/destination-retry.json" "$scratch/destination.json"
cp "$scratch/reviewed-move/generated/plan.json" "$scratch/candidate-plan.json"
echo '{"updated":true}' > "$scratch/lock-content"
managed_db -c 'UPDATE webhook_events SET waiting_for_host_key = FALSE, pending_ssh = NULL, available_at = now()'
touch "$scratch/test-worker-handoff" "$scratch/project-fleet" "$scratch/provision-handoff"
export HOSTENV_SIGNING_KEY_FILE=secrets/signing/provider.key
mv "$scratch/managed-checkout/secrets/signing/secret.key" "$scratch/managed-checkout/$HOSTENV_SIGNING_KEY_FILE"
"$service" --worker --config "$scratch/automatic-source.json" >> "$scratch/service.log" 2>&1 &
worker_pid=$!
wait_for waiting_to_repeat_move
move_event=$(managed_db -c 'SELECT id FROM webhook_events')
move_generation=$(managed_db -c 'SELECT generation FROM webhook_events')
confirm_move() {
  http --cookie "hostenv_session=$admin_session" --data "csrf=$admin_csrf&action=retry-move&event=$move_event&generation=$1" "$deployment_url"
}
[[ $(confirm_move "$((move_generation - 1))") == 409 ]] && waiting_to_repeat_move &&
  [[ $(confirm_move "$move_generation") == 302 ]] ||
  fail "Retry move must require administrator confirmation for the current saved push."
worker_handoff_started() {
  [[ $(managed_db -c "
    SELECT phase = 'preparing' AND trigger_event = $move_event AND trigger_generation = $move_generation
    FROM provider_handoff_source") == t ]]
}
wait_for worker_handoff_started
worker_handoff_staged() {
  [[ -d "$scratch/imported-checkout" ]] &&
    [[ $(managed_db -c "
      SELECT phase = 'preparing' AND operator_detail = '' AND status LIKE '%triggered a move%'
      FROM provider_handoff_source JOIN provider_project_deployment ON event_id = trigger_event") == t ]] &&
    [[ $(destination_db -c 'SELECT restored FROM provider_handoff_destination') == t ]]
}
wait_for worker_handoff_staged
kill "$worker_pid"
wait "$worker_pid" || true
worker_pid=
handoff_credentials="$scratch/source-reservation.json.source"
handoff_id=$(jq -er '.handoff' "$handoff_credentials")
reviewed_revision=$(jq -er '.revision' "$handoff_credentials")
trigger_generation=$(destination_db -c 'SELECT generation FROM provider_publication')
cmp "$scratch/oauth" "$scratch/destination-state/gitlab-oauth" &&
  cmp "$HOME/.ssh/known_hosts" "$scratch/destination-home/.ssh/known_hosts" &&
  [[ $(readlink "$scratch/destination-home/.ssh/id_ed25519") == "$scratch/destination-state/deployment-ssh/id_ed25519" ]] &&
  [[ $(stat -c '%a' "$scratch/destination-state/deployment-ssh/id_ed25519") == 600 ]] &&
  [[ $(ssh-keygen -y -f "$scratch/destination-home/.ssh/id_ed25519" | cut -d' ' -f1,2) == "$(cut -d' ' -f1,2 < "$managed_key.pub")" ]] ||
  fail "The destination did not receive the private OAuth file, approved host keys and matching deployment identity."
grep -Fxq pinned "$scratch/imported-checkout/module/value" || fail "The restored provider omitted the pinned module."
[[ $(git -C "$scratch/imported-checkout" rev-parse HEAD) == "$reviewed_revision" ]] &&
  [[ $(git -C "$scratch/imported-checkout" for-each-ref --format='%(upstream:remotename) %(upstream:remoteref)' refs/heads/main) == 'origin refs/heads/main' ]] &&
  [[ $(destination_db -c "SELECT proposed_commit, deploy_commit IS NULL, targets->>'tag' = 'WholeFleet' FROM provider_publication") == "$reviewed_revision|t|t" ]] &&
  [[ $(git_origin rev-parse main) == "$move_base" ]] ||
  fail "The automatic handoff did not preserve the reviewed checkout, its upstream branch or the deployment that triggered it."
stop_peer
"$service" --config "$scratch/destination.json" >> "$scratch/service.log" 2>&1 &
peer_pid=$!
wait_for destination_closed
renew_destination_token() {
  local state
  state=$(new_oauth_state "" "$scratch/destination.sock")
  curl -s --max-time 3 --unix-socket "$scratch/destination.sock" -o "$scratch/response" \
    -w '%{http_code}' "$callback?code=$1&state=$state"
}
[[ $(renew_destination_token after-expiry) == 302 &&
   $(destination_db -c "SELECT state FROM provider_queue_state") == closed &&
   $(destination_db -c "SELECT token FROM gitlab_tokens JOIN provider_git_account USING (user_id) WHERE project_id IS NULL") == sign-in-after-expiry ]] ||
  fail "The connected administrator could not renew the token on the restored destination while intake was closed."
token_delivery 202 "$address" db-token
confirm_destination() {
  "$service" --confirm-handoff-destination "$handoff_id" "$reviewed_revision" --config "$scratch/destination.json"
}
if jq -c '{proof:.token, gitlabConnections:[]}' "$handoff_credentials" | confirm_destination > "$scratch/handoff-error.log" 2>&1; then
  fail "The destination accepted the readiness token as proof of ownership."
fi
if callback_handoff --transfer-handoff > "$scratch/handoff-error.log" 2>&1; then
  fail "The source transferred ownership before publication."
fi
"$service" --check-handoff-destination "$handoff_id" "$reviewed_revision" --config "$scratch/destination.json"
for field in url branch; do
  jq --arg field "$field" '.repository[$field] += "-changed"' "$scratch/destination.json" > "$scratch/destination-mismatch.json"
  if "$service" --take-over-handoff "$handoff_credentials" --config "$scratch/destination-mismatch.json" > "$scratch/handoff-error.log" 2>&1; then
    fail "The destination took ownership with a different repository.$field."
  fi
  grep -Fq "repository.$field differs" "$scratch/handoff-error.log" &&
    [[ $(git_origin rev-parse main) == "$move_base" &&
       $(managed_db -c 'SELECT phase FROM provider_handoff_source') == preparing ]] &&
    destination_closed ||
    fail "The destination did not reject repository.$field before publication and ownership transfer."
done
jq '.webhookHost = "renamed.hosting.test"' "$scratch/destination.json" > "$scratch/destination-renamed.json"
if "$service" --take-over-handoff "$handoff_credentials" --config "$scratch/destination-renamed.json" > "$scratch/handoff-error.log" 2>&1; then
  fail "The destination accepted a handoff with a different configured webhook hostname."
fi
[[ $(git_origin rev-parse main) == "$move_base" &&
   $(managed_db -c 'SELECT phase FROM provider_handoff_source') == preparing ]] &&
  destination_closed &&
  grep -Fq ' hosting.test ' "$scratch/handoff-error.log" &&
  grep -Fq ' renamed.hosting.test.' "$scratch/handoff-error.log" ||
  fail "The destination did not leave the old server in charge and explain the hostname mismatch."

mv "$reject_hook" "$reject_hook.saved"
printf '#!%s\nexit 1\n' "$BASH" > "$reject_hook"
chmod +x "$reject_hook"
if callback_handoff --publish-handoff > "$scratch/handoff-error.log" 2>&1; then
  fail "The handoff published when Git rejected the update."
fi
mv "$reject_hook.saved" "$reject_hook"
[[ $(git_origin rev-parse main) == "$move_base" ]] &&
  [[ $(managed_db -c 'SELECT phase FROM provider_handoff_source') == preparing ]] ||
  fail "The source did not record that Git had finished rejecting publication."
take_over() {
  "$service" --take-over-handoff "$handoff_credentials" --config "$scratch/destination.json"
}
touch "$scratch/interrupt-before-takeover"
if take_over > "$scratch/handoff-error.log" 2>&1; then
  fail "The destination reported ownership when SSH stopped before takeover."
fi
[[ $(git_origin rev-parse main) == "$reviewed_revision" ]] &&
  [[ $(managed_db -c "SELECT phase FROM provider_handoff_source") == published ]] ||
  fail "The destination's readiness callback did not publish and record the reviewed revision."
stop_service
start_service
[[ $(managed_db -c 'SELECT state FROM provider_queue_state') == buffering ]] &&
  destination_closed ||
  fail "Restart opened intake or changed queue ownership between publication and takeover."
check_cutover_owner() {
  jq -er '.token' "$handoff_credentials" |
    "$service" --check-handoff-owner "$handoff_id" "$reviewed_revision" --config "$scratch/destination.json"
}
if check_cutover_owner > "$scratch/handoff-error.log" 2>&1; then
  fail "The destination approved DNS cutover before taking ownership."
fi
rm "$scratch/interrupt-before-takeover"
touch "$scratch/lose-ownership-receipt"
if take_over > "$scratch/handoff-error.log" 2>&1; then
  fail "The destination recorded ownership after losing the source's transfer receipt."
fi
[[ $(managed_db -c 'SELECT phase FROM provider_handoff_source') == transferred ]] &&
  destination_closed ||
  fail "The lost ownership receipt should leave the source transferred and the destination closed."
managed_db -c "UPDATE provider_handoff_source SET deadline = clock_timestamp() - interval '1 second'"
rm "$scratch/lose-ownership-receipt"
git_origin -c user.name=Fixture -c user.email=fixture@example.test \
  commit -q --allow-empty -m 'Advance the provider branch during the move.'
take_over
take_over
[[ $(managed_db -c "SELECT phase = 'transferred' AND state = 'buffering' FROM provider_handoff_source JOIN provider_queue_state USING (singleton)") == t ]] ||
  fail "The destination could not recover the transfer after the deadline and a branch advance."
[[ $(destination_db -c 'SELECT deploy_commit FROM provider_publication') == "$reviewed_revision" ]] ||
  fail "Taking ownership did not mark the saved deployment ready to run from the published commit."
stop_peer
"$service" --config "$scratch/destination.json" >> "$scratch/service.log" 2>&1 &
peer_pid=$!
destination_accepting() {
  kill -0 "$peer_pid" 2>/dev/null || fail "The destination web service exited after accepting ownership."
  [[ -S "$scratch/destination.sock" ]] &&
    [[ $(curl -s -o "$scratch/response" -w '%{http_code}' --unix-socket "$scratch/destination.sock" \
      -H 'Content-Type: application/json' -H 'X-Gitlab-Token: db-token' --data '{}' "http://localhost/webhook/$address") == 202 ]]
}
wait_for destination_accepting
[[ $(curl -s -o "$scratch/response" -w '%{http_code}' --unix-socket "$scratch/destination.sock" \
  --cookie "hostenv_session=$admin_session" http://localhost/ui/deployments) == 200 ]] &&
  grep -Fq "$handoff_id" "$scratch/response" &&
  grep -Fq 'the old server forwards its remaining GitLab notifications' "$scratch/response" ||
  fail "Deployments did not show the receiving handoff while the old server still had deliveries to forward."
printf 'sign-in-admin\n' > "$scratch/provider-required-token"
if check_cutover_owner > "$scratch/handoff-error.log" 2>&1; then
  fail "The fixture allowed a Git fetch with the expired destination token."
fi
[[ $(renew_destination_token admin) == 302 ]] ||
  fail "The connected administrator could not renew the token while the destination was receiving webhooks."
[[ $(check_cutover_owner) == hosting.test ]] ||
  fail "The destination could not check the live plan and confirm it was receiving webhooks after credential renewal."
rm "$scratch/provider-required-token"
[[ $(destination_db -c "SELECT owned AND state = 'receiving' FROM provider_handoff_destination JOIN provider_queue_state USING (singleton)") == t ]] ||
  fail "The destination did not retain ownership and keep deployments paused across restart."
(
  # A second administrator may need to renew the account that reads a
  # project. Only the destination that owns the queue may change access.
  destination_db -c "UPDATE users SET role='admin' WHERE gitlab_user_id=43"
  [[ $(renew_destination_token user) == 302 ]] ||
    fail "The destination refused to reconnect the project administrator."
  touch "$scratch/private-settings"
  review_access() {
    curl -s --max-time 15 --unix-socket "$scratch/destination.sock" --cookie "hostenv_session=$admin_session" \
      -o "$scratch/response" -w '%{http_code}' "$@" 'http://localhost/ui/repository-access?branch&all'
  }
  read_access
  choice=$(grep -o 'name="use" value="[^"]*"' "$scratch/response" | cut -d'"' -f4 | grep '\.727\.')
  [[ $(review_access --data "$access_form&use=$choice") == 302 &&
     $(destination_db -c 'SELECT count(*) FROM repository_permissions WHERE repo_id=727') == 1 &&
     $(destination_db -c 'SELECT state FROM provider_queue_state') == receiving ]] ||
    fail "The destination could not approve the branch's private input with deployments paused."
)

generation_before_forward=$(destination_db -c 'SELECT generation FROM webhook_events')
touch "$scratch/lose-delivery-receipt"
if callback_handoff --drain-handoff > "$scratch/handoff-error.log" 2>&1; then
  fail "The source reported successful forwarding after losing the receipt."
fi
[[ $(managed_db -c 'SELECT count(*) FROM provider_delivery_buffer') == 1 ]] &&
  [[ $(destination_db -c 'SELECT count(*) FROM provider_forwarded_delivery') == 1 ]] &&
  [[ $(destination_db -c 'SELECT generation FROM webhook_events') == "$((generation_before_forward + 1))" ]] ||
  fail "The lost receipt did not leave one accepted delivery at the destination and its copy at the source."
callback_handoff --drain-handoff
[[ $(managed_db -c 'SELECT count(*) FROM provider_delivery_buffer') == 0 ]] &&
  [[ $(destination_db -c 'SELECT generation FROM webhook_events') == "$((generation_before_forward + 1))" ]] ||
  fail "Forwarding the same delivery again duplicated it or left it in the source buffer."

"$service" --worker --config "$scratch/automatic-source.json" >> "$scratch/service.log" 2>&1 &
worker_pid=$!
wait_for test -e "$scratch/cutover-started"
[[ $(provider_delivery refs/heads/main) == 202 ]] ||
  fail "The source stopped accepting deliveries while DNS cutover was running."
forwarded_during_cutover() {
  [[ $(destination_db -c 'SELECT count(*) FROM provider_forwarded_delivery') == 2 ]] &&
    [[ $(managed_db -c "SELECT state = 'buffering' AND NOT drain_completed FROM provider_queue_state JOIN provider_handoff_source USING (singleton)") == t ]]
}
wait_for forwarded_during_cutover
printf 'waiting\n' > "$scratch/destination-generation"
jq --arg file "$scratch/destination-generation" '.workerGenerationFile = $file' \
  "$scratch/destination.json" > "$scratch/destination-worker.json"
"$service" --worker --config "$scratch/destination-worker.json" >> "$scratch/service.log" 2>&1 &
destination_worker_pid=$!
[[ ! -e "$scratch/retirement-started" ]] ||
  fail "The destination attempted to retire the source before the final drain."

change_live_repository() {
  git_origin show "$reviewed_revision:generated/plan.json" |
    jq --arg field "$1" '.environments.main.providerServiceRepository[$field] += "-changed"' \
      > "$scratch/provider-origin/generated/plan.json"
  commit_origin "Change the provider repository $1 after ownership transferred."
}
for field in url branch; do
  change_live_repository "$field"
  if check_cutover_owner > "$scratch/handoff-error.log" 2>&1 ||
     ! grep -Fq "repository.$field differs" "$scratch/handoff-error.log"; then
    cat "$scratch/handoff-error.log" >&2
    fail "The live repository.$field change did not block DNS cutover."
  fi
  git_origin -c user.name=Fixture -c user.email=fixture@example.test revert --no-edit HEAD
done

git_origin show "$move_base:generated/plan.json" > "$scratch/provider-origin/generated/plan.json"
commit_origin 'Place the service back on the old server.'
if check_cutover_owner > "$scratch/handoff-error.log" 2>&1; then
  fail "The destination approved DNS cutover after the plan placed the service back on the old server."
fi
touch "$scratch/interrupt-finish" "$scratch/allow-cutover"
interrupted_drain() {
  [[ $(managed_db -c "SELECT state = 'closed' AND NOT drain_completed AND operator_detail LIKE '%Final confirmation interrupted.%' FROM provider_handoff_source JOIN provider_queue_state USING (singleton)") == t ]]
}
wait_for interrupted_drain
kill "$worker_pid"
wait "$worker_pid" || true
touch "$scratch/dns-rolled-back"
rm "$scratch/interrupt-finish"
if jq -er .token "$handoff_credentials" | "$service" --close-and-drain-handoff "$handoff_id" "$reviewed_revision" \
    node2 --config "$scratch/automatic-source.json" > "$scratch/handoff-error.log" 2>&1 ||
    ! grep -Fq 'Point hosting.test to node2.hosting.test' "$scratch/handoff-error.log"; then
  cat "$scratch/handoff-error.log" >&2
  fail "The manual drain did not verify the current DNS records before confirming final delivery."
fi
managed_db -c 'UPDATE provider_handoff_source SET next_check_at = NULL'
"$service" --worker --config "$scratch/automatic-source.json" >> "$scratch/service.log" 2>&1 &
worker_pid=$!
rollback_detected() {
  [[ $(managed_db -c "SELECT NOT drain_completed AND operator_detail LIKE '%Point hosting.test to node2.hosting.test%' FROM provider_handoff_source") == t ]]
}
wait_for rollback_detected
[[ $(destination_db -c 'SELECT retirement_source IS NULL FROM provider_handoff_destination') == t ]] ||
  fail "The resumed drain authorised retirement after DNS reverted to the old server."
rm "$scratch/dns-rolled-back"
managed_db -c 'UPDATE provider_handoff_source SET next_check_at = NULL'
cutover_drained() {
  [[ $(managed_db -c "SELECT drain_completed AND state = 'closed' FROM provider_queue_state JOIN provider_handoff_source USING (singleton)") == t ]] &&
    [[ ! -e "$scratch/source-reservation.json.source" ]]
}
wait_for cutover_drained
retirement_blocked() {
  [[ $(destination_db -c "SELECT NOT retired AND retirement_error <> '' AND state = 'receiving' FROM provider_handoff_destination JOIN provider_queue_state USING (singleton)") == t ]]
}
wait_for retirement_blocked
[[ ! -e "$scratch/retirement-started" ]] ||
  fail "The destination attempted to retire the old account while the plan assigned the service to it."
git_origin -c user.name=Fixture -c user.email=fixture@example.test revert --no-edit HEAD
change_live_repository branch
destination_db -c 'UPDATE provider_handoff_destination SET retirement_retry_at = NULL'
repository_blocked() {
  [[ $(destination_db -c "SELECT NOT retired AND retirement_error LIKE '%repository.branch differs%' FROM provider_handoff_destination") == t ]]
}
wait_for repository_blocked
[[ ! -e "$scratch/retirement-started" ]] ||
  fail "The destination attempted to retire the old account with a different live provider branch."
touch "$scratch/deny-private-pin"
git_origin -c user.name=Fixture -c user.email=fixture@example.test revert --no-edit HEAD
destination_db -c 'UPDATE provider_handoff_destination SET retirement_retry_at = NULL'
private_pin_blocked() {
  [[ $(destination_db -c "SELECT NOT retired AND retirement_error LIKE '%Private repository returned HTTP 403%' FROM provider_handoff_destination") == t ]]
}
wait_for private_pin_blocked
[[ ! -e "$scratch/retirement-started" ]] ||
  fail "Hostenv attempted retirement before the destination could read the private Nix pin."
touch "$scratch/allow-private-pin"
destination_db -c 'UPDATE provider_handoff_destination SET retirement_retry_at = NULL'
wait_for test -e "$scratch/retirement-started"
[[ $(destination_db -c "SELECT owned AND NOT retired AND state = 'receiving' FROM provider_handoff_destination JOIN provider_queue_state USING (singleton)") == t ]] ||
  fail "The destination resumed normal deployment while retirement was still running."
touch "$scratch/allow-retirement"
wait_for test -s "$scratch/handoff-deployment-commits"
wait "$destination_worker_pid"
destination_worker_pid=
token_delivery 503 "$address" db-token
[[ $(managed_db -c 'SELECT count(*) FROM provider_delivery_buffer') == 0 ]] &&
  [[ $(destination_db -c 'SELECT count(*) FROM provider_forwarded_delivery') == 2 ]] &&
  [[ $(destination_db -c "SELECT retired AND state = 'open' FROM provider_queue_state JOIN provider_handoff_destination USING (singleton)") == t ]] &&
  [[ $(cat "$scratch/handoff-deployment-commits") == "$(git_origin rev-parse main)" ]] &&
  [[ $(destination_db -c 'SELECT count(*) FROM provider_publication') == 0 ]] &&
  [[ $(destination_db -c "SELECT generation > $trigger_generation FROM webhook_events") == t ]] ||
  fail "The destination did not finish the saved project deployment after retirement or keep the later project delivery queued."
stop_peer

if [[ -n ${HOSTENV_TEST_NIX:-} && ! -e "$scratch/checked-evaluator-settings" ]]; then
  fail "The service did not exercise the evaluator with conflicting system credentials."
fi
echo "Provider webhook queue, repository setup and publication tests passed."
