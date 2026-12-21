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

access_checkout=$scratch/managed-checkout
cp "$scratch/provider-origin/generated/plan.json" "$scratch/before-access"
cp "$HOME/.ssh/known_hosts" "$scratch/before-trust"
access_plan() {
  jq --argjson n "$1" '
    .environments[].node = "node-1" |
    .nodes = (reduce range(1;$n+1) as $i ({}; .["node-\($i)"] = {provider:{deployPublicKeys:[]}})) |
    .nodeConnections = (.nodes | with_entries(.value = {hostname:(.key+".access.test"),sshOpts:["-p","2222"]}))' \
    "$scratch/before-access" > "$scratch/access-plan"
  cp "$scratch/access-plan" "$scratch/provider-origin/generated/plan.json"
}
sync_access_plan() {
  commit_origin "$1"
  git -C "$access_checkout" fetch -q "$scratch/provider-origin" main
  git -C "$access_checkout" merge --quiet --ff-only FETCH_HEAD
}

separate_keys() {
  sed -i '/provider.deployPublicKeys = \[/,/];/c\        provider.deployPublicKeys = import ./keys.nix;' "$scratch/provider-origin/flake.nix"
  echo '[ "ssh-ed25519 existing-operator" ]' > "$scratch/provider-origin/keys.nix"
  git_origin add keys.nix
}
