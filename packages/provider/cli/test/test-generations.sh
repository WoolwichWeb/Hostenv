#!/usr/bin/env bash
set -euo pipefail

cli=$1
operations=$2
fixture=$(mktemp -d)
trap 'chmod -R u+w "$fixture"; rm -rf -- "$fixture"' EXIT
export NIX_REMOTE="local?store=$fixture/store&state=$fixture/nix-state&log=$fixture/nix-log"
export NIX_CONFIG="experimental-features = nix-command flakes"
export XDG_CACHE_HOME="$fixture/cache" XDG_STATE_HOME="$fixture/xdg" HOME="$fixture/home"
export GIT_AUTHOR_NAME=Fixture GIT_AUTHOR_EMAIL=fixture@example.test
export GIT_COMMITTER_NAME=Fixture GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
export REAL_ENV="$(command -v nix-env)"
export TEST_DIR="$fixture" REAL_NIX="$(command -v nix)" REAL_STORE="$(command -v nix-store)"
mkdir "$HOME" "$fixture/bin"
git init -q -b main "$fixture/module"
echo '"module-value"' > "$fixture/module/value.nix"
git -C "$fixture/module" add .
git -C "$fixture/module" commit -qm 'Add the provider module.'
git init -q -b main "$fixture/provider"
cd "$fixture/provider"
git -c protocol.file.allow=always submodule add -q "$fixture/module" module
cat >flake.nix <<'NIX'
{
  inputs.settings.url = "path:./settings";
  outputs = {self,settings}: let
    servers = if mode == "omit" then {b={};} else {a = {}; b = {};};
    entry = name: uid: node: {
      inherit uid node;
      hostenv = { userName = name; hostname = name + ".hosting.test"; runtimeDir = "/run/hostenv/" + name; };
    };
    mode = import ./value.nix;
    plan = {
      hostenvHostname = "hosting.test";
      nodes = servers // (if import ./value.nix == "system" then {a.nginx = true;} else {});
      nodeRemoteBuild = {a=true; b=true;};
      nodeStatus = {a=if mode == "retiring" then "retiring" else "active"; b="active";};
      projectInputs = [];
      environments = {second = entry "second" 2001 "b";} // (if builtins.elem mode ["removed" "omit" "retiring"] then {} else {
        first = (entry "first" (state.first.uid or 2000) (if builtins.elem mode ["moved" "moved-service" "migration"] then "b" else "a")) // {
          providerServiceRepository = if builtins.elem mode ["running" "moved-service"] then {url="https://git.example.test/provider"; branch="main";} else null;
          release = import ./value.nix;
          virtualHosts = if mode == "dns" then {"first.hosting.test"={};} else {};
          migrations = if mode == "migration" then ["demo-migrate"] else [];
          requiredSecretFiles = if import ./value.nix == "secret" then ["app_key"] else [];
          deploymentVerification.enforce = mode != "warn";
          deploymentVerification.checks = if builtins.elem mode ["verify" "warn" "running edit" "migration" "dns"] then [{
            request.virtualHost = "first.hosting.test";
          }] else [];
        };
      });
      module = import ./module/value.nix;
    };
    state = if builtins.pathExists ./state.json then builtins.fromJSON (builtins.readFile ./state.json) else {};
    output = {
      plan = builtins.toFile "plan.json" (builtins.toJSON plan);
      state = builtins.toFile "state.json" (builtins.toJSON (state // {
        first = {userName="first"; uid=state.first.uid or 2000; virtualHosts=["first.example.test"];};
        second = {userName="second"; uid=2001; virtualHosts=[];};
      } // (import ./extra.nix)));
      flake = builtins.toFile "flake.nix" ''
        {
          inputs.parent.url = "path:..";
          outputs = {self,parent}: {
            deploy.nodes = if import (parent + /value.nix) == "invalid" then throw "Invalid saved deployment" else {a.profiles.system.path={outPath=if import (parent + /value.nix) == "system" then "/nix/store/new-system" else "/nix/store/system";}; b.profiles.system.path={outPath="/nix/store/system";}; a.profiles.first.path={drvPath="checked";outPath="/nix/store/first";}; b.profiles.second.path={drvPath="checked";outPath="/nix/store/second";}; b.profiles.first.path={drvPath="checked";outPath="/nix/store/first";};};
            saved = import (parent + /value.nix);
          };
        }
      '';
    };
  in {
    lib.provider.deployment.publisher = if builtins.isString (import ./module/value.nix) then "local" else "service";
    lib.provider.pinBackend = "native";
    lib.provider.planPaths = builtins.listToAttrs (map (name: {inherit name; value=output;})
      ["x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin"]);
  };
}
NIX
mkdir settings
echo '{outputs = {self}: {};}' >settings/flake.nix
echo '"base"' >value.nix
echo '{}' >extra.nix
git add .
git commit -qm 'Start a native provider.'
echo 'private fixture' >untracked
for cmd in nix nix-store nix-env ssh dig curl; do printf '#!%s\nset -eu\n' "$BASH" > "$fixture/bin/$cmd"; done
cat >> "$fixture/bin/curl" <<'SH'
if [[ -e "$TEST_DIR/suspend" ]]; then
  touch "$TEST_DIR/verifying"
  while [[ -e "$TEST_DIR/suspend" ]]; do sleep .1; done
fi
echo "$*" >>"$TEST_DIR/verification"
if [[ -f $TEST_DIR/healthy ]]; then
  printf 'ready\n__HOSTENV_PROVIDER_HTTP_STATUS__:200\n'
  exit 0
fi
echo "fixture failure" >&2
exit 7
SH
cat >> "$fixture/bin/nix" <<'SH'
if [[ $1 == run && $2 == *'#deploy-rs' ]]; then
  if [[ ${INTERRUPT_AT:-} == before ]]; then kill -KILL "$PPID"; exit 1; fi
  echo "$*" >>"$TEST_DIR/calls"
  if [[ ${INTERRUPT_AT:-} == after ]]; then
    touch "$TEST_DIR/installed"
    kill -KILL "$PPID"
    exit 1
  fi
  path=${2#path:}
  path=${path%%\?*}
  while [[ -e "$TEST_DIR/hold" ]]; do sleep .1; done
  test -f "$path/flake.nix"
  if [[ -n ${FAIL_SYSTEM:-} && $* == *'#"a"."system"'* ]]; then
    echo "System activation failed" >&2
    exit 1
  fi
  if [[ -e "$TEST_DIR/migrating" && $* == *'#"b"."first"'* ]]; then
    mv "$TEST_DIR/restore-plan" "$TEST_DIR/consumed"
    touch "$TEST_DIR/installed"
  fi
  exit 0
fi
if [[ "$*" == *"#deploy.nodes --apply builtins.attrNames"* && -e "$TEST_DIR/edit-reservations" ]]; then
  printf '\n' >>state.json
fi
if [[ "$*" == *" store add-path "* && -e "$TEST_DIR/pause" ]]; then
  touch "$TEST_DIR/planning"
  while [[ -e "$TEST_DIR/pause" ]]; do sleep .1; done
fi
exec "$REAL_NIX" "$@"
SH
cat >> "$fixture/bin/nix-store" <<'SH'
if [[ ${4:-} == */inputs && -e "$TEST_DIR/refuse-inputs" ]]; then
  echo 'Fixture refused the preparation root.' >&2
  exit 1
fi
if [[ "${4:-}" == */deployment && -e "$TEST_DIR/prune" ]]; then
  rm .hostenv-provider/provider-plan-*-link
  "$REAL_STORE" --delete "$2"
  exit 1
fi
exec "$REAL_STORE" "$@"
SH
cat >> "$fixture/bin/nix-env" <<'SH'
if [[ -n ${FAIL_SWITCH:-} ]]; then echo 'Fixture prevented profile selection' >&2; exit 1; fi
"$REAL_ENV" "$@"
if [[ -e "$TEST_DIR/stop-before" ]]; then
  next=$(cat "$TEST_DIR/stop-before")
  mkdir -p "$(dirname "$next")"
  printf '\n' >> "$next"
fi
if [[ -e "$TEST_DIR/reset-on-retry" ]]; then
  git restore --source=HEAD --staged --worktree .
fi
if [[ -e "$TEST_DIR/interrupt" ]]; then
  printf '\n' >>flake.lock
fi
if [[ -e "$TEST_DIR/after-switch" ]]; then
  echo "Fixture lost the profile switch reply" >&2
  exit 1
fi
SH
cat >> "$fixture/bin/dig" <<'SH'
echo "$*" >> "$TEST_DIR/dns"
if [[ -e "$TEST_DIR/dns-fail" || ( -n ${FAIL_FIRST_DNS:-} && $* == *first.hosting.test* ) ]]; then
  echo ';; ->>HEADER<<- opcode: QUERY, status: SERVFAIL, id: 1'
else
  echo ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1'
  if [[ -e "$TEST_DIR/dns-ready" && " $* " == *' NS '* ]]; then
    echo 'hosting.test. 60 IN NS ns1.hosting.test.'
  elif [[ -e "$TEST_DIR/dns-ready" && $* == *first.hosting.test* ]]; then
    echo "first.hosting.test. 60 IN CNAME ${DNS_NODE:-a}.hosting.test."
  fi
  if [[ -e "$TEST_DIR/dns-old" && $* == *first.hosting.test* ]]; then
    echo 'first.hosting.test. 60 IN CNAME lost.hosting.test.'
  fi
fi
SH
cat >> "$fixture/bin/ssh" <<'SH'
script=$(cat)
echo "$*" >>"$TEST_DIR/ssh"
case "$* $script" in
  *HOSTENV_RUNTIME_PROBE*) exit 0 ;;
  *hostenv-check-restore*)
    if [[ ${BAD_RECEIPT:-} == missing ]]; then echo 'No snapshot receipt' >&2; exit 1; fi
    if [[ ${BAD_RECEIPT:-} == stale ]]; then echo 0000000000000000; exit 0; fi
    test ! -e "$TEST_DIR/restore-plan"
    cat "$TEST_DIR/consumed" ;;
  *hostenv-check-profile*)
    if [[ -n ${RETIRING_ACCOUNT:-} ]]; then
      case "$* $script" in
        *hostenv-check-profile*system*) echo system ;;
        *hostenv-check-profile*first*) echo first ;;
        *hostenv-check-profile*retiring*) echo retiring ;;
      esac >>"$TEST_DIR/retry-events"
    fi
    if [[ -n ${FAIL_APPLICATION_INSPECTION:-} && "$* $script" == *hostenv-check-profile*first* ]]; then
      echo "Application inspection failed" >&2
      exit 255
    fi
    if [[ -n ${FAIL_INSPECTION:-} ]]; then
      echo "System inspection failed" >&2
      exit 255
    fi
    echo "$script" >> "$TEST_DIR/inspected"
    if [[ $script == *hostenv-check-profile*system* ]]; then echo "${SYSTEM_OUTPUT:-/nix/store/system}"; exit 0; fi
    if [[ -f $TEST_DIR/installed ]]; then echo /nix/store/first; else echo absent; fi ;;
  *"loginctl enable-linger"*) echo rollback >>"$TEST_DIR/retry-events" ;;
  *"loginctl disable-linger"*)
    if [[ -n ${RETIRING_ACCOUNT:-} ]]; then echo stop >>"$TEST_DIR/retry-events"; exit 0; fi
    cmp "$TEST_DIR/snapshot" "$TEST_DIR/consumed"
    touch "$TEST_DIR/cleaned" ;;
  *"systemctl --user show -p LoadState"*) echo LoadState=loaded ;;
  *"systemctl --user start --wait restic"*|*"test -x ~/.local/bin/restic-"*) exit 0 ;;
  *"snapshots --latest 1"*) printf '[{"id":"%s"}]\n' "$(cat "$TEST_DIR/snapshot")" ;;
  *"sudo tee "*"/restore/plan.json"*) echo "$script" | grep '^{' | jq -er '.snapshots["demo-migrate"]' >"$TEST_DIR/restore-plan" ;;
  *"sudo mkdir -p /run/hostenv/"*|*"sudo install -m 0600 /dev/null /run/hostenv/"*) exit 0 ;;
  *"id"*first*) echo 2000 ;;
  *"id"*second*) echo 2001 ;;
  */etc/os-release*) echo ID=nixos ;;
  *migration-handoffs*'sudo cat "$marker_path"'*)
    if [[ $* == *b.hosting.test* && -n ${MARKER_UID:-} && $script == *"migration-handoffs/$MARKER_UID'"* ]]; then
      if [[ -z ${MARKER_SOURCE:-} ]]; then exit 95; fi
      echo "quiesced $MARKER_SOURCE"
    else exit 95; fi ;;
  *"'find'"*migration-handoffs*)
    if [[ -e "$TEST_DIR/denied" ]]; then echo 'sudo denied inspection' >&2; exit 1; fi
    if [[ $* == *b.hosting.test* && -n ${MARKER_UID:-} ]]; then
      printf 'f/var/lib/hostenv/provider/migration-handoffs/%s\0' "$MARKER_UID"
    fi ;;
  *getent*)
    if [[ $* == *b.hosting.test* && -n ${EMPTY_DESTINATION:-} ]]; then
      echo root:x:0:x
      exit 0
    fi
    if [[ -n ${LATE_FILE:-} ]]; then
      mkdir -p "$(dirname "$LATE_FILE")"
      echo 'local work' >"$LATE_FILE"
    fi
    if [[ -n ${RETIRING_ACCOUNT:-} && $* == *a.hosting.test* ]]; then
      echo "$RETIRING_ACCOUNT"
      exit 0
    fi
    if [[ -e "$TEST_DIR/migrating" ]]; then
      if [[ "$*" == *a.hosting.test* || -e "$TEST_DIR/installed" ]]; then echo first:x:2000:x; fi
      exit 0
    fi
    if [[ -e "$TEST_DIR/fleet" ]]; then exit 0; fi
    if [[ -e "$TEST_DIR/unreachable" ]]; then echo 'Server unavailable' >&2; exit 255; fi
    if [[ -e "$TEST_DIR/no-observations" ]]; then exit 0; fi
    if [[ -e "$TEST_DIR/unresolved" ]]; then echo 'unknown:x:2023:x'; fi
    printf 'first:x:%s:x\nsecond:x:2001:x\n' "${FIRST_UID:-2000}" ;;
  *migration-handoffs*"accepted a"*)
    if [[ -n ${FAIL_ACCEPTANCE:-} ]]; then echo 'Cannot acknowledge migration' >&2; exit 1; fi ;;
  *migration-handoffs*) exit 0 ;;
  *) echo "Unexpected SSH call $* $script" >&2; exit 1 ;;
