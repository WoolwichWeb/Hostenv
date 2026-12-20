# Sourced by test-webhook-queue.sh after connecting the provider and before
# starting its deployment worker. Use the real HTTP service and queue.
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
access_plan 2
sed -i '/provider.deployPublicKeys = \[/,/];/c\        provider.deployPublicKeys = import ./keys.nix;' "$scratch/provider-origin/flake.nix"
echo '[ "ssh-ed25519 existing-operator" ]' > "$scratch/provider-origin/keys.nix"
git_origin add keys.nix
sync_access_plan 'Use a separate key list and two servers.'
identity_before=$(cksum < "$managed_key")
touch "$scratch/preview-unavailable"
prepare_key && wait_for key_page_shows 'Fixture unavailable [redacted] [redacted]' &&
  grep -Fq 'Retry preview' "$scratch/response" &&
  ! grep -Fqf "$scratch/preview-token" "$scratch/response" ||
  fail "The failed fetch lost its diagnostic or exposed an OAuth credential."
rm "$scratch/preview-unavailable"
touch "$scratch/private-shop" "$scratch/watch-probes"
: > "$scratch/observed-probes"
prepare_key || fail "Could not preview the external key list."
wait_for key_page_shows 'Could not find a single literal provider.deployPublicKeys'
grep -Fq '2 server identities need verification' "$scratch/response" &&
  grep -Fq 'couldn’t add the key automatically' "$scratch/response" &&
  grep -Fq 'keys.nix' "$scratch/response" &&
  grep -Fq 'Copy public key' "$scratch/response" &&
  grep -Fq 'View manual setup instructions' "$scratch/response" &&
  grep -Fq 'Show technical details' "$scratch/response" &&
  ! grep -Eq 'sign-in-admin|sign-in-renewed|PRIVATE KEY|Commit and push deployment key' "$scratch/response" &&
  cmp "$HOME/.ssh/known_hosts" "$scratch/before-trust" ||
  fail "The external key preview omitted recovery steps, offered publication, exposed credentials or approved a host."
! grep -Fq '/fixture/acme__site.git' "$scratch/observed-probes" &&
  ! grep -Fq 'Generating the deployment plan' "$scratch/response" ||
  fail "Manual key setup tried to read an unrelated project or regenerate the plan."
rm "$scratch/private-shop" "$scratch/watch-probes"
access_page() { [[ $(http --cookie "hostenv_session=$admin_session" "$keys_url") == 200 ]]; }
read_review "$first"
[[ $(approve "$admin_session" "$admin_csrf" "$first") == 200 ]] &&
  grep -Fq 'Identity verified. Sign-in refused' "$scratch/response" ||
  fail "Hostenv did not preserve the first approval after sign-in was refused."
read_review "$first"
[[ $(approve "$admin_session" "$admin_csrf" "$first" manual=confirmed) == 200 ]] &&
  grep -Fq '2 of 2 verified' "$scratch/response" &&
  ! grep -Fq 'Retry ready deployments' "$scratch/response" ||
  fail "Manual comparison did not verify the second server, or offered to retry an empty queue."
cp "$HOME/.ssh/known_hosts" "$scratch/access-trust"
managed_db <<'SQL'
INSERT INTO projects (org, project, git_host, repo_id, repo_url, repo_path, flake_input)
VALUES ('example','single','example.test',908,'https://example.test/example/single','example/single','example__single'),
       ('example','both','example.test',909,'https://example.test/example/both','example/both','example__both');
INSERT INTO webhook_events (project_id,waiting_for_host_key,pending_ssh)
SELECT id,true,CASE project WHEN 'single' THEN '[["node-1","deploy@node-1.access.test",["-p","2222"]]]'::jsonb
  ELSE '[["node-1","deploy@node-1.access.test",["-p","2222"]],["node-2","deploy@node-2.access.test",["-p","2222"]]]'::jsonb END
