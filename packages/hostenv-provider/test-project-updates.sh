#!/usr/bin/env bash
set -euo pipefail

cli="$1"
operations="$2"
fixture="$(mktemp -d)"
trap 'chmod -R u+w "$fixture"; rm -rf -- "$fixture"' EXIT
export NIX_REMOTE="local?store=$fixture/store&state=$fixture/nix-state&log=$fixture/nix-log"
export NIX_CONFIG="experimental-features = nix-command flakes"
export XDG_CACHE_HOME="$fixture/cache" XDG_STATE_HOME="$fixture/xdg"
export GIT_AUTHOR_NAME=Hostenv GIT_AUTHOR_EMAIL=test@example.test
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"

set_revision() {
  local name="$1" release="$2" repo="$fixture/$1"
  printf '{ outputs = { self }: let release = "%s"; in\n' "$release" > "$repo/flake.nix"
  cat >> "$repo/flake.nix" <<'EOF'
  let
    activation = system: builtins.derivation {
      name = "fixture-activation";
      inherit system;
      builder = "/fixture-builder-must-not-run";
    };
  in {
    inherit release;
    packages.x86_64-linux = rec {
      main = activation "x86_64-linux";
      canary = main;
    };
    packages.aarch64-linux = {
      main = activation "aarch64-linux";
    } // (if release == "missing-activation" then {} else {
      canary = activation "aarch64-linux";
    });
  };
}
EOF
  git -C "$repo" add flake.nix
  git -C "$repo" commit -qm "$name $release"
  git -C "$repo" rev-parse HEAD
}

declare -A old latest
for name in alpha beta zeta; do
  git init -q -b main "$fixture/$name"
  old[$name]="$(set_revision "$name" old)"
done

mkdir -p "$fixture/provider/generated"
cd "$fixture/provider"
git init -q -b main
printf '"git+file://%s"\n' "$fixture" > repos.nix
cat > deploy-outputs.nix <<'EOF'
{ inputs, plan }:
let
  nodeSystems = { node-x86 = "x86_64-linux"; node-arm = "aarch64-linux"; };
  onNode = node: builtins.removeAttrs plan.environments
    (builtins.filter (name: plan.environments.${name}.node != node)
      (builtins.attrNames plan.environments));