esac
SH
chmod +x "$fixture/bin/"*
export PATH="$fixture/bin:$PATH"
fail() { echo "$*" >&2; exit 1; }
reject() {
  if "$cli" "$@" > "$fixture/log" 2>&1; then fail "Unexpected success for $*"; fi
  cat "$fixture/log"
}
selected=.hostenv-provider/provider-plan

if [[ ${3:-} == --browser-only ]]; then
  browserTest=${4:?Pass the absolute path to the browser test after --browser-only.}
  "$cli" initialise
  "$cli" serve > session.log 2> session.err &
  session=$!
  trap 'kill "$session" 2>/dev/null || true; wait "$session" || true; cat session.err; chmod -R u+w "$fixture"; rm -rf -- "$fixture"' EXIT
  for attempt in {1..100}; do
    if grep -q 'http://' session.log; then break; fi
    sleep .1
  done
  node "$browserTest" "$cli"
  exit
fi

# A reservation can outlive both plans. Only query names in the provider's
# domain, and keep the reservation when a retired name still points to a.
(
  git clone -q . "$fixture/retired-dns"
  cd "$fixture/retired-dns"
  git -c protocol.file.allow=always submodule update --init
  "$cli" initialise
  "$cli" deploy --publish-only
  echo '"retiring"' >value.nix
  "$cli" deploy --publish-only
  jq -e '.environments | keys == ["second"]' "$selected/generated/plan.json"
  jq '.first.virtualHosts += ["First.Hosting.Test.", "first.otherhosting.test"]' state.json >tmp
  mv tmp state.json
  echo '"omit"' >value.nix
  touch "$fixture/fleet"
  : >"$fixture/dns"
  "$cli" deploy --dry-run 2>"$fixture/warnings"
  test "$(grep -Fc 'first.hosting.test CNAME' "$fixture/dns")" -eq 1
  if grep -E 'first\.(example|otherhosting)\.test' "$fixture/dns"; then fail 'Queried an unrelated domain'; fi
  if grep -F first.hosting.test "$fixture/warnings"; then fail 'Warned about an absent record'; fi
  FAIL_FIRST_DNS=1 reject deploy --publish-only
  grep -F first.hosting.test "$fixture/log" | grep -F SERVFAIL
  jq -e '.nodes | has("a")' "$selected/generated/plan.json"
  touch "$fixture/dns-ready"
  "$cli" deploy --publish-only 2>"$fixture/warnings"
  grep -F first.hosting.test "$fixture/warnings" | grep -F a.hosting.test
  jq -e '.nodes | keys == ["b"]' "$selected/generated/plan.json"
  jq -e '.first.uid == 2000 and (.first.virtualHosts | index("First.Hosting.Test."))' state.json
  cmp state.json "$selected/state.json"
  rm "$fixture/fleet"
  git commit -qam 'Remove server a.'
  git clone -q . "$fixture/retired-recovery"
  cd "$fixture/retired-recovery"
  git -c protocol.file.allow=always submodule update --init
  rm generated/plan.json
  cp state.json "$fixture/claims"
  EMPTY_DESTINATION=1 "$cli" recover 2>"$fixture/warnings"
  grep -F first.hosting.test "$fixture/warnings" | grep -F a.hosting.test
  rm "$fixture/dns-ready"
  EMPTY_DESTINATION=1 "$cli" recover 2>"$fixture/warnings"
  if grep -F first.hosting.test "$fixture/warnings"; then fail 'Warned after removing the record'; fi
  FAIL_FIRST_DNS=1 reject recover --confirm
  grep -F first.hosting.test "$fixture/log" | grep -F SERVFAIL
  cmp "$fixture/claims" state.json
  test ! -e "$selected"
)

# Show where DNS actually points, even when both servers are in the fleet.
(
  git clone -q . "$fixture/active-dns"
  cd "$fixture/active-dns"
  git -c protocol.file.allow=always submodule update --init
  "$cli" initialise
  "$cli" deploy --publish-only
  touch "$fixture/dns-ready"
  for destination in a b; do
    : >"$fixture/dns"
    DNS_NODE=$destination "$cli" recover >"$fixture/dns-preview"
    grep -F 'first on a' "$fixture/dns-preview" | grep -F first.hosting.test | grep -F "$destination.hosting.test"
    grep -F 'second on b' "$fixture/dns-preview" | grep -F second.hosting.test | grep -Fi 'no CNAME'
    test "$(grep -Fc 'first.hosting.test CNAME' "$fixture/dns")" -eq 1
  done
  rm "$fixture/dns-ready"
  "$cli" recover >"$fixture/dns-preview"
  grep -F 'first on a' "$fixture/dns-preview" | grep -F first.hosting.test | grep -Fi 'no CNAME'
)

# Interrupt a first publication and a replacement after each individual
# write. Changing the next file forces the comparison to fail before it
# can be replaced.
for prior in first replacement; do
  for next in flake.lock generated/flake.lock generated/flake.nix; do
    (
      repo=$(mktemp -d "$fixture/interrupt.XXXXXX")
      git clone -q . "$repo"
      cd "$repo"
      git -c protocol.file.allow=always submodule update --init
      "$cli" initialise
      if [[ $prior == replacement ]]; then
        "$cli" deploy --publish-only
        before=$(readlink -f "$selected")
      fi
      echo '{reserved = {uid=10042;userName="reserved";virtualHosts=["taken.test"];};}' >extra.nix
      echo "$next" > "$fixture/stop-before"
      reject deploy --environment first
      grep -F "concurrent edit to $next" "$fixture/log"
      test ! -e "$fixture/calls"
      if [[ $prior == replacement ]]; then test "$(readlink -f "$selected")" != "$before"; fi
      jq -e '.reserved.uid==10042' state.json
      cmp state.json "$selected/state.json"
      test ! -e .hostenv-provider/publishing
      test ! -e .hostenv-provider/publication.json
      rm "$fixture/stop-before"
      if [[ $prior == first ]]; then rm "$next"; fi
      echo '{}' >extra.nix
      "$cli" deploy --publish-only
      jq -e '.reserved.virtualHosts==["taken.test"]' "$selected/state.json"
      test ! -e .hostenv-provider/publication.json
    )
  done
done

# Failure to save the backup must precede selection and all checkout writes.
(
  git clone -q . "$fixture/first-backup"
  cd "$fixture/first-backup"
  git -c protocol.file.allow=always submodule update --init
  "$cli" initialise
  HOSTENV_PROVIDER_BACKUP="$PWD/flake.nix" reject deploy --publish-only
  grep -F 'backing up' "$fixture/log"
  test ! -e generated/plan.json
  FAIL_SWITCH=1 reject deploy --environment first
  grep -F 'Fixture prevented profile selection' "$fixture/log"
  test ! -e "$selected"
  test ! -e flake.lock
  test ! -e generated/flake.lock
  test ! -e "$fixture/calls"
  : >"$fixture/dns"
  touch "$fixture/dns-fail"
  reject deploy --publish-only
  grep -F 'DNS could not be checked' "$fixture/log"
  grep -F 'first.hosting.test CNAME' "$fixture/dns"
  test ! -e "$selected"
  rm "$fixture/dns-fail"
  "$cli" deploy --publish-only
  test "$(readlink "$selected")" = provider-plan-1-link
  touch "$fixture/dns-fail"
  "$cli" deploy --publish-only
  rm "$fixture/dns-fail"
)

(
  git clone -q . "$fixture/switch"
  cd "$fixture/switch"
  git -c protocol.file.allow=always submodule update --init
  "$cli" initialise
  touch "$fixture/after-switch"
  reject deploy --environment first
  grep -F 'Fixture lost the profile switch reply' "$fixture/log"
  rm "$fixture/after-switch"
  switched=$(readlink -f "$selected")
  jq -e '.first.uid==2000' "$switched/state.json"
  jq -e 'has("first")|not' state.json
  reject deploy --publish-only
  grep -F 'lost UID' "$fixture/log"
  "$cli" recover --confirm
  jq -e '.first.uid==2000' state.json
  test ! -e "$fixture/calls"
  test ! -e .hostenv-provider/results
  "$operations" status >"$fixture/reopened"
  jq -e --arg store "$switched" '.selected==$store' "$fixture/reopened"
  test ! -e .hostenv-provider/publication.json
  "$operations" status | jq -e --arg store "$switched" '
    .selected==$store and .outstanding==[] and .attempts==[] and .reservations.first.uid==2000'
  "$cli" deploy --publish-only
  "$operations" status | jq -e '.outstanding==[] and .attempts==[]'
  "$cli" deploy --environment second
  "$operations" status | jq -e '.outstanding==[] and .attempts==[]'
  "$cli" deploy --environment first
  test "$(readlink -f "$selected")" = "$switched"
  test ! -e .hostenv-provider/provider-plan-2-link
  test "$(wc -l < "$fixture/calls")" = 2
  rm "$fixture/calls"
  rm "$fixture/ssh"
  "$operations" status | jq -e '.outstanding==[] and .attempts==[]'
)
reject deploy --publish-only
test ! -e state.json
"$cli" initialise
"$cli" deploy --dry-run --environment first
test ! -e "$selected"
test ! -e generated

reject deploy --node missing
grep -F 'Server missing' "$fixture/log"
reject deploy --environment first --expected-node b
grep -F 'expected server' "$fixture/log"
test ! -e "$selected"
test ! -e "$fixture/ssh"
echo '"local edit"' >value.nix
"$cli" deploy --environment first
old=$(readlink -f "$selected")
test ! -e .hostenv-provider/prepared
test -z "$(find "$fixture/store" -name '*-hostenv-provider-inputs.json' -print -quit)"
test ! -e "$old/untracked"
test ! -e "$old/.git"
test ! -e "$old/module/.git"
test ! -e generated/state.json
test ! -e "$old/generated/state.json"
git show :state.json | cmp - "$old/state.json"
grep module-value "$old/module/value.nix"
grep -F "path:$old?dir=generated#\"a\".\"first\"" "$fixture/calls"
test ! -e .hostenv-provider/results
cp "$fixture/calls" "$fixture/first-call"
echo '"invalid"' >value.nix
reject deploy --environment first
grep -F 'Invalid saved deployment' "$fixture/log"
test "$(readlink -f "$selected")" = "$old"
test "$(wc -l < "$fixture/calls")" = 1
test "$(nix eval --raw "path:$old?dir=generated#saved")" = 'local edit'
echo '{provisional = {uid=2091;userName="provisional";virtualHosts=[];};}' >extra.nix
echo '"reviewed"' >value.nix
touch "$fixture/refuse-inputs"
reject deploy --prepare-only
grep -F 'Fixture refused the preparation root.' "$fixture/log"
test -z "$(find .hostenv-provider/prepared -mindepth 1 -print -quit)"
test "$(readlink -f "$selected")" = "$old"
rm "$fixture/refuse-inputs"
"$cli" deploy --prepare-only > "$fixture/review"
generation=$(awk '/^Prepared / {print $2}' "$fixture/review")
test -n "$generation"
inputs=.hostenv-provider/prepared/$generation/inputs
original=$(readlink "$inputs")
[[ $original == "$fixture/store/"*-hostenv-provider-inputs.json ]]
test ! -e "$inputs.json"
test "$(readlink "$(dirname "$inputs")/source")" = "$fixture/store/$generation"
nix-store --verify-path "$original"
if nix-store --delete "$original"; then fail "The prepared inputs had no garbage collection root."; fi
for edit in '.store = $old' '.files += [".tack/patches/../outside"]'; do
  jq --arg old "$old" "$edit" "$original" > "$fixture/edited"
  ln -sfn "$(nix store add-path --name hostenv-provider-inputs.json "$fixture/edited")" "$inputs"
  reject deploy --generation "$generation" --environment second
  grep -F "$generation" "$fixture/log"
  test "$(readlink -f "$selected")" = "$old"
  cmp "$fixture/first-call" "$fixture/calls"
