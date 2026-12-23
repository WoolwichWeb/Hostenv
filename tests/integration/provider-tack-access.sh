# Run inside the migration VM with a fresh copy of the migrated provider.
set -euo pipefail
cd /root
git clone -q provider-origin key-check
cd key-check
base=$(git rev-parse HEAD)
mkdir /root/server-settings /root/shop
echo '[ "key from the shop" ]' >/root/server-settings/keys.nix
cat >/root/shop/flake.nix <<'NIX'
{
  inputs.keyFile = { url = "gitlab:example/unused"; flake = false; };
  outputs = { keyFile, ... }:
    assert import (keyFile + "/keys.nix") == [ "key from the shop" ];
    { };
}
NIX
cat >>.tack/pins.toml <<'TOML'

[inputs.projects.fixture__shop]
url = "git+file:///root/shop?ref=main"
follows.keyFile = "settings"

[inputs.infrastructure.settings]
url = "git+file:///root/server-settings?ref=main"
flake = false
TOML

# Compute the two locks without populating Nix's download cache.
lock_pin() {
  local name=$1 source=$2 hash rev
  hash=$(nix hash path "$source")
  git -C "$source" init -qb main
  git -C "$source" add .
  git -C "$source" commit -qm 'Create the source for the provider access check.'
  rev=$(git -C "$source" rev-parse HEAD)
  jq --arg name "$name" --arg url "file://$source" --arg rev "$rev" --arg hash "$hash" '
    .[$name] = {type:"git", url:$url, ref:"main", rev:$rev, narHash:$hash} |
    ."$declared"[$name] = ("git+" + $url + "?ref=main")
  ' .tack/pins.lock.json >new-lock
  mv new-lock .tack/pins.lock.json
}
lock_pin fixture__shop /root/shop
lock_pin settings /root/server-settings
mv /root/server-settings /root/hidden
keys() { nix eval --offline --json --no-update-lock-file .#lib.provider.deploymentKeys; }
keys >/dev/null || { echo 'Inline keys required an unrelated project input.' >&2; exit 1; }

node=nodes/node-a/configuration.nix
sed -i '/^ *imports =/a\  provider.deployPublicKeys = import (inputs.parent.inputs.settings + "/keys.nix");' "$node"
git commit -qam 'Read a project-only pin from the server configuration.'
git push -q origin main

request=(admin-client --silent --show-error --fail --unix-socket /run/hostenv-provider.sock -b hostenv_session=admin)
check_blocked() {
  local page
  "${request[@]}" -d 'csrf=fixture-csrf&action=check-repository&return=projects' http://localhost/ui/deployment
  for page in http://localhost/ui http://localhost/ui/host-keys?status; do
    "${request[@]}" "$page" > /root/result
    grep -Fq 'Missing provider declaration for settings (git+file:///root/server-settings' /root/result &&
      grep -Fq '[inputs.provider.settings]' /root/result &&
      grep -Fq 'GitLab is one commit ahead' /root/result || {
        cat /root/result
        echo "$page did not explain the undeclared provider use with a $1 cache." >&2
        exit 1
      }
  done
}
check_blocked cold

# Planning must let the project resolve its own follows. The same server
# check must still refuse that source after the project has fetched it.
mv /root/hidden /root/server-settings
nix eval --offline --json --no-update-lock-file ".#lib.provider.tackPinDeclarations.$(nix eval --impure --raw --expr builtins.currentSystem)" >/dev/null
check_blocked warm
for input in inputs.parent.inputs.fixture__shop.inputs.keyFile inputs.settings; do
  git show "HEAD:$node" | sed "s/inputs.parent.inputs.settings/$input/" >"$node"
  if keys >/root/direct 2>&1; then
    echo "The node read a project-only setting through $input." >&2
    exit 1
  fi
  grep -F 'Missing provider declaration for' /root/direct
done
sed -i 's/inputs.infrastructure.settings/inputs.provider.settings/' .tack/pins.toml
keys | jq -e '.nodes."node-a".provider.deployPublicKeys == ["key from the shop"]'

# A private copy at the same revision now needs its own provider permission.
remote=https://gitlab.test/example/server-settings.git
sed -i "s|file:///root/server-settings|$remote|" .tack/pins.toml
jq --arg url "$remote" '
  .settings.url = $url | ."$declared".settings = ("git+" + $url + "?ref=main")
' .tack/pins.lock.json >new-lock
mv new-lock .tack/pins.lock.json
git commit -qam 'Declare a private server settings repository for the provider.'
git push -q origin main
"${request[@]}" -d 'csrf=fixture-csrf&action=check-repository&return=projects' http://localhost/ui/deployment
for page in http://localhost/ui http://localhost/ui/host-keys?status; do
  "${request[@]}" "$page" > /root/result
  grep -Fq 'gitlab.test/example/server-settings' /root/result &&
    grep -Fq 'Review repository access' /root/result &&
    grep -Fq '/repository-access?branch&scope=' /root/result || {
      cat /root/result
      echo "$page did not offer a review of the provider's use of server settings." >&2
      exit 1
    }
done
git -C /root/provider-origin update-ref refs/heads/main "$base" "$(git rev-parse HEAD)"
test "$(git -C /root/provider rev-parse HEAD)" = "$base"