in {
  providerRelease = inputs.parent.providerRelease;
  applicationRelease = inputs.beta.release;
  deploy.nodes = builtins.mapAttrs (node: system: {
    profiles = builtins.mapAttrs (name: env: {
      path = inputs.${name}.packages.${system}.${env.hostenv.environmentName};
    }) (onNode node);
  }) nodeSystems;
}
EOF
cat > flake.nix <<EOF
{
  inputs.org__alpha.url = "git+file://$fixture/alpha?ref=main";
  inputs.org__beta.url = "git+file://$fixture/beta?ref=main";
  inputs.org__zeta.url = "git+file://$fixture/zeta?ref=main";
EOF
cat >> flake.nix <<'EOF'
  outputs = { self, ... } @ inputs:
    let
      projects = [ "org__alpha" "org__beta" "org__zeta" ];
      names = [ "alpha" "beta" "zeta" ];
      byProject = f: builtins.listToAttrs (map (name: {
        inherit name;
        value = f name inputs."org__${name}";
      }) names);
      byEnvironment = f: byProject f // (if inputs.org__beta.release == "remove-canary" then {} else {
        beta-canary = f "beta-canary" inputs.org__beta;
      });
      projectFor = name: if name == "beta-canary" then "beta" else name;
      appInputs = byEnvironment (name: input: {
        url = (import ./repos.nix) + "/${projectFor name}?ref=main"
          + (if input.release == "invalid-app" then "&dir=missing" else "");
      });
      # Application branch locks are independent of the project locks.
      generatedFlake = ''
        {
          inputs = {
            parent.url = "path:..";
            ${builtins.concatStringsSep "\n" (map (name:
              ''${name}.url = ${builtins.toJSON appInputs.${name}.url};''
            ) (builtins.attrNames appInputs))}
          };
          outputs = inputs: import (inputs.parent + /deploy-outputs.nix) {
            inherit inputs;
            plan = builtins.fromJSON (builtins.readFile ./plan.json);
          };
        }
      '';
      path = {
        plan = builtins.toFile "plan.json" (builtins.toJSON {
          projectInputs = projects;
          nodes = {node-x86 = {}; node-arm = {};};
          hostenvHostname = "hosting.test";
          environments = byEnvironment (name: input: {
            release = if name == "alpha" && inputs.org__beta.release == "change-alpha" then "unexpected" else input.release;
            providerInput = "org__${projectFor name}";
            node = if name == "beta-canary" || (name == "beta" && input.release == "move-beta") then "node-arm" else "node-x86";
            hostenv.environmentName = if name == "beta-canary" then "canary" else "main";
            deploymentVerification.checks = [{
              request.virtualHost = "${name}.example.test";
              constraints = [{
                rule = "stdoutRegexMustMatch";
                value = if input.release == "invalid-check" then "[" else "^ready$";
              }];
            }];
          });
        });
        flake = builtins.toFile "flake.nix" generatedFlake;
        state =
          let
            existing = if builtins.pathExists ./generated/state.json
              then builtins.fromJSON (builtins.readFile ./generated/state.json) else {};
            highest = builtins.foldl' (uid: item: if item.uid > uid then item.uid else uid)
              1001 (builtins.attrValues existing);
            allocation = if existing ? former && !(existing ? newcomer)
              then { newcomer = { userName = "newcomer"; uid = highest + 1; virtualHosts = []; }; }
              else {};
          in builtins.toFile "state.json" (builtins.toJSON (existing // allocation));
      };
    in {
      providerRelease = inputs.org__alpha.release;
      lib.provider.pinBackend = "native";
      lib.provider.planPaths = builtins.listToAttrs (map (name: { inherit name; value = path; })
        [ "aarch64-darwin" "aarch64-linux" "x86_64-darwin" "x86_64-linux" ]);
    };
}
EOF

# A native provider can use Tack for other dependencies.
mkdir .tack
printf '[inputs]\n' > .tack/pins.toml
git add flake.nix repos.nix deploy-outputs.nix .tack/pins.toml
nix flake lock
git add flake.lock
system="$(nix eval --impure --raw --expr builtins.currentSystem)"
for output in plan flake state; do
  suffix=json
  if [ "$output" = flake ]; then suffix=nix; fi
  cp "$(nix build --no-link --print-out-paths ".#lib.provider.planPaths.$system.$output")" \
    "generated/$output.$suffix"
done
git add generated
nix flake lock ./generated
git add generated/flake.lock
git commit -qm 'Prepare the initial provider plan'
"$cli" adopt

latest[alpha]="$(set_revision alpha new)"
latest[beta]="$(set_revision beta invalid-check)"
latest[zeta]="$(set_revision zeta new)"

# Keep the configuration cases independent of the build machine's CPU count.
export HOSTENV_TEST_REAL_NIX="$(command -v nix)"
mkdir "$fixture/bin"
printf '#!%s\n' "$BASH" > "$fixture/bin/nix"
cat >> "$fixture/bin/nix" <<'EOF'
case "$*" in
  *'--option max-jobs auto config show max-jobs')
    printf '%s\n' "${HOSTENV_TEST_AUTO_JOBS:-32}"
    ;;
  *'config show max-jobs')
    if [ "${HOSTENV_TEST_MAX_JOBS:-1}" = fail ]; then exit 1; fi
    printf '%s\n' "${HOSTENV_TEST_MAX_JOBS:-1}"
    ;;
  *) exec "$HOSTENV_TEST_REAL_NIX" "$@" ;;
esac
EOF
chmod +x "$fixture/bin/nix"

reject() {
  if "$cli" plan "$@" > "$fixture/plan.log" 2>&1; then
    echo "Plan reported success after a project update was rejected" >&2
    cat "$fixture/plan.log" >&2
    exit 1
  fi
  cat "$fixture/plan.log"
  grep -Fq 'Kept the previous revisions for org__beta' "$fixture/plan.log"
}