done
unlink "$inputs"
cp "$original" "$inputs"
reject deploy --generation "$generation" --environment second
grep -F "$generation" "$fixture/log"
test "$(readlink -f "$selected")" = "$old"
# Older checkouts kept the same data in a regular file. Reading status
# leaves it alone. First publication still checks the original baseline.
mv "$inputs" "$inputs.json"
"$cli" status > "$fixture/old-preparation"
test -f "$inputs.json"
test ! -e "$inputs"
jq -e '.provisional.uid==2091' "$fixture/store/$generation/state.json"
jq -e 'has("provisional")|not' "$selected/state.json"
jq -e 'has("provisional")|not' state.json
test "$(readlink -f "$selected")" = "$old"
cp flake.lock "$fixture/saved-lock"
printf '\n' >>flake.lock
reject deploy --generation "$generation" --environment second
grep -F 'flake.lock' "$fixture/log"
test "$(readlink "$inputs")" = "$original"
test ! -e "$inputs.json"
cmp "$fixture/first-call" "$fixture/calls"
cp "$fixture/saved-lock" flake.lock
echo '"new edit"' >value.nix
"$cli" deploy --generation "$generation" --environment second
test ! -d "$(dirname "$inputs")"
nix-store --delete "$original"
reviewed=$(readlink -f "$selected")
jq -e '.provisional.uid==2091' state.json
echo '{}' >extra.nix
test "$(nix eval --raw "path:$reviewed?dir=generated#saved")" = reviewed
grep -F "path:$reviewed?dir=generated#\"b\".\"second\"" "$fixture/calls"
test "$(grep -Fc '#"a"."first"' "$fixture/calls")" = 1
reject deploy --generation unknown-hostenv-provider --environment second
"$cli" restore 1 --dry-run >"$fixture/log"
test "$(readlink -f "$selected")" = "$reviewed"
# A terminal can approve this comparison in one command. Default to no
# and refuse to switch if a reservation changed during review.
python3 - "$cli" <<'PY'
from pathlib import Path
import os, pty, select, subprocess, sys

profile = Path(".hostenv-provider/provider-plan")
state = Path("state.json")
before, original = profile.resolve(), state.read_bytes()
for answer, edit in [(b"\n", False), (b"yes\n", True), (b"y\n", False)]:
    master, slave = pty.openpty()
    child = subprocess.Popen([sys.argv[1], "restore", "1"], stdin=slave, stdout=slave, stderr=slave)
    os.close(slave)
    output = b""
    try:
        while b"[y/N]" not in output:
            if not select.select([master], [], [], 30)[0]:
                raise RuntimeError("Timed out waiting for restore to ask for approval")
            output += os.read(master, 8192)
        assert b"Changes from the selected generation" in output
        assert profile.resolve() == before
        if edit:
            state.write_bytes(original + b"\n")
        os.write(master, answer)
        status = child.wait(timeout=30)
        assert (status != 0) == edit
        assert (profile.resolve() == before) == (edit or answer == b"\n")
        if edit:
            assert state.read_bytes() == original + b"\n"
            state.write_bytes(original)
    except Exception:
        print(output.decode(errors="replace"), file=sys.stderr)
        raise
    finally:
        os.close(master)
        if child.poll() is None:
            child.kill()
            child.wait()
PY
restored=$(readlink -f "$selected")
cmp "$old/value.nix" "$selected/value.nix"
cmp state.json "$selected/state.json"
jq -e '.provisional.uid==2091' "$selected/state.json"

# Inject failures between atomic writes without a production fault switch.
echo '{retired = {uid=2050;userName="retired";virtualHosts=["retired.example.test"];};}' >extra.nix
touch "$fixture/interrupt"
reject deploy --publish-only
grep -F 'concurrent edit to flake.lock' "$fixture/log"
test "$(readlink -f "$selected")" != "$restored"
partial=$(readlink -f "$selected")
jq -e '.retired.uid == 2050' state.json
test ! -e .hostenv-provider/publication.json
rm "$fixture/interrupt"
echo '{}' >extra.nix
mkdir "$fixture/backup"
touch "$fixture/backup/occupied"
export HOSTENV_PROVIDER_BACKUP="$fixture/backup/occupied"
cp "$fixture/calls" "$fixture/before-backup"
reject deploy --environment first
cmp "$fixture/calls" "$fixture/before-backup"
grep -F 'backing up' "$fixture/log"
test "$(readlink -f "$selected")" = "$partial"
jq -e '.retired.uid == 2050' state.json
echo '{}' >extra.nix
export HOSTENV_PROVIDER_BACKUP="$fixture/backup"
"$cli" deploy --publish-only
jq -e '.retired.uid == 2050' "$selected/state.json"
# The worker consumes an accepted commit without dirtying its checkout.
git add value.nix extra.nix
git commit -qm 'Accept the reservations and application locks.'
(
  git -c protocol.file.allow=always clone -q --recurse-submodules . "$fixture/preview-baseline"
  cd "$fixture/preview-baseline"
  echo '"removed"' >value.nix
  reject deploy --dry-run --node b
  grep -F 'fleet deployment' "$fixture/log"
  test ! -e "$selected"
  reject deploy --node b
  grep -F 'fleet deployment' "$fixture/log"
)
git clone -q . "$fixture/managed"
(
  cd "$fixture/managed"
  git -c protocol.file.allow=always submodule update --init
  git clone -q . "$fixture/preview"
  git -C "$fixture/preview" -c protocol.file.allow=always submodule update --init
  echo '{preview = {uid=2055;userName="preview";virtualHosts=[];};}' > "$fixture/preview/extra.nix"
  echo '"preview"' > "$fixture/preview/value.nix"
  "$operations" managed "$fixture/preview"
  jq -e '.preview.uid == 2055' "$fixture/preview/state.json"
  test ! -e "$fixture/preview/.hostenv-provider"
  jq -e 'has("preview") | not' state.json
  test ! -e .hostenv-provider/reservations.json
  test ! -e "$selected/generated/state.json"
  test "$(cat "$selected/generated/provider-revision")" = "$(git rev-parse HEAD)"
  test -z "$(git status --porcelain)"
  accepted=$(readlink -f "$selected")
  grep -F "path:$accepted?dir=generated#\"a\".\"first\"" "$fixture/calls"
  grep -F "path:$accepted?dir=generated#\"b\".\"second\"" "$fixture/calls"
  test "$(wc -l < "$fixture/calls")" = 4
  test ! -e .hostenv-provider/installation.json
)
git clone -q . "$fixture/local"
(
  cd "$fixture/local"
  git -c protocol.file.allow=always submodule update --init
  "$cli" adopt
  test "$(readlink "$selected")" = provider-plan-1-link
  for file in generated/plan.json generated/flake.lock flake.lock state.json module/value.nix; do
    cmp "$file" "$selected/$file"
  done
  test ! -e .hostenv-provider/results
  "$cli" adopt
  test ! -e .hostenv-provider/provider-plan-2-link
  "$operations" local
  test ! -e .hostenv-provider/results
  confirmed=$(readlink -f "$selected")
  test ! -e .hostenv-provider/selected.json
  for setting in system secret; do
    printf '"%s"\n' "$setting" >value.nix
    reject deploy --environment first
    grep -E 'system configuration|required secret files' "$fixture/log"
    test "$(readlink -f "$selected")" = "$confirmed"
  done
  echo '"invalid"' >value.nix
  "$operations" failure validation
  test "$(readlink -f "$selected")" = "$confirmed"
  test "$(wc -l < "$fixture/calls")" = 5
  echo '"verify"' >value.nix
  "$operations" failure verification
  reject deploy --environment first
  grep -F 'fixture failure' "$fixture/log"
  grep -F "Verification failed for a.first" "$fixture/log"
  test "$(wc -l < "$fixture/calls")" = 7

  # The local command inspects the profile, then repeats an unconfirmed activation.
  touch "$fixture/installed" "$fixture/healthy"
  "$cli" deploy --environment first
  test "$(wc -l < "$fixture/calls")" = 8
  grep -F 'profiles/per-user' "$fixture/inspected"
  rm "$fixture/healthy"
  confirmed=$(readlink -f "$selected")
  echo '"warn"' >value.nix
  "$cli" deploy --environment first >"$fixture/warning"
  grep -F "Verification failed for a.first" "$fixture/warning"
  rm "$fixture/installed"

  # A verified application still needs its DNS record before confirmation.
  echo '"dns"' >value.nix
  touch "$fixture/fleet" "$fixture/healthy"
  reject deploy --node a
  grep -F 'passed for first (HTTP 200)' "$fixture/log"
  grep -F 'domain setup could not finish' "$fixture/log"
  grep -F "Dns failed" "$fixture/log"
  rm "$fixture/healthy"
  # The external installation controls the checkout after the worker stops.
  touch "$fixture/fleet"
  echo '"running"' >value.nix
  "$cli" deploy --publish-only
  jq -e '.environments.first.providerServiceRepository.branch=="main"' "$selected/generated/plan.json"
  echo '"disabled"' >value.nix
  "$cli" deploy
  jq -e '.environments.first.node=="a" and .environments.first.providerServiceRepository==null' "$selected/generated/plan.json"
  for change in moved removed; do
    before=$(readlink -f "$selected")
    printf '"%s"\n' "$change" >value.nix
    : > "$fixture/calls"
    cp "$fixture/ssh" "$fixture/previous-ssh"
    reject deploy --node b
    grep -F 'fleet deployment' "$fixture/log"
    test "$(readlink -f "$selected")" = "$before"
    test ! -s "$fixture/calls"
    cmp "$fixture/ssh" "$fixture/previous-ssh"
    "$cli" deploy
    grep -F '#"a"."system"' "$fixture/calls"
    grep -F '#"b"."system"' "$fixture/calls"
    if [[ $change == moved ]]; then
      grep -F '#"b"."first"' "$fixture/calls"
    else
      jq -e '.environments | has("first") | not' "$selected/generated/plan.json"
    fi
  done
  rm "$fixture/fleet"
)
rm -rf "$fixture/local"
cmp state.json "$fixture/backup/$(basename "$(readlink -f "$selected")")/state.json"
unset HOSTENV_PROVIDER_BACKUP

