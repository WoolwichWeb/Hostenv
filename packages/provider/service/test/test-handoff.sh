#!/usr/bin/env bash
set -euo pipefail
tests=$(dirname "${BASH_SOURCE[0]}")
source "$tests/fixture.sh"
source "$tests/provider.sh"
source "$tests/worker.sh"
connect_provider
enable_provider_webhook
register_project
retry_url=$deployment_url

# Start with a deployed provider and a second project whose webhook will
# need a new address when the service moves.
source "$tests/access.sh"
touch "$scratch/ssh-auth-fails" "$scratch/deployment-commits"
prepare_key || fail "Could not prepare the deployment key for the source server."
wait_for key_preview
key_tree=$(preview_tree)
[[ -n "$key_tree" && $(key_action "$admin_session" "$admin_csrf" publish-deployment-key "&tree=$key_tree") == 302 ]] ||
  fail "Could not publish the deployment key for the source server."
wait_for key_page_shows 'Published '
rm "$scratch/ssh-auth-fails"
# Hostenv ignores its own push. A subsequent external change must deploy.
git_origin -c user.name=Fixture -c user.email=fixture@example.test commit --allow-empty -qm 'Deploy the source provider.'
start_embedded_worker
wait_for branch_seen "$(git_origin rev-parse main)"
[[ $(cat "$scratch/fleet-deployment-commits") == "$(git_origin rev-parse main)" ]] ||
  fail "The worker did not deploy the source provider before the move."
[[ $(add_managed_project) == 200 ]] || fail "Could not register the second project before the move."
wait_for managed_empty
[[ $(managed_db -c "SELECT webhook_id FROM webhooks JOIN projects ON project_id=projects.id WHERE repo_id=702") == 802 ]] ||
  fail "The second project needs a webhook before testing the move."