assert_revision() {
  local file="$1" input="$2" expected="$3"
  jq -e --arg input "$input" --arg rev "$expected" \
    '.nodes as $nodes | $nodes[$nodes[.root].inputs[$input]].locked.rev == $rev' "$file"
}

# An upgrade must keep application pins even when their branches advance.
for source in legacy root both empty uid hostname; do
  git clone -q . "$fixture/$source"
  (
    cd "$fixture/$source"
    selected=.hostenv-provider/provider-plan
    legacy='{"alpha":{"uid":2000,"virtualHosts":["active.test"]},"former":{"uid":10042,"virtualHosts":["reserved.test"]}}'
    printf '%s\n' "$legacy" >generated/state.json
    case $source in
      legacy) ;;
      root) mv generated/state.json state.json ;;
      both) echo '{"other":{"uid":10043,"virtualHosts":["other.test"]}}' >state.json ;;
      empty) echo '{}' >state.json ;;
      uid) echo '{"other":{"uid":10042}}' >state.json ;;
      hostname) echo '{"other":{"uid":10043,"virtualHosts":["RESERVED.test"]}}' >state.json ;;
    esac
    if [[ $source == uid || $source == hostname ]]; then
      cp state.json "$fixture/root-before"
      cp generated/state.json "$fixture/legacy-before"
      if "$cli" adopt >"$fixture/conflict" 2>&1; then exit 1; fi
      grep 'former and other' "$fixture/conflict"
      cmp state.json "$fixture/root-before"
      cmp generated/state.json "$fixture/legacy-before"
      test ! -e "$selected"
      exit 0
    fi
    "$cli" adopt
    jq -e '.former.uid==10042' state.json
    git show :state.json | cmp - state.json
    # Changing the compatibility copy after adoption cannot reserve a UID.
    echo '{"unrelated":{"uid":10500}}' > generated/state.json
    "$cli" plan
    jq -e 'has("unrelated") | not' state.json
    test ! -e .hostenv-provider/reservations.json
    git show :state.json | cmp - "$selected/generated/state.json"
    jq -e '.alpha.uid==2000 and .alpha.virtualHosts==["active.test"] and .former.uid==10042 and .former.virtualHosts==["reserved.test"]' state.json
    if [[ $source == both ]]; then
      jq -e '.other.uid==10043 and .newcomer.uid==10044' state.json
    else
      jq -e '.newcomer.uid==10043' state.json
    fi
    for project in alpha beta zeta; do
      assert_revision "$selected/generated/flake.lock" "$project" "${old[$project]}"
    done
    if [[ $source == legacy ]]; then
      nix flake update org__alpha
      "$cli" plan
      store=$(readlink -f "$selected")
      test "$(nix eval --raw "path:$store#providerRelease")" = new
      test "$(nix eval --raw "path:$store?dir=generated#providerRelease")" = new
      test "$(nix eval --raw "path:$store?dir=generated#applicationRelease")" = old
      assert_revision "$store/generated/flake.lock" beta "${old[beta]}"
      rm state.json
      if "$cli" plan >"$fixture/missing" 2>&1; then exit 1; fi
      grep 'state.json is missing' "$fixture/missing"
      test ! -e state.json
      test "$(readlink -f "$selected")" = "$store"
    fi
  )
done
git commit -qm 'Save the imported reservations.'

assert_partial_plan() {
  assert_revision flake.lock org__alpha "${latest[alpha]}"
  assert_revision flake.lock org__beta "${old[beta]}"
  assert_revision flake.lock org__zeta "${latest[zeta]}"
  assert_revision generated/flake.lock alpha "${latest[alpha]}"
  assert_revision generated/flake.lock beta "${old[beta]}"
  assert_revision generated/flake.lock beta-canary "${old[beta]}"
  assert_revision generated/flake.lock zeta "${latest[zeta]}"
  jq -e --arg alpha "${latest[alpha]}" --arg beta "${old[beta]}" --arg zeta "${latest[zeta]}" '
    .nodes as $nodes | $nodes[$nodes[.root].inputs.parent].inputs as $parent
    | [$nodes[$parent.org__alpha].locked.rev, $nodes[$parent.org__beta].locked.rev, $nodes[$parent.org__zeta].locked.rev]
      == [$alpha, $beta, $zeta]
  ' generated/flake.lock
  jq -e '[.environments.alpha.release, .environments.beta.release, .environments.zeta.release]
    == ["new", "old", "new"]' generated/plan.json
  git diff --quiet
}

