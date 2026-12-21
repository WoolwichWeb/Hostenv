# Sourced with two trusted servers, a failed preview and two waiting
# deliveries. The Git HTTP server handles real fetches but sends no pushes.
repository_snapshot() {
  (
    cd "$access_checkout"
    find . -type f -print0 | sort -z | xargs -0 sha256sum
    git show-ref
    git ls-files --stage
  )
  managed_db -c "SELECT 'SELECT row_to_json(r) FROM ' || quote_ident(tablename) ||
    ' r ORDER BY row_to_json(r)::text;' FROM pg_tables WHERE schemaname = 'public' AND
    (tablename LIKE 'provider_%' OR tablename LIKE 'webhook%') AND
    tablename NOT IN ('provider_repository_check','provider_ssh_success','provider_key_advice') ORDER BY tablename" |
    managed_db | sha256sum
}
repository_post() {
  curl --silent --show-error --max-time 60 --unix-socket "$scratch/$1.sock" \
    --cookie "hostenv_session=$admin_session" --data "csrf=$admin_csrf&action=check-repository&return=$2" \
    -o /dev/null -w '%{http_code} %{redirect_url}' http://localhost/ui/deployment
}
comparison() { managed_db -c "SELECT success FROM provider_repository_check"; }
compare_branch() {
  local expected='302 http://localhost/ui' actual
  if [[ $page == access ]]; then expected+='/host-keys?status'; fi
  expected+='#repository'
  repository_snapshot > "$scratch/before-comparison"
  actual=$(repository_post service "$page")
  [[ $actual == "$expected" ]] || fail "$page did not return to the repository after a check ($actual)."
  repository_snapshot > "$scratch/after-comparison"
  diff -u "$scratch/"{before,after}-comparison ||
    fail "The check from $page changed the checkout or deployment state ($automation)."
  for url in http://localhost/ui "$keys_url"; do
    [[ $(http --cookie "hostenv_session=$admin_session" "$url") == 200 ]] ||
      fail "Could not load $url after checking the repository."
    for fact in "$automation" 'Branch <code>main</code>' 'Last successful check' 'Check configuration' 'Check details' "$@"; do
      grep -Fq "$fact" "$scratch/response" ||
        fail "$url did not show '$fact' after the check from $page ($automation)."
    done
    if [[ $* == *'Hostenv will retry at'* ]]; then
      [[ $(comparison) == "$previous_success" ]] ||
        fail "A temporary download failure replaced the historical key result."
    elif [[ $1 == 'Historical result.' ]]; then
      [[ $(comparison) == "$previous_success" ]] &&
        ! grep -Fq 'Hostenv’s copy is up to date.' "$scratch/response" &&
        ! grep -Fqf "$scratch/preview-token" "$scratch/response" ||
        fail "The failed check replaced the last comparison, claimed success or exposed a credential."
    else
      ! grep -Eq 'Historical result|Could not look up the branch|has no branch with this name|Could not evaluate the provider configuration' "$scratch/response" &&
        grep -Fq "$(git -C "$access_checkout" rev-parse HEAD)" "$scratch/response" &&
        grep -Fq "$(git_origin rev-parse main)" "$scratch/response" ||
        fail "The comparison omitted a revision or retained an obsolete error."
    fi
  done
}
# compare_branch leaves the Servers page in response. Projects only shows the summary.
server_details() {
  local fact
  for fact in "$@"; do
    grep -Fq "$fact" "$scratch/response" || fail "Servers omitted '$fact' after checking from $page."
  done
}
pause_comparison() {
  touch "$scratch/pause-comparison"
  repository_post service "$1" > "$scratch/delayed-response" &
  delayed_pid=$!
  wait_for test -f "$scratch/comparing"
}
finish_comparison() {
  local latest
  latest=$(managed_db -c 'SELECT row_to_json(r) FROM provider_repository_check r')
  rm "$scratch/comparing"
  wait "$delayed_pid"
  grep -q '^302 ' "$scratch/delayed-response" &&
    [[ $(managed_db -c 'SELECT row_to_json(r) FROM provider_repository_check r') == "$latest" ]] ||
    fail "The older check from $page replaced a newer observation."
}
local_git() { git -C "$access_checkout" -c user.name=Fixture -c user.email=fixture@example.test "$@"; }
key_config() {
  jq -n --arg first "$1" --arg second "$2" \
    '{"node-1":[$first | select(.!="")],"node-2":[$second | select(.!="")]}' > "$scratch/provider-origin/keys.json"
  git_origin add keys.json
  commit_origin 'Change the provider key list.'
}