# The publishing checkout has already fast-forwarded past deletion of
# the native lock. Evaluate both sides using their own saved entry point.
(
  git clone -q . "$fixture/backend"
  cd "$fixture/backend"
  git -c protocol.file.allow=always submodule update --init
  "$cli" adopt
  "$cli" deploy --publish-only
  native=$(readlink -f "$selected")
  git clone -q . "$fixture/upstream"
  (
    cd "$fixture/upstream"
    git rm -q flake.lock generated/flake.lock
    mkdir .tack
    echo '[inputs]' >.tack/pins.toml
    echo '{"env-first":{"rev":"tack-first"},"env-second":{"rev":"tack-second"}}' >.tack/pins.lock.json
    echo 'builtins.fromJSON (builtins.readFile ./pins.lock.json)' >.tack/default.nix
    sed -i -e '/inputs.settings.url/d' -e 's/{self,settings}/{self}/' \
      -e 's/lib.provider.pinBackend = "native";/lib.provider.pinBackend = "tack"; lib.provider.tackPinDeclarations = builtins.mapAttrs (_: _: {}) self.lib.provider.planPaths;/' \
      -e '/inputs.parent.url/d' -e 's/{self,parent}/{self}/' \
      -e 's/if import (parent + \/value.nix) == "invalid" then throw "Invalid saved deployment" else //' \
      -e 's@if import (parent + /value.nix) == "system" then "/nix/store/new-system" else @@' \
      -e 's/saved = import (parent + \/value.nix);/saved = (import ..\/.tack\/default.nix).env-first.rev;/' flake.nix
    git add flake.nix .tack
    git commit -qm 'Migrate the deployment to Tack.'
  )
  git pull -q --ff-only "$fixture/upstream" main
  test ! -e generated/flake.lock
  "$cli" deploy --publish-only
  migrated=$(readlink -f "$selected")
  test ! -e generated/flake.lock
  test ! -e "$migrated/generated/flake.lock"
  test "$(nix eval --raw "path:$migrated?dir=generated#saved")" = tack-first
  test "$(nix eval --raw "path:$native?dir=generated#saved")" = "new edit"
  cmp .tack/pins.lock.json "$migrated/.tack/pins.lock.json"
  for next in .tack/pins.lock.json generated/flake.nix; do
    (
      first=$(mktemp -d "$fixture/tack.XXXXXX")
      git clone -q . "$first"
      cd "$first"
      git -c protocol.file.allow=always submodule update --init
      "$cli" adopt
      echo "$next" >"$fixture/stop-before"
      reject deploy --environment first
      grep -F "concurrent edit to $next" "$fixture/log"
      cmp state.json "$selected/state.json"
      cp "$next" "$fixture/edited"
      rm "$fixture/stop-before"
      "$cli" deploy --publish-only >"$fixture/retry" 2>&1
      if [[ $next == .tack/pins.lock.json ]]; then cmp "$fixture/edited" "$next"; fi
      jq -e '.retired.uid==2050' "$selected/state.json"
    )
    echo "# $next" >>value.nix
    echo "$next" >"$fixture/stop-before"
    reject deploy --environment first
    grep -F "concurrent edit to $next" "$fixture/log"
    cmp state.json "$selected/state.json"
    cp "$next" "$fixture/edited"
    rm "$fixture/stop-before"
    "$cli" deploy --publish-only >"$fixture/retry" 2>&1
    if [[ $next == .tack/pins.lock.json ]]; then cmp "$fixture/edited" "$next"; fi
    migrated=$(readlink -f "$selected")
  done
)
rm -rf "$fixture/backend"

# An uninitialised Git link must never disappear from a generation.
(
  git worktree add --detach "$fixture/uninitialised" HEAD
  cd "$fixture/uninitialised"
  if "$operations" bind >"$fixture/log" 2>&1; then fail 'Imported a generation without its submodule.'; fi
  grep -F 'submodule update' "$fixture/log"
  test ! -e "$selected"
  git -c protocol.file.allow=always submodule update --init --recursive
  pinned=$(git -C module rev-parse HEAD)
  git -C module -c user.name=Fixture -c user.email=fixture@example.test commit --allow-empty -qm 'Move off the pinned revision.'
  if "$operations" bind >"$fixture/log" 2>&1; then fail 'Imported a generation at the wrong submodule revision.'; fi
  test ! -e "$selected"
  git -C module checkout -q "$pinned"
  "$operations" bind
  cmp module/value.nix "$selected/module/value.nix"
)
# Validate the existing plan before importing or staging any reservations.
(
  git clone -q . "$fixture/adopt-accounts"
  cd "$fixture/adopt-accounts"
  git -c protocol.file.allow=always submodule update --init
  cp state.json "$fixture/original-claims"
  for change in 'del(.uid)' 'del(.hostenv)' '.hostenv.userName="other"' '.uid=2055' '.uid=0'; do
    git show HEAD:generated/plan.json | jq ".environments.first |= ($change)" >generated/plan.json
    reject adopt
    grep -F 'first' "$fixture/log"
    cmp "$fixture/original-claims" state.json
    test ! -e "$selected"
    git diff --cached --exit-code
  done
  git restore generated/plan.json
  jq 'del(.first)' state.json >tmp
  mv tmp state.json
  reject adopt
  grep -F first "$fixture/log"
  git restore state.json
  "$cli" deploy --dry-run
  cmp "$fixture/original-claims" state.json
  "$cli" adopt
  "$cli" deploy --publish-only
  jq -e '.first.uid==2000' "$selected/state.json"
)

# An intervening edit during registration must survive, and retrying
# adoption must include both the old and new reservations on retry.
(
  git clone -q . "$fixture/import-retry"
  cd "$fixture/import-retry"
  git -c protocol.file.allow=always submodule update --init
  jq '.retired = {uid:2050,virtualHosts:["retired.test"]}' state.json >old
  mv old state.json
  mkdir intercept
  export REAL_GIT
  REAL_GIT=$(command -v git)
  printf '#!%s\n' "$BASH" >intercept/git
  cat >>intercept/git <<'SH'
if [[ $* == *"--git-path info/exclude" ]]; then
  if [[ -e state.json ]]; then
    jq '.other={uid:2112}' state.json >tmp && mv tmp state.json
  else
    echo '{"other":{"uid":2112}}' >state.json
  fi
fi
exec "$REAL_GIT" "$@"
SH
  chmod +x intercept/git
  PATH="$PWD/intercept:$PATH" reject adopt
  grep -F 'changed during import' "$fixture/log"
  jq -e '.other.uid==2112' state.json
  test ! -e "$selected"
  "$cli" adopt
  jq -e '.other.uid==2112 and .retired.uid==2050' state.json
  git show :state.json | cmp - "$selected/state.json"
)

# Import once even if the first switch succeeded but its reply was lost.
# Selecting a newer plan must still respect the last confirmed system.
(
  git clone -q . "$fixture/adoption"
  cd "$fixture/adoption"
  git -c protocol.file.allow=always submodule update --init
  touch "$fixture/after-switch"
  reject adopt
  grep -F 'Fixture lost the profile switch reply' "$fixture/log"
  rm "$fixture/after-switch"
  "$cli" adopt
  test "$(readlink "$selected")" = provider-plan-1-link
  "$operations" status | jq -e '.attempts==[] and .outstanding==[]'
  test ! -e .hostenv-provider/publication.json

  touch "$fixture/fleet"
  "$cli" deploy --node a
  cp "$fixture/calls" "$fixture/initial-system"
  echo '"system"' >value.nix
  "$cli" deploy --publish-only
  jq -e '.nodes.a.nginx' "$selected/generated/plan.json"
  reject deploy --environment first
  grep -F 'system configuration' "$fixture/log"
  cmp "$fixture/initial-system" "$fixture/calls"
  "$cli" deploy --node a
  SYSTEM_OUTPUT=/nix/store/new-system "$cli" deploy --environment first
  rm "$fixture/fleet"
)

# Use one generation for two independent deployments across restarts.
(
  git clone -q . "$fixture/prepared"
  cd "$fixture/prepared"
  git -c protocol.file.allow=always submodule update --init
  "$cli" adopt
  "$cli" deploy --publish-only
  original=$(readlink -f "$selected")
  echo '{new = {uid=2112;userName="new";virtualHosts=[];};}' >extra.nix
  echo '"saved setting"' >value.nix
  "$cli" deploy --prepare-only > "$fixture/ready"
  id=$(awk '/^Prepared / {print $2}' "$fixture/ready")
  path="$fixture/store/$id"
  jq -e '.new.uid==2112' "$path/state.json"
  jq -e 'has("new")|not' state.json
  cmp state.json "$original/state.json"
  test "$(readlink -f "$selected")" = "$original"
  reject deploy --generation "$id" --node missing
  test "$(readlink -f "$selected")" = "$original"
  touch "$fixture/fleet"
  : >"$fixture/calls"
  "$cli" deploy --generation "$id" --node a
  cmp state.json "$path/state.json"
  test "$(readlink -f "$selected")" = "$path"
  test "$(readlink "$selected")" = provider-plan-2-link
  test ! -d ".hostenv-provider/prepared/$id"
  test ! -e .hostenv-provider/results/b.system.json
  test ! -e .hostenv-provider/results
  echo '"invalid"' >value.nix
  "$cli" deploy --node b --generation "$id"
  test "$(readlink -f "$selected")" = "$path"
  test "$(readlink "$selected")" = provider-plan-2-link

  for target in '"a"."system"' '"a"."first"' '"b"."system"' '"b"."second"'; do
    test "$(grep -Fc "path:$path?dir=generated#$target" "$fixture/calls")" = 1
  done
  "$operations" status | jq -e --arg path "$path" '.selected==$path and .attempts==[] and .outstanding==[]'
  rm "$fixture/fleet"
)
# A checkout reset can undo an allocation after its first write. Keep
# the interrupted generation available for explicit recovery.
(
  git clone -q . "$fixture/reset"
  cd "$fixture/reset"
  git -c protocol.file.allow=always submodule update --init
  "$cli" adopt
  "$cli" deploy --publish-only
  git commit -qam 'Save the original reservations.' --allow-empty
  echo '{one = {uid=2142;userName="one";virtualHosts=[];};}' >extra.nix
  "$cli" deploy --prepare-only >"$fixture/initial-preparation"
  id=$(awk '/^Prepared / {print $2}' "$fixture/initial-preparation")
  echo '{two = {uid=2143;userName="two";virtualHosts=["two.test"];};}' >extra.nix
  touch "$fixture/interrupt"
  reject deploy --publish-only
  rm "$fixture/interrupt"
  jq -e '.two.uid==2143' state.json
  echo '"retry"' >value.nix
  touch "$fixture/reset-on-retry"
  reject deploy --publish-only
  rm "$fixture/reset-on-retry"
  grep -F 'concurrent edit to state.json' "$fixture/log"
  reject deploy --generation "$id" --node a
  grep -F 'UID 2143' "$fixture/log"
  reject deploy --publish-only
  grep -F 'UID 2143' "$fixture/log"
  jq -e 'has("two")|not' state.json
  "$cli" recover --confirm
  jq -e '.two.uid==2143' state.json
  cp state.json "$fixture/written"
  git restore --source=HEAD --staged --worktree .
  echo '{three = {uid=2143;userName="three";virtualHosts=["two.test"];};}' >extra.nix
  reject deploy --publish-only
  grep -F 'UID 2143' "$fixture/log"
  cp "$fixture/written" state.json
  echo '{}' >extra.nix
  "$cli" deploy --publish-only
  jq -e '.two.uid==2143 and .two.virtualHosts==["two.test"]' "$selected/state.json"
  test ! -e .hostenv-provider/reservations.json
)

