# Use a connected provider with a separate worker. Each suite decides when
# to start the worker and whether the provider should receive webhooks.
source "$tests/ssh.sh"
mkdir -p "$HOME/.ssh"
printf '[backend.test]:2222 %s\n' "$(cut -d' ' -f1,2 "$scratch/offered-key.pub")" > "$HOME/.ssh/known_hosts"
printf 'current\n' > "$scratch/worker-generation"
cp "$scratch/candidate-plan.json" "$checkout/generated/plan.json"
printf '%s\n' '{"main":{"userName":"main","uid":2000,"virtualHosts":["main.hosting.test"]},"retired":{"userName":"retired","uid":2100,"virtualHosts":["retired.test"]}}' > "$checkout/state.json"
save_fixture_plan "Save the fixture plan."

# Only the test repositories use a local file URL for their submodule.
export GIT_ALLOW_PROTOCOL=file:https:http:ssh
createdb -h "$scratch" hostenv_managed
printf 'client_id=fixture\nclient_secret=fixture\n' > "$scratch/oauth"
jq --arg dir "$scratch" --arg gitlab "$gitlab_host" --arg other "127.0.0.1:$gitlab_port" '
  .dataDir = ($dir + "/managed-checkout") |
  .dbUri = ("host=" + $dir + " dbname=hostenv_managed") |
  .gitlabOAuthSecretsFile = ($dir + "/oauth") |
  .gitlabHosts = [$gitlab, $other] |
  .gitConfigFile = ($dir + "/managed-state/gitconfig") |
  .gitCredentialsFile = ($dir + "/managed-state/git-credentials") |
  .serviceProfile = "main" |
  .workerGenerationFile = ($dir + "/worker-generation") |
  .repository = {url:("https://" + $gitlab + "/example/provider.git"), branch:"main", identity:{host:$gitlab}} |
  .initialAdmin = {username:"Admin"}
' "$scratch/config.json" > "$scratch/managed.json"
mv "$scratch/managed.json" "$scratch/config.json"
mkdir -p "$scratch/managed-state"
printf '[user]\n  name = Fixture\n[credential]\n  helper = unrelated\n' > "$scratch/managed-state/gitconfig"
cp "$scratch/managed-state/gitconfig" "$scratch/original-gitconfig"

