# Each test has its own Git repositories, GitLab listener and database.
# The service and its worker share only this test's temporary directory.

service=$1
scratch=$(mktemp -d "${TMPDIR:-/tmp}/hostenv-webhook.XXXXXX")
checkout=$scratch/checkout
mkdir -p "$scratch/bin" "$scratch/repository" "$scratch/home"
export HOME="$scratch/home"
unset SSH_AUTH_SOCK
export WEBHOOK_TEST_DIR="$scratch"
export WEBHOOK_TEST_SERVICE="$service"
# Direct database assertions use the same synthetic credential key as the fixture service.
export PGOPTIONS="-c hostenv.credential_key=$(printf %s hostenv.gitlab.credentials/fixture | sha256sum | cut -d' ' -f1)"
fixture_psql() {
  PGOPTIONS="$PGOPTIONS -c search_path=fixture,public,local,deployment,repository,identity,handoff" psql "$@"
}
install_fixtures() {
  "$1" -1 -f "$tests/service-fixture.sql" -f "$tests/permission-fixture.sql"
}
export XDG_STATE_HOME="$scratch/local-state"
mkdir "$scratch/nix-system"
echo 'access-tokens = gitlab.example.test/fixture/site=OAuth2:SYSTEM gitlab.example.test=OAuth2:GLOBAL' > "$scratch/nix-system/nix.conf"

fail() {
  printf '%s\n' "$*" >&2
  if [[ -f "$scratch/response" ]]; then cat "$scratch/response" >&2; fi
  cat "$scratch/service.log" "$scratch/nix.log" "$scratch/postgres.log" "$scratch/gitlab.log" >&2
  exit 1
}

wait_attempts=150
wait_for() {
  for ((attempt=0; attempt<wait_attempts; attempt++)); do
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
  'run .#provider-cli '*) echo "Unexpected provider CLI" >&2; exit 99 ;;