# Check numbered links even when an earlier generation is selected.
(
  git clone -q . "$fixture/links"
  cd "$fixture/links"
  git -c protocol.file.allow=always submodule update --init
  "$cli" adopt
  original=$(readlink -f "$selected")
  cp state.json "$fixture/start"
  rm "$selected"
  reject deploy --dry-run
  test ! -L "$selected"
  "$cli" repair
  test "$(readlink -f "$selected")" = "$original"
  rm "$selected-1-link"
  reject repair
  grep -F "provider-plan-1-link" "$fixture/log"
  # The missing numbered link was the only record of the store path.
  nix-store --add-root "$PWD/$selected-1-link" --indirect -r "$original"
  "$cli" repair
  test "$(readlink -f "$selected")" = "$original"
  echo '{one = {uid=2112;userName="one";virtualHosts=["reserved.example.test"];};}' >extra.nix
  "$cli" deploy --publish-only
  middle=$(readlink -f "$selected")
  echo '"third"' >value.nix
  "$cli" deploy --publish-only
  latest=$(readlink -f "$selected")
  # Simulate an existing profile rolled back before restores created new generations.
  "$REAL_ENV" --profile "$PWD/$selected" --switch-generation 1

  cp "$fixture/start" state.json
  echo '{two = {uid=2112;userName="two";virtualHosts=["reserved.example.test"];};}' >extra.nix
  mkdir "$fixture/incomplete"
  cp -r "$latest/generated" "$fixture/incomplete"
  for broken in "$fixture/missing" "$fixture/incomplete"; do
    ln -sfn "$broken" "$selected-3-link"
    reject deploy --publish-only
    grep -F 'provider-plan-3-link' "$fixture/log"
    grep -F "$middle" "$fixture/log"
    reject repair --remove 3 --confirm
    test "$(readlink -f "$selected")" = "$original"
    cmp "$fixture/start" state.json
  done
  ln -sfn "$latest" "$selected-3-link"
  reject deploy --publish-only
  grep -F 'UID 2112' "$fixture/log"
  cp "$latest/state.json" state.json
  ln -sfn "$fixture/missing" "$selected-2-link"
  "$cli" repair --remove 2
  test -L "$selected-2-link"
  reject repair --remove 1 --confirm
  "$cli" repair --remove 2 --confirm
  test ! -L "$selected-2-link"
  test "$(readlink -f "$selected")" = "$original"
)
# Publication can finish before the first deployment result exists.
(
  git clone -q . "$fixture/pending-link"
  cd "$fixture/pending-link"
  git -c protocol.file.allow=always submodule update --init
  "$cli" adopt
  echo '"pending work"' >value.nix
  touch "$fixture/after-switch"
  reject deploy --environment first
  rm "$fixture/after-switch"
  "$operations" status >"$fixture/pending-status"
  pending=$(readlink -f "$selected")
  echo '"subsequent plan"' >value.nix
  "$cli" deploy --publish-only
  rm "$selected-2-link"
  nix-store --delete "$pending"
  ln -s "$pending" "$selected-2-link"
  "$cli" repair --remove 2 --confirm
  test ! -L "$selected-2-link"
  "$operations" status | jq -e '.outstanding==[] and .attempts==[]'
)
# Review a replacement selection using the matching reservation backup.
(
  git clone -q . "$fixture/lost-selection"
  cd "$fixture/lost-selection"
  git -c protocol.file.allow=always submodule update --init
  "$cli" adopt
  cp state.json "$fixture/older"
  echo '"lost selected path"' >value.nix
  echo '{one = {uid=2112;userName="one";virtualHosts=["reserved.example.test"];};}' >extra.nix
  HOSTENV_PROVIDER_BACKUP="$fixture/reserve-backup" "$cli" deploy --publish-only
  lost=$(readlink -f "$selected")
  rm "$selected-2-link"
  nix-store --delete "$lost"
  ln -s "$lost" "$selected-2-link"
  cp "$fixture/older" state.json
  reject deploy --publish-only
  grep -F 'Available generation 1' "$fixture/log"
  reject recover --confirm
  grep -F "$lost" "$fixture/log"
  export HOSTENV_PROVIDER_BACKUP="$fixture/reserve-backup"
  manifest="$HOSTENV_PROVIDER_BACKUP/${lost##*/}/generation.json"
  cp "$manifest" "$fixture/manifest"
  jq '.[1]="different-generation"' "$fixture/manifest" >"$manifest"
  reject recover --confirm
  cp "$fixture/manifest" "$manifest"
  "$cli" recover
  cmp state.json "$fixture/older"
  test "$(readlink "$selected")" = provider-plan-2-link
  test ! -e "$selected"
  echo '"reviewed replacement"' >value.nix
  "$cli" recover --confirm
  test "$(readlink "$selected")" = provider-plan-3-link
  jq -e '.one.uid==2112 and .one.virtualHosts==["reserved.example.test"]' state.json
  cmp state.json "$selected/state.json"
  "$cli" deploy --publish-only
)
# A source edit can affect the deployment while every generated record
# stays byte-identical. Include submodules in both directions of the diff.
(
  git clone -q . "$fixture/sources"
  cd "$fixture/sources"
  git -c protocol.file.allow=always submodule update --init
  echo '"original module"' >node.nix
  git add node.nix
  "$cli" adopt
  "$cli" deploy --publish-only
  initial=$(readlink -f "$selected")
  echo '"new module"' >node.nix
  "$cli" deploy --dry-run >"$fixture/source-preview"
  grep -F 'node.nix' "$fixture/source-preview"
  grep -F 'new module' "$fixture/source-preview"
  "$cli" deploy --publish-only
  second=$(readlink -f "$selected")
  cmp "$initial/generated/plan.json" "$second/generated/plan.json"
  # Only the tracked submodule file changes in the next generation.
  echo '"independent setting"' >module/setting.nix
  git -C module add setting.nix
  "$cli" deploy --prepare-only >"$fixture/source-prepare"
  grep -F 'module/setting.nix' "$fixture/source-prepare"
  "$cli" deploy --publish-only
  cmp "$second/generated/plan.json" "$selected/generated/plan.json"
  "$cli" restore 1 --dry-run >"$fixture/log"
  grep -F 'node.nix' "$fixture/log"
  grep -F 'module/setting.nix' "$fixture/log"
  reject restore 42 --confirm
  grep -F 'generation 42' "$fixture/log"
  if grep -E '^(-{3}|diff --git)' "$fixture/log"; then fail "Compared a missing generation"; fi
  cp state.json "$fixture/pre-restore"
  touch "$fixture/after-switch"
  reject restore 1 --confirm
  rm "$fixture/after-switch"
  grep -F 'Fixture lost the profile switch reply' "$fixture/log"
  test "$(readlink -f "$selected")" = "$initial"
  "$operations" status >"$fixture/recovered"
  "$operations" status | jq -e --arg path "$initial" '.selected==$path and .outstanding==[]'
  cmp state.json "$fixture/pre-restore"
  test ! -e .hostenv-provider/publication.json
)
# A hosted deployment may fail before the managed checkout advances.
(
  git clone -q . "$fixture/pending-checkout"
  cd "$fixture/pending-checkout"
  git -c protocol.file.allow=always submodule update --init
  export HOSTENV_TEST_EVENTS="$fixture/$(basename "$PWD").events"
  "$operations" bind
  base=$(git rev-parse HEAD)
  git worktree add -q --detach "$fixture/incoming" HEAD
  (
    cd "$fixture/incoming"
    git -c protocol.file.allow=always submodule update --init
    "$cli" adopt
    echo '"verify"' >value.nix
    echo '{incoming = {uid=2444;userName="incoming";virtualHosts=["added.test"];};}' >extra.nix
    "$cli" deploy --publish-only
    git commit -qam 'Reserve an account on the provider branch.'
  )
  incoming=$(git -C "$fixture/incoming" rev-parse HEAD)
  touch "$fixture/fleet"
  "$operations" fleet-failure "$fixture/incoming"
  rm "$fixture/fleet"
  git worktree remove --force "$fixture/incoming"
  test "$(git rev-parse HEAD)" = "$base"
  jq -e 'has("incoming")|not' state.json
  "$operations" status | jq -e --arg commit "$incoming" '.providerCommit==$commit and
    .reservations.incoming.uid==2444 and .outstanding==[["a","first"]] and
    any(.attempts[]; .target=="first" and .verification.tag=="ChecksFailed")'
  git merge -q --ff-only "$incoming"
  git restore --source="$base" -- state.json
  if "$operations" status >"$fixture/lost" 2>&1; then fail 'A reservation reset was accepted'; fi
  grep -F 'UID 2444' "$fixture/lost"
)
# A fetched plan cannot be its own baseline, before or after selection.
for selection in initial selected; do
  (
    repo="$fixture/removal-$selection"
    git clone -q . "$repo"
    cd "$repo"
    git -c protocol.file.allow=always submodule update --init
    "$operations" bind
    test "$(readlink "$selected")" = provider-plan-1-link
    cmp generated/plan.json "$selected/generated/plan.json"
    if [[ $selection == selected ]]; then "$operations" publish; fi
    before=$(readlink -f "$selected")
    echo '"omit"' >value.nix
    jq 'del(.nodes.a, .environments.first)' generated/plan.json >tmp
    mv tmp generated/plan.json
    git commit -qam 'Fetch a plan that omits the assigned server.'
    if "$operations" publish >"$fixture/refused" 2>&1; then fail 'Accepted removal of an assigned server'; fi
    grep -F 'first@a' "$fixture/refused"
    test "$(readlink -f "$selected")" = "$before"
    test ! -e .hostenv-provider/results
  )
done

(
  git clone -q . "$fixture/restore"
  cd "$fixture/restore"
  git -c protocol.file.allow=always submodule update --init
  "$cli" adopt
  for i in {2..10}; do
    echo "\"revision $i\"" >value.nix
    "$cli" deploy --publish-only
  done
  echo '"revision 11"' >value.nix
  "$cli" deploy --environment first
  test "$(readlink "$selected")" = provider-plan-11-link
  cp "$fixture/calls" "$fixture/confirmed"
  echo '{reserved = {uid=10042;userName="reserved";virtualHosts=["taken.test"];};}' >extra.nix
  echo '"moved"' >value.nix
  "$cli" deploy --publish-only
  test "$(readlink "$selected")" = provider-plan-12-link
  jq -cSj '.retiredLater={userName:"retiredLater",uid:2112,virtualHosts:["later.test"]}' state.json >tmp
  mv tmp state.json
  cp state.json "$fixture/latest"
  git diff --cached >"$fixture/index"
  "$cli" restore 11 </dev/null >"$fixture/log"
  grep -F 'later.test' "$fixture/log"
  test "$(readlink "$selected")" = provider-plan-12-link
  touch "$fixture/edit-reservations"
  reject restore 11 --confirm
  rm "$fixture/edit-reservations"
  grep -F 'changed during planning' "$fixture/log"
  test "$(readlink "$selected")" = provider-plan-12-link
  { cat "$fixture/latest"; echo; } | cmp - state.json
  # Unattended restoration uses reservations added since the preview.
  jq -cSj '.retiredLater.virtualHosts+=["since-preview.test"]' "$fixture/latest" >state.json
  cp state.json "$fixture/latest"
  touch "$fixture/after-switch"
  reject restore 11 --confirm
  rm "$fixture/after-switch"
  grep -F 'Fixture lost the profile switch reply' "$fixture/log"
  "$cli" restore 11 --confirm
  test "$(readlink "$selected")" = provider-plan-13-link
  test ! -e "$selected-14-link"
  git diff --cached | cmp - "$fixture/index"
  cmp state.json "$fixture/latest"
  cmp state.json "$selected/state.json"
  jq -e '.retiredLater.virtualHosts | index("since-preview.test") != null' "$selected/state.json"
  diff -r --exclude=state.json "$selected-11-link/" "$selected/"
  jq -e 'has("reserved")|not' "$selected-11-link/state.json"
  jq -e '.reserved.uid==10042 and (has("retiredLater")|not)' "$selected-12-link/state.json"
  cp "$selected-11-link/state.json" state.json
  reject deploy --publish-only
  grep -E 'UID (10042|2112)' "$fixture/log"
  grep -F recover "$fixture/log"
  cmp "$selected-11-link/state.json" state.json
  cp "$fixture/latest" state.json
  cmp "$fixture/confirmed" "$fixture/calls"
  restored=$(basename "$(readlink -f "$selected")")
  for uid in 10042 2112; do
    RETIRING_ACCOUNT=other:x:$uid:x reject deploy --generation "$restored" --node a
    grep -F "UID $uid" "$fixture/log"
  done
  cmp "$fixture/confirmed" "$fixture/calls"
  git diff HEAD > "$fixture/before-review"
  cp -a .hostenv-provider "$fixture/records"
  "$cli" deploy --dry-run >"$fixture/dry"
  diff -r --no-dereference "$fixture/records" .hostenv-provider
  "$cli" deploy --prepare-only >"$fixture/proposed"
  for output in dry proposed; do
    sed '/Changes to working files/,$d' "$fixture/$output" > "$fixture/comparison"
    for value in '"a"' '"b"' '"revision 11"' '"moved"'; do grep -F "$value" "$fixture/comparison"; done
    if sed -n '/Changes to working files/,$p' "$fixture/$output" | grep -F '(proposed)'; then fail "Unexpected checkout rewrite"; fi
  done
  git diff HEAD | cmp - "$fixture/before-review"
  generation=$(awk '/^Prepared / {print $2}' "$fixture/proposed")
  git switch -qc changed
  reject deploy --generation "$generation"
  grep 'branch or revision' "$fixture/log"
  git switch -q main
  jq '.unrelated={uid:2143,virtualHosts:["unrelated.test"]}' "$fixture/latest" >state.json
  reject deploy --generation "$generation"
  grep 'state.json' "$fixture/log"
  jq -e '.unrelated.uid==2143 and .unrelated.virtualHosts==["unrelated.test"]' state.json
  cp "$fixture/latest" state.json
  # Revision 10 differs from both the selection and the saved proposal.
  "$cli" restore 10 --confirm
  reject deploy --generation "$generation"
  grep 'selected generation' "$fixture/log"
  # Restoring 12 with the latest reservations publishes the very same
  # inputs as the proposal. The profile now protects that store path.
  "$cli" restore 12 --confirm
  test "$(basename "$(readlink -f "$selected")")" = "$generation"
  test ! -e ".hostenv-provider/prepared/$generation"
  "$cli" restore 11 --confirm
  echo '{newcomer = {uid=10042;userName="newcomer";virtualHosts=[];};}' >extra.nix
  reject deploy --publish-only
  grep 'UID 10042 claimed by newcomer and reserved' "$fixture/log"
  echo '{newcomer = {uid=10043;userName="newcomer";virtualHosts=["taken.test"];};}' >extra.nix
  reject deploy --publish-only
  grep 'hostname taken.test claimed by newcomer and reserved' "$fixture/log"
  echo '{newcomer = {uid=10043;userName="newcomer";virtualHosts=["free.test"];};}' >extra.nix
  "$cli" deploy --publish-only
  jq -e '.reserved.uid==10042 and .newcomer.uid==10043 and .newcomer.virtualHosts==["free.test"]' state.json
  cmp "$fixture/confirmed" "$fixture/calls"
)

