#!/usr/bin/env bash
set -euo pipefail
tests=$(dirname "${BASH_SOURCE[0]}")
source "$tests/fixture.sh"
source "$tests/provider.sh"
connect_provider
stop_service

# Start the managed provider on a template that still has native inputs.
# Nix and Tack return the same sources as the project's other browser checks.
git_origin rm -qr .tack
cat > "$scratch/provider-origin/flake.nix" <<'NIX'
{
  inputs = { hostenv.url = "git+https://gitlab.test/fixture/hostenv.git"; };
  outputs = inputs@{ flake-parts, hostenv, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      imports = [ hostenv.flakeModules.provider ];
    };
}
NIX
echo '{}' > "$scratch/provider-origin/flake.lock"
git_origin add flake.nix flake.lock
git_origin -c user.name=Fixture -c user.email=fixture@example.test commit -qm 'Use native provider inputs.'
managed="$scratch/managed-checkout"
git -C "$managed" fetch -q "$scratch/provider-origin" main
git -C "$managed" merge -q --ff-only FETCH_HEAD
before=$(git_origin rev-parse HEAD)
sed -i '3i if [[ "$*" == "eval --json --file "* ]]; then jq '\''."$declared"|map_values({url:.})'\'' "$d/checkout/.tack/pins.lock.json"; exit; fi' "$scratch/bin/nix"
sed -i '3i if [[ $1 == update ]]; then exit; fi' "$scratch/bin/tack"
sed -i '3i if [[ "$*" == "init --convert" ]]; then cp -r "$d/checkout/.tack" .; sed -i -E "s/inputs\\.(infrastructure|projects)\\./inputs./" .tack/pins.toml; exit; fi' "$scratch/bin/tack"
start_service
node "$tests/test-browser-setup.cjs" "$scratch" "$admin_session" migration
[[ $(git_origin rev-parse HEAD^) == "$before" && $(git_origin rev-parse HEAD) == "$(git -C "$managed" rev-parse HEAD)" &&
  -f "$managed/.tack/pins.lock.json" && ! -e "$managed/flake.lock" ]] &&
  grep -q mkTackProvider "$managed/flake.nix" ||
  fail "Publishing the reviewed migration did not advance both copies by one commit."