esac
if [[ $1 == --extra-experimental-features ]]; then
  shift 2
  case "$*" in
    *'#lib.provider --apply '*)
      if [[ -e $d/publisher-failed ]]; then echo "Fixture publisher evaluation failed." >&2; exit 1; fi
      if [[ -e $d/publisher-local ]] || grep -Fq 'publisher = "local"' flake.nix; then echo local; else echo service; fi ;;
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
    'copy --to ssh://'*) exit 0 ;;
    'store add-path --name hostenv-provider-inputs.json '*)
      inputs=$(mktemp "$d/XXXXXXXX-hostenv-provider-inputs.json")
      cp "${!#}" "$inputs"
      chmod a-w "$inputs"
      echo "$inputs" ;;
    'store add-path '*)
      if [[ -f $d/same-output ]]; then
        store=$(cat "$d/same-output")
        diff -r "${!#}" "$store" >&2 || exit 1
        echo "$store"
        exit 0
      fi
      store=$(mktemp -d "$d/XXXXXXXX-hostenv-provider")
      cp -R "${!#}/." "$store/"
      echo "$store" ;;
    *'#deploy.nodes --apply builtins.attrNames'|*'#deploy.nodes --apply nodes: builtins.deepSeq '*'profile.path.drvPath'*)
      {
        path=${5#path:}
        rm -f "${path%%\?*}/attempt"
        jq -c '.nodes | keys' "${path%%\?*}/generated/plan.json"
      } ;;
    *'.drvPath') echo checked ;;
    *'#nixosConfigurations.'*'.config.system.build.toplevel.outPath') echo "$d/toplevel" ;;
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
      if [[ ${LOCAL_PROFILE_TEST:-} == repair && -f "$d/repair-plan" ]]; then
        cp "$d/repair-plan" "$meta/evaluated"
      fi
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
  'eval '*'.drvPath')
    if [[ -e $d/diagnostic ]]; then echo "Fixture derivation error." >&2; exit 1; fi
    echo checked ;;
  'eval '*'#deploy.nodes --apply '*) echo checked ;;
  'run path:'*'#deploy-rs '*)
    path=${2#path:}; store=${path%%\?*}
    target=${!#}; target=${target##*#}
    if [[ ${LOCAL_PROFILE_TEST:-} == repair ]]; then
      echo "$target" >> "$d/local-activations"
      if [[ ${FAIL_LOCAL_ACTIVATION:-} == "$target" ]]; then
        touch "$d/installed"
        echo "Activation failed after installing $target" >&2
        exit 1
      fi
      exit 0
    fi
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
    if [[ ! -e "$store/generated/provider-revision" ]] ||
       { [[ -e "$d/source-reservation.json.source" ]] && jq -e --arg path "$store" '.generation==$path' "$d/source-reservation.json.source" >/dev/null; }; then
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
        if [[ -e "$d/project-fleet" || $(psql -h "$d" -d hostenv_managed -X -qAt -c "SELECT count(*) FROM deployment.provider_branch_deployment WHERE attempted_commit = '$revision'") == 1 ]]; then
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
  if [[ $2 == *-hostenv-provider-inputs.json ]]; then test -f "$2"; exit $?; fi
  test -f "$2/state.json" && echo "$2" >>"$WEBHOOK_TEST_DIR/verified"
  exit $?
fi
ln -sfn "$2" "$4" || exit 1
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
    ln -s "$4" "$2-$n-link"
    if [[ -e $WEBHOOK_TEST_DIR/fail-between-links ]]; then
      echo 'Interrupted before selecting the numbered generation.' >&2
      exit 1
    fi ;;
  *) echo "Unexpected profile change $*" >&2; exit 1 ;;
esac
ln -sfn "$(basename "$2")-$n-link" "$2"
if [[ -e $WEBHOOK_TEST_DIR/fail-after-switch ]]; then
  echo 'The fixture lost the profile switch reply.' >&2
  exit 1
fi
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
  .value.hostenv.stateDir = ("/srv/hostenv-state/" + $name) |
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
    *hostenv-check-running-system*)
      # Run the worker's comparison against the fixture's running closure.
      sed -e "s|exec 'sudo' '-n' |exec |" -e "s|/run/current-system|$d/current-system|g" <<< "$script" | bash || exit 1 ;;
    *hostenv-check-profile*)
      if [[ -e "$d/fail-inspection" ]]; then echo 'Inspection unavailable' >&2; exit 255; fi
      if [[ -e "$d/installed" || $script == *hostenv-check-profile*system* ]]; then echo /nix/store/expected; else echo absent; fi ;;
    *'/etc/os-release'*) echo ID=nixos ;;
    *"'id' '-u' '--' 'registration'"*) echo 2005 ;;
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
        fs.appendFileSync(dir + '/oauth-attempts', 'attempt\n');
        if (fields.get('redirect_uri') !== 'https://hosting.test/ui/oauth/gitlab/callback' ||
            !fs.existsSync(refreshPath) || previous !== fs.readFileSync(refreshPath, 'utf8')) {
          return res.writeHead(400).end(JSON.stringify({ error: 'invalid_grant' }));
        }
        if (fs.existsSync(dir + '/oauth-refresh-unavailable')) return res.writeHead(503).end(JSON.stringify({error:'temporarily_unavailable'}));
        const serial = Number(previous.split('-').pop()) + 1;
        const refresh = 'fixture-refresh-' + serial;
        const access = 'fixture-access-' + serial;
        fs.appendFileSync(dir + '/oauth-refreshes', serial + '\n');
        fs.writeFileSync(refreshPath, refresh);
        fs.writeFileSync(dir + '/oauth-current-access', access);
        if (fs.existsSync(dir + '/oauth-lost-reply')) return res.writeHead(504).end();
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
if [[ -e $d/fail-branch-lookup && "$*" == *'fetch --no-tags -- origin refs/heads/main' ]]; then
  echo 'Fixture cannot fetch the provider branch.' >&2
  exit 128
fi
if [[ -e $d/lose-push-reply && " $* " == *" push "* ]]; then
  "$real_git" "$@" || exit $?
  rm "$d/lose-push-reply"
  echo 'Fixture lost the Git reply.' >&2
  exit 1
fi
# Automatic maintenance can remove a lock between listing and hashing
# the files in the test checkout. Apply this only to the fixture's Git.
exec "$real_git" -c maintenance.auto=false "$@"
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
http() {
  local client=curl
  case " $* " in
    *"/ui/login "*|*"/ui/logout "*|*"/ui/oauth/"*|*"/webhook/"*) ;;
    *"http://localhost/ui"*) client=admin-client ;;
  esac
  "$client" --silent --max-time 15 --unix-socket "$scratch/service.sock" --output "$scratch/response" --write-out '%{http_code}' "$@"
}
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

peer_ready() {
  kill -0 "$peer_pid" 2>/dev/null || fail "The second instance using the same checkout exited."
  [[ $(curl --silent --max-time 3 --unix-socket "$scratch/peer.sock" --output /dev/null \
    --write-out '%{http_code}' http://localhost/ui/login) == 200 ]]
}

address="project-$(printf '%048d' 1)"