install_rejection_hook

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
  [[ $(managed_db -c 'SELECT ssh_hold_id IS NOT NULL AND retry_at IS NULL FROM provider_branch_deployment') == t ]]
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
  [[ $(managed_db -c "SELECT waiting_for_host_key AND EXISTS(SELECT FROM deployment.waiting_connections WHERE hold_id=ssh_hold_id AND destination LIKE '%discovery.test%') FROM webhook_events") == t ]]
}
wait_for project_discovery_waiting
token_delivery 202 "$address" db-token
[[ $(managed_db -c "SELECT waiting_for_host_key AND deploy_commit IS NOT NULL AND e.generation > p.generation
  FROM webhook_events e JOIN provider_publication p ON e.id = p.event_id") == t ]] ||
  fail "A newer delivery displaced the SSH approval for an already published deployment."
# Keep the exact targets captured by the worker for the later database copy.
pending_connections=$(managed_db -c 'SELECT jsonb_agg(jsonb_build_array(w.server_name,w.destination,
  ARRAY(SELECT argument FROM deployment.connection_arguments a WHERE a.hold_id=w.hold_id AND a.connection_number=w.position ORDER BY a.position)) ORDER BY w.position)
  FROM deployment.waiting_connections w JOIN webhook_events e ON e.ssh_hold_id=w.hold_id')
[[ $(managed_db -c "SELECT scope = 'Servers' FROM provider_publication") == t ]] ||
  fail "The SSH discovery fixture did not run a node-scoped deployment."
jq -e 'any(.[]; .[0]=="node3" and .[1]=="deploy@node3.hosting.test")' <<<"$pending_connections" &&
  [[ $(managed_db -c "SELECT NOT EXISTS(SELECT FROM deployment.publication_servers s WHERE s.event_id=provider_publication.event_id AND server_name='node3') FROM provider_publication") == t ]] ||
  fail "The worker must check SSH access to node3 without requesting its activation."
[[ $(http --cookie "hostenv_session=$admin_session" "$keys_url") == 200 ]] &&
  grep -Fq '[discovery.test]:2222' "$scratch/response" ||
  fail "The discovery connection that blocked the project deployment is missing from SSH host key review."
managed_db -c "INSERT INTO provider_cancelled_destination (provider_id,node) VALUES (fixture.provider_id(),'node2')"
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
wait_attempts=450 wait_for managed_empty
managed_db -c "DELETE FROM provider_cancelled_destination WHERE node = 'node2'"
rm "$scratch/project-discovery"
jq '.nodes.node2 = {} | .nodes.node3 = {}' "$scratch/plan-before-project-discovery" > "$scratch/candidate-plan.json"

mv "$scratch/managed-checkout/$HOSTENV_SIGNING_KEY_FILE" "$scratch/managed-checkout/secrets/signing/secret.key"
unset HOSTENV_SIGNING_KEY_FILE
stop_service
# Restart against the installed baseline with queued deployment history.
[[ $(managed_db -c "SELECT version FROM local.schema_version") == 2 ]] || fail "Check the provider schema version before restarting."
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
# Leave the automatic retry in place. Allow time for the 30-second delay
# as well as preparation and publication with the renewed account.
deadline=$((SECONDS + 30 + worker_wait_seconds))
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
UPDATE repository.hook_registrations SET webhook_url = :'url', webhook_id = '805' FROM projects
WHERE hook_registrations.project_id = projects.id AND projects.flake_input = 'acme__site';
UPDATE repository.hook_owners SET user_id = (SELECT id FROM users WHERE gitlab_user_id = 43)
FROM projects WHERE hook_owners.project_id = projects.id AND projects.flake_input = 'acme__site';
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
  managed_db -c "UPDATE repository.hook_registrations SET update_retry_at = now() WHERE webhook_id = '805'"
  wait_for latest_rename_rejected "$code" false
done
[[ $(managed_db -c "SELECT 'https://renamed.hosting.test/webhook/$address' = ANY (possible_webhook_urls) FROM webhooks WHERE webhook_id = '805'") == t ]] ||
  fail "Trying a third address discarded the unconfirmed address GitLab still uses."
rm "$scratch/reject-next-rename"
managed_db -c "UPDATE repository.hook_registrations SET update_retry_at = now() WHERE webhook_id = '805'"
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
UPDATE repository.hook_registrations SET webhook_url = replace(replace(webhook_url, 'renamed.hosting.test', 'hosting.test'), 'latest.hosting.test', 'hosting.test'),
  update_target = NULL, update_token_id = NULL, update_retry_at = NULL, update_error = NULL, possible_webhook_urls = '{}';
UPDATE repository.hook_owners SET user_id = (SELECT user_id FROM provider_git_account)
FROM projects WHERE hook_owners.project_id = projects.id AND projects.flake_input = 'acme__site';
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

reject_unprepared_move() {
  local revision=$1 reason=$2
  if "$service" --begin-handoff "$move_base" "$revision" --config "$scratch/handoff-source.json" > "$scratch/handoff-error.log" 2>&1; then
    fail "The source accepted an unprepared move despite a mismatch in $reason."
  fi
  grep -Fq "$reason" "$scratch/handoff-error.log" &&
    [[ $(managed_db -c "SELECT state = 'open' AND NOT EXISTS (SELECT FROM provider_move) FROM provider_queue_state") == t ]] &&
    [[ $(readlink "$scratch/managed-checkout/.hostenv-provider/provider-plan") == "$before_move" ]] ||
    fail "Expected rejection before pausing or selecting a generation for $reason. $(cat "$scratch/handoff-error.log")"
}
before_move=$(readlink "$scratch/managed-checkout/.hostenv-provider/provider-plan")
cp "$scratch/managed-checkout/generated/plan.json" "$scratch/access-plan"
reject_unprepared_move "$reviewed_revision" 'evaluated plan differs'
rm "$scratch/access-plan"
cp "$scratch/reservations.jq" "$scratch/published-reservations.jq"
echo '| .main.virtualHosts += ["unpublished.hosting.test"]' >> "$scratch/reservations.jq"
reject_unprepared_move "$reviewed_revision" 'branch lacks reservations'
mv "$scratch/published-reservations.jq" "$scratch/reservations.jq"
# Tack removes this obsolete lock during planning. The branch must already
# contain the reviewed inputs when a move starts.
echo '{}' > "$scratch/reviewed-move/generated/flake.lock"
git -C "$scratch/reviewed-move" add -f generated/flake.lock
git -C "$scratch/reviewed-move" -c user.name=Fixture -c user.email=fixture@example.test \
  commit -qm 'Leave a stale deployment lock in the move.'
reject_unprepared_move "$(git -C "$scratch/reviewed-move" rev-parse HEAD)" 'updated generated/flake.lock'
git -C "$scratch/reviewed-move" switch -q --detach "$reviewed_revision"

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
  [[ $(managed_db -c "SELECT waiting_for_host_key AND deploy_commit IS NULL AND EXISTS(SELECT FROM deployment.waiting_connections WHERE hold_id=e.ssh_hold_id AND destination LIKE '%wrong.test%')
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
      AND scope = 'WholeFleet'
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
# Fail after the store paths have been checked and rooted, before the move
# can be recorded. The service must release only its temporary links.
temporary_roots="$scratch/managed-checkout/.hostenv-provider/handoff-temporary"
if "$service" --begin-handoff "$move_base" "$reviewed_revision" --config "$scratch/handoff-source.json" > "$scratch/handoff-error.log" 2>&1; then
  fail "The move started without a place to save the source ticket."
fi
grep -Fq 'handoffReservationFile' "$scratch/handoff-error.log" &&
  [[ -d $temporary_roots && -z $(find "$temporary_roots" -type l -print -quit) ]] ||
  fail "Failed preparation left temporary generation roots. $(cat "$scratch/handoff-error.log")"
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
wait_for waiting_on_lock 'INSERT INTO deployment.webhook_events%'
source_profile="$scratch/managed-checkout/.hostenv-provider"
prepared_before=$(find "$source_profile" -name inputs -type l -printf '%p %l\n' | sort)
selected_before=$(readlink "$source_profile/provider-plan")
begin_move &
pause_pid=$!
wait_for waiting_on_lock 'SELECT state FROM local.provider_queue_state FOR UPDATE'
managed_db -c "SELECT pg_cancel_backend(pid) FROM pg_stat_activity WHERE application_name = 'handoff-test-queue-lock'" >/dev/null
wait "$queue_lock_pid" || true
wait "$in_flight_pid"
wait "$pause_pid"
[[ $(readlink "$source_profile/provider-plan") == "$selected_before" &&
   $(find "$source_profile" -name inputs -type l -printf '%p %l\n' | sort) == "$prepared_before" ]] ||
  fail "Starting the move selected a generation or changed the source's saved preparations."
[[ $(stat -c '%a' "$scratch/source-reservation.json.source") == 600 ]] &&
  jq -e --slurpfile original "$handoff_credentials" '. == $original[0]' "$scratch/source-reservation.json.source" >/dev/null ||
  fail "Starting a manual move did not save the private source ticket for cutover."
handoff_id=$(jq -er '.handoff' "$handoff_credentials")
[[ -n $(find "$temporary_roots" -type l -print -quit) ]] ||
  fail "The source did not keep the generations rooted for the recorded move."
[[ $(git_origin rev-parse main) == "$move_base" ]] &&
  [[ $(git -C "$scratch/managed-checkout" rev-parse "refs/hostenv/handoffs/$handoff_id") == "$reviewed_revision" ]] &&
  [[ $(managed_db -c "SELECT source_node || '|' || destination_node || '|' || phase FROM provider_handoff_source") == 'node1|node2|preparing' ]] ||
  fail "The source did not preserve the reviewed move without publishing it."
[[ $(managed_db -c 'SELECT count(*) FROM webhook_events') == 1 ]] ||
  fail "The pause did not wait for a delivery already saving to the normal queue."

token_delivery 202 "$address" db-token
[[ $(provider_delivery refs/heads/main) == 202 ]] ||
  fail "The source rejected a provider push while buffering was active."
[[ $(managed_db -c 'SELECT count(*) FROM local.forwarding_queue q JOIN repository.hook_registrations h ON h.hook_id=q.webhook_id WHERE q.acknowledged_at IS NULL AND h.project_id IS NOT NULL') == 1 ]] &&
  [[ $(managed_db -c 'SELECT count(*) FROM local.forwarding_queue q JOIN repository.hook_registrations h ON h.hook_id=q.webhook_id WHERE q.acknowledged_at IS NULL AND h.project_id IS NULL') == 1 ]] &&
  [[ $(managed_db -c 'SELECT sum(generation) FROM webhook_events') == 1 ]] &&
  provider_queue_empty ||
  fail "The source did not buffer both project and provider pushes separately from the worker queue."

stop_service
start_service
[[ $(managed_db -c 'SELECT count(*) FROM local.forwarding_queue WHERE acknowledged_at IS NULL') == 2 ]] ||
  fail "The web service lost a saved delivery after a restart."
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

createdb -h "$scratch" hostenv_destination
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
INSERT INTO deployment.holds(provider_id,operation_id,reason)
 SELECT provider_id,operation_id,'ssh' FROM deployment.next_deliveries WHERE queue_number IS NOT NULL
 RETURNING id AS hold \gset
INSERT INTO deployment.waiting_connections(provider_id,hold_id,position,server_name,destination)
 SELECT fixture.provider_id(),:'hold',n,c->>0,c->>1 FROM jsonb_array_elements(:'pending'::jsonb) WITH ORDINALITY t(c,n);
INSERT INTO deployment.connection_arguments(provider_id,hold_id,connection_number,position,argument)
 SELECT fixture.provider_id(),:'hold',n,i,argument FROM jsonb_array_elements(:'pending'::jsonb) WITH ORDINALITY t(c,n)
 CROSS JOIN LATERAL jsonb_array_elements_text(c->2) WITH ORDINALITY a(argument,i);
UPDATE webhook_events SET waiting_for_host_key=true,ssh_hold_id=:'hold';
SQL
managed_db -c "UPDATE provider_branch_deployment SET retry_at = '2099-01-01 12:00:00+00', status = 'Fleet deployment failed'"
queued_commit=$(git -C "$scratch/managed-checkout" -c user.name=Fixture -c user.email=fixture@example.test \
  commit-tree "$move_base^{tree}" -p "$move_base" -m 'A queued unpublished update.')
managed_db -v "base=$move_base" -v "proposed=$queued_commit" -v "url=https://$gitlab_host/example/provider.git" <<'SQL'
INSERT INTO provider_publication (provider_id,singleton,event_id,generation,provider_url,provider_branch,base_commit,proposed_commit,scope)
SELECT provider_id,true,id,generation,:'url','main',:'base',:'proposed','WholeFleet' FROM webhook_events;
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
token_delivery 202 "$address" db-token
[[ $(managed_db -c 'SELECT count(*) FROM local.forwarding_queue WHERE acknowledged_at IS NULL') == 3 ]] ||
  fail "The web service acknowledged a push during the database copy without saving it."
touch "$scratch/resume-snapshot"
wait "$snapshot_pid"
[[ $snapshot_protected == t ]] ||
  fail "Schema setup could acquire the schema lock while the source was taking a database snapshot."

managed_db -c "UPDATE provider_queue_state SET state = 'closed'"
token_delivery 503 "$address" db-token
[[ $(provider_delivery refs/heads/main) == 503 ]] &&
  [[ $(managed_db -c 'SELECT count(*) FROM local.forwarding_queue WHERE acknowledged_at IS NULL') == 3 ]] ||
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
expect_startup_error "$scratch/destination.json" 'regular file owned by' "$scratch/reserve-permissions.log"
chmod 0600 "$scratch/destination-reservation.json"
mv "$scratch/destination-reservation.json" "$scratch/saved-reservation"
ln -s "$scratch/missing" "$scratch/destination-reservation.json"
expect_startup_error "$scratch/destination.json" 'symbolic link' "$scratch/reserve-link.log"
mv -fT "$scratch/saved-reservation" "$scratch/destination-reservation.json"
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
destination_db() { fixture_psql -h "$scratch" -d "$destination_database" -X -qAt -v ON_ERROR_STOP=1 "$@"; }
[[ $(destination_db -c 'SELECT state, handoff_id, reviewed_commit FROM provider_queue_state JOIN provider_handoff_destination USING (singleton)') == "closed|$handoff_id|$reviewed_revision" ]] ||
  fail "The destination startup replaced the saved handoff reservation."

restore_snapshot() {
  "$service" --restore-handoff-snapshot "$handoff_id" "$reviewed_revision" --config "$scratch/destination.json" < "$archive"
}
install_fixtures destination_db
destination_db -c 'ALTER TABLE repository.projects ADD COLUMN other_schema_column text'
if restore_snapshot > "$scratch/restore.log" 2>&1 ||
  ! grep -Fq 'same schema' "$scratch/restore.log"; then
  cat "$scratch/restore.log" >&2
  fail "The restore did not reject a destination with a different schema."
fi
destination_db -c 'ALTER TABLE repository.projects DROP COLUMN other_schema_column'
destination_db -c "INSERT INTO repository.providers(name) VALUES ('other')"
if restore_snapshot > "$scratch/restore.log" 2>&1 ||
  ! grep -Fq 'already contains data' "$scratch/restore.log"; then
  cat "$scratch/restore.log" >&2
  fail "The restore did not reject a populated destination database."
fi
destination_db -c 'DELETE FROM repository.providers'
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
[[ $(destination_db -c 'SELECT count(*) FROM local.forwarding_queue WHERE acknowledged_at IS NULL') == 0 ]] &&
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
[[ $(admin-client -s -o "$scratch/response" -w '%{http_code}' --unix-socket "$scratch/destination.sock" \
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
released_move_roots() {
  [[ -z $(find "$temporary_roots" -type l -print -quit) ]]
}
wait_for released_move_roots
[[ $(managed_db -c 'SELECT node FROM provider_cancelled_destination') == node2 ]] ||
  fail "The old server did not protect the cancelled copy before reopening deployments."
[[ $(managed_db -c 'SELECT generation = 3 AND waiting_for_host_key FROM webhook_events') == t ]] &&
  [[ $(managed_db -c 'SELECT count(*) FROM local.forwarding_queue WHERE acknowledged_at IS NULL') == 0 ]] &&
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
createdb -h "$scratch" "$destination_database"
jq --arg db "host=$scratch dbname=$destination_database" --arg checkout "$scratch/imported-checkout" \
  '.dbUri = $db | .dataDir = $checkout' \
  "$scratch/destination.json" > "$scratch/destination-retry.json"
mv "$scratch/destination-retry.json" "$scratch/destination.json"
cp "$scratch/reviewed-move/generated/plan.json" "$scratch/candidate-plan.json"
echo '{"updated":true}' > "$scratch/lock-content"
managed_db <<'SQL'
WITH released AS (
  INSERT INTO deployment.events(provider_id,operation_id,sequence_number,event_type)
  SELECT h.provider_id,h.operation_id,max(e.sequence_number)+1,'released' FROM deployment.holds h
  JOIN webhook_events w ON w.ssh_hold_id=h.id JOIN deployment.events e ON e.operation_id=h.operation_id
  GROUP BY h.provider_id,h.operation_id RETURNING provider_id,operation_id,sequence_number
)
UPDATE deployment.holds h SET released_at=now(),resolution_sequence=r.sequence_number FROM released r
 WHERE h.operation_id=r.operation_id AND h.reason='ssh' AND h.released_at IS NULL;
UPDATE webhook_events SET waiting_for_host_key=false,ssh_hold_id=NULL,available_at=now();
SQL
export HOSTENV_HANDOFF_FIXTURES
HOSTENV_HANDOFF_FIXTURES=$(realpath "$tests")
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
      SELECT phase = 'preparing' AND operator_detail = '' AND staged AND preparation_error = ''
      FROM provider_handoff_source JOIN provider_publication ON event_id = trigger_event AND generation = trigger_generation") == t ]] &&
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
  [[ $(destination_db -c "SELECT proposed_commit, deploy_commit IS NULL, scope = 'WholeFleet' FROM provider_publication") == "$reviewed_revision|t|t" ]] &&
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
# A partial restore must leave responsibility with the source, even if the
# checkout has already been created and the initial import succeeded.
refuse_incomplete_move() {
  if take_over > "$scratch/handoff-error.log" 2>&1; then
    fail "The destination took over without $1."
  fi
  grep -Fq "$1" "$scratch/handoff-error.log" && destination_closed &&
    [[ $(managed_db -c "SELECT phase FROM provider_handoff_source") == preparing ]] &&
    [[ $(git_origin rev-parse main) == "$move_base" ]] ||
    fail "The incomplete transfer did not identify $1 and leave the source responsible. $(cat "$scratch/handoff-error.log")"
}
imported="$scratch/imported-checkout"
destination_db -c "UPDATE provider_handoff_destination SET ownership_hash=repeat('0',64)"
refuse_incomplete_move 'ownership hash'
destination_db -c "UPDATE provider_handoff_destination SET ownership_hash='$(jq -er .ownershipHash "$handoff_credentials")'"
mv "$imported/state.json" "$scratch/latest-state"
refuse_incomplete_move state.json
mv "$scratch/latest-state" "$imported/state.json"
destination_db -c "UPDATE webhook_events SET waiting_for_host_key = true"
refuse_incomplete_move 'deployment.webhook_events key'
destination_db -c "UPDATE webhook_events SET waiting_for_host_key = false"
move_path=$(jq -er .generation "$handoff_credentials")
# The correct proposal under the next number is still an unexpected
# change before transfer. It cannot stand in for the ownership receipt.
selected="$imported/.hostenv-provider/provider-plan"
next=1
while [[ -L $selected-$next-link ]]; do ((next+=1)); done
ln -s "$move_path" "$selected-$next-link"
refuse_incomplete_move 'source profile'
rm "$selected-$next-link"
mv "$move_path" "$move_path.saved"
refuse_incomplete_move "$move_path"
mv "$move_path.saved" "$move_path"
# Simulate damage during the restore as the database owner. The worker
# cannot update previous events through the progress view.
changed_event=$(destination_db -c "SELECT event_id FROM deployment.progress WHERE tag='Activated' ORDER BY sequence DESC LIMIT 1")
[[ -n $changed_event ]] || fail "The source did not record an activation before the move."
change_activation() {
  destination_db -v "event=$changed_event" -v "label=$1" <<'SQL'
BEGIN;
ALTER TABLE deployment.progress DISABLE TRIGGER USER;
UPDATE deployment.progress SET tag=:'label' WHERE event_id=:'event';
ALTER TABLE deployment.progress ENABLE TRIGGER USER;
-- The independent review must catch a change even if the row inventory
-- was rebuilt from the damaged history.
UPDATE handoff.copy_rows c SET row_digest=i.row_digest FROM handoff.inventory() i
WHERE c.relation_name='deployment.progress' AND c.relation_name=i.relation_name AND c.key_digest=i.key_digest;
COMMIT;
SQL
}
change_activation ApplicationVerified
refuse_incomplete_move 'migration evidence'
change_activation Activated
jq '.generation += "-other"' "$handoff_credentials" > "$scratch/wrong-ticket"
chmod 600 "$scratch/wrong-ticket"
if "$service" --take-over-handoff "$scratch/wrong-ticket" --config "$scratch/destination.json" >"$scratch/handoff-error.log" 2>&1; then
  fail "The destination took over with the wrong generation in its ticket."
fi
grep -Fq "$move_path" "$scratch/handoff-error.log" || fail "The ticket refusal did not identify the reviewed generation."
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
before=$(readlink "$selected")
touch "$scratch/fail-between-links"
if take_over >"$scratch/handoff-error.log" 2>&1; then
  fail "The destination opened deployments before selecting the numbered generation."
fi
destination_closed && [[ $(readlink "$selected") == "$before" ]] &&
  [[ $(destination_db -c 'SELECT receipt_received FROM provider_handoff_destination') == t ]] ||
  fail "The old selection or receipt was lost between profile links. $(cat "$scratch/handoff-error.log")"
numbered=$(find "$(dirname "$selected")" -name 'provider-plan-*-link' -lname "$move_path")
[[ -L $numbered ]] || fail "The interrupted switch did not create exactly one numbered link to $move_path."
rm "$scratch/fail-between-links"
touch "$scratch/fail-after-switch"
if take_over >"$scratch/handoff-error.log" 2>&1; then
  fail "The destination opened deployments after losing the profile switch reply."
fi
destination_closed && [[ $(readlink -e "$selected") == "$move_path" ]] &&
  [[ $(readlink "$selected") == "$(basename "$numbered")" ]] &&
  [[ $(destination_db -c 'SELECT receipt_received FROM provider_handoff_destination') == t ]] ||
  fail "The selected generation or receipt was lost after an interrupted profile switch. $(cat "$scratch/handoff-error.log")"
number=$(readlink "$selected")
rm "$scratch/fail-after-switch"
stop_service
start_service
take_over
take_over
[[ $(readlink "$selected") == "$number" ]] || fail "Recovering the switch published another generation."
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
[[ $(admin-client -s -o "$scratch/response" -w '%{http_code}' --unix-socket "$scratch/destination.sock" \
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
  destination_db -c "UPDATE identity.provider_memberships SET role='admin' WHERE user_id=(SELECT person FROM fixture.users WHERE gitlab_user_id=43)"
  [[ $(renew_destination_token user) == 302 ]] ||
    fail "The destination refused to reconnect the project administrator."
  touch "$scratch/private-settings"
  review_access() {
    admin-client -s --max-time 15 --unix-socket "$scratch/destination.sock" --cookie "hostenv_session=$admin_session" \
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
[[ $(managed_db -c 'SELECT count(*) FROM local.forwarding_queue WHERE acknowledged_at IS NULL') == 1 ]] &&
  [[ $(destination_db -c 'SELECT count(*) FROM provider_forwarded_delivery') == 1 ]] &&
  [[ $(destination_db -c 'SELECT generation FROM webhook_events') == "$((generation_before_forward + 1))" ]] ||
  fail "The lost receipt did not leave one accepted delivery at the destination and its copy at the source."
callback_handoff --drain-handoff
[[ $(managed_db -c 'SELECT count(*) FROM local.forwarding_queue WHERE acknowledged_at IS NULL') == 0 ]] &&
  [[ $(destination_db -c 'SELECT generation FROM webhook_events') == "$((generation_before_forward + 1))" ]] ||
  fail "Forwarding the same delivery again duplicated it or left it in the source buffer."

# A transferred source must keep buffering until it can read its own private ticket.
ticket_rejected() {
  [[ $(managed_db -c "SELECT state = 'buffering' AND NOT drain_completed AND operator_detail LIKE '%$1%' FROM provider_queue_state JOIN provider_handoff_source USING (singleton)") == t ]] &&
    [[ ! -e "$scratch/cutover-started" ]]
}
chmod 0644 "$handoff_credentials"
"$service" --worker --config "$scratch/automatic-source.json" >> "$scratch/service.log" 2>&1 &
worker_pid=$!
wait_for ticket_rejected 'regular file owned by'
chmod 0600 "$handoff_credentials"
mv "$handoff_credentials" "$scratch/saved-source-ticket"
ln -s "$scratch/saved-source-ticket" "$handoff_credentials"
managed_db -c 'UPDATE provider_handoff_source SET next_check_at = NULL'
wait_for ticket_rejected 'symbolic link'
mv -fT "$scratch/saved-source-ticket" "$handoff_credentials"
managed_db -c 'UPDATE provider_handoff_source SET next_check_at = NULL'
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
[[ $(managed_db -c 'SELECT count(*) FROM local.forwarding_queue WHERE acknowledged_at IS NULL') == 0 ]] &&
  [[ $(destination_db -c 'SELECT count(*) FROM provider_forwarded_delivery') == 2 ]] &&
  [[ $(destination_db -c "SELECT retired AND state = 'open' FROM provider_queue_state JOIN provider_handoff_destination USING (singleton)") == t ]] &&
  [[ $(cat "$scratch/handoff-deployment-commits") == "$(git_origin rev-parse main)" ]] &&
  [[ $(destination_db -c 'SELECT count(*) FROM provider_publication') == 0 ]] &&
  [[ $(destination_db -c "SELECT generation > $trigger_generation FROM webhook_events") == t ]] ||
  fail "The destination did not finish the saved project deployment after retirement or keep the later project delivery queued."
stop_peer

# Replay a saved request from the previous placement through the new worker.
# The automatic retry should use the new plan. An explicit generation must
# still use its own activation without selecting that generation again.
previous=$(readlink -e "$scratch/managed-checkout/.hostenv-provider/provider-plan")
active=$(readlink -e "$selected")
destination_db -c "UPDATE webhook_events SET available_at=now()+interval '1 day'"
for requested in "" "$previous"; do
  expected=${requested:-$active}
  git -C "$imported" update-ref "refs/hostenv/proposals/$move_base" "$move_base"
  destination_db -v "base=$move_base" -v "requested=$requested" -v "url=https://$gitlab_host/example/provider.git" <<'SQL'
WITH delivery AS (
  INSERT INTO webhook_events (provider_id,project_id)
  SELECT provider_id,id FROM projects WHERE flake_input='fixture__new' RETURNING provider_id,id,generation
), pending AS (
  SELECT *,fixture.schedule(id,generation) FROM delivery
)
INSERT INTO provider_publication (provider_id,singleton,event_id,generation,provider_url,provider_branch,base_commit,proposed_commit,deploy_commit,scope,profile_name,expected_server,requested_generation)
SELECT provider_id,true,id,generation,:'url','main',:'base',:'base',:'base','OneProfile','registration','node1',nullif(:'requested','') FROM pending;
SQL
  [[ $(destination_db -c 'SELECT count(*) FROM provider_publication') == 1 ]] || fail "Missing the original project request."
  : >"$scratch/activated"
  "$service" --worker --config "$scratch/destination-worker.json" >> "$scratch/service.log" 2>&1 &
  destination_worker_pid=$!
  request_finished() {
    [[ $(destination_db -c 'SELECT count(*) FROM provider_publication') == 0 ]] ||
      [[ -n $(destination_db -c 'SELECT failure FROM webhook_events JOIN provider_publication ON event_id=id') ]]
  }
  wait_for request_finished
  # Let the worker release the Git proposal before stopping between deliveries.
  printf 'finished-%s\n' "$destination_worker_pid" > "$scratch/destination-generation"
  wait "$destination_worker_pid"
  destination_worker_pid=
  [[ $(destination_db -c 'SELECT count(*) FROM provider_publication') == 0 ]] &&
    ! git -C "$imported" show-ref --verify --quiet "refs/hostenv/proposals/$move_base" &&
    [[ $(cat "$scratch/activated") == '"node1"."registration"' ]] &&
    [[ $(readlink -e "$selected") == "$active" ]] &&
    grep -Fq "path:$expected?dir=generated#\"node1\".\"registration\"" "$scratch/nix.log" ||
    fail "The retry at $expected did not keep the original profile and current selection. $(destination_db -c 'SELECT failure,failure_details FROM webhook_events')"
done

if [[ -n ${HOSTENV_TEST_NIX:-} && ! -e "$scratch/checked-evaluator-settings" ]]; then
  fail "The service did not exercise the evaluator with conflicting system credentials."
fi
echo "Provider handoff tests passed."
