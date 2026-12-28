#!/usr/bin/env bash
set -euo pipefail
tests=$(dirname "${BASH_SOURCE[0]}")
source "$tests/fixture.sh"
source "$tests/provider.sh"
source "$tests/worker.sh"
operations=$2
connect_provider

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

source "$tests/access.sh"
source "$tests/comparison.sh"
source "$tests/test-worker-status.sh"

preview_finished() {
  key_page_shows 'id="key-setup"' && ! grep -Fq 'Preparing preview' "$scratch/response"
}

cp "$scratch/provider-origin/flake.nix" "$scratch/original-key-flake"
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
review=$(grep -oE '/ui/repository-access\?branch&scope=[0-9a-f]{64}&servers' "$scratch/response" | head -1)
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
  grep -Fq "$review" "$scratch/response" && grep -Fq 'Prepare again' "$scratch/response" ||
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
  grep -Fq "$review" "$scratch/response" && grep -Fq 'Prepare again' "$scratch/response" ||
  fail "A partial correction must keep plan recovery available and limit manual edits to node2."
touch "$scratch/preview-unavailable"
[[ $(repository_post service access) == '302 '* ]] && key_page_shows 'Could not look up the branch on GitLab.' &&
  grep -Fq 'Hostenv couldn’t confirm the current deployment keys.' "$scratch/response" &&
  ! grep -Eq 'Which servers need the key|Find the key list for|Open <code>flake.nix</code>' "$scratch/response" &&
  grep -Fq "$review" "$scratch/response" && grep -Fq 'Prepare again' "$scratch/response" ||
  fail "A failed comparison must keep plan recovery available without recommending edits to unconfirmed servers."
rm "$scratch/preview-unavailable"
[[ $(repository_post service access) == '302 '* ]] && key_page_shows 'Find the key list for node2' &&
  grep -Fq "$review" "$scratch/response" ||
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
CREATE TRIGGER reject_invalidation BEFORE UPDATE ON local.provider_repository_check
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
managed_db -c 'DROP TRIGGER reject_invalidation ON local.provider_repository_check; DROP FUNCTION reject_invalidation()'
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
  grep -Fq 'deploy --dry-run' "$scratch/response" &&
  grep -Fq 'nix run .#provider-cli -- deploy' "$scratch/response" &&
  ! grep -Eq 'Copy public key|Find the key list for|Which servers need the key' "$scratch/response" ||
  fail "With SSH sign-in refused, confirming the published key hid the deployment steps or offered to add it again."
git_origin reset -q --hard "$published_key_commit"

