# Run later, once the worker can deploy. Keep an unrelated delivery on
# hold. Only the worker may change the checkout or deployment records.
check_during_deployment() {
  local page hooked tip waiting count
  managed_db -c "INSERT INTO deployment.webhook_events (provider_id,project_id,waiting_for_host_key)
    SELECT provider_id,id,true FROM projects WHERE org='acme' AND project='site'"
  waiting=$(access_queue)
  [[ -n $waiting ]] || fail "The worker test needs a waiting project."
  managed_db -c 'CREATE TABLE saved_hook AS WITH removed AS (DELETE FROM repository.hook_registrations WHERE provider_url IS NOT NULL RETURNING *) SELECT * FROM removed'
  for hooked in no yes; do
    if [[ $hooked == yes ]]; then
      managed_db -c 'INSERT INTO repository.hook_registrations SELECT * FROM saved_hook; DROP TABLE saved_hook'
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
      managed_db -c 'SELECT fixture.fleet()'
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
    managed_db -c "CREATE TRIGGER reject_comparison BEFORE UPDATE ON local.provider_repository_check
      FOR EACH ROW WHEN ($condition) EXECUTE FUNCTION reject_comparison()"
    git_origin -c user.name=Fixture -c user.email=fixture@example.test commit --allow-empty -qm "Reject the $stage comparison write."
    tip=$(git_origin rev-parse main)
    queue_provider_deployment
    wait_for branch_seen "$tip"
    wait_for grep -Fq "Could not $stage the automatic repository check." "$scratch/service.log"
    [[ $(tail -n 1 "$scratch/fleet-deployment-commits") == "$tip" ]] ||
      fail "Rejecting the $stage comparison write prevented deployment of $tip."
    managed_db -c 'DROP TRIGGER reject_comparison ON local.provider_repository_check'
  done

  # Keep HEAD unchanged so only the new request can retire the old success.
  [[ $(repository_post service projects) == '302 '* ]] && key_page_shows 'Hostenv’s copy is up to date.' ||
    fail "Could not establish a current comparison before rejecting the failed lookup."
  previous=$(comparison)
  managed_db -c 'CREATE TRIGGER reject_comparison BEFORE UPDATE OF failure ON local.provider_repository_check
    FOR EACH ROW WHEN (NEW.failure IS NOT NULL) EXECUTE FUNCTION reject_comparison()'
  touch "$scratch/preview-unavailable"
  queue_provider_deployment
  wait_for refresh_will_retry
  rm "$scratch/preview-unavailable"
  managed_db -c 'DROP TRIGGER reject_comparison ON local.provider_repository_check'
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
