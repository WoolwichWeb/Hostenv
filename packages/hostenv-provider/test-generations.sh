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
    servers = {a = {}; b = {};};
    entry = name: uid: node: {
      inherit uid node;
      hostenv = { userName = name; hostname = name + ".hosting.test"; runtimeDir = "/run/hostenv/" + name; };
    };
    mode = import ./value.nix;
    plan = {
      hostenvHostname = "hosting.test";
      nodes = servers // (if import ./value.nix == "system" then {a.nginx = true;} else {});
      nodeRemoteBuild = {a=true; b=true;};
      nodeStatus = {a="active"; b="active";};
      projectInputs = [];
      environments = {second = entry "second" 2001 "b";} // (if mode == "removed" then {} else {
        first = (entry "first" 2000 (if mode == "moved" then "b" else "a")) // {
          providerServiceRepository = if mode == "running" then {url="https://git.example.test/provider"; branch="main";} else null;
          release = import ./value.nix;
          requiredSecretFiles = if import ./value.nix == "secret" then ["app_key"] else [];
          deploymentVerification.checks = if import ./value.nix == "verify" then [{
            request.virtualHost = "first.hosting.test";
          }] else [];
        };
      });
      module = import ./module/value.nix;
    };
    state = if builtins.pathExists ./generated/state.json then builtins.fromJSON (builtins.readFile ./generated/state.json) else {};
    output = {
      plan = builtins.toFile "plan.json" (builtins.toJSON plan);
      state = builtins.toFile "state.json" (builtins.toJSON (state // {
        first = {userName="first"; uid=2000; virtualHosts=["first.example.test"];};
        second = {userName="second"; uid=2001; virtualHosts=[];};
      } // (import ./extra.nix)));
      flake = builtins.toFile "flake.nix" ''
        {
          inputs.parent.url = "path:..";
          outputs = {self,parent}: {
            deploy.nodes = if import (parent + /value.nix) == "invalid" then throw "Invalid saved deployment" else {a.profiles.first.path.drvPath="checked"; b.profiles.second.path.drvPath="checked";};
            saved = import (parent + /value.nix);
          };
        }
      '';
    };
  in {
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
for cmd in nix nix-store ssh dig curl; do printf '#!%s\nset -eu\n' "$BASH" > "$fixture/bin/$cmd"; done
cat >> "$fixture/bin/curl" <<'SH'
echo "fixture failure" >&2
exit 7
SH
cat >> "$fixture/bin/nix" <<'SH'
if [[ $1 == run && $2 == *'#deploy-rs' ]]; then
  echo "$*" >>"$TEST_DIR/calls"
  path=${2#path:}
  path=${path%%\?*}
  while [[ -e "$TEST_DIR/hold" ]]; do sleep .1; done
  test -f "$path/flake.nix"
  exit 0
fi
if [[ "$*" == *" store add-path "* && -e "$TEST_DIR/pause" ]]; then
  touch "$TEST_DIR/planning"
  while [[ -e "$TEST_DIR/pause" ]]; do sleep .1; done
fi
exec "$REAL_NIX" "$@"
SH
cat >> "$fixture/bin/nix-store" <<'SH'
if [[ "${4:-}" == */deployment && -e "$TEST_DIR/prune" ]]; then
  rm .hostenv-provider/provider-plan-*-link
  "$REAL_STORE" --delete "$2"
  exit 1
fi
if [[ "${4:-}" == */publishing && -e "$TEST_DIR/interrupt" ]]; then
  printf '\n' >>flake.lock
fi
exec "$REAL_STORE" "$@"
SH
echo "echo ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1'" >> "$fixture/bin/dig"
cat >> "$fixture/bin/ssh" <<'SH'
script=$(cat)
echo "$*" >>"$TEST_DIR/ssh"
case "$* $script" in
  *"id"*first*) echo 2000 ;;
  *"id"*second*) echo 2001 ;;
  */etc/os-release*) echo ID=nixos ;;
  *migration-handoffs*'sudo cat'*) if [[ -e "$TEST_DIR/fleet" ]]; then exit 95; fi ;;
  *getent*) exit 0 ;;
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
reject plan
test ! -e state.json
"$cli" initialise
"$cli" deploy --dry-run --environment first
test ! -e "$selected"
test ! -e generated
XDG_STATE_HOME="$fixture/another-machine" reject deploy --environment first
grep -F 'managed by' "$fixture/log"
test ! -e "$selected"
reject deploy --node missing
grep -F 'Server missing' "$fixture/log"
reject deploy --environment first --expected-node b
grep -F 'expected server' "$fixture/log"
test ! -e "$selected"
test ! -e "$fixture/ssh"
echo '"local edit"' >value.nix
"$cli" deploy --environment first
old=$(readlink -f "$selected")
test ! -e "$old/untracked"
test ! -e "$old/.git"
test ! -e "$old/module/.git"
grep module-value "$old/module/value.nix"
grep -F "path:$old?dir=generated#\"a\".\"first\"" "$fixture/calls"
jq -e --arg old "$old" '.confirmed == $old and .verification=="passed"' .hostenv-provider/results/a.first.json
cp .hostenv-provider/results/a.first.json "$fixture/first-result"
echo '"invalid"' >value.nix
reject deploy --environment first
grep -F 'Invalid saved deployment' "$fixture/log"
test "$(readlink -f "$selected")" = "$old"
test "$(wc -l < "$fixture/calls")" = 1
test "$(nix eval --raw "path:$old?dir=generated#saved")" = 'local edit'
echo '"reviewed"' >value.nix
"$cli" deploy --environment second
reviewed=$(readlink -f "$selected")
test "$(nix eval --raw "path:$reviewed?dir=generated#saved")" = reviewed
grep -F "path:$reviewed?dir=generated#\"b\".\"second\"" "$fixture/calls"
cmp "$fixture/first-result" .hostenv-provider/results/a.first.json
old=$reviewed