# The service may not restore itself to a different server.
(
  git clone -q . "$fixture/hosted-restore"
  cd "$fixture/hosted-restore"
  git -c protocol.file.allow=always submodule update --init
  "$operations" bind
  for location in moved-service running; do
    echo "\"$location\"" >value.nix
    jq --arg mode "$location" '.environments.first |= (.release=$mode | .node=(if $mode=="running" then "a" else "b" end) |
      .providerServiceRepository={url:"https://git.example.test/provider",branch:"main"})' generated/plan.json >tmp
    mv tmp generated/plan.json
    git commit -qam 'Publish the reviewed service placement.'
    "$operations" publish
  done
  if "$operations" restore 2 >"$fixture/handoff" 2>&1; then fail 'Moved a running service without a handoff'; fi
  grep handoff "$fixture/handoff"
  test "$(readlink "$selected")" = provider-plan-3-link
)

# Stop a real process after deploy-rs reports success, as the health
# check starts. A new process must check the installed profile first.
(
  git clone -q . "$fixture/partial"
  cd "$fixture/partial"
  git -c protocol.file.allow=always submodule update --init
  "$cli" adopt
  "$cli" deploy --publish-only
  test ! -e .hostenv-provider/results
  touch "$fixture/fleet"
  "$cli" deploy --node a
  confirmed=$(readlink -f "$selected")
  "$operations" status | jq -e '.outstanding==[] and .attempts==[]'

  echo '"verify"' >value.nix
  touch "$fixture/suspend"
  "$cli" deploy --environment first >"$fixture/check" 2>&1 &
  process=$!
  for ((i=0; i<200; i++)); do
    [[ ! -e "$fixture/verifying" ]] || break
    sleep .1
  done
  if [[ ! -e "$fixture/verifying" ]]; then cat "$fixture/check"; fail 'The health check did not start'; fi
  kill -KILL "$process"
  wait "$process" || test "$?" -eq 137
  rm "$fixture/suspend"
  "$operations" status | jq -e '.outstanding==[] and .attempts==[]'
  touch "$fixture/installed" "$fixture/healthy"
  cp "$fixture/calls" "$fixture/no-reactivation"
  "$cli" deploy --environment first
  test "$(wc -l <"$fixture/calls")" -eq "$(($(wc -l <"$fixture/no-reactivation")+1))"
  "$operations" status | jq -e '.outstanding==[]'
  rm "$fixture/installed" "$fixture/healthy"
  reject deploy --environment first
  echo '"retiring"' >value.nix
  "$cli" deploy --publish-only
  echo '"omit"' >value.nix
  RETIRING_ACCOUNT=first:x:2000:x reject deploy --publish-only
  grep -F first "$fixture/log"
  echo '"retiring"' >value.nix
  "$cli" deploy
  test ! -e .hostenv-provider/results/a.first.json
  test ! -e .hostenv-provider/retired
  echo '"omit"' >value.nix
  "$cli" deploy --publish-only
  jq -e '.nodes | keys==["b"]' "$selected/generated/plan.json"
  rm "$fixture/fleet"

  saved=$(readlink -f "$selected")
  rm "$selected"
  "$cli" deploy --publish-only
  test "$(readlink -f "$selected")" = "$saved"
  rm "$selected"
  "$cli" recover --confirm
  "$operations" status | jq -e --arg selected "$(readlink -f "$selected")" '.selected==$selected and .outstanding==[]'
  cmp generated/plan.json "$selected/generated/plan.json"
  "$cli" deploy --publish-only
  jq -e '.nodes | keys==["b"]' "$selected/generated/plan.json"
  test ! -e .hostenv-provider/results
)

# After a lost switch reply, the operator can repeat the local command.
(
  git clone -q . "$fixture/unstarted"
  cd "$fixture/unstarted"
  git -c protocol.file.allow=always submodule update --init
  jq 'del(.environments.first)' generated/plan.json >tmp
  mv tmp generated/plan.json
  "$cli" adopt
  echo '"retiring"' >value.nix
  touch "$fixture/fleet" "$fixture/after-switch"
  reject deploy --node a
  grep -F 'Fixture lost the profile switch reply' "$fixture/log"
  rm "$fixture/after-switch"
  before=$(readlink -f "$selected")
  "$operations" status | jq -e '.outstanding==[] and .attempts==[]'
  test "$(readlink -f "$selected")" = "$before"
  echo '"retiring"' >value.nix
  "$cli" deploy --node a
  echo '"omit"' >value.nix
  "$cli" deploy --publish-only
  rm "$fixture/fleet"
)

# Reopen a hosted request that lost the reply to the profile switch.
# A later publication and a deployment on b must leave a.system pending.
(
  git clone -q . "$fixture/hosted-restart"
  cd "$fixture/hosted-restart"
  git -c protocol.file.allow=always submodule update --init
  echo '"retiring"' >value.nix
  jq 'del(.environments.first) | .nodeStatus.a="retiring"' generated/plan.json >tmp
  mv tmp generated/plan.json
  git commit -qam 'Retire the empty server.'
  export HOSTENV_TEST_EVENTS="$fixture/$(basename "$PWD").events"
  "$operations" bind
  touch "$fixture/fleet" "$fixture/after-switch"
  if "$operations" hosted-server a >"$fixture/interrupted" 2>&1; then fail 'Expected an interrupted hosted deployment'; fi
  grep -F 'Fixture lost the profile switch reply' "$fixture/interrupted" || { cat "$fixture/interrupted"; exit 1; }
  rm "$fixture/after-switch"
  before=$(readlink -f "$selected")
  "$operations" status >"$fixture/reopened"
  "$operations" status | jq -e --arg path "$before" '.selected==$path and .attempts[0].pending and .outstanding==[["a","system"]]'
  echo '# updated module' >node.nix
  git add node.nix
  git commit -qm 'Update a server module.'
  "$operations" publish
  test "$(readlink -f "$selected")" != "$before"
  "$operations" hosted-profile second b
  "$operations" status | jq -e '.outstanding==[["a","system"]] and [.attempts[]|select(.pending==false).target]==["second"]'
  echo '"omit"' >value.nix
  jq 'del(.nodes.a) | .nodeStatus.a="active"' generated/plan.json >tmp
  mv tmp generated/plan.json
  jq '.first.virtualHosts += ["first.hosting.test"]' state.json >tmp
  mv tmp state.json
  git commit -qam 'Remove the retired server.'
  HOSTENV_TEST_EVENTS="$fixture/no-history" "$operations" hold-outstanding a
  if "$operations" publish >"$fixture/refused" 2>&1; then fail 'Removed a server awaiting deployment'; fi
  grep -F 'outstanding deployment of system' "$fixture/refused" || { cat "$fixture/refused"; exit 1; }
  git revert --no-edit HEAD
  "$operations" hosted-server a
  "$operations" status | jq -e '.outstanding==[]'
  git revert --no-edit HEAD
  touch "$fixture/dns-ready"
  "$operations" publish
  jq -se 'any(.[]; .tag=="RetiredDnsRecord" and .contents==["first.hosting.test","a.hosting.test"])' "$HOSTENV_TEST_EVENTS"
  jq -e '.nodes | keys==["b"]' "$selected/generated/plan.json"
  rm "$fixture/fleet" "$fixture/dns-ready"
)

# The hosted caller receives both the health result and the later failure.
for change in dns migration; do
  (
    git clone -q . "$fixture/hosted-$change"
    cd "$fixture/hosted-$change"
    git -c protocol.file.allow=always submodule update --init
    export HOSTENV_TEST_EVENTS="$fixture/$(basename "$PWD").events"
    "$operations" bind
    touch "$fixture/fleet" "$fixture/healthy"
    if [[ $change == dns ]]; then "$operations" hosted-server a; fi
    previous=$(readlink -f "$selected")
    printf '"%s"\n' "$change" >value.nix
    jq --arg mode "$change" '.environments.first |= (
      .release=$mode | .deploymentVerification.checks=[{request:{virtualHost:"first.hosting.test"}}] |
      if $mode=="dns" then .virtualHosts={"first.hosting.test":{}}
      else .node="b" | .migrations=["demo-migrate"] end)' generated/plan.json >tmp
    mv tmp generated/plan.json
    git commit -qam 'Update the application and its checks.'
    if [[ $change == dns ]]; then
      "$operations" finalisation-failure a 'domain setup could not finish'
      "$operations" status | jq -e --arg old "$previous" '
        any(.outstanding[]; .==["a","first"]) and
        any(.attempts[]; .node=="a" and .target=="first" and .verification.tag=="ChecksPassed" and .confirmed==$old)'
      jq -se 'any(.[]; .tag=="TargetFailed" and .contents[1].contents[0]=="Dns")' "$HOSTENV_TEST_EVENTS"
      "$operations" hosted-profile first a
      "$operations" status | jq -e --arg old "$previous" '
        any(.attempts[]; .target=="first" and .pending and .confirmed==$old)'
      jq -se 'last.tag=="ApplicationVerified"' "$HOSTENV_TEST_EVENTS"
      touch "$fixture/dns-ready"
      "$operations" hosted-fleet
      rm "$fixture/dns-ready"
      "$operations" status | jq -e '.outstanding==[]'
    else
      touch "$fixture/migrating"
      rm "$fixture/healthy"
      echo 1111111111111111 >"$fixture/snapshot"
      "$operations" hosted-migration-failure 'fixture failure'
      cmp "$fixture/snapshot" "$fixture/consumed"
      test ! -e "$fixture/cleaned"
      touch "$fixture/healthy"
      for receipt in missing stale; do
        BAD_RECEIPT=$receipt "$operations" hosted-migration-failure 'Could not confirm demo-migrate'
        test ! -e "$fixture/cleaned"
      done
      echo 4444444444444444 >"$fixture/snapshot"
      FAIL_ACCEPTANCE=1 "$operations" finalisation-failure b 'Cannot acknowledge migration'
      "$operations" status | jq -e 'any(.outstanding[]; .==["b","first"]) and
        any(.attempts[]; .node=="b" and .target=="first" and .verification.tag=="ChecksPassed" and .confirmed==null)'
      cmp "$fixture/snapshot" "$fixture/consumed"
      jq -se 'any(.[]; .tag=="TargetFailed" and .contents[1].contents[0]=="Migration")' "$HOSTENV_TEST_EVENTS"
      test ! -e "$fixture/cleaned"
      "$operations" hosted-profile first b
      "$operations" status | jq -e 'any(.attempts[]; .node=="b" and .target=="first" and .pending and .confirmed==null)'
      jq -se 'last.tag=="ApplicationVerified"' "$HOSTENV_TEST_EVENTS"
      echo 5555555555555555 >"$fixture/snapshot"
      "$operations" hosted-fleet
      cmp "$fixture/snapshot" "$fixture/consumed"
      test -e "$fixture/cleaned"
      jq -se 'any(.[]; .tag=="MigrationCompleted")' "$HOSTENV_TEST_EVENTS"
      "$operations" status | jq -e '.outstanding==[]'
      rm "$fixture/migrating" "$fixture/installed" "$fixture/cleaned"
      # Replay the case where the source was retired before a crash, but
      # the destination still has the marker for the accepted migration.
      prior=$(wc -l <"$HOSTENV_TEST_EVENTS")
      MARKER_UID=2000 MARKER_SOURCE=a "$operations" hosted-fleet
      tail -n "+$((prior+1))" "$HOSTENV_TEST_EVENTS" | jq -se '
        any(.[]; .tag=="MigrationCompleted" and .contents==[{"serverName":"b","profileName":"first"},"a"])'
    fi
    rm "$fixture/fleet" "$fixture/healthy"
  )
done

# Generation 1 predates a retired account on a server it would remove.
(
  git clone -q . "$fixture/restore-retirement"
  cd "$fixture/restore-retirement"
  git -c protocol.file.allow=always submodule update --init
  git rm -q generated/plan.json
  "$cli" adopt
  echo '"omit"' >value.nix
  "$cli" deploy --publish-only
  earlier=$(readlink -f "$selected")
  echo '"retiring"' >value.nix
  echo '{later = {uid=2100;userName="later";virtualHosts=[];};}' >extra.nix
  "$cli" deploy --publish-only
  current=$(readlink -f "$selected")
  cp state.json "$fixture/latest"
  echo '"omit"' >value.nix
  export RETIRING_ACCOUNT=later:x:2100:x
  reject deploy --publish-only
  grep -F 'later' "$fixture/log"
  reject restore 1 --confirm
  grep -F 'runtime state: later' "$fixture/log"
  test "$(readlink -f "$selected")" = "$current"
  cmp "$fixture/latest" state.json
  RETIRING_ACCOUNT=other:x:2100:x reject restore 1 --confirm
  grep -F 'reserved UID 2100 owned by other' "$fixture/log"
  unset RETIRING_ACCOUNT
  touch "$fixture/fleet"
  "$cli" restore 1 --confirm
  cmp "$earlier/generated/plan.json" "$selected/generated/plan.json"
  cmp state.json "$selected/state.json"
  cmp "$fixture/latest" state.json
  rm "$fixture/fleet"
)