FROM projects WHERE org = 'example';
SQL
access_queue() { managed_db -c 'SELECT row_to_json(e) FROM webhook_events e ORDER BY id'; }
source "$(dirname "${BASH_SOURCE[0]}")/test-repository-status.sh"
before_queue=$(access_queue)
stop_service
start_service
[[ $(cksum < "$managed_key") == "$identity_before" ]] || fail "Restart replaced the service identity."
# No HTTP requests to the access page while waiting for these repairs.
success_count() { [[ $(managed_db -c 'SELECT count(*) FROM provider_ssh_success') == "$1" ]]; }
baseline=$(managed_db -c 'SELECT count(*) FROM provider_ssh_success')
touch "$scratch/allow-node-1.access.test"
wait_for success_count "$((baseline+1))"
[[ $(access_queue) == "$before_queue" ]] &&
  [[ $(key_action "$admin_session" "$admin_csrf" check) == 200 ]] &&
  [[ $(access_queue) == "$before_queue" ]] &&
  cmp "$HOME/.ssh/known_hosts" "$scratch/access-trust" &&
  grep -Fq 'Retry will queue Project example/single. Hostenv can connect to node-1' "$scratch/response" &&
  grep -Fq 'Project example/both</strong> is on hold' "$scratch/response" &&
  ! grep -Fq 'Retry will queue Project example/both' "$scratch/response" ||
  fail "A check changed trust or the queue, or failed to show the two different retry scopes."
[[ $(key_action "$admin_session" "$admin_csrf" retry) == 200 ]] &&
  [[ $(managed_db -c "SELECT string_agg(project,',' ORDER BY project) FROM projects p JOIN webhook_events e ON e.project_id=p.id WHERE waiting_for_host_key") == both ]] ||
  fail "The retry did not release just the single-server deployment."
before_queue=$(access_queue)
grep -Fq 'Could not find a single literal provider.deployPublicKeys' "$scratch/response" &&
  grep -Fq 'keys.nix' "$scratch/response" &&
  [[ $(managed_db -c 'SELECT count(*) FROM provider_key_advice') == 1 ]] ||
  fail "Restart or partial repair cleared the failed preview before both servers allowed sign-in."