[[ $(http --cookie "hostenv_session=$admin_session" --data 'action=check-repository&csrf=wrong' "$deployment_url") == 403 &&
   $(http --cookie "hostenv_session=$user_session" --data 'action=check-repository' "$deployment_url") == 403 &&
   -n $(access_queue) ]] || fail "Repository checks need an administrator, a form token and a waiting deployment in this test."
initial=$(git_origin rev-parse main)
# ls-remote also returns this suffix match, even when main is absent.
git_origin branch test/refs/heads/main
public=$(cat "$managed_key.pub")
ssh-keygen -q -t ed25519 -N '' -f "$scratch/alternate-key"
managed_db -c 'CREATE TABLE saved_hook AS WITH removed AS (DELETE FROM webhooks WHERE provider_url IS NOT NULL RETURNING *) SELECT * FROM removed'

# The provider account still works, but a different account owns the
# project. An independent key check must leave that account alone.
managed_db -v host="$gitlab_host" <<'SQL'
INSERT INTO projects (org, project, git_host, repo_id, repo_url, repo_path, flake_input)
VALUES ('example','private',:'host',910,'https://' || :'host' || '/example/private.git','example/private','example__private');
INSERT INTO gitlab_tokens (user_id, project_id, git_host, token, scopes)
SELECT users.id, projects.id, projects.git_host, 'old-registration', 'api read_repository'
FROM users JOIN projects ON users.gitlab_host = projects.git_host WHERE users.gitlab_user_id = 43 AND projects.repo_id = 910;
UPDATE gitlab_tokens SET expires_at = now() - interval '1 day' WHERE token = 'sign-in-user' AND project_id IS NULL;
SQL
printf 'fixture-refresh-0' > "$scratch/oauth-current-refresh"
shared_git_files() { sha256sum "$scratch/managed-state/"{gitconfig,git-credentials,git-credentials.config}; }
cmp "$scratch/original-gitconfig" "$scratch/managed-state/gitconfig" ||
  fail "Service startup replaced the administrator's Git settings."
before_credentials=$(shared_git_files)
pause_comparison projects
wait_for test -s "$scratch/comparison-gitconfig"
check_config=$(cat "$scratch/comparison-gitconfig")
[[ $(shared_git_files) == "$before_credentials" && ! -s "$scratch/oauth-refreshes" ]] &&
  ! printf 'url=https://%s/example/private.git\n\n' "$gitlab_host" |
    GIT_CONFIG_GLOBAL="$check_config" GIT_TERMINAL_PROMPT=0 git credential fill >/dev/null 2>&1 ||
  fail "The key check renewed or exposed an unrelated project credential."
rm "$scratch/comparing"
wait "$delayed_pid"
grep -q '^302 ' "$scratch/delayed-response" && key_page_shows 'Hostenv’s copy is up to date.' &&
  [[ $(shared_git_files) == "$before_credentials" ]] ||
  fail "The manual check failed or replaced the worker's Git files."
managed_db -c "DELETE FROM projects WHERE repo_id = 910"
rm -f "$scratch/oauth-current-refresh" "$scratch/oauth-current-access" "$scratch/oauth-refreshes"
[[ $(http "$callback?code=user&state=$(new_oauth_state)") == 302 ]] ||
  fail "Could not restore the project owner's sign-in after checking renewal."

