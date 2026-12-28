repository_snapshot() {
  (
    cd "$access_checkout"
    find . -type f -print0 | sort -z | xargs -0 sha256sum
    git show-ref
    git ls-files --stage
  )
  managed_db -c "SELECT format('SELECT row_to_json(r) FROM %I.%I r ORDER BY row_to_json(r)::text;',schemaname,tablename)
    FROM pg_tables WHERE schemaname IN ('deployment','local','repository')
    AND tablename NOT IN ('provider_repository_check','provider_ssh_success','provider_key_advice','provider_worker',
                          'repository_inputs','grant_checks') ORDER BY schemaname,tablename" |
    managed_db | sha256sum
}
repository_post() {
  admin-client --silent --show-error --max-time 60 --unix-socket "$scratch/$1.sock" \
    --cookie "hostenv_session=$admin_session" --data "csrf=$admin_csrf&action=check-repository&return=$2" \
    -o /dev/null -w '%{http_code} %{redirect_url}' http://localhost/ui/deployment
}
comparison() { managed_db -c "SELECT success FROM provider_repository_check"; }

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

access_queue() { managed_db -c 'SELECT row_to_json(e) FROM webhook_events e ORDER BY id'; }
