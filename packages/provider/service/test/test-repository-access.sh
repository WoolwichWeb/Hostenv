#!/usr/bin/env bash
set -euo pipefail
tests=$(dirname "${BASH_SOURCE[0]}")
source "$tests/fixture.sh"
source "$tests/provider.sh"

for repository_filter in 'del(.repository)' '.repository = null'; do
  jq "$repository_filter" "$scratch/config.json" > "$scratch/missing-repository.json"
  expect_startup_error "$scratch/missing-repository.json" 'Set repository to the provider Git URL' "$scratch/missing-repository.log"
done
jq 'del(.initialAdmin)' "$scratch/config.json" > "$scratch/invalid-admin.json"
expect_startup_error "$scratch/invalid-admin.json" 'Set initialAdmin to the GitLab account' "$scratch/invalid-admin.log"
jq '.gitlabOAuthSecretsFile = null' "$scratch/config.json" > "$scratch/invalid-admin.json"
expect_startup_error "$scratch/invalid-admin.json" 'Set gitlabOAuthSecretsFile to the GitLab OAuth secrets file' "$scratch/invalid-admin.log"
jq '.initialAdmin.issuer = ("https://" + .gitlabHosts[1])' "$scratch/config.json" > "$scratch/invalid-admin.json"
expect_startup_error "$scratch/invalid-admin.json" 'Set initialAdmin.issuer to the HTTPS origin of repository.identity.host.' "$scratch/invalid-admin.log"
jq '.repository.identity.host = "https://gitlab.test"' "$scratch/config.json" > "$scratch/invalid-repository.json"
expect_startup_error "$scratch/invalid-repository.json" 'Set repository.identity.host to the Git service hostname' "$scratch/invalid-repository.log"
printf 'client_id=fixture\nclient_secret=\n' > "$scratch/empty-oauth"
jq --arg file "$scratch/empty-oauth" '.gitlabOAuthSecretsFile = $file' "$scratch/config.json" > "$scratch/invalid-admin.json"
expect_startup_error "$scratch/invalid-admin.json" 'Set client_id and client_secret' "$scratch/invalid-admin.log"
for invalid_username in '' '@admin' 'https://gitlab.test/admin' 'admin name'; do
  jq --arg username "$invalid_username" '.initialAdmin.username = $username' "$scratch/config.json" > "$scratch/invalid-admin.json"
  expect_startup_error "$scratch/invalid-admin.json" 'Set initialAdmin.username to the GitLab username without the @ prefix.' "$scratch/invalid-admin.log"
done

openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=unrelated.test \
  -keyout "$scratch/unrelated.key" -out "$scratch/unrelated.crt" >/dev/null 2>&1
SSL_CERT_FILE="$scratch/unrelated.crt" start_service
untrusted_state=$(new_oauth_state)
[[ $(http "$callback?code=private-fixture-code&state=$untrusted_state") == 500 ]] &&
  grep -Fq 'trusted certificates on this server' "$scratch/response" &&
  ! grep -Eq 'private-fixture-code|client_secret|Try again shortly' "$scratch/response" ||
  fail "The failed TLS handshake did not explain the trust problem or contained OAuth request details."
stop_service
connect_provider

touch "$scratch/access-review"
touch "$scratch/access-outage" "$scratch/hide-manual"
read_access
[[ $(grep -o 'name="use"' "$scratch/response" | wc -l) == 1 ]] &&
  grep -Fq '1 repository selected' "$scratch/response" &&
  grep -Fq 'check again in one minute' "$scratch/response" &&
  grep -Fq 'Repository unavailable.' "$scratch/response" &&
  [[ $(managed_db -c 'SELECT count(*) FROM repository_approvals') == 0 ]] ||
  fail "The review offered unknown identities or hid the discovery retry."