managed_db() { fixture_psql -h "$scratch" -d hostenv_managed -X -qAt -v ON_ERROR_STOP=1 "$@"; }
new_oauth_state() {
  local headers
  local start=http://localhost/ui/oauth/gitlab/start
  if [[ -n ${1:-} ]]; then start+="?host=$1"; fi
  headers=$(curl --silent --max-time 3 --unix-socket "${2:-$scratch/service.sock}" --dump-header - \
    --output /dev/null "$start")
  if [[ ! $headers =~ [?\&]scope=([^\&[:space:]]+) ]] ||
     [[ ${BASH_REMATCH[1]//+/%20} != api%20read_repository ]]; then
    fail "GitLab sign-in did not request exactly api and read_repository."
  fi
  sed -n 's/.*[?&]state=\([A-Za-z0-9]*\).*/\1/p' <<< "$headers"
}
callback=http://localhost/ui/oauth/gitlab/callback

connect_provider() {
  start_service
  install_fixtures managed_db
  user_state=$(new_oauth_state)
  [[ -n "$user_state" && $(http "$callback?code=user&state=$user_state") == 302 ]] ||
    fail "The ordinary GitLab user could not sign in."
  [[ $(managed_db -c 'SELECT count(*) FROM initial_admin_claim') == 0 ]] ||
    fail "An ordinary GitLab account with a matching display name claimed the initial administrator role."
  other_state=$(new_oauth_state "127.0.0.1:$gitlab_port")
  [[ -n "$other_state" && $(http "$callback?code=admin&state=$other_state") == 302 &&
     $(managed_db -c 'SELECT count(*) FROM initial_admin_claim') == 0 ]] ||
    fail "The same username at a different GitLab origin claimed administrator access."
  first_state=$(new_oauth_state)
  second_state=$(new_oauth_state)
  http "$callback?code=admin&state=$first_state" > "$scratch/first-callback" &
  first_callback=$!
  http "$callback?code=admin&state=$second_state" > "$scratch/second-callback" &
  second_callback=$!
  wait "$first_callback" "$second_callback"
  [[ $(cat "$scratch/first-callback") == 302 && $(cat "$scratch/second-callback") == 302 &&
     $(managed_db -c "SELECT count(*) FROM users WHERE role = 'admin'") == 1 &&
     $(managed_db -c 'SELECT count(*) FROM users WHERE gitlab_user_id = 42') == 2 &&
     $(managed_db -c 'SELECT count(*) FROM initial_admin_claim') == 1 &&
     $(http "$callback?code=admin&state=$first_state") == 400 ]] ||
    fail "Concurrent sign-ins did not grant one administrator with a single claim and single-use callbacks."
  admin_session=$(managed_db -c "SELECT sessions.id FROM sessions JOIN users ON users.id=user_id WHERE role='admin' LIMIT 1")
  user_session=$(managed_db -c "SELECT sessions.id FROM sessions JOIN users ON users.id=user_id WHERE role='user' LIMIT 1")
  admin_csrf=$(managed_db -c "SELECT csrf_token FROM sessions WHERE id='$admin_session'")
  setup_url=http://localhost/ui/setup
  [[ $(http "$setup_url") == 403 && $(http --cookie "hostenv_session=$user_session" "$setup_url") == 403 ]] ||
    fail "Repository setup was accessible without an administrator session."
  [[ $(http --cookie "hostenv_session=$admin_session" "$setup_url") == 200 ]] &&
    grep -Fq 'Connect provider repository' "$scratch/response" &&
    [[ ! -e "$scratch/managed-checkout" ]] ||
    fail "The service could not open repository setup before cloning."
  [[ $(http --cookie "hostenv_session=$admin_session" --data 'csrf=wrong&action=connect' "$setup_url") == 403 &&
     ! -e "$scratch/managed-checkout" ]] ||
    fail "Repository setup cloned without a valid form token."

  [[ $(http --cookie "hostenv_session=$admin_session" --data "csrf=$admin_csrf&action=connect" "$setup_url") == 409 ]] &&
    [[ ! -e "$scratch/managed-checkout" ]] ||
    fail "A failed repository connection left a partially installed checkout."

  git init -q -b main "$scratch/provider-origin"
  mkdir "$scratch/provider-origin/generated"
  cp "$checkout/generated/flake.nix" "$scratch/provider-origin/generated/flake.nix"
  cp -r "$checkout/.tack" "$scratch/provider-origin/"
cat > "$scratch/provider-origin/flake.nix" <<'NIX'
{
  outputs = { self }:
    let pins = import ./.tack; in
    pins.hostenv.lib.provider.mkTackProvider {
      inherit self;
      modules = [{
        provider.deployPublicKeys = [
          "ssh-ed25519 existing-operator"
        ];
      }];
    };
}
NIX
  cp "$checkout/state.json" "$scratch/provider-origin/state.json"
  jq --slurpfile cfg "$scratch/config.json" '.environments.main.providerServiceRepository = ($cfg[0].repository | {url, branch})' \
    "$checkout/generated/plan.json" > "$scratch/provider-origin/generated/plan.json"
  cp "$scratch/provider-origin/generated/plan.json" "$scratch/candidate-plan.json"
  # A service checkout and its temporary worktrees need the pinned source,
  # even when the submodule branch has advanced since publication.
  git init -q -b main "$scratch/provider-module"
  echo pinned >"$scratch/provider-module/value"
  git -C "$scratch/provider-module" add value
  git -C "$scratch/provider-module" -c user.email=fixture@example.test -c user.name=Fixture commit -qm 'Pin a module.'
  git -C "$scratch/provider-origin" -c protocol.file.allow=always submodule add -q "$scratch/provider-module" module
  echo newer >"$scratch/provider-module/value"
  git -C "$scratch/provider-module" -c user.email=fixture@example.test -c user.name=Fixture commit -qam 'Advance the module.'
  git -C "$scratch/provider-origin" add --force .
  git -C "$scratch/provider-origin" -c user.email=fixture@example.test -c user.name=Fixture commit -qm 'Save a provider plan.'
  git -C "$scratch/provider-origin" config receive.denyCurrentBranch updateInstead
  git -C "$scratch/provider-origin" config http.receivepack true
  if [[ ${BROWSER_SETUP:-} == 1 ]]; then
    connection_redirect=$(node "$tests/test-browser-setup.cjs" "$scratch" "$admin_session")
  else
    connection_redirect=$(admin-client --silent --max-time 10 --unix-socket "$scratch/service.sock" --output "$scratch/response" \
      --write-out '%{redirect_url}' --cookie "hostenv_session=$admin_session" \
      --data "csrf=$admin_csrf&action=connect" "$setup_url")
  fi
  grep -Fxq pinned "$scratch/managed-checkout/module/value" || fail "The initial checkout omitted the pinned module."
  managed_key="$scratch/managed-state/deployment-ssh/id_ed25519"
  [[ "$connection_redirect" == "$keys_url" ]] &&
    [[ $(git -C "$scratch/managed-checkout" rev-parse HEAD) == "$(git -C "$scratch/provider-origin" rev-parse HEAD)" ]] &&
    [[ $(readlink "$HOME/.ssh/id_ed25519") == "$managed_key" ]] &&
    [[ $(http --cookie "hostenv_session=$admin_session" "$keys_url") == 200 ]] &&
    grep -Fq "$(cut -d' ' -f1,2 "$managed_key.pub")" "$scratch/response" ||
    fail "Repository setup did not clone the provider, generate a deployment key and open Servers."
}

deployment_url=http://localhost/ui/deployment
setup_provider_webhook() {
  # The worker holds the checkout lock while comparing and deploying the branch.
  http --show-error --max-time 30 --cookie "hostenv_session=$admin_session" \
    --data "csrf=$1&action=setup-provider-webhook" "$deployment_url"
}

enable_provider_webhook() {
  [[ $(setup_provider_webhook "$admin_csrf") == 302 ]] ||
    fail "Could not enable automatic deployments for the provider."
  provider_token=$(cat "$scratch/provider-webhook-token")
}

git_origin() { git -C "$scratch/provider-origin" "$@"; }
commit_origin() { git_origin -c user.email=fixture@example.test -c user.name=Fixture commit -qam "$1"; }

review_url=http://localhost/ui/repository-access?all
review_access() {
  http --cookie "hostenv_session=$admin_session" "$@" "$review_url"
}
read_access() {
  [[ $(review_access) == 200 ]] || fail "Could not open the repository access review."
  version=$(grep -o 'name="version" value="[^"]*"' "$scratch/response" | cut -d'"' -f4)
  access_form="csrf=$admin_csrf&version=$version"
}