for automation in 'Automatic deployments are off' 'Automatic deployments are enabled'; do
  for page in projects access; do
    echo "Checking the provider repository from $page. $automation."
    compare_branch 'Hostenv’s copy is up to date.' 'Deployment key missing on node-1, node-2.'
    server_details 'Key missing' 'SSH sign-in refused.'
    previous_success=$(comparison)
    touch "$scratch/temporary-source"
    compare_branch 'Hostenv’s copy is up to date.' 'Historical result.' 'Hostenv will retry at'
    [[ $(managed_db -c 'SELECT retry_at > now() FROM provider_repository_check') == t ]] ||
      fail "An anonymous repository outage did not schedule a new comparison."
    rm "$scratch/temporary-source"
    compare_branch 'Hostenv’s copy is up to date.' 'Deployment key missing on node-1, node-2.'
    server_details 'Key missing' 'SSH sign-in refused.'
    git_origin -c user.name=Fixture -c user.email=fixture@example.test commit --allow-empty -qm 'Advance only GitLab.'
    compare_branch 'GitLab is one commit ahead' 'Advance only GitLab.'
    git_origin reset -q --hard "$initial"
    local_git commit --allow-empty -qm 'Advance only the local copy.'
    compare_branch 'Hostenv has one commit missing from GitLab.'
    key_config "$public" ''
    compare_branch 'The histories have diverged.'
    local_git reset -q --hard "$initial"

    for kind in partial restricted both; do
      case $kind in
        partial) advice='Key configured · SSH sign-in refused.' ;;
        restricted) key_config "from=\"office\" $public" ''; advice='Key configured with restrictions' ;;
        both) key_config "from=\"office\" $public" "$public"; advice='Key configured with restrictions' ;;
      esac
      if [[ $kind == partial ]]; then
        compare_branch 'Deployment key missing on node-2.'
      else
        compare_branch 'Some keys have restrictions.'
      fi
      server_details 'node-1</strong> · Key configured' "$advice" 'SSH sign-in refused.'
      ! grep -Eq 'couldn’t add the key automatically|Could not find a single literal|Add the key for node-1' "$scratch/response" ||
        fail "The corrected first server retained obsolete setup advice."
      if [[ $kind == both ]]; then
        ! grep -Eq 'Copy public key|Key missing|Add the key for' "$scratch/response" &&
          grep -Fq 'node-2</strong> · Key configured · SSH sign-in refused.' "$scratch/response" ||
          fail "Both keys are configured but SSH access still fails."
      else
        grep -Fq 'Add the key for node-2.' "$scratch/response" &&
          grep -Fq 'node-2</strong> · Key missing · SSH sign-in refused.' "$scratch/response" ||
          fail "The second server lost its instructions."
      fi
      [[ $kind == partial ]] || grep -Fq 'office' "$scratch/response" ||
        fail "The restricted key lost its SSH options."
    done
    [[ $(managed_db -c 'SELECT count(*) FROM provider_key_advice') == 0 ]] ||
      fail "The corrected key still has saved setup instructions."
    previous_success=$(comparison)
    touch "$scratch/preview-unavailable"
    compare_branch 'Historical result.' 'Could not look up the branch'
    rm "$scratch/preview-unavailable"
    ! grep -Eq 'couldn’t add the key automatically|Could not find a single literal|Copy public key' "$scratch/response" ||
      fail "A failed lookup restored obsolete setup instructions."

    git_origin reset -q --hard "$initial"
    touch "$scratch/allow-node-1.access.test"
    compare_branch 'The next deployment could remove SSH access to node-1.'
    server_details 'node-1</strong> · Key missing · SSH sign-in successful.' 'The next deployment could remove access.'
    rm "$scratch/allow-node-1.access.test"

    prepare_key || fail "Could not preview the missing key again."
    wait_for key_page_shows 'couldn’t add the key automatically'
    compare_branch 'Hostenv’s copy is up to date.' 'Deployment key missing on'
    for failure in missing lookup evaluation; do
      previous_success=$(comparison)
      case $failure in
        missing)
          git_origin branch -m main absent
          compare_branch 'Historical result.' 'GitLab has no branch with this name.'
          [[ $(http --cookie "hostenv_session=$admin_session" http://localhost/ui/repository-access?branch) == 200 ]] &&
            grep -Fq 'GitLab has no branch named main' "$scratch/response" ||
            fail "The repository review did not identify the missing branch."
          git_origin branch -m absent main ;;
        lookup)
          touch "$scratch/preview-unavailable"
          compare_branch 'Historical result.' 'Could not look up the branch on GitLab.' 'Fixture unavailable [redacted] [redacted]'
          [[ $(http --cookie "hostenv_session=$admin_session" http://localhost/ui/repository-access?branch) == 200 ]] &&
            grep -Fq 'Fixture unavailable [redacted] [redacted]' "$scratch/response" &&
            ! grep -Fqf "$scratch/preview-token" "$scratch/response" ||
            fail "The review dropped the Git error or exposed a credential."
          rm "$scratch/preview-unavailable" ;;
        evaluation)
          echo 'invalid' > "$scratch/provider-origin/keys.json"
          git_origin add keys.json
          commit_origin 'Break configuration evaluation.'
          compare_branch 'Historical result.' 'Could not evaluate the provider configuration' "$(git_origin rev-parse main)"
          git_origin reset -q --hard "$initial" ;;
      esac
      compare_branch 'Hostenv’s copy is up to date.' 'Deployment key missing on node-1, node-2.'
      server_details 'SSH sign-in refused.'
      grep -Fq 'couldn’t add the key automatically' "$scratch/response" ||
        fail "A successful retry dismissed an unresolved preview warning."
    done

    # Release a successful check only after the newer request has finished.
    for changed in tip branch key working failure; do
      key_config "$public" "$public"
      pause_comparison "$page"
      git_origin reset -q --hard "$initial"
      case $changed in
        branch)
          git_origin branch alternate
          local_git switch -qc alternate
          jq --arg dir "$scratch" --arg checkout "$(realpath --relative-to="$PWD" "$access_checkout")" \
            '.dataDir=$checkout | .repository.branch="alternate" | .listenSocket=($dir+"/peer.sock")' \
            "$scratch/config.json" > "$scratch/peer.json"
          # The disposable repository must use the checkout's SHA-1 format.
          GIT_DEFAULT_HASH=sha256 "$service" --config "$scratch/peer.json" >> "$scratch/service.log" 2>&1 &
          peer_pid=$!
          wait_for peer_ready
          [[ $(repository_post peer "$page") == '302 '* && $(comparison | jq -r .inputs.branch) == alternate ]] ||
            fail "The second instance did not compare the newly configured branch." ;;
        key)
          mv "$managed_key.pub" "$scratch/saved-key.pub"
          cp "$scratch/alternate-key.pub" "$managed_key.pub"
          compare_branch 'Hostenv’s copy is up to date.' 'Deployment key missing on' ;;
        working)
          local_git commit -qm 'Change HEAD during a check.' --allow-empty
          compare_branch 'Hostenv has one commit missing from GitLab.' 'Deployment key missing on' ;;
        failure)
          previous_success=$(comparison)
          touch "$scratch/preview-unavailable"
          compare_branch 'Historical result.' 'Could not look up the branch'
          rm "$scratch/preview-unavailable" ;;
        tip) compare_branch 'Hostenv’s copy is up to date.' 'Deployment key missing on' ;;
      esac
      finish_comparison
      case $changed in
        branch)
          stop_peer
          local_git switch -q main
          local_git branch -D alternate
          git_origin branch -D alternate ;;
        key) mv "$scratch/saved-key.pub" "$managed_key.pub" ;;
        working) local_git reset -q --hard "$initial" ;;
      esac
      key_page_shows 'couldn’t add the key automatically' ||
        fail "The stale $changed comparison dismissed the failed preview."
    done
  done
  if [[ $automation == *off ]]; then
    managed_db -c 'INSERT INTO webhooks SELECT * FROM saved_hook; DROP TABLE saved_hook'
  fi