rm "$scratch/ssh-auth-fails"
# Several GitLab events can name ancestors of the same reviewed tip.
branch_push() {
  local after=$2 ref=${3:-refs/heads/main}
  [[ $(http -H "X-Gitlab-Token: $provider_token" -H "X-Gitlab-Event-UUID: $1" -H 'Content-Type: application/json' \
    --data "{\"object_kind\":\"push\",\"project_id\":1,\"ref\":\"$ref\",\"before\":\"$key_base\",\"after\":\"$after\"}" http://localhost/webhook/provider) == 202 ]] ||
    fail "The provider rejected delivery $1 for $ref."
}
for n in 3 2 1 1; do
  branch_push "batch-$n" "$(git_origin rev-parse main~$n)"
done
branch_push outside-history ffffffffffffffffffffffffffffffffffffffff
branch_push unrelated "$key_base" refs/heads/staging
[[ $(managed_db -c "SELECT ignored_reason FROM repository.deliveries WHERE external_delivery_id='unrelated'") == *refs/heads/staging* ]] ||
  fail "The service did not explain why the staging push matched no subscription."
# The repository setup tests run before starting the deployment worker.
start_embedded_worker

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

register_project
key_commit=$(git_origin rev-parse main)
[[ $(managed_db -c "SELECT count(*) FROM provider_published_push WHERE ref = 'refs/heads/main' AND before_commit = '$key_base' AND after_commit = '$key_commit'") == 1 ]] ||
  fail "Publishing the deployment key did not record its exact push transition."
push_delivery refs/heads/main "$key_base" "$key_commit"
managed_empty || fail "The deployment key push queued an automatic deployment."
wait_for provider_queue_empty
[[ $(cat "$scratch/fleet-deployment-commits") == "$key_commit" &&
   $(git -C "$scratch/managed-checkout" rev-parse HEAD) == "$key_commit" ]] ||
  fail "Setting up the provider webhook did not deploy a branch change that had no webhook delivery."
[[ $(managed_db -c "SELECT count(*), count(DISTINCT r.commit_hash), count(DISTINCT l.operation_id)
  FROM repository.deliveries d JOIN repository.pushes p ON p.delivery_id=d.id
  JOIN repository.revisions r ON r.id=p.after_revision_id JOIN deployment.delivery_operations l ON l.delivery_id=d.id
  JOIN deployment.deployments a ON a.operation_id=l.operation_id WHERE d.external_delivery_id LIKE 'batch-%'") == '3|3|1' &&
   $(managed_db -c "SELECT count(*) FROM deployment.unchecked u JOIN deployment.holds h USING (provider_id,operation_id)
     WHERE pushed_revision=repeat('f',40) AND released_at IS NULL") == 1 ]] ||
  fail "Check that one deployment covered the three reachable pushes once and kept the missing revision on hold."
: > "$scratch/fleet-deployment-commits"

expire_admin_oauth() {
  managed_db -c "UPDATE identity.credentials SET expires_at = now() - interval '1 week' WHERE connection_id =
    (SELECT connection_id FROM gitlab_tokens JOIN users ON user_id = users.id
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
# GitLab accepted this renewal but the gateway lost the reply. A
# second request must not send the potentially spent token again.
expire_admin_oauth
: > "$scratch/oauth-attempts"
touch "$scratch/oauth-lost-reply"
[[ $(setup_provider_webhook "$admin_csrf") == 409 ]] ||
  fail "The webhook setup succeeded without the replacement access token."
rm "$scratch/oauth-lost-reply"
[[ $(setup_provider_webhook "$admin_csrf") == 409 &&
   $(cat "$scratch/oauth-current-refresh") == fixture-refresh-3 &&
   $(wc -l < "$scratch/oauth-attempts") == 1 &&
   $(managed_db -c "SELECT renewal_pending FROM identity.credentials WHERE connection_id IN (SELECT connection_id FROM gitlab_tokens WHERE token='fixture-access-2')") == t ]] ||
  fail "The service repeated or forgot the renewal after a gateway timeout."
[[ $(http "$callback?code=admin&state=$(new_oauth_state)") == 302 ]] ||
  fail "Could not restore the fixture's sign-in for the following tests."

# Failure cannot grant permission to deploy the fleet.
touch "$scratch/escalate-project"
printf '{"escalated":true}\n' > "$scratch/lock-content"
token_delivery 202 "$address" db-token
wait_for managed_retry
scoped_revision=$(managed_db -c "SELECT deploy_commit FROM provider_publication WHERE scope = 'OneProfile'")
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
profile="$scratch/managed-checkout/.hostenv-provider/provider-plan"
previous=$(readlink -e "$profile")
touch "$scratch/fail-branch-lookup"
resume_managed
lookup_failed() { [[ $(managed_db -c "SELECT status LIKE '%Fixture cannot fetch the provider branch%' FROM provider_worker") == t ]]; }
wait_for lookup_failed
[[ $(readlink -e "$profile") == "$previous" &&
   $(managed_db -c 'SELECT proposed_commit FROM provider_publication WHERE deploy_commit IS NULL') == "$proposal" ]] ||
  fail "A failed branch lookup discarded the saved proposal or changed the selection."
rm "$scratch/fail-branch-lookup"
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
previous=$(readlink -e "$profile")
rm "$scratch/reject-push"
resume_managed
wait_for managed_retry
[[ $(managed_db -c 'SELECT count(*) FROM provider_publication') == 0 &&
   $(managed_db -c "SELECT failure LIKE '%branch changed%' OR failure_details LIKE '%branch changed%' FROM webhook_events") == t &&
   $(readlink -e "$profile") == "$previous" ]] ||
  fail "The competing push should require another plan and preserve the previous selection."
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
managed_db -c "UPDATE repository.access_grants SET revoked_at=clock_timestamp() WHERE id IN (SELECT grant_id FROM repository.active_reads WHERE consumer='fixture__new')"

install_rejection_hook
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
# The worker must discard the rejected proposal, publish the new one,
# deploy it and acknowledge the delivery before the queue is empty.
wait_attempts=450 wait_for managed_empty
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
wait_for fleet_attempts 2
wait_for fleet_retry

stop_service
start_service
token_delivery 202 "$address" db-token
git_origin -c user.name=Fixture -c user.email=fixture@example.test commit --allow-empty -qm 'Correct the fleet plan.'
fixed_fleet=$(git_origin rev-parse main)
rm "$scratch/fail" "$scratch/fail-fleet"
queue_provider_deployment
# A new push must respect the original retry deadline. Request an early
# retry so the fleet can cover the project before its own timer expires.
[[ $(http --cookie "hostenv_session=$admin_session" --data "csrf=$admin_csrf&action=retry&scope=provider" "$retry_url") == 302 ]] ||
  fail "The administrator could not retry the corrected fleet deployment."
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

if [[ -n ${HOSTENV_TEST_NIX:-} && ! -e "$scratch/checked-evaluator-settings" ]]; then
  fail "The service did not exercise the evaluator with conflicting system credentials."
fi
echo "Provider publication tests passed."
