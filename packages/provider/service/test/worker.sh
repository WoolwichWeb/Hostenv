# The worker may fetch the branch and prepare a full project deployment
# before it reports a result or asks for SSH approval. Poll every 100 ms.
worker_wait_seconds=45
wait_attempts=$((worker_wait_seconds * 10))

start_embedded_worker() {
  stop_service
  jq '.workerGenerationFile = null' "$scratch/config.json" > "$scratch/embedded.json"
  mv "$scratch/embedded.json" "$scratch/config.json"
  mkdir -p "$scratch/managed-checkout/secrets/signing"
  printf 'fixture signing key\n' > "$scratch/managed-checkout/secrets/signing/secret.key"
  printf '/secrets/signing/\n' >> "$scratch/managed-checkout/.git/info/exclude"
  start_service
}

register_project() {
  managed_db -v fixture_host="$gitlab_host" <<'SQL'
INSERT INTO projects (org, project, git_host, repo_id, repo_url, repo_path, flake_input, webhook_address)
VALUES ('acme','site',:'fixture_host',1,'https://' || :'fixture_host' || '/example/provider.git','example/provider','acme__site','project-' || lpad('1',48,'0'));
INSERT INTO webhooks (project_id, secret) SELECT id, 'db-token' FROM projects;
INSERT INTO gitlab_tokens (user_id, project_id, git_host, token, scopes)
SELECT users.id, projects.id, projects.git_host, 'registration-token', 'api read_repository'
FROM users JOIN projects ON users.gitlab_host = projects.git_host WHERE users.role = 'admin' AND projects.repo_id = 1;
SQL
}

managed_retry() { [[ $(managed_db -c 'SELECT count(*) FROM webhook_events WHERE available_at > now()') == 1 ]]; }
managed_pending() { [[ $(managed_db -c 'SELECT count(*) FROM provider_publication WHERE deploy_commit IS NULL') == 1 ]]; }
managed_empty() { [[ $(managed_db -c 'SELECT count(*) FROM webhook_events') == 0 ]]; }
branch_seen() {
  [[ $(managed_db -c 'SELECT seen_commit FROM provider_branch_deployment') == "$1" ]]
}
fleet_retry() {
  [[ $(managed_db -c "SELECT status FROM provider_branch_deployment") == "Fleet deployment failed" ]]
}
resume_managed() { managed_db -c 'UPDATE webhook_events SET available_at = now()'; }
push_delivery() {
  local ref=$1 before=$2 after=$3
  [[ $(http -H 'X-Gitlab-Token: db-token' -H 'Content-Type: application/json' \
    --data "{\"ref\":\"$ref\",\"before\":\"$before\",\"after\":\"$after\"}" "http://localhost/webhook/$address") == 202 ]] ||
    fail "The provider rejected a push notification for $ref from $before to $after."
}
provider_delivery() {
  local ref=$1 token=${2:-$provider_token} project_id=${3:-1}
  http -H "X-Gitlab-Token: $token" -H 'Content-Type: application/json' \
    --data "{\"object_kind\":\"push\",\"project_id\":$project_id,\"ref\":\"$ref\"}" "http://localhost/webhook/provider"
}
queue_provider_deployment() {
  [[ $(provider_delivery refs/heads/main) == 202 ]] ||
    fail "The service did not accept the provider branch webhook."
}
provider_queue_empty() {
  [[ $(managed_db -c 'SELECT retry_at IS NULL FROM provider_branch_deployment') == t ]]
}

add_managed_project() {
  local branch=deploy%2Fproduction
  if (($#)); then branch=$1; fi
  http --cookie "hostenv_session=$admin_session" --data "csrf=$admin_csrf&repo_id=702&org=fixture&project=new&branch=$branch" http://localhost/ui/add-project
}

fleet_attempts() { [[ $(wc -l < "$scratch/fleet-deployment-commits") == "$1" ]]; }

install_rejection_hook() {
  reject_hook="$scratch/provider-origin/.git/hooks/pre-receive"
  printf '#!%s\n' "$BASH" > "$reject_hook"
  cat >> "$reject_hook" <<'HOOK'
while read -r _ revision _; do
  if git show "$revision:.tack/pins.lock.json" | jq -e '.acme__site.rejected'; then
    printf '%s\n' 'The fixture rejects this pin update.' >&2
    exit 1
  fi
done
exit 0
HOOK
  chmod +x "$reject_hook"
}