done
# A preview that fetched the old configuration must leave the newer
# observation intact, including an unsuccessful lookup.
preview_finished() {
  key_page_shows 'id="key-setup"' && ! grep -Fq 'Preparing preview' "$scratch/response"
}
for newer in success failure; do
  touch "$scratch/pause-comparison"
  prepare_key || fail "Could not start a key preview before the newer $newer."
  wait_for test -f "$scratch/comparing"
  if [[ $newer == success ]]; then
    key_config "$public" "$public"
    expected='GitLab already has the key for every server.'
  else
    touch "$scratch/preview-unavailable"
    expected='Could not look up the branch on GitLab.'
  fi
  [[ $(repository_post service access) == '302 '* ]] || fail "The newer repository check failed to return to setup."
  latest=$(managed_db -c 'SELECT row_to_json(r) FROM provider_repository_check r')
  rm "$scratch/comparing"
  wait_for preview_finished
  [[ $(managed_db -c 'SELECT row_to_json(r) FROM provider_repository_check r') == "$latest" ]] &&
    grep -Fq "$expected" "$scratch/response" ||
    fail "An older preview invalidated a newer repository $newer."
  [[ $(managed_db -c 'SELECT count(*) FROM provider_key_advice') == 0 ]] ||
    fail "An older preview saved obsolete instructions after a newer $newer."
  if [[ $newer == success ]]; then
    for url in http://localhost/ui "$keys_url"; do
      [[ $(http --cookie "hostenv_session=$admin_session" "$url") == 200 ]] &&
        grep -Fq 'SSH deployment key for both servers.' "$scratch/response" &&
        grep -Fq 'No further action is needed for this check.' "$scratch/response" &&
        grep -Eq '<details id="check-details">.*GitLab is one commit ahead' "$scratch/response" ||
        fail "The completed check on $url should confirm both keys and keep commit counts in Check details."
    done
    [[ $(http --cookie "hostenv_session=$admin_session" http://localhost/ui/deployments) == 200 ]] &&
      grep -Fq 'no record of a successful server deployment' "$scratch/response" ||
      fail "Checking the pushed settings should not count as a successful deployment."
    git_origin reset -q --hard "$initial"
  else
    rm "$scratch/preview-unavailable"
  fi
done

# A local preview failure cannot resolve the preceding GitLab lookup error.
touch "$access_checkout/local-edit"
prepare_key || fail "Could not start a preview with local edits."
wait_for key_page_shows 'The provider checkout has local changes.'
rm "$access_checkout/local-edit"
for url in http://localhost/ui "$keys_url"; do
  [[ $(http --cookie "hostenv_session=$admin_session" "$url") == 200 ]] &&
    grep -Fq 'Could not look up the branch on GitLab.' "$scratch/response" ||
    fail "The local preview failure dismissed the GitLab lookup error on $url."
done

# Retain both forms of the key, even when one copy has no restrictions.
jq -n --arg key "$public" '{"node-1":[("from=\"office\" " + $key),$key],"node-2":[]}' > "$scratch/provider-origin/keys.json"
git_origin add keys.json
commit_origin 'Add an unrestricted copy of a restricted key.'
compare_branch 'Review the unrestricted key on node-1.' 'can bypass the SSH options'
server_details 'Unrestricted copy of the same key' 'office'
! grep -Fq 'Key configured with restrictions' "$scratch/response" ||
  fail "The unrestricted copy was described as restricted."

# A waiting deployment still uses the original connection for this name.
key_config "$public" ''
for setting in '.nodeConnections["node-1"].hostname="new.access.test"' '.deployUser="other"' '.nodeConnections["node-1"].sshOpts=["-p","2223"]'; do
  jq "$setting" "$scratch/provider-origin/generated/plan.json" > "$scratch/access-plan"
  compare_branch 'Deployment key missing on node-2.'
  server_details 'No matching connection was confirmed.'
  grep -Fq 'GitLab lists a different SSH connection' "$scratch/response" &&
    ! grep -Fq 'Check that the configuration on GitLab has been deployed' "$scratch/response" ||
    fail "The proposed $setting was applied to an existing SSH connection."
done
cp "$scratch/provider-origin/generated/plan.json" "$scratch/access-plan"
git_origin reset -q --hard "$initial"
git_origin branch -D test/refs/heads/main
prepare_key || fail "Could not prepare the manual setup instructions for the restart test."
wait_for key_page_shows 'couldn’t add the key automatically'
managed_db -c 'DELETE FROM provider_repository_check; DELETE FROM provider_ssh_success'

# Run later, once the worker can deploy. Keep an unrelated delivery on
# hold. Only the worker may change the checkout or deployment records.
check_during_deployment() {
  local page hooked tip waiting count
  managed_db -c "INSERT INTO webhook_events (project_id,waiting_for_host_key)
    SELECT id,true FROM projects WHERE org='acme' AND project='site'"
  waiting=$(access_queue)
  [[ -n $waiting ]] || fail "The worker test needs a waiting project."
  managed_db -c 'CREATE TABLE saved_hook AS WITH removed AS (DELETE FROM webhooks WHERE provider_url IS NOT NULL RETURNING *) SELECT * FROM removed'
  for hooked in no yes; do
    if [[ $hooked == yes ]]; then
      managed_db -c 'INSERT INTO webhooks SELECT * FROM saved_hook; DROP TABLE saved_hook'
    fi
    for page in projects access; do
      count=$(wc -l < "$scratch/fleet-deployment-commits")
      repository_snapshot > "$scratch/worker-before"
      pause_comparison "$page"
      repository_snapshot > "$scratch/worker-paused"
      diff -u "$scratch/worker-before" "$scratch/worker-paused" ||
        fail "Checking $page wrote deployment state before the worker ran."
      git_origin -c user.name=Fixture -c user.email=fixture@example.test commit --allow-empty -qm 'Advance the checkout during a comparison.'
      tip=$(git_origin rev-parse main)
      # Resume an outstanding deployment independently of webhook delivery.
      managed_db -c 'UPDATE provider_branch_deployment SET retry_at = now()'
      wait_for branch_seen "$tip"
      [[ $(local_git rev-parse HEAD) == "$tip" && $(comparison | jq -r .remote) == "$tip" &&
         $(access_queue) == "$waiting" ]] && fleet_attempts "$((count + 1))" ||
        fail "The worker did not compare and deploy the new revision independently."
      repository_snapshot > "$scratch/worker-finished"
      finish_comparison
      repository_snapshot > "$scratch/worker-released"
      diff -u "$scratch/worker-finished" "$scratch/worker-released" ||
        fail "Finishing the old check from $page changed the worker's result."
      [[ $(http --cookie "hostenv_session=$admin_session" http://localhost/ui/deployments) == 200 ]] &&
        grep -Fq 'last successful server deployment used the revision Hostenv checked' "$scratch/response" ||
        fail "Deployments did not recognise the worker’s successful deployment of the checked revision."
    done
  done
  managed_db -c "DELETE FROM webhook_events WHERE project_id IN (SELECT id FROM projects WHERE org='acme' AND project='site')"
}

# Only writes to the comparison table fail. The verified provider commit
# must still deploy, even if the worker cannot reserve a comparison.
check_advisory_failures() {
  local stage condition tip previous url
  managed_db <<'SQL'
CREATE FUNCTION reject_comparison() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'Fixture rejected comparison update';
END $$;
SQL
  touch "$scratch/old-hostenv"
  git_origin -c user.name=Fixture -c user.email=fixture@example.test commit --allow-empty -qm 'Deploy with an older Hostenv pin.'
  tip=$(git_origin rev-parse main)
  queue_provider_deployment
  wait_for branch_seen "$tip"
  wait_for provider_queue_empty
  for url in http://localhost/ui "$keys_url"; do
    [[ $(http --cookie "hostenv_session=$admin_session" "$url") == 200 ]] &&
      grep -Fq 'Hostenv’s copy is up to date.' "$scratch/response" &&
      grep -Fq 'The pinned Hostenv version lacks' "$scratch/response" &&
      grep -Fq 'Historical result.' "$scratch/response" ||
      fail "After deployment $url lost the key failure or showed the old branch comparison."
  done
  rm "$scratch/old-hostenv"
  for stage in start save confirm; do
    case $stage in
      start) condition='NEW.request <> OLD.request' ;;
      save) condition='NEW.request = OLD.request' ;;
      confirm) condition="NEW.request = OLD.request AND NEW.success->'inputs'->>'working' = NEW.success->>'remote'" ;;
    esac
    managed_db -c "CREATE TRIGGER reject_comparison BEFORE UPDATE ON provider_repository_check
      FOR EACH ROW WHEN ($condition) EXECUTE FUNCTION reject_comparison()"
    git_origin -c user.name=Fixture -c user.email=fixture@example.test commit --allow-empty -qm "Reject the $stage comparison write."
    tip=$(git_origin rev-parse main)
    queue_provider_deployment
    wait_for branch_seen "$tip"
    wait_for grep -Fq "Could not $stage the automatic repository check." "$scratch/service.log"
    [[ $(tail -n 1 "$scratch/fleet-deployment-commits") == "$tip" ]] ||
      fail "Rejecting the $stage comparison write prevented deployment of $tip."
    managed_db -c 'DROP TRIGGER reject_comparison ON provider_repository_check'
  done

  # Keep HEAD unchanged so only the new request can retire the old success.
  [[ $(repository_post service projects) == '302 '* ]] && key_page_shows 'Hostenv’s copy is up to date.' ||
    fail "Could not establish a current comparison before rejecting the failed lookup."
  previous=$(comparison)
  managed_db -c 'CREATE TRIGGER reject_comparison BEFORE UPDATE OF failure ON provider_repository_check
    FOR EACH ROW WHEN (NEW.failure IS NOT NULL) EXECUTE FUNCTION reject_comparison()'
  touch "$scratch/preview-unavailable"
  queue_provider_deployment
  wait_for refresh_will_retry
  rm "$scratch/preview-unavailable"
  managed_db -c 'DROP TRIGGER reject_comparison ON provider_repository_check'
  [[ $(comparison) == "$previous" && $(managed_db -c 'SELECT failure IS NULL FROM provider_repository_check') == t ]] ||
    fail "The fixture did not preserve the previous success while rejecting the lookup error."
  for url in http://localhost/ui "$keys_url"; do
    [[ $(http --cookie "hostenv_session=$admin_session" "$url") == 200 ]] &&
      grep -Fq 'Historical result.' "$scratch/response" &&
      ! grep -Fq 'Hostenv’s copy is up to date.' "$scratch/response" ||
      fail "$url treated the previous comparison as current after the worker could not save the lookup error."
  done
  queue_provider_deployment
  wait_for provider_queue_empty
  key_page_shows 'Hostenv’s copy is up to date.' || fail "The successful retry did not restore the current comparison."
  managed_db -c 'DROP FUNCTION reject_comparison()'
}