# Both workstations start from the same commit with no local records.
# Trace the quiet library runner separately from the CLI.
(
  touch "$fixture/fleet" "$fixture/healthy"
  for client in one two memory hosted; do
    git clone -q . "$fixture/$client"
    (
      cd "$fixture/$client"
      export XDG_STATE_HOME="$fixture/xdg-$client"
      git -c protocol.file.allow=always submodule update --init
      trace=()
      if command -v strace >/dev/null; then
        trace=(strace -f -qq -A -e trace=%file,connect -o "$fixture/$client.trace")
      fi
      : >"$fixture/calls"
      if [[ $client == hosted ]]; then
        "$operations" bind
        "$operations" hosted-profile first a
        "$operations" hosted-server a
        "$operations" hosted-fleet
      elif [[ $client == memory ]]; then
        echo '"verify"' >value.nix
        "${trace[@]}" "$operations" in-memory >"$fixture/quiet" 2>&1
        test ! -s "$fixture/quiet"
      else
        "${trace[@]}" "$cli" deploy --environment first
        "${trace[@]}" "$cli" deploy --node a
        "${trace[@]}" "$cli" deploy
        "${trace[@]}" "$operations" status | jq -e '.attempts==[] and .outstanding==[]'
      fi
      if [[ -s $fixture/$client.trace ]]; then
        if grep -E '(identity|installation|reservations|selected|initial-plan)\.json|/\.hostenv-provider/(results|retired)/|\.s\.PGSQL' "$fixture/$client.trace"; then
          fail "$client consulted local deployment records or PostgreSQL"
        fi
      fi
      if [[ $client != memory ]]; then
        sed 's/.*#//' "$fixture/calls" >"$fixture/$client.targets"
        cmp "$fixture/one.targets" "$fixture/$client.targets"
        echo '"moved"' >value.nix
        if [[ $client == hosted ]]; then
          jq '.environments.first |= (.node="b"|.release="moved")' generated/plan.json >tmp
          mv tmp generated/plan.json
          git commit -qam 'Move first to b.'
          if "$operations" hosted-server b >"$fixture/log" 2>&1; then fail 'Hosted move only deployed b'; fi
        else
          reject deploy --node b
        fi
        grep -o 'Moving or removing an environment needs a fleet deployment[^"]*' "$fixture/log" | cut -d. -f1 >"$fixture/$client.reason"
        cmp "$fixture/one.reason" "$fixture/$client.reason"
        sed 's/.*#//' "$fixture/calls" | cmp - "$fixture/one.targets"
      fi
    )
  done
  rm "$fixture/fleet" "$fixture/healthy"
)

# A published plan can omit an account that is still running. Check the
# whole request before stopping services or deploying even the first server.
(
  git clone -q . "$fixture/published-removal"
  cd "$fixture/published-removal"
  git -c protocol.file.allow=always submodule update --init
  "$cli" adopt
  touch "$fixture/fleet"
  export RETIRING_ACCOUNT=first:x:2000:x
  : >"$fixture/calls"
  : >"$fixture/retry-events"
  echo '"removed"' >value.nix
  reject deploy --node a
  grep -F 'fleet deployment' "$fixture/log"
  "$cli" deploy --publish-only
  reject deploy --node a
  grep -F 'first on a' "$fixture/log"
  grep -F 'fleet deployment' "$fixture/log"
  reject deploy --generation "$(basename "$(readlink -f "$selected")")" --node b
  grep -F 'fleet deployment' "$fixture/log"
  FAIL_APPLICATION_INSPECTION=1 reject deploy
  grep -F 'Application inspection failed' "$fixture/log"
  test ! -s "$fixture/calls"
  if grep -Fxq stop "$fixture/retry-events"; then fail 'Stopped first before checking its installed profile'; fi
  "$cli" deploy
  grep -Fx stop "$fixture/retry-events"
  grep -F '#"a"."system"' "$fixture/calls"
  unset RETIRING_ACCOUNT
  "$cli" deploy --node a
  rm "$fixture/fleet" "$fixture/retry-events"
)
(
  git clone -q . "$fixture/published-move"
  cd "$fixture/published-move"
  git -c protocol.file.allow=always submodule update --init
  touch "$fixture/fleet"
  "$cli" adopt
  echo '"moved"' >value.nix
  "$cli" deploy --publish-only
  : >"$fixture/calls"
  before=$(readlink -f "$selected")
  RETIRING_ACCOUNT=first:x:2000:x reject deploy --dry-run --node b --skip-migrations first
  grep -F 'fleet deployment' "$fixture/log"
  MARKER_UID=2000 MARKER_SOURCE=a reject deploy --dry-run --node a
  grep -F 'unfinished migration' "$fixture/log"
  test "$(readlink -f "$selected")" = "$before"
  test ! -s "$fixture/calls"
  RETIRING_ACCOUNT=first:x:2000:x reject deploy --node b --skip-migrations first
  grep -F 'fleet deployment' "$fixture/log"
  MARKER_UID=2000 MARKER_SOURCE=a reject deploy --node a
  grep -F 'fleet deployment' "$fixture/log"
  test ! -s "$fixture/calls"
  rm "$fixture/fleet"
)
(
  git clone -q . "$fixture/service-removal"
  cd "$fixture/service-removal"
  git -c protocol.file.allow=always submodule update --init
  touch "$fixture/fleet"
  export HOSTENV_TEST_EVENTS="$fixture/service-removal.events"
  "$operations" bind
  echo '"removed"' >value.nix
  jq 'del(.environments.first)' generated/plan.json >tmp
  mv tmp generated/plan.json
  git commit -qam 'Remove first from the provider.'
  "$operations" publish
  : >"$fixture/calls"
  : >"$fixture/retry-events"
  RETIRING_ACCOUNT=first:x:2000:x "$operations" held-servers b a
  test ! -s "$fixture/calls"
  test ! -s "$fixture/retry-events"
  "$operations" hosted-server b
  grep -F '#"b"."system"' "$fixture/calls"
  rm "$fixture/fleet" "$fixture/retry-events"
)

# Check allocations made during preparation and ones added to the
# checkout after the generation was selected.
(
  git clone -q . "$fixture/current-reservations"
  cd "$fixture/current-reservations"
  git -c protocol.file.allow=always submodule update --init
  touch "$fixture/fleet"
  test ! -e "$selected"
  echo '{candidate = {uid=2349; userName="candidate"; virtualHosts=[];};}' >extra.nix
  "$cli" deploy --prepare-only >"$fixture/prepared-plan"
  cmp generated/plan.json "$selected/generated/plan.json"
  cmp state.json "$selected/state.json"
  git diff --cached --exit-code
  generation=$(awk '/^Prepared / {print $2}' "$fixture/prepared-plan")
  : >"$fixture/calls"
  : >"$fixture/retry-events"
  RETIRING_ACCOUNT=other:x:2349:x reject deploy --generation "$generation" --node a
  grep -F 'candidate expects UID 2349, which is owned by other' "$fixture/log"
  test ! -s "$fixture/calls"
  "$cli" deploy --generation "$generation" --node b
  saved=$(readlink -f "$selected")
  jq '.later={userName:"later",uid:2350,virtualHosts:[]}' state.json >tmp
  mv tmp state.json
  cp state.json "$fixture/current-state"
  : >"$fixture/calls"
  RETIRING_ACCOUNT=other:x:2350:x reject deploy --generation "$generation" --node a
  grep -F 'later expects UID 2350, which is owned by other' "$fixture/log"
  RETIRING_ACCOUNT=later:x:2351:x reject deploy --generation "$generation" --node a
  grep -F 'later observed=2351 expected=2350' "$fixture/log"
  test ! -s "$fixture/calls"
  RETIRING_ACCOUNT=later:x:2350:x reject deploy --generation "$generation" --node a
  grep -F 'later on a' "$fixture/log"
  test ! -s "$fixture/calls"
  RETIRING_ACCOUNT=later:x:2350:x "$cli" deploy --generation "$generation"
  if grep -Fxq stop "$fixture/retry-events"; then fail 'Stopped an account absent from the saved generation'; fi
  grep -F "path:$saved?dir=generated#\"a\".\"first\"" "$fixture/calls"
  test "$(readlink -f "$selected")" = "$saved"
  cmp state.json "$fixture/current-state"
  jq -es 'all(.[]; .candidate.uid==2349 and (has("later") | not))' "$saved/state.json"
  rm "$fixture/fleet" "$fixture/retry-events"
)

# Interrupt deploy-rs either side of the simulated remote effect. The new
# process must inspect the server even when the old process received no reply.
(
  git clone -q . "$fixture/interrupted-activation"
  cd "$fixture/interrupted-activation"
  git -c protocol.file.allow=always submodule update --init
  "$cli" deploy --publish-only
  for point in before after; do
    : >"$fixture/calls"
    status=0
    INTERRUPT_AT=$point "$cli" deploy --environment first || status=$?
    test "$status" = 137
    if [[ $point == before ]]; then test ! -s "$fixture/calls"; else test -s "$fixture/calls"; fi
    cp "$fixture/calls" "$fixture/at-interruption"
    FAIL_APPLICATION_INSPECTION=1 reject deploy --environment first
    grep -F 'Application inspection failed' "$fixture/log"
    cmp "$fixture/at-interruption" "$fixture/calls"
    "$cli" deploy --environment first
    test ! -e .hostenv-provider/results
    rm -f "$fixture/installed"
  done
  touch "$fixture/fleet" "$fixture/healthy"
  echo '"verify"' >value.nix
  "$cli" deploy --node a --remote-build >"$fixture/remote"
  grep -F 'Verification passed for a.first' "$fixture/remote"
  "$cli" deploy --node a --skip-verification >"$fixture/skipped"
  grep -F 'Skipped verification for a.first' "$fixture/skipped"
  grep -F 'No checks configured for a.system' "$fixture/skipped"
  rm "$fixture/fleet" "$fixture/healthy"
)

# A failed retry inspection must leave services running after rollback.
(
  git clone -q . "$fixture/system-retry"
  cd "$fixture/system-retry"
  git -c protocol.file.allow=always submodule update --init
  jq 'del(.environments.first)' generated/plan.json >tmp
  mv tmp generated/plan.json
  "$cli" adopt
  echo '"retiring"' >value.nix
  touch "$fixture/fleet"
  export FAIL_SYSTEM=1 RETIRING_ACCOUNT=first:x:2000:x
  reject deploy
  grep -Fx first "$fixture/retry-events"
  printf 'stop\nrollback\n' | cmp - <(tail -2 "$fixture/retry-events")
  : > "$fixture/retry-events"
  cp "$fixture/calls" "$fixture/before-retry"
  export FAIL_INSPECTION=1
  reject deploy
  grep -F 'System inspection failed' "$fixture/log"
  printf 'system\n' | cmp - "$fixture/retry-events"
  cmp "$fixture/before-retry" "$fixture/calls"
  rm "$fixture/fleet"
)

# Check an unfinished application before stopping a retiring account or activating the system.
(
  git clone -q . "$fixture/application-retry"
  cd "$fixture/application-retry"
  git -c protocol.file.allow=always submodule update --init
  "$cli" adopt
  echo '"verify"' >value.nix
  touch "$fixture/fleet"
  reject deploy --environment first
  grep -F "Verification failed for a.first" "$fixture/log"

  cp "$fixture/calls" "$fixture/before-retry"
  echo '{retiring = {uid=2100; userName="retiring"; virtualHosts=[];};}' >extra.nix
  export RETIRING_ACCOUNT=$'first:x:2000:x\nretiring:x:2100:x'
  : >"$fixture/retry-events"
  FAIL_APPLICATION_INSPECTION=1 reject deploy
  grep -F 'Application inspection failed' "$fixture/log"
  grep -Fx first "$fixture/retry-events"
  if grep -Fxq stop "$fixture/retry-events"; then fail 'Stopped the retiring account before inspecting first'; fi
  : > "$fixture/retry-events"
  cmp "$fixture/before-retry" "$fixture/calls"

  test ! -e .hostenv-provider/results/a.system.json

  # Both profiles must be inspected before the account can be stopped.
  touch "$fixture/healthy" "$fixture/installed"
  "$cli" deploy >"$fixture/retried"
  grep -Fx first "$fixture/retry-events"
  grep -Fx retiring "$fixture/retry-events"
  test "$(tail -1 "$fixture/retry-events")" = stop
  rm "$fixture/retry-events"
  grep -F "Verification passed for a.first" "$fixture/retried"
  rm "$fixture/fleet" "$fixture/healthy" "$fixture/installed"
)