PATH="$fixture/bin:$PATH" HOSTENV_TEST_AUTO_JOBS=4 reject --update-projects org__beta
grep -Fq 'stdoutRegexMustMatch' "$fixture/plan.log"
! grep -Fq 'Nix max-jobs is 1' "$fixture/plan.log"
test -z "$(git status --porcelain)"

PATH="$fixture/bin:$PATH" GIT_DIR="$PWD/.git" GIT_WORK_TREE="$PWD" GIT_INDEX_FILE="$PWD/.git/index" \
  reject --dry-run --update-projects
grep -Fq 'Dry run: project updates ready for org__alpha, org__zeta' "$fixture/plan.log"
grep -Fq 'generated/flake.lock (proposed)' "$fixture/plan.log"
test "$(grep -Fc 'Nix max-jobs is 1' "$fixture/plan.log")" -eq 1
grep -Fq 'Nix detects 32 CPUs' "$fixture/plan.log"
grep -Fq "See 'Checking several environments at once' in docs/provider-reference.md." "$fixture/plan.log"
test -z "$(git status --porcelain)"

reject --update-projects
assert_partial_plan

# A failure while locking the app also rolls back the project's config revision.
git restore --staged --worktree -- flake.lock generated
latest[beta]="$(set_revision beta invalid-app)"
reject --update-projects
grep -Fq 'missing' "$fixture/plan.log"
assert_partial_plan

# The ARM canary package is missing even though the x86 packages evaluate.
git restore --staged --worktree -- flake.lock generated
latest[beta]="$(set_revision beta missing-activation)"
reject --update-projects org__alpha org__beta
grep -Fq 'Could not evaluate the activation package for beta-canary on node-arm' "$fixture/plan.log"
assert_revision flake.lock org__alpha "${latest[alpha]}"
assert_revision generated/flake.lock alpha "${latest[alpha]}"
assert_revision flake.lock org__beta "${old[beta]}"
assert_revision generated/flake.lock beta "${old[beta]}"
assert_revision generated/flake.lock beta-canary "${old[beta]}"
cmp flake.lock .hostenv-provider/provider-plan/flake.lock
cmp generated/flake.lock .hostenv-provider/provider-plan/generated/flake.lock
test ! -d .hostenv-provider/results

latest[beta]="$(set_revision beta fixed)"
PATH="$fixture/bin:$PATH" HOSTENV_TEST_MAX_JOBS=fail "$cli" plan --update-projects org__beta
assert_revision flake.lock org__beta "${latest[beta]}"
assert_revision generated/flake.lock beta "${latest[beta]}"
assert_revision generated/flake.lock beta-canary "${latest[beta]}"
git diff --quiet

git commit -qm 'Accept the reviewed project updates'

# A named update must stage the root lock even when the trial did not change it.
manual_beta="$(set_revision beta manually-refreshed)"
nix flake update org__beta
git diff --cached --quiet -- flake.lock
"$operations" update org__alpha
git show :flake.lock | assert_revision /dev/stdin org__beta "$manual_beta"
git show :generated/plan.json | jq -e '.environments.beta.release == "manually-refreshed"'
git show :generated/flake.lock | assert_revision /dev/stdin beta "${latest[beta]}"
git diff --quiet
git commit -qm 'Save the plan with the manually updated project input'

# A rejected webhook must leave both locks and the saved plan intact.
set_revision beta invalid-check >/dev/null
if "$cli" plan --update-projects org__beta --webhook-project org__beta > "$fixture/plan.log" 2>&1; then
  echo "The webhook planned a project with an invalid health check." >&2
  exit 1
fi
grep -Fq 'Kept the previous revisions for org__beta' "$fixture/plan.log"
test -z "$(git status --porcelain)"