# Inject failures between atomic writes without a production fault switch.
echo '{retired = {uid=2050;userName="retired";virtualHosts=["retired.example.test"];};}' >extra.nix
touch "$fixture/interrupt"
reject plan
grep -F 'concurrent edit to flake.lock' "$fixture/log"
test "$(readlink -f "$selected")" = "$old"
jq -e '.retired.uid == 2050' state.json
jq -e '.completed == ["state.json"]' .hostenv-provider/publication.json
rm "$fixture/interrupt"
echo '{}' >extra.nix
"$cli" plan
jq -e '.retired.uid == 2050' "$selected/generated/state.json"
# The worker consumes an accepted commit without dirtying its checkout.
git add value.nix extra.nix
git commit -qm 'Accept the reservations and application locks.'
git clone -q . "$fixture/managed"
(
  cd "$fixture/managed"
  git -c protocol.file.allow=always submodule update --init
  git clone -q . "$fixture/preview"
  git -C "$fixture/preview" -c protocol.file.allow=always submodule update --init
  echo '{preview = {uid=2055;userName="preview";virtualHosts=[];};}' > "$fixture/preview/extra.nix"
  "$operations" managed "$fixture/preview"
  jq -e '.preview.uid == 2055' "$fixture/preview/state.json"
  test ! -e "$fixture/preview/.hostenv-provider"
  jq -e 'has("preview") | not' .hostenv-provider/reservations.json
  test "$(cat "$selected/generated/provider-revision")" = "$(git rev-parse HEAD)"
  test -z "$(git status --porcelain)"
  accepted=$(readlink -f "$selected")
  grep -F "path:$accepted?dir=generated#\"a\".\"first\"" "$fixture/calls"
  grep -F "path:$accepted?dir=generated#\"b\".\"second\"" "$fixture/calls"
  test "$(wc -l < "$fixture/calls")" = 4
  export HOSTENV_PROVIDER_INSTALLATION=service HOSTENV_PROVIDER_PUBLISHER="$PWD"
  reject deploy --environment first
  grep -F 'managed by hosted service' "$fixture/log"
)
git clone -q . "$fixture/local"
(
  cd "$fixture/local"
  git -c protocol.file.allow=always submodule update --init
  "$cli" adopt
  "$operations" local
  result=.hostenv-provider/results/a.first.json
  confirmed=$(readlink -f "$selected")
  jq -e --arg before "$confirmed" '.confirmed == $before and .verification == "passed"' "$result"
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
  jq -e --arg old "$confirmed" '.confirmed == $old and .activation=="succeeded" and .verification=="failed"' "$result"
  test "$(wc -l < "$fixture/calls")" = 7

  # The external installation controls the checkout after the worker stops.
  touch "$fixture/fleet"
  echo '"running"' >value.nix
  "$cli" plan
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

touch "$fixture/pause"
"$cli" plan &
planner=$!
for ((i=0; i<200; i++)); do
  [[ ! -e "$fixture/planning" ]] || break
  sleep .1
done
test -f "$fixture/planning"
reject plan
grep -F 'Could not lock' "$fixture/log"
rm "$fixture/pause"
wait "$planner"

echo '"running edit"' >value.nix
touch "$fixture/hold"
: > "$fixture/calls"
"$cli" deploy --environment first &
pid=$!
for ((i=0; i<200 && $(wc -l < "$fixture/calls")<1; i++)); do sleep .1; done
running=$(readlink -f "$selected")
echo '"later generation"' >value.nix
"$cli" plan
test "$(readlink -f "$selected")" != "$running"
for link in .hostenv-provider/provider-plan-*-link; do
  if [[ $(readlink -f "$link") == "$running" ]]; then rm "$link"; fi
done
if nix-store --delete "$running"; then fail "Deployment lost its GC root"; fi
rm "$fixture/hold"
wait "$pid"
jq -e --arg running "$running" '.confirmed==$running' .hostenv-provider/results/a.first.json
nix-store --delete "$running"
touch "$fixture/prune"
cp "$fixture/ssh" "$fixture/before"
reject deploy --environment first
grep -F 'protect generation' "$fixture/log"
cmp "$fixture/ssh" "$fixture/before"