# A retry must process a new snapshot even if the installed output matches.
(
  git clone -q . "$fixture/migration"
  cd "$fixture/migration"
  git -c protocol.file.allow=always submodule update --init
  "$cli" adopt
  echo '"migration"' >value.nix
  touch "$fixture/migrating"
  echo 1111111111111111 > "$fixture/snapshot"
  reject deploy
  grep -F "Verification failed for b.first" "$fixture/log"
  cmp "$fixture/snapshot" "$fixture/consumed"
  test ! -e "$fixture/cleaned"
  echo 2222222222222222 > "$fixture/snapshot"
  touch "$fixture/healthy"
  for receipt in missing stale; do
    BAD_RECEIPT=$receipt reject deploy
    grep -F 'Could not confirm demo-migrate snapshot 2222222222222222' "$fixture/log"
    test ! -e "$fixture/cleaned"
  done
  FAIL_ACCEPTANCE=1 reject deploy
  grep -F 'passed for first (HTTP 200)' "$fixture/log"
  grep -F 'Cannot acknowledge migration' "$fixture/log"
  grep -F 'migration could not continue' "$fixture/log"
  grep -F "Migration failed" "$fixture/log"
  test ! -e "$fixture/cleaned"
  echo 3333333333333333 > "$fixture/snapshot"
  "$cli" deploy >"$fixture/migrated"
  grep -F "Confirmed b.first" "$fixture/migrated"
  cmp "$fixture/snapshot" "$fixture/consumed"
  test ! -e "$fixture/restore-plan"
  test -e "$fixture/cleaned"
  rm "$fixture/migrating" "$fixture/healthy" "$fixture/installed"
)

(
  git clone -q . "$fixture/inventory"
  cd "$fixture/inventory"
  git -c protocol.file.allow=always submodule update --init
  cp generated/plan.json "$fixture/valid"
  cp state.json "$fixture/reservations"
  cp "$fixture/ssh" "$fixture/ssh-before"
  cp "$fixture/dns" "$fixture/dns-before"
  for change in 'del(.nodes.a)' 'del(.environments.first.hostenv.hostname)' \
      '.environments.first.hostenv.hostname=" "' '.environments.first.uid=0' \
      '.environments.first.hostenv.userName="other"' '.nodeConnections.a.sshOpts=5'; do
    jq "$change" "$fixture/valid" >generated/plan.json
    reject recover --confirm
    grep -F 'recovery plan' "$fixture/log"
    cmp "$fixture/ssh" "$fixture/ssh-before"
    cmp "$fixture/dns" "$fixture/dns-before"
    cmp "$fixture/reservations" state.json
  done
  cp "$fixture/valid" generated/plan.json
  touch "$fixture/denied"
  reject recover --confirm
  grep -F 'sudo denied inspection' "$fixture/log"
  rm "$fixture/denied"
  MARKER_UID=2001 reject recover --confirm
  grep -F 'disappeared during inspection' "$fixture/log"
  for pair in 2000:a 2050:a 2001:b 2001:unknown; do
    MARKER_UID=${pair%:*} MARKER_SOURCE=${pair#*:} reject recover --confirm
    grep -F 'disagrees with the recovery plan' "$fixture/log"
  done
  EMPTY_DESTINATION=1 MARKER_UID=2001 MARKER_SOURCE=a reject recover --confirm
  grep -F 'UID 2001 requires the account second on b' "$fixture/log"
  reject recover --unmanaged a=first --confirm
  grep -F 'marked --unmanaged a=first' "$fixture/log"
  test ! -e .hostenv-provider/installation.json
  cmp "$fixture/reservations" state.json
  MARKER_UID=2001 MARKER_SOURCE=a "$cli" recover --confirm
)
# Check the revisions chosen when the plan and both locks have been lost.
(
  git clone -q . "$fixture/missing-locks"
  cd "$fixture/missing-locks"
  git -c protocol.file.allow=always submodule update --init
  git init -qb main "$fixture/revisions"
  cp settings/flake.nix "$fixture/revisions/"
  git -C "$fixture/revisions" add .
  git -C "$fixture/revisions" commit -qm 'Publish the provider settings.'
  revision=$(git -C "$fixture/revisions" rev-parse HEAD)
  sed -i "s|path:./settings|git+file://$fixture/revisions|" flake.nix
  git rm -q generated/plan.json flake.lock generated/flake.lock
  "$cli" recover >"$fixture/recovery-preview"
  grep -F "$revision" "$fixture/recovery-preview"
  grep -F 'Proposed placement for first on a' "$fixture/recovery-preview"
  test ! -e flake.lock
  test ! -e generated/flake.lock
  "$cli" recover --confirm
  jq -e --arg rev "$revision" '.nodes.settings.locked.rev==$rev' flake.lock
  cmp flake.lock "$selected/flake.lock"
  cmp generated/flake.lock "$selected/generated/flake.lock"
)
git clone -q . "$fixture/no-records"
(
  cd "$fixture/no-records"
  git -c protocol.file.allow=always submodule update --init
  git rm -q generated/plan.json state.json
  touch "$fixture/dns-fail"
  reject recover --confirm
  grep 'DNS could not be checked' "$fixture/log"
  rm "$fixture/dns-fail"
  touch "$fixture/dns-old"
  reject recover --confirm
  grep 'lost' "$fixture/log"
  test ! -e state.json
  rm "$fixture/dns-old"
  FIRST_UID=2081 reject recover --confirm --unmanaged a=first --unmanaged b=first
  grep -F 'marked --unmanaged a=first' "$fixture/log"
  test ! -e state.json
  FIRST_UID=2081 "$cli" recover --confirm
  jq -e '.first.uid == 2081 and .second.uid == 2001' state.json
  jq -e '.environments.first.uid == 2081' "$selected/generated/plan.json"
  cmp state.json "$selected/state.json"
  "$cli" deploy --dry-run
)
# Recovery uses all surviving claims when allocating a new account.
(
  git clone -q . "$fixture/root-only"
  cd "$fixture/root-only"
  git -c protocol.file.allow=always submodule update --init
  git rm -q generated/plan.json
  echo '{"retired":{"uid":2050}}' >state.json
  sed -i '/environments = {second =/a\        newcomer = entry "newcomer" (if state ? retired then state.retired.uid + 1 else 2050) "b";' flake.nix
  "$cli" recover --confirm
  jq -e '.retired.uid==2050 and .newcomer.uid==2051' state.json
)
# Use uncommitted settings unique to this installation so no other
# installation can keep this store path alive during archive recovery.
echo '"archived local edit"' >value.nix
"$cli" deploy --publish-only
archive=$(readlink -f "$selected")
cache="file://$fixture/offsite?store=$fixture/store"
nix copy --to "$cache" "$archive"
# Leave the profile links in place for subsequent deployment tests.
link=$(readlink "$selected")
rm ".hostenv-provider/$link"
nix-store --delete "$archive"
test ! -e "$archive"
ln -s "$archive" ".hostenv-provider/$link"
reject deploy --publish-only
grep -F "$archive" "$fixture/log"
HOSTENV_PROVIDER_ARCHIVE="$cache" "$cli" repair
test "$(readlink -f "$selected")" = "$archive"
nix-store --verify-path "$archive"
nix-store --query --roots "$archive" | grep -F "$PWD/.hostenv-provider/$link -> $archive"
git init -q -b main "$fixture/registration"
(
  cd "$fixture/registration"
  export REAL_GIT
  REAL_GIT=$(command -v git)
  PATH="$fixture/import-retry/intercept:$PATH" reject recover --archive "$archive" --confirm
  grep -F 'state.json changed during recovery' "$fixture/log"
  jq -e '.other.uid==2112' state.json
  test -z "$(git ls-files)"
  test ! -e "$selected"
)
git init -q -b main "$fixture/replacement"
(
  cd "$fixture/replacement"
  touch "$fixture/unreachable"
  reject recover --archive "$archive" --confirm
  grep -F 'Server unavailable' "$fixture/log"
  rm "$fixture/unreachable"
  touch "$fixture/no-observations"
  reject recover --archive "$archive" --confirm
  grep -F 'No accounts were returned' "$fixture/log"
  rm "$fixture/no-observations"
  FIRST_UID=2081 reject recover --archive "$archive" --confirm
  grep -F 'differs from the saved reservation' "$fixture/log"
  test ! -e state.json
  touch "$fixture/unresolved"
  reject recover --archive "$archive" --confirm
  grep -F 'Ownership of a=unknown' "$fixture/log"
  rm "$fixture/unresolved"
  "$cli" recover --archive "$archive"
  test ! -e state.json
  for file in value.nix module/extra; do
    LATE_FILE="$PWD/$file" reject recover --archive "$archive" --confirm
    grep -F 'empty Git checkout' "$fixture/log"
    grep -Fx 'local work' "$file"
    test -z "$(git ls-files)"
    test ! -e state.json
    rm -rf -- value.nix module
  done
  echo '{"later":{"uid":2100,"virtualHosts":["reserved.test"]}}' >state.json
  touch "$fixture/after-switch"
  reject recover --archive "$archive" --confirm
  rm "$fixture/after-switch"
  grep -F 'Fixture lost the profile switch reply' "$fixture/log"
  "$operations" status >"$fixture/recovered-switch"
  "$operations" status | jq -e --arg path "$(readlink -f "$selected")" '.selected==$path and .reservations.later.uid==2100'
  test ! -e .hostenv-provider/publication.json
  test ! -e "$selected-2-link"
  jq -e '.later.uid==2100 and .later.virtualHosts==["reserved.test"]' state.json
  jq -e '.retired.uid == 2050 and .retired.virtualHosts==["retired.example.test"]' state.json
  cmp "$archive/value.nix" value.nix
  test "$(nix eval --raw "path:$archive?dir=generated#saved")" = "archived local edit"
  cmp "$archive/generated/flake.lock" generated/flake.lock
  cmp "$archive/generated/plan.json" "$selected/generated/plan.json"
  cmp state.json "$selected/state.json"
  git ls-files --error-unmatch value.nix module/value.nix state.json
  git diff --exit-code
  test -z "$(git ls-files -- .hostenv-provider)"
  "$cli" deploy --dry-run
)
echo '"concurrent edit"' >value.nix
echo state.json >"$fixture/stop-before"
cp state.json "$fixture/concurrent"
printf '\n' >>"$fixture/concurrent"
reject deploy --publish-only
grep 'concurrent edit to state.json' "$fixture/log"
cmp state.json "$fixture/concurrent"
rm "$fixture/stop-before"

echo '{one = {uid=2142;userName="one";virtualHosts=[];};}' >extra.nix
touch "$fixture/pause"
"$cli" deploy --publish-only &
planner=$!
for ((i=0; i<200; i++)); do
  [[ ! -e "$fixture/planning" ]] || break
  sleep .1
done
test -f "$fixture/planning"
echo '{two = {uid=2142;userName="two";virtualHosts=[];};}' >extra.nix
reject deploy --publish-only
grep -F 'Could not lock' "$fixture/log"
rm "$fixture/pause"
wait "$planner"
reject deploy --publish-only
grep 'UID 2142 claimed by one and two' "$fixture/log"
jq -e '.one.uid==2142 and (has("two")|not)' state.json
echo '{}' >extra.nix

touch "$fixture/healthy"
echo '"running edit"' >value.nix
touch "$fixture/hold"
: > "$fixture/calls"
  "$cli" deploy --environment first >"$fixture/running-output" &
pid=$!
for ((i=0; i<200 && $(wc -l < "$fixture/calls")<1; i++)); do sleep .1; done
running=$(readlink -f "$selected")
echo '"later generation"' >value.nix
echo '"later module"' >module/value.nix
cp "$running/generated/flake.lock" "$fixture/running.lock"
"$cli" deploy --publish-only
test "$(readlink -f "$selected")" != "$running"
for link in .hostenv-provider/provider-plan-*-link; do
  if [[ $(readlink -f "$link") == "$running" ]]; then rm "$link"; fi
done
if nix-store --delete "$running"; then fail "Deployment lost its GC root"; fi
jq -e '.module=="module-value"' "$running/generated/plan.json"
jq -e '.module=="later module"' "$selected/generated/plan.json"
test "$(nix eval --raw "path:$running?dir=generated#saved")" = "running edit"
cmp "$fixture/running.lock" "$running/generated/flake.lock"
: > "$fixture/verification"
rm "$fixture/hold"
wait "$pid"
grep -F first.hosting.test "$fixture/verification"
grep -F "Confirmed a.first" "$fixture/running-output"
nix-store --delete "$running"
touch "$fixture/prune"
cp "$fixture/ssh" "$fixture/before"
reject deploy --node a
grep -F 'protect generation' "$fixture/log"
cmp "$fixture/ssh" "$fixture/before"