# A later webhook can still update a different project.
webhook_alpha="$(set_revision alpha webhook-update)"
"$cli" plan --update-projects org__alpha --webhook-project org__alpha > "$fixture/plan.log"
tail -n 1 "$fixture/plan.log" | jq -e '. == ["node-x86"]'
assert_revision flake.lock org__alpha "$webhook_alpha"
assert_revision flake.lock org__beta "$manual_beta"
assert_revision generated/flake.lock beta "${latest[beta]}"
git commit -qm 'Save the accepted webhook update'

# Removing the input can leave the old pin in flake.lock until the next manual plan.
sed -i '/inputs\.org__beta\.url/d' flake.nix
status=0
"$cli" plan --update-projects org__beta --webhook-project org__beta > "$fixture/plan.log" 2>&1 || status=$?
if [[ $status != 2 ]]; then cat "$fixture/plan.log" >&2; exit 1; fi
grep -Fq 'Provider input org__beta is missing from flake.nix' "$fixture/plan.log"
git diff --exit-code HEAD -- flake.lock generated/
git show HEAD:flake.nix > flake.nix

# A pre-existing broken lock outside a named update still fails the final check.
previous=$(readlink -f .hostenv-provider/provider-plan)
set_revision alpha next >/dev/null
set_revision zeta next >/dev/null
nix flake update org__beta
git add flake.lock
git commit -qm 'Advance the beta lock manually'
if "$cli" plan --update-projects org__alpha org__zeta > "$fixture/plan.log" 2>&1; then
  echo "Plan published an update alongside a pre-existing invalid health check" >&2
  exit 1
fi
cat "$fixture/plan.log"
grep -Fq 'The combined plan was rejected before saving updates' "$fixture/plan.log"
test "$(readlink -f .hostenv-provider/provider-plan)" = "$previous"
test -z "$(git status --porcelain)"

git revert --no-edit HEAD
# An authorised project removal is saved and selects a fleet deployment.
set_revision beta remove-canary >/dev/null
"$cli" plan --update-projects org__beta --webhook-project org__beta > "$fixture/plan.log"
tail -n 1 "$fixture/plan.log" | jq -e '. == []'
git show :generated/plan.json | jq -e '.environments | has("beta-canary") | not'
git commit -qm 'Save the removal for fleet deployment.'

# The operator restored the old plan, leaving the incoming provider lock
# and the generated files that a fresh evaluation would produce.
selected=.hostenv-provider/provider-plan
number=$(readlink "$selected" | cut -d- -f3)
before=$(readlink -f "$selected")
old_beta=$(jq -r '.nodes as $nodes | $nodes[$nodes[.root].inputs.org__beta].locked.rev' flake.lock)
new_beta=$(set_revision beta move-beta)
nix flake update org__beta
"$cli" plan
git commit -qm 'Prepare a move with the new provider lock.'
"$cli" restore "$number" --confirm
"$cli" deploy --dry-run >"$fixture/dry"
test -z "$(git status --porcelain)"
"$cli" deploy --prepare-only >"$fixture/review"
for file in dry review; do
  sed '/Changes to working files/,$d' "$fixture/$file" >"$fixture/diff"
  for expected in node-x86 node-arm "$old_beta" "$new_beta"; do grep -F "$expected" "$fixture/diff"; done
  if sed -n '/Changes to working files/,$p' "$fixture/$file" | grep -F '(proposed)'; then exit 1; fi
  test "$(readlink -f "$selected")" = "$before"
done
git revert --no-edit HEAD
# Moving an existing project environment also needs the source node.

"$cli" plan --update-projects org__beta --webhook-project org__beta > "$fixture/plan.log"
tail -n 1 "$fixture/plan.log" | jq -e '. == []'
git show :generated/plan.json | jq -e '.environments.beta.node == "node-arm"'
git commit -qm 'Save the move for fleet deployment.'

set_revision beta change-alpha >/dev/null
if "$cli" plan --update-projects org__beta --webhook-project org__beta > "$fixture/plan.log" 2>&1; then
  echo "The webhook accepted a change to another project's environment." >&2
  exit 1
fi
grep -Fq 'The update would change the plan for another project.' "$fixture/plan.log"
test -z "$(git status --porcelain)"