[[ $(http --cookie "hostenv_session=$admin_session" http://localhost/ui/deployments) == 200 ]] &&
  grep -Fq 'Project example/single is queued.' "$scratch/response" &&
  grep -Fq 'Project example/both is waiting for SSH access.' "$scratch/response" &&
  ! grep -Eq 'No deployment result|Retry deployment…' "$scratch/response" ||
  fail "Deployments did not distinguish queued work from the project still waiting for server access."
touch "$scratch/allow-node-2.access.test"
wait_for success_count "$((baseline+2))"
checks_before=$(wc -l < "$scratch/checks")
sleep 11
[[ $(wc -l < "$scratch/checks") == "$checks_before" && $(access_queue) == "$before_queue" ]] &&
  [[ $(managed_db -c 'SELECT count(*) FROM provider_key_advice') == 0 ]] &&
  cmp "$HOME/.ssh/known_hosts" "$scratch/access-trust" &&
  [[ $(http --cookie "hostenv_session=$admin_session" "$keys_url?status") == 200 ]] &&
  grep -Fq 'Deployment access verified' "$scratch/response" &&
  ! grep -Fq 'Could not find a single literal' "$scratch/response" ||
  fail "Background checks did not stop and clear obsolete advice after both repairs, or altered trust or waiting work."
managed_db -c "DELETE FROM projects WHERE org='example'"
touch "$scratch/offline-node-1.access.test"
access_page && grep -Fq 'Server unreachable' "$scratch/response" &&
  grep -Fq '[node-1.access.test]:2222' "$scratch/response" &&
  grep -Fq 'Last successful sign-in' "$scratch/response" &&
  grep -Fq 'Check deployment access' "$scratch/response" &&
  ! grep -Fq 'Retry ready deployments' "$scratch/response" ||
  fail "The offline server lost its last success or offered an empty deployment retry."
rm "$scratch/offline-node-1.access.test" "$scratch/allow-node-1.access.test" "$scratch/allow-node-2.access.test"
cp "$scratch/before-trust" "$HOME/.ssh/known_hosts"
check_removed_keys() {
  cp "$scratch/provider-origin/generated/plan.json" "$scratch/access-plan"
  [[ $(repository_post service access) == '302 '* ]] &&
    key_page_shows 'Add the key for node-1, node-2.' &&
    ! grep -Eq 'The server configuration already includes this key|The key has SSH options on' "$scratch/response" ||
    fail "Removing every deployment key left the previous preview advice in step 1."
  touch "$scratch/preview-unavailable"
  [[ $(repository_post service projects) == '302 '* ]] &&
    key_page_shows 'Could not look up the branch on GitLab.' &&
    ! grep -Eq 'The server configuration already includes this key|The key has SSH options on|Key configured on GitLab' "$scratch/response" ||
    fail "A failed refresh restored advice for a key removed from every server."
  rm "$scratch/preview-unavailable"
}
# An effective key from another file must be detected before attempting an edit.
touch "$scratch/private-shop"
jq --arg key "$(cut -d' ' -f1,2 "$managed_key.pub")" '.nodes["node-1"].provider.deployPublicKeys = ["restrict " + $key, $key]' \
  "$scratch/provider-origin/generated/plan.json" > "$scratch/access-plan"
prepare_key && wait_for key_page_shows 'An unrestricted copy of this key can bypass the SSH options on node-1' &&
  ! grep -Fq 'Commit and push deployment key' "$scratch/response" ||
  fail "The preview missed an unrestricted duplicate of a restricted key."
jq --arg key "$(cut -d' ' -f1,2 "$managed_key.pub")" '.nodes[].provider.deployPublicKeys = [$key]' \
  "$scratch/provider-origin/generated/plan.json" > "$scratch/access-plan"
prepare_key && wait_for key_page_shows 'The server configuration already includes this key for node-1, node-2' &&
  ! grep -Fq 'Commit and push deployment key' "$scratch/response" ||
  fail "Hostenv offered a duplicate of the key supplied by the external list."
check_removed_keys
jq --arg key "$(cut -d' ' -f1,2 "$managed_key.pub")" '.nodes["node-1"].provider.deployPublicKeys = ["restrict " + $key]' \
  "$scratch/provider-origin/generated/plan.json" > "$scratch/access-plan"
prepare_key && wait_for key_page_shows 'The key has SSH options on node-1' &&
  ! grep -Fq 'Commit and push deployment key' "$scratch/response" ||
  fail "Hostenv offered an unrestricted copy of the restricted key."
check_removed_keys
rm "$scratch/private-shop"
if [[ -n ${PLAYWRIGHT_CORE:-} ]]; then
  access_plan 20
  sync_access_plan 'Add twenty servers for browser checks.'
  stop_service
  start_service
  node "$(dirname "${BASH_SOURCE[0]}")/test-deployment-access.cjs" "$scratch" "$admin_session" "$first"
  [[ $(managed_db -c "SELECT consumer || '/' || repo_id FROM repository_permissions") == /727 ]] ||
    fail "Reviewing the server settings should grant just the provider permission, with no project approvals."
  managed_db -c 'DELETE FROM repository_permissions WHERE repo_id=727'
fi
cp "$scratch/before-trust" "$HOME/.ssh/known_hosts"
cp "$scratch/before-access" "$scratch/provider-origin/generated/plan.json"
cp "$scratch/original-key-flake" "$scratch/provider-origin/flake.nix"
git_origin rm -q keys.nix
sync_access_plan 'Restore the single deployment server.'
rm "$scratch/access-plan"