rm "$scratch/access-outage" "$scratch/hide-manual"
read_access
mapfile -t use_ids < <(grep -o 'name="use" value="[^"]*"' "$scratch/response" | cut -d'"' -f4)
[[ ${#use_ids[@]} == 3 ]] && grep -Fq '3 repositories selected' "$scratch/response" ||
  fail "The review should select all three private repositories."
selection="$access_form&use=${use_ids[0]}&use=${use_ids[1]}"
[[ $(review_access --data "csrf=wrong&version=$version&use=${use_ids[0]}") == 403 &&
   $(http --cookie "hostenv_session=$user_session" --data "$selection" "$review_url") == 403 &&
   $(review_access --data "$access_form&use=unreviewed") == 409 &&
   $(managed_db -c 'SELECT count(*) FROM repository_permissions') == 0 ]] ||
  fail "A forged or unauthorised request changed repository access."
touch "$scratch/access-replaced"
[[ $(review_access --data "$access_form&use=${use_ids[0]}") == 409 &&
   $(managed_db -c 'SELECT count(*) FROM repository_permissions') == 0 ]] &&
  grep -Fq 'GitLab project has changed' "$scratch/response" ||
  fail "A different GitLab ID at the reviewed path was accepted before the first approval."
rm "$scratch/access-replaced"
# Signing out cancels only that session's pending decisions.
(
  managed_db -c "INSERT INTO identity.sessions (session_key,user_id,csrf_token,expires_at)
    SELECT 'pending-approval',user_id,csrf_token,expires_at FROM identity.sessions WHERE session_key='$admin_session'"
  admin_session=pending-approval
  read_access
  touch "$scratch/access-outage"
  [[ $(review_access --data "$access_form&use=${use_ids[0]}") == 409 &&
     $(managed_db -c 'SELECT count(*) FROM repository_approvals') == 1 &&
     $(http --cookie "hostenv_session=$admin_session" http://localhost/ui/logout) == 302 &&
     $(managed_db -c 'SELECT count(*) FROM repository_approvals') == 0 &&
     $(managed_db -c 'SELECT count(*) FROM repository_permissions') == 0 ]] ||
    fail "Signing out left a first approval pending or granted access during the outage."
)
[[ $(review_access --data "$access_form&use=${use_ids[0]}") == 409 &&
   $(managed_db -c 'SELECT count(*) FROM repository_permissions') == 0 &&
   $(managed_db -c 'SELECT retry_at > now() FROM repository_approvals') == t ]] &&
  grep -Fq 'Hostenv will retry at' "$scratch/response" ||
  fail "An outage on first approval should schedule the decision without granting access."
rm "$scratch/access-outage"
touch "$scratch/pause-probe"
managed_db -c 'UPDATE repository_approvals SET retry_at=now()'
"$service" --worker --config "$scratch/config.json" >> "$scratch/service.log" 2>&1 &
worker_pid=$!
wait_for test -s "$scratch/probe-files"
wait_for test ! -e "$(head -n1 "$scratch/probe-files")"
[[ $(managed_db -c 'SELECT retry_at > now() FROM repository_approvals') == t ]] ||
  fail "The timed-out approval stayed at the front of the queue."
rm "$scratch/probing" "$scratch/probe-files"
# GitLab rotates the credential immediately but takes longer to reply
# than a disposable check is allowed to run.
printf 'fixture-refresh-0' > "$scratch/oauth-current-refresh"
touch "$scratch/slow-renewal"
managed_db -c "UPDATE identity.credentials SET expires_at=now() WHERE connection_id IN (SELECT connection_id FROM gitlab_tokens WHERE token='sign-in-admin')"
managed_db -c 'UPDATE repository_approvals SET retry_at=now()'
approval_saved() { [[ $(managed_db -c 'SELECT repo_id FROM repository_permissions') == 709 ]]; }
wait_for test -s "$scratch/oauth-refreshes"
wait_for approval_saved
printf 'approval-checked\n' > "$scratch/worker-generation.next"
mv "$scratch/worker-generation.next" "$scratch/worker-generation"
wait "$worker_pid" || fail "The approval worker did not stop after the generation changed."
worker_pid=
[[ $(cat "$scratch/oauth-refreshes") == 1 &&
   $(managed_db -c "SELECT refresh_token FROM gitlab_tokens WHERE token='fixture-access-1'") == fixture-refresh-1 ]] ||
  fail "The slow response lost the replacement connection or renewed it twice."
managed_db -c "UPDATE identity.credentials SET access_token=identity.pgp_sym_encrypt('sign-in-admin',current_setting('hostenv.credential_key')),refresh_token=identity.pgp_sym_encrypt('fixture-refresh-0',current_setting('hostenv.credential_key')) WHERE connection_id IN (SELECT connection_id FROM gitlab_tokens WHERE token='fixture-access-1')"
rm "$scratch/slow-renewal" "$scratch/oauth-current-refresh" "$scratch/oauth-current-access" "$scratch/oauth-refreshes"
read_access
[[ $(managed_db -c 'SELECT count(*) FROM repository_approvals') == 0 &&
   $(review_access --data "$access_form&remove=${use_ids[0]}") == 302 ]] ||
  fail "The worker did not finish the original approval after GitLab recovered."
touch "$scratch/private-settings"
jq '.nodes[].provider.deployPublicKeys = ["ssh-ed25519 existing-operator"]' \
  "$scratch/provider-origin/generated/plan.json" > "$scratch/access-plan"
[[ $(http --cookie "hostenv_session=$admin_session" --data "csrf=$admin_csrf&action=check-repository&return=projects" http://localhost/ui/deployment) == 302 &&
   $(managed_db -c "SELECT failure::text LIKE '%PermissionRequired%' FROM provider_repository_check") == t ]] ||
  fail "The server configuration check did not stop for the settings permission."
read_access
settings_id=$(grep -o 'name="use" value="[^"]*\.727\."' "$scratch/response" | cut -d'"' -f4)
selection="$access_form&use=${use_ids[0]}&use=${use_ids[1]}&use=$settings_id"
touch "$scratch/hide-manual"
[[ $(review_access --data "$selection") == 409 ]] && grep -Fq 'HTTP 404' "$scratch/response" &&
  [[ $(managed_db -c 'SELECT failure IS NULL AND success IS NOT NULL FROM provider_repository_check') == t &&
     $(managed_db -c "SELECT string_agg(consumer || '/' || repo_id,',' ORDER BY repo_id) FROM repository_permissions") == acme__site/709,/727 &&
     $(managed_db -c 'SELECT count(*) FROM webhooks') == 0 &&
     $(review_access --data "$selection") == 409 ]] && grep -Fq 'Repository access has changed' "$scratch/response" ||
  fail "Check partial approval, the hidden repository and the stale approval form."
rm "$scratch/hide-manual" "$scratch/private-settings" "$scratch/access-plan"
managed_db -c 'UPDATE repository.access_grants SET revoked_at=clock_timestamp() WHERE id IN (SELECT grant_id FROM repository_permissions WHERE repo_id=727)'
read_access
use_id=${use_ids[0]}
touch "$scratch/access-outage"
[[ $(review_access --data "$access_form&recheck=$use_id") == 409 &&
   $(managed_db -c 'SELECT checked_at IS NOT NULL AND retry_at > now() FROM repository_permissions') == t ]] ||
  fail "A GitLab outage should keep the last successful check and schedule another."
rm "$scratch/access-outage"
# A configuration check can recover before the worker wakes waiting jobs.
managed_db <<'SQL'
SELECT fixture.other_permission(709,'','',0,'fixture/env-extra',727,'Temporary outage');
SQL
[[ $(http --cookie "hostenv_session=$admin_session" --data "csrf=$admin_csrf&action=check-repository&return=projects" http://localhost/ui/deployment) == 302 &&
   $(managed_db -c 'SELECT checked_at IS NOT NULL AND problem IS NULL AND retry_at IS NOT NULL FROM repository_permissions WHERE repo_id=727') == t ]] ||
  fail "An ordinary configuration check consumed the worker's permission retry."
managed_db -c 'UPDATE repository.access_grants SET revoked_at=clock_timestamp() WHERE id IN (SELECT grant_id FROM repository_permissions WHERE repo_id=727)'
touch "$scratch/access-replaced"
[[ $(review_access --data "$access_form&recheck=$use_id") == 409 &&
   $(managed_db -c 'SELECT repo_id=709 AND retry_at IS NULL FROM repository_permissions') == t ]] &&
  grep -Fq 'GitLab project has changed' "$scratch/response" ||
  fail "A replacement at the same path must require a new approval."
rm "$scratch/access-replaced"
[[ $(review_access --data "$access_form&remove=$use_id") == 302 &&
   $(managed_db -c 'SELECT count(*) FROM repository_permissions') == 0 ]] ||
  fail "Removing read access left a permission in the database."
(
managed_db -v host="$gitlab_host" <<'SQL'
SELECT fixture.add_project('acme','site',:'host',709,'https://'||:'host'||'/fixture/acme__site.git','fixture/acme__site','acme__site','project-'||repeat('1',48));
SELECT fixture.add_hook(id,'previous','809') FROM projects WHERE repo_id=709;
SQL
touch "$scratch/access-replaced"
review_url='http://localhost/ui/repository-access?branch&all'
read_access
choice=$(grep -o 'name="use" value="[^"]*"' "$scratch/response" | cut -d'"' -f4 | grep '\.710\.710')
touch "$scratch/fail-after-approval"
[[ $(review_access --data "$access_form&use=$choice") == 200 &&
   $(managed_db -c 'SELECT repo_id FROM repository_permissions') == 710 ]] &&
  grep -Fq 'Repository access saved' "$scratch/response" &&
  grep -Fq 'could not check for further inputs' "$scratch/response" &&
  grep -Fq 'Fixture unavailable [redacted] [redacted]' "$scratch/response" ||
  fail "The failed follow-up fetch hid the saved permission or lost its diagnostic."
rm "$scratch/fail-after-approval" "$scratch/preview-unavailable"
[[ $(http --cookie "hostenv_session=$admin_session" http://localhost/ui) == 200 ]] &&
  grep -Fq 'previous GitLab project' "$scratch/response" &&
  grep -Fq 'Set up updates for this project' "$scratch/response" &&
  ! grep -Fq 'data-label="Automatic updates"><strong>Enabled' "$scratch/response" ||
  fail "Approving the replacement's read access should leave automatic updates off."
register=http://localhost/ui/register-project
[[ $(http --cookie "hostenv_session=$admin_session" "$register?pin=acme__site") == 200 ]] &&
  grep -Fq 'name="previous" value="709"' "$scratch/response" &&
  grep -Fq 'name="replacement" value="710"' "$scratch/response" &&
  [[ $(managed_db -c 'SELECT repo_id FROM projects') == 709 ]] ||
  fail "The webhook confirmation must identify both projects and leave the old registration alone."
form="csrf=$admin_csrf&pin=acme__site&host=$gitlab_host&repository=fixture/acme__site&previous=709&replacement=710"
rm "$scratch/access-replaced"
[[ $(http --cookie "hostenv_session=$admin_session" --data "$form" "$register") == 500 &&
   $(managed_db -c 'SELECT repo_id FROM projects') == 709 ]] ||
  fail "A stale replacement decision changed the registration."
touch "$scratch/access-replaced"
[[ $(http --cookie "hostenv_session=$admin_session" --data "$form" "$register") == 200 &&
   $(managed_db -c "SELECT repo_id=710 AND webhook_id='810' AND secret<>'previous' AND webhook_address<>'project-'||repeat('1',48) FROM projects JOIN webhooks ON project_id=projects.id") == t &&
   $(http --cookie "hostenv_session=$admin_session" http://localhost/ui) == 200 ]] &&
  grep -Fq 'data-label="Automatic updates"><strong>Enabled' "$scratch/response" ||
  fail "The confirmed replacement did not get a fresh webhook address and secret."
managed_db -c 'UPDATE repository.projects SET retired_at=now() WHERE registration_number IN (SELECT id FROM projects WHERE repo_id=710); UPDATE repository.access_grants SET revoked_at=clock_timestamp() WHERE id IN (SELECT grant_id FROM repository_permissions WHERE repo_id=710)'
rm "$scratch/access-replaced"
)
while read -r config; do
  [[ ! -e $config ]] || fail "A Git credential file survived the repository check."
done < "$scratch/download-configs"
# A public project can use a private library. Its pin name alone must
# never transfer the library permission to its replacement.
(
candidate=$scratch/managed-checkout
manifest=$candidate/.tack/pins.toml
lock=$candidate/.tack/pins.lock.json
write_declarations() {
  local url="https://$gitlab_host/fixture/$1.git" name=client__site
  local library="https://$gitlab_host/fixture/acme__site.git"
  printf '[inputs.projects.%s]\nurl = "git+%s"\nfollows.library = "library"\n[inputs.infrastructure.library]\nurl = "git+%s"\n' "$name" "$url" "$library" > "$manifest"
  jq -n --arg name "$name" --arg url "$url" --arg library "$library" 'def pin($loc): {type:"git",url:$loc,rev:("a"*40),narHash:("sha256-"+("A"*43)+"=")}; .[$name]=pin($url) | .library=pin($library) | ."$declared"[$name]=("git+"+$url) | ."$declared".library=("git+"+$library)' > "$lock"
}
write_declarations shop
read_access
! grep -Fq 'fixture/shop · client__site' "$scratch/response" ||
  fail "The only shop should use its short repository name."
managed_db -v host="$gitlab_host" <<'SQL'
SELECT fixture.add_project('client','site',:'host',720,'https://'||:'host'||'/fixture/shop.git','fixture/shop','client__site','project-'||repeat('2',48));
SELECT fixture.add_hook(id,'previous','820') FROM projects WHERE repo_id=720;
SQL
touch "$scratch/replace-shop"
read_access
[[ $(http --cookie "hostenv_session=$admin_session" http://localhost/ui) == 200 ]] &&
  grep -Fq 'Set up updates for this project' "$scratch/response" &&
  [[ $(http --cookie "hostenv_session=$admin_session" 'http://localhost/ui/register-project?pin=client__site') == 200 ]] &&
  grep -Fq 'name="previous" value="720"' "$scratch/response" &&
  grep -Fq 'name="replacement" value="721"' "$scratch/response" &&
  [[ $(managed_db -c 'SELECT count(*) FROM repository_permissions') == 0 ]] ||
  fail "The public replacement inherited its predecessor’s webhook or needed a read grant."
rm "$scratch/replace-shop"
managed_db -c 'UPDATE repository.projects SET retired_at=now() WHERE registration_number IN (SELECT id FROM projects WHERE repo_id=720)'
cat >> "$manifest" <<EOF
[inputs.projects.another__site]
url = "git+https://$gitlab_host/fixture/shop.git"
follows.library = "library"
[inputs.projects.another__host]
url = "git+https://127.0.0.1:$gitlab_port/fixture/shop.git"
EOF
jq --arg other "https://127.0.0.1:$gitlab_port/fixture/shop.git" '
  .another__site=.client__site | ."$declared".another__site=."$declared".client__site |
  .another__host=(.client__site | .url=$other) | ."$declared".another__host=("git+"+$other)' "$lock" > "$lock.tmp"
mv "$lock.tmp" "$lock"
read_access
for project in client__site another__site; do
  grep -Fq "$gitlab_host/fixture/shop · $project" "$scratch/response" ||
    fail "The shared library choice did not identify $project."
done
[[ $(http --cookie "hostenv_session=$admin_session" http://localhost/ui/repository-access) == 200 ]] ||
  fail "Could not find the individual library reviews."
scope=$(grep -o 'scope=[0-9a-f]*&overview" aria-label="Review access to fixture/acme__site for [^"]*client__site"' "$scratch/response" | cut -d'&' -f1)
[[ -n $scope && $(http --cookie "hostenv_session=$admin_session" "http://localhost/ui/repository-access?$scope") == 200 ]] &&
  grep -Fq "Project $gitlab_host/fixture/shop · client__site only" "$scratch/response" &&
  ! grep -Fq 'another__site' "$scratch/response" ||
  fail "The individual decision did not identify just the selected project."
write_declarations shop
read_access
mapfile -t use_ids < <(grep -o 'name="use" value="[^"]*"' "$scratch/response" | cut -d'"' -f4)
[[ ${#use_ids[@]} == 1 && $(review_access --data "$access_form&use=${use_ids[0]}") == 302 &&
   $(managed_db -c 'SELECT consumer_id FROM repository_permissions') == 720 ]] ||
  fail "The shop library approval was not bound to the shop's GitLab identity."
touch "$scratch/replace-shop"
read_access
grep -Fq 'The project using this repository changed' "$scratch/response" ||
  fail "A replacement at the shop path inherited the library approval."
rm "$scratch/replace-shop"
write_declarations museum
read_access
grep -Fq '1 repository selected' "$scratch/response" &&
  grep -Fq 'Permissions outside this configuration' "$scratch/response" &&
  ! grep -Fq 'can read all the repositories' "$scratch/response" ||
  fail "The museum inherited the shop library permission or hid its removal control."
allow_current() {
  read_access
  local choice
  choice=$(grep -o 'name="use" value="[^"]*"' "$scratch/response" | cut -d'"' -f4)
  [[ $(review_access --data "$access_form&use=$choice") == 302 ]] ||
    fail "Could not grant the current project its own library permission."
}
remove_other() {
  read_access
  ! grep -Fq 'name="use"' "$scratch/response" ||
    fail "The working project lost its library permission after the other project was approved."
  local unused
  unused=$(sed 's/Permissions outside this configuration/\nOBSOLETE/' "$scratch/response" |
    grep '^OBSOLETE' | grep -o 'name="remove" value="[^"]*"' | cut -d'"' -f4)
  [[ $(review_access --data "$access_form&remove=$unused") == 302 &&
     $(managed_db -c 'SELECT consumer_id FROM repository_permissions') == "$1" ]] ||
    fail "Withdrawing approval for the other project affected the current permission."
}
allow_current
shared_connection=$(managed_db -c "SELECT min(connection_id) FROM repository_permissions HAVING count(*)=2 AND count(DISTINCT connection_id)=1")
[[ -n $shared_connection ]] || fail "The shop and museum did not share their approved connection."
printf 'fixture-refresh-0' > "$scratch/oauth-current-refresh"
managed_db -c "UPDATE identity.credentials SET expires_at=now() WHERE connection_id IN (SELECT connection_id FROM gitlab_tokens WHERE id=$shared_connection)"
read_access
shared_use=$(grep -o 'name="recheck" value="[^"]*"' "$scratch/response" | cut -d'"' -f4 | sed -n '1p')
[[ -n $shared_use && $(review_access --data "$access_form&recheck=$shared_use") == 302 ]] ||
  fail "The service could not check the shared repository with the renewed connection."
other_sign_in=$(new_oauth_state)
[[ $(http "$callback?code=renewed-user&state=$other_sign_in") == 302 &&
   $(managed_db -c "SELECT count(*) FROM repository_permissions p JOIN gitlab_tokens t ON t.id=p.connection_id
       WHERE p.connection_id=$shared_connection AND t.token='fixture-access-1'") == 2 ]] ||
  fail "Another sign-in replaced the shared connection or the service failed to renew it."
write_declarations shop
remove_other 720
[[ $(managed_db -c "SELECT connection_id FROM repository_permissions") == "$shared_connection" ]] ||
  fail "Revoking the museum's permission changed the shop's connection."
managed_db -c "UPDATE identity.credentials SET access_token=identity.pgp_sym_encrypt('sign-in-admin',current_setting('hostenv.credential_key')),refresh_token=identity.pgp_sym_encrypt('fixture-refresh-0',current_setting('hostenv.credential_key')) WHERE connection_id IN (SELECT connection_id FROM gitlab_tokens WHERE id=$shared_connection)"
rm "$scratch/oauth-current-refresh" "$scratch/oauth-current-access" "$scratch/oauth-refreshes"
write_declarations museum
allow_current
remove_other 722
write_declarations shop
allow_current
remove_other 720
read_access
unused=$(grep -o 'name="remove" value="[^"]*"' "$scratch/response" | cut -d'"' -f4)
[[ $(review_access --data "$access_form&remove=$unused") == 302 &&
   $(managed_db -c 'SELECT count(*) FROM repository_permissions') == 0 ]] ||
  fail "An administrator could not withdraw the final library permission."
git -C "$candidate" restore -- .tack/pins.toml .tack/pins.lock.json
)
# Production and test use two project revisions with different data
# locks. The provider declares neither of the two data revisions.
(
candidate=$scratch/managed-checkout
shop="https://$gitlab_host/fixture/acme__site.git"
cat > "$candidate/.tack/pins.toml" <<EOF
[inputs.projects.acme__site]
url = "git+$shop"
dir = ".hostenv"
[inputs.hostenv-environments.env-main]
url = "git+$shop"
dir = ".hostenv"
EOF
jq -n --arg url "$shop" 'def pin($n): {type:"git",url:$url,rev:($n*40),narHash:("sha256-"+("A"*43)+"=")};
   {acme__site:pin("b"),"env-main":pin("c"),"$declared":{acme__site:("git+"+$url),"env-main":("git+"+$url)}}' > "$candidate/.tack/pins.lock.json"
for pair in bd ce; do
  folder=$scratch/project-inputs/$(printf "%0.s${pair:0:1}" {1..40})/.hostenv
  mkdir -p "$folder"
  jq -n --arg url "https://$gitlab_host/fixture/shop-data.git" --arg n "${pair:1}" '
    {root:"root",nodes:{root:{inputs:{myProjectDep:"data"}},
      data:{flake:false,locked:{type:"git",url:$url,rev:($n*40),narHash:("sha256-"+("A"*43)+"=")}}}}' > "$folder/flake.lock"
done
git -C "$candidate" -c user.name=Fixture -c user.email=fixture@example.test commit -qm "Include both shop revisions." -- .tack
git -C "$candidate" push -q "$scratch/provider-origin" HEAD:main
: > "$scratch/data-reads"
(
review_url=http://localhost/ui/repository-access?setup
read_access
choice=$(grep -o 'name="use" value="[^"]*"' "$scratch/response" | cut -d'"' -f4)
touch "$scratch/missing-project-revision"
check_diagnostic() {
  grep -Fq '<details><summary>Show technical details</summary><pre>' "$scratch/response" &&
    grep -Fq '<fixture> [redacted]' "$scratch/response" &&
    grep -Fq 'Cannot inspect the locked tree.' "$scratch/response" &&
    ! grep -Fq 'sign-in-admin' "$scratch/response"
}
saved_url=$(admin-client --silent --unix-socket "$scratch/service.sock" --output /dev/null --write-out '%{redirect_url}' \
  --cookie "hostenv_session=$admin_session" --data "$access_form&use=$choice" "$review_url")
[[ $saved_url == "$review_url&saved="* &&
   $(http --cookie "hostenv_session=$admin_session" "$saved_url") == 200 &&
   $(managed_db -c 'SELECT repo_id FROM repository_permissions') == 709 ]] &&
  grep -Fq 'Repository access saved' "$scratch/response" &&
  grep -Fq 'Refresh review' "$scratch/response" && check_diagnostic ||
  fail "Setup skipped a missing revision after saving access or lost the redacted command output."
[[ $(http --cookie "hostenv_session=$admin_session" http://localhost/ui) == 200 ]] &&
  grep -Fq 'Check the pinned commit and flake.lock' "$scratch/response" &&
  ! grep -Fq 'Missing project object' "$scratch/response" ||
  fail "Projects lost the incomplete discovery check or exposed the command output."
read_access
check_diagnostic ||
  fail "The detailed access review hid the original project discovery failure."
rm "$scratch/missing-project-revision"
managed_db -c 'UPDATE repository.access_grants SET revoked_at=clock_timestamp() WHERE id IN (SELECT grant_id FROM repository_permissions WHERE repo_id=709)'
)
read_access
choice=$(grep -o 'name="use" value="[^"]*"' "$scratch/response" | cut -d'"' -f4)
! grep -Fq 'shop-data' "$scratch/response" &&
  [[ $(review_access --data "$access_form&use=$choice") == 302 &&
     $(managed_db -c 'SELECT repo_id FROM repository_permissions') == 709 ]] ||
  fail "The first review included an input from an unreadable project."
read_access
mapfile -t choices < <(grep -o 'name="use" value="[^"]*"' "$scratch/response" | cut -d'"' -f4)
[[ ${#choices[@]} == 1 && ! -s $scratch/data-reads ]] &&
  grep -Fq 'acme__site.myProjectDep' "$scratch/response" &&
  grep -Fq 'env-main.myProjectDep' "$scratch/response" &&
  grep -Fq 'fixture/shop-data' "$scratch/response" ||
  fail "Review should group both data pins without reading them."
[[ $(review_access --data "$access_form&use=${choices[0]}") == 302 &&
   $(managed_db -c "SELECT count(*)=2 AND count(DISTINCT connection_id)=1 AND bool_and(consumer_id=709) FROM repository_permissions") == t ]] ||
  fail "The further review did not reuse the shop's account."
# The shop and its private input share an account. Losing the connection
# needs one sign-in. A scheduled retry needs no decision.
managed_db -c "UPDATE repository.grant_checks SET problem='Sign in to Hostenv again with the connected GitLab account.' WHERE grant_id IN (SELECT grant_id FROM repository_permissions)"
[[ $(http --cookie "hostenv_session=$admin_session" http://localhost/ui) == 200 &&
   $(grep -o '>Review connection<' "$scratch/response" | wc -l) == 1 &&
   $(http --cookie "hostenv_session=$admin_session" http://localhost/ui/repository-access) == 200 &&
   $(grep -o '>Sign in again as ' "$scratch/response" | wc -l) == 1 ]] ||
  fail "One expired GitLab account should ask for one sign-in for both repositories."
connection=$(managed_db -c 'SELECT DISTINCT connection_id FROM repository_permissions')
[[ $(http --cookie "hostenv_session=$admin_session" "http://localhost/ui/repository-access?connection=$connection") == 200 ]] &&
  grep -Fq 'fixture/shop-data' "$scratch/response" &&
  grep -Fq 'fixture/acme__site' "$scratch/response" &&
  grep -Fq 'Back without changes' "$scratch/response" &&
  ! grep -Eq 'permissions-form|Review all repositories' "$scratch/response" ||
  fail "The GitLab sign-in review lost an affected repository or offered unrelated permission changes."
managed_db -c "UPDATE repository.grant_checks SET problem='GitLab is temporarily unavailable.', retry_at=now()+interval '1 minute' WHERE grant_id IN (SELECT grant_id FROM repository_permissions)"
[[ $(http --cookie "hostenv_session=$admin_session" http://localhost/ui) == 200 ]] &&
  ! grep -Fq '>Review connection<' "$scratch/response" &&
  grep -Fq 'Waiting for GitLab' "$scratch/response" &&
  [[ $(http --cookie "hostenv_session=$admin_session" http://localhost/ui/repository-access) == 200 ]] &&
  grep -Fq 'Hostenv will retry at' "$scratch/response" ||
  fail "A temporary failure should show the next automatic attempt without requesting sign-in."
managed_db -c "UPDATE repository.grant_checks SET problem=NULL, retry_at=NULL WHERE grant_id IN (SELECT grant_id FROM repository_permissions)"
# Planning a registration checks source access before Nix.
preview() {
  http --cookie "hostenv_session=$admin_session" --data "csrf=$admin_csrf&repo_id=702&org=fixture&project=new" http://localhost/ui/add-project >/dev/null
}
# Stop registration after it reads the existing project's inputs.
profile=$candidate/.hostenv-provider/provider-plan
[[ ! -L $profile ]] || fail "The input preview needs a fresh provider profile."
touch "$scratch/tack-evaluation-failed"
for run in cold warm; do
  : > "$scratch/data-reads"
  preview
  for revision in d e; do
    grep -Fxq "$(printf "%0.s$revision" {1..40})" "$scratch/data-reads" ||
      fail "The $run preview missed the approved $revision data lock."
  done
done
rm "$scratch/tack-evaluation-failed"
read_access
remove=$(grep -o 'name="remove" value="[^"]*"' "$scratch/response" | cut -d'"' -f4 | grep '\.724\.')
[[ $(review_access --data "$access_form&remove=$remove") == 302 ]] ||
  fail "Could not withdraw access to the data."
: > "$scratch/data-reads"
preview
grep -Fq 'fixture/shop-data' "$scratch/response" && [[ ! -s $scratch/data-reads ]] ||
  fail "The preview reused the withdrawn input."
[[ -L $profile && -L $profile-1-link ]] ||
  fail "Registration did not capture the original provider plan."
for revision in b c; do
  [[ -f "$scratch/project-inputs/$(printf "%0.s$revision" {1..40})/.hostenv/flake.lock" ]] ||
    fail "The preview removed the project lock for revision $revision."
done
)

echo "Repository access tests passed."
