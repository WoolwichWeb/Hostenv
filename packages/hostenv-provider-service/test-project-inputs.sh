# The worker discovers a dependency in the proposed project revision
# before it can publish a change to the provider's lock.
(
db -v host="$gitlab_host" <<'SQL'
UPDATE users SET gitlab_host=:'host' WHERE username='admin';
SQL
touch "$scratch/private-shop"
review_url=http://localhost/ui/repository-access?all
review() { http --cookie hostenv_session=admin "$@" "$review_url"; }
permission_action() {
  local action=$1 version choice
  [[ $(review) == 200 ]] || fail "Could not review the project inputs."
  version=$(grep -o 'name="version" value="[^"]*"' "$scratch/response" | cut -d'"' -f4)
  choice=$(grep -o "name=\"$action\" value=\"[^\"]*\"" "$scratch/response" | cut -d'"' -f4)
  [[ -n $choice && $(review --data "csrf=csrf&version=$version&$action=$choice") == 302 ]] ||
    fail "Could not apply $action to the selected input."
}
permission_action use
[[ $(db -c 'SELECT repo_id FROM repository_permissions') == 709 ]] ||
  fail "The first approval should apply only to the shop."
change_input() {
  local project_revision data_revision
  project_revision=$(printf '%040d' "$1")
  data_revision=$(printf '%040d' "$2")
  jq --arg rev "$project_revision" '.rev=$rev' "$scratch/valid-contents" > "$scratch/lock-content"
  mkdir -p "$scratch/project-inputs/$project_revision"
  jq -n --arg rev "$data_revision" --arg url "https://$gitlab_host/fixture/${3:-shop-data}.git" '
    {root:"root",nodes:{root:{inputs:{myProjectDep:"data"}},
      data:{flake:false,locked:{type:"git",url:$url,rev:$rev,narHash:("sha256-"+("A"*43)+"=")}}}}' \
    > "$scratch/project-inputs/$project_revision/flake.lock"
  if [[ $1 == 10 ]]; then
    local lock="$scratch/project-inputs/$project_revision/flake.lock"
    jq '.nodes.root.inputs.catalogue="catalogue" |
        .nodes.catalogue=(.nodes.data | .locked.url |= sub("museum-data";"shop-data"))' "$lock" > "$lock.tmp"
    mv "$lock.tmp" "$lock"
  fi
  token_delivery 202 "$address" db-token
}
blocked_input() {
  wait_for queued_for_retry
  local target
  target=$(db -c "SELECT access_scope FROM webhook_events WHERE waiting_for_access AND available_at='infinity'")
  review_url="http://localhost/ui/repository-access?branch&scope=$target"
  [[ -n $target && $(review) == 200 ]] &&
    grep -Fq 'acme__site.myProjectDep' "$scratch/response" &&
    grep -Fq "fixture/${1:-shop-data}" "$scratch/response" ||
    fail "The worker did not offer the newly discovered input for the shop."
}
# Under strace, checking a dependency and deploying the provider revision
# can each take most of the time allowed by wait_for.
downloaded_revision() {
  [[ -f $scratch/data-reads ]] && grep -Fxq "$(printf '%040d' "$1")" "$scratch/data-reads"
}
wait_for_input_delivery() {
  wait_for downloaded_revision "$1"
  wait_for queue_empty
}
change_input 10 20 museum-data
blocked_input museum-data
full_review='http://localhost/ui/repository-access?branch&all'
[[ $(http --cookie hostenv_session=admin "$full_review") == 200 &&
   $(grep -o 'name="use"' "$scratch/response" | wc -l) == 2 ]] &&
  grep -Fq 'fixture/shop-data' "$scratch/response" && grep -Fq 'fixture/museum-data' "$scratch/response" ||
  fail "The review must offer both new repositories before the first approval."
[[ $(review) == 200 ]] || fail "Could not return to the first permission."
[[ ! -e $scratch/data-reads ]] || fail "The worker downloaded a private input before its approval."
version=$(grep -o 'name="version" value="[^"]*"' "$scratch/response" | cut -d'"' -f4)
choice=$(grep -o 'name="use" value="[^"]*"' "$scratch/response" | cut -d'"' -f4)
# A corrected project revision must be checked without the obsolete grant.
jq '.rev=("e"*40)' "$scratch/valid-contents" > "$scratch/lock-content"
token_delivery 202 "$address" db-token
wait_for queue_empty
[[ $(review --data "csrf=csrf&version=$version&use=$choice") == 409 &&
   $(db -c 'SELECT count(*) FROM repository_permissions WHERE repo_id IN (724,726)') == 0 ]] ||
  fail "The corrected project push left its old dependency available for approval."
change_input 11 21
blocked_input
[[ $(review --data "csrf=csrf&version=$version&use=$choice") == 409 ]] ||
  fail "A later delivery reused the approval form for a superseded push."
permission_action use
wait_for_input_delivery 21
change_input 12 22
wait_for_input_delivery 22
[[ $(db -c 'SELECT consumer_id FROM repository_permissions WHERE repo_id=724') == 709 ]] ||
  fail "The new data revision did not reuse the shop's approval."
permission_action remove
: > "$scratch/data-reads"
token_delivery 202 "$address" db-token
blocked_input
[[ ! -s $scratch/data-reads ]] || fail "The worker used a cached input after permission was withdrawn."
permission_action use
wait_for_input_delivery 22
touch "$scratch/replace-data"
: > "$scratch/data-reads"
token_delivery 202 "$address" db-token
blocked_input
[[ ! -s $scratch/data-reads ]] || fail "The replacement inherited the former data repository's approval."
permission_action remove
permission_action use
wait_for_input_delivery 22
[[ $(db -c 'SELECT consumer_id FROM repository_permissions WHERE repo_id=725') == 709 ]] ||
  fail "The replacement did not get its own approval."
# The museum already has access to a different repository. Keeping
# myProjectDep as the input name must not authorise the shop to use it.
db <<'SQL'
INSERT INTO repository_permissions(provider_url,consumer,consumer_repo,consumer_id,git_host,repo_path,repo_id,connection_id,checked_at)
SELECT provider_url,'museum',git_host||'/fixture/museum',722,git_host,'fixture/museum-data',726,connection_id,now()
FROM repository_permissions WHERE repo_id=725;
SQL
: > "$scratch/data-reads"
change_input 13 23 museum-data
blocked_input museum-data
! grep -Fxq "$(printf '%040d' 23)" "$scratch/data-reads" ||
  fail "The shop used the museum's approval."
permission_action use
wait_for_input_delivery 23
[[ $(db -c 'SELECT count(DISTINCT consumer_id) FROM repository_permissions WHERE repo_id=726') == 2 ]] ||
  fail "The shop and museum should have separate approvals."
jq '.rev=("a"*40)' "$scratch/valid-contents" > "$scratch/lock-content"
token_delivery 202 "$address" db-token
wait_for queue_empty
cp "$scratch/valid-contents" "$scratch/lock-content"
rm "$scratch/private-shop" "$scratch/replace-data"
db -c 'DELETE FROM repository_permissions WHERE repo_id IN (709,725,726)'
)
