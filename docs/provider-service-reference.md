# Hostenv provider service reference

Use this reference to configure the provider service, manage the GitLab
projects it deploys and diagnose problems. For a first installation, see the
[provider service quickstart](provider-service-quickstart.md).

## Contents

- [Configure the service](#configure-the-service)
  - [Private GitLab repositories](#private-gitlab-repositories)
- [Run and maintain the service](#run-and-maintain-the-service)
  - [Add a project](#add-a-project)
  - [Stop the service for manual work](#stop-the-service-for-manual-work)
  - [Review changes and update the provider checkout](#review-changes-and-update-the-provider-checkout)
  - [Publish changes to the provider repository](#publish-changes-to-the-provider-repository)
  - [Renew GitLab credentials](#renew-gitlab-credentials)
- [Troubleshoot the service](#troubleshoot-the-service)
  - [The sign-in page does not load](#the-sign-in-page-does-not-load)
  - [GitLab sign-in fails or access is denied](#gitlab-sign-in-fails-or-access-is-denied)
  - [A project cannot be added or updated](#a-project-cannot-be-added-or-updated)
  - [A push did not deploy](#a-push-did-not-deploy)
- [Migrate a provider to Tack](#migrate-a-provider-to-tack)
  - [Migrate in the provider service](#migrate-in-the-provider-service)
  - [Migrate manually](#migrate-manually)
  - [Move generated flake input overrides](#move-generated-flake-input-overrides)

## Configure the service

Set these options under `services.hostenv-provider` in the service project's
`.hostenv/hostenv.nix`. After changing the configuration, deploy the project
again and restart `hostenv-provider.service` as the service account.
[Find the account and check the service](#the-sign-in-page-does-not-load)

| Setting | What it controls |
| --- | --- |
| `dataDir` | The path to the provider repository clone. It defaults to `$HOME/.local/share/hostenv-provider` for the service account. |
| `repository` | The Git URL and branch Hostenv uses for its checkout and publishes to, and the host-assigned repository identity. Leave it unset to use a manually managed checkout. |
| `initialAdmin` | The GitLab HTTPS origin and username authorised to become the first administrator. |
| `flakeRoot` | The directory within that clone containing the provider's `flake.nix`. It defaults to `.`. |
| `webhookHost` | The hostname for GitLab webhooks and the web interface. It defaults to the environment's canonical public hostname, which falls back to the generated Hostenv hostname. Set this explicitly to serve the provider on a different virtual host or keep an existing webhook address when the environment's canonical hostname changes. |
| `uiBasePath` | The web interface path. It defaults to `/ui`. |
| `uiHost` and `uiScheme` | The hostname and scheme used for the GitLab sign-in redirect. They default to `webhookHost` and `https`. |
| `gitlabHosts` | The GitLab hosts allowed for sign-in. The default is `[ "gitlab.com" ]`. |
| `gitlabOAuthSecretsFile` | The path to the private file with the GitLab application's ID and secret. The default is `$HOME/.local/state/hostenv-provider/gitlab-oauth` for the service account. Set a different path if you provision the file elsewhere, or set `null` to run without GitLab sign-in. |
| `dbUri` | The PostgreSQL connection string. By default it uses the local socket, the `hostenv-provider` database and the service's Linux account. Keep passwords out of this option because Nix writes it to the store. |

With the default connection string, Hostenv enables PostgreSQL for the
service account, creates the database and starts PostgreSQL before either
provider service unit. If you supply a different connection string,
arrange for that PostgreSQL instance and database to be available yourself.

If you change the web address, update the redirect URI in the GitLab OAuth
application. The service appends `/oauth/gitlab/callback` to the web
interface path. If the webhook hostname changes, add each registered
project again under its existing name so the service updates its webhook.
[GitLab sign-in settings](provider-service-quickstart.md#3-set-up-gitlab-sign-in)

### Private GitLab repositories

For a private HTTPS provider repository, configure a Git credential helper
for the repository URL in the service account's Git configuration. The
credential needs read and write access to the configured provider branch.
Hostenv uses the helper when connecting the checkout and when fetching or
publishing updates. Keep the credential itself outside the repository.

For private repositories listed with a `gitlab:` URL, use a version of Nix
that supports those URLs. Set `access-tokens` in the Nix configuration
read by the account running Tack. For the web service, use the service
account's `~/.config/nix/nix.conf`.
[Example of the Nix access token setting](provider-secrets.md#4-create-the-secrets-file)

From the provider directory, use `TACK_NIX_CONF_TOKENS=1 tack update`
when updating these revisions by hand. For automatic updates and
migration through the web page, add this setting to the service project's
`.hostenv/hostenv.nix` and redeploy it. This allows Tack to use tokens and
`netrc-file` credentials from Nix configuration when contacting Git hosts.
The deployment worker inherits this setting from the web service.

```nix
systemd.services.hostenv-provider.environment.TACK_NIX_CONF_TOKENS = "1";
```

If the service account's Nix settings are in a separate file, set
`NIX_USER_CONF_FILES` to that file's path for both units. For example, in a
module that takes `{ config, ... }`, use the following for a file in the
service account's state directory.

```nix
systemd.services.hostenv-provider.environment.NIX_USER_CONF_FILES =
  "${config.hostenv.stateDir}/hostenv-provider/nix.conf";
```

## Run and maintain the service

### Add a project

Sign in to the service as an administrator and select **Add project from
GitLab**. Choose a repository with at least one enabled Hostenv
environment in `.hostenv/`. You need permission to manage the
repository's webhooks. Leave the organisation and project fields blank
to use the repository path, or enter the existing Hostenv names if the
project is already in the provider configuration.

When you select **Add project**, the service records the project in the
provider plan and sets up the GitLab webhook. With a configured
`repository`, the service publishes the plan and pin together. Once the
registration is on the provider branch, a push to the project's branch
triggers deployment. Use the service log to check the result.
[Check a webhook deployment](#check-a-webhook-deployment)

### Publish changes to the provider repository

With `services.hostenv-provider.repository` configured, project
registrations and webhook updates push changes to the pins and plan
directly to the configured branch. Give the service account's repository
credential permission to push to that branch.

```nix
services.hostenv-provider.repository = {
  url = "ssh://git@gitlab.com/example/hosting.git";
  branch = "main";
  identity = {
    host = "gitlab.com";
    id = "123456";
  };
};
```

Set `identity.host` to the Git service hostname and port shown on the
project's web page. For GitLab, copy the **project ID** from the project's
**Actions** menu and put it in `identity.id` as a string. This lets Hostenv
recognise its own pushes when it also watches the provider repository as a
project. If you clone through an SSH alias, keep the web hostname in
`identity.host`.

The worker records the published revision before deploying and retries
that revision if deployment fails. Check
`journalctl --user -u hostenv-provider-worker.service` for the revision
and deployment result. If Git rejects a push, check the error in the
journal and make sure the service account's repository credential can
push to the configured branch. The worker retries publication before
deploying.

If the Git service rejects the contents of an unpublished project update,
correct the project and push again so it sends a new webhook. On the next
attempt, the worker checks the provider branch for the original proposal.
If it is still unpublished, the worker prepares a fresh plan from the
newer delivery. If the original push reached the branch, the worker
deploys that revision first and then processes the newer delivery.

If the branch advances before the push, the worker plans a webhook update
again from the new revision. For a new registration, add the same project
again to prepare the registration against the new revision.

### Stop the service for manual work

Before editing the provider clone or deploying from it by hand, check
the service log and wait for any current deployment to finish. Stop every
service instance using that clone. On each server, run this as the
account that runs the service.

```sh
systemctl --user stop hostenv-provider.service hostenv-provider-worker.service
```

### Review changes and update the provider checkout

The service keeps one Git clone of the provider repository. Set
`services.hostenv-provider.repository` to let it publish updates
automatically. With a manually managed clone, project registration and
automatic deployments can leave changes for you to review and commit.
Stop the service before changing the clone.
[Stop the service for manual work](#stop-the-service-for-manual-work)

On the server, open a shell as the service account. From the directory
containing the provider's `flake.nix`, check the changes since the last
commit.

```sh
git status --short
git diff HEAD -- .tack/ generated/
```

Review the changes to project settings and revisions in `.tack/` together
with the plan and account reservations in `generated/`. Commit the files
that belong to the same update together. If you also manage the provider
from another clone, bring the reviewed changes into the branch you deploy
from before making further changes there.

To bring a published provider change into the service's clone, use
`git pull --ff-only` once you have dealt with any local changes. If Git
reports that the branches have diverged, compare the histories and
reconcile them before restarting the service. Check that the clone still
has the plan and state for the reviewed configuration, then restart the
service and check its log.
[Resume webhook processing](#resume-webhook-processing)

### Deploy the provider-service environment from a webhook

Register the project that defines the provider-service environment in the
same way as other projects. When a webhook updates that project, the worker
deploys the existing provider-service profile on its current node. A move
to another node, an account change or additional profiles in the same
project need a full provider deployment.

The deployment queue runs in the separate `hostenv-provider-worker.service`
user unit. The activation hook restarts the HTTP service when its
configuration changes and checks its Unix socket before activation
completes. The worker records the deployment outcome before switching to the
new generation. Use the worker’s journal for deployment outcomes.

The project can update its own Hostenv configuration. If its `hostenv`
input follows the provider’s infrastructure pin, update that pin to upgrade
the provider-service code. Install the separate worker and update the
planning checkout to a Hostenv revision that provides
`deploy --environment PROFILE --expected-node NODE`
before registering the service’s own project.

### Renew GitLab credentials

If you replace the GitLab application's secret, update the private file
named by `gitlabOAuthSecretsFile`, restart the service and sign in again to
check the new secret.
[GitLab sign-in settings](provider-service-quickstart.md#3-set-up-gitlab-sign-in)

To renew the credential the service uses for an individual repository,
sign in with a GitLab account that can read the repository and manage its
webhooks. Add the repository again under its existing Hostenv name.

## Troubleshoot the service

### The sign-in page does not load

On the server that runs the service, open a shell as the Linux account
Hostenv created for that environment. You can find the account in
`generated/state.json` by looking for the service hostname. Check the
service status and its recent log messages.

```sh
systemctl --user status hostenv-provider.service
journalctl --user -u hostenv-provider.service -n 50
```

Use the error in the log to decide what to check next.

- **Missing Git clone or `flake.nix`.** Check the service account's clone
  of the provider repository. The default location is
  `$HOME/.local/share/hostenv-provider`. If you changed
  `services.hostenv-provider.dataDir`, check that directory instead. If
  `flake.nix` is in a subdirectory, set
  `services.hostenv-provider.flakeRoot` to its path within the clone.
  With a configured repository, sign in as an administrator and use
  **Connect provider repository** to retry a failed connection.
- **Missing plan or state.** Look for `generated/plan.json` and
  `generated/state.json` beside the provider's `flake.nix`. Restore
  missing state from the last deployment to keep the existing environment
  accounts and hostname reservations. If the plan is missing, run
  `nix run .#hostenv-provider -- plan` from that directory as the service
  account.
- **Database connection failed.** With the quickstart configuration, check
  `systemctl --user status postgresql.service`. If PostgreSQL is running,
  check that the `hostenv-provider` database was created and that the
  service account can connect to it. After fixing PostgreSQL, start both
  `hostenv-provider.service` and `hostenv-provider-worker.service`.
  In the service account's shell, run `nix shell nixpkgs#postgresql -c psql -h "/run/hostenv/user/$(id -un)" -d hostenv-provider` using your configured runtime root in place of `/run/hostenv` if it differs.
- **Missing or unreadable GitLab credentials file.** Check
  `$HOME/.local/state/hostenv-provider/gitlab-oauth`, or the path set in
  `services.hostenv-provider.gitlabOAuthSecretsFile`. Make sure the
  service account can read the file and that it contains both
  `client_id` and `client_secret`.
  [Set up GitLab sign-in](provider-service-quickstart.md#3-set-up-gitlab-sign-in)

After correcting the problem, run
`systemctl --user restart hostenv-provider.service` and check the log
again. If the service is running but the browser still cannot reach it,
check that the service hostname points to the right server and that the
server is serving it over HTTPS.
[DNS and HTTPS during deployment](provider-reference.md#dns-and-https-during-deployment)

### GitLab sign-in fails or access is denied

If GitLab rejects the sign-in, check the application's redirect URI,
application ID, secret and scopes against the service configuration. The
quickstart uses `https://provider.example.com/ui/oauth/gitlab/callback`
with your service hostname. If you changed the web address, use the actual
address and path in the redirect URI.
[Set up GitLab sign-in](provider-service-quickstart.md#3-set-up-gitlab-sign-in)

If you see an access denied page during setup, check that `initialAdmin`
names the GitLab origin and username you used to sign in. If an
administrator already exists, use that account to finish setup.
[Connect the provider repository](provider-service-quickstart.md#4-connect-the-provider-repository)

### A project cannot be added or updated

Read the error shown when you add the project. If a push triggered the
update, check the service log. In the provider repository, each project
should have an entry under `inputs.projects` in `.tack/pins.toml`.
Tack records the selected revisions in `.tack/pins.lock.json`.

- **GitLab refuses repository access.** For a `gitlab:` URL, check that
  Tack can read a Nix access token for that GitLab server.
  [Private GitLab repositories](#private-gitlab-repositories)
- **A repository added through the web page fails to fetch.** For a
  `git+https:` URL, check that it matches the project's HTTPS clone URL
  in GitLab, with the `git+` prefix. Sign in again with the GitLab account
  that supplied the project's credential. The worker uses the renewed
  credential on its next attempt. To switch accounts, sign in as an
  administrator with access to the repository and add it using the same
  Hostenv project name. If a provider update or deployment is pending,
  the service can renew the credential for an existing project while
  keeping the saved plan and revision.
- **Hostenv could not plan the project.** Check the reported planning error
  and make sure the project defines at least one enabled environment. An
  entry in `.tack/pins.toml` can already exist even if no webhook was
  created. Compare that file, `.tack/pins.lock.json` and the files under
  `generated/` before retrying with the same name.
- **GitLab could not create or update the webhook.** The service saves
  the registration first. With a configured provider repository, it
  queues the provider update only after webhook setup succeeds. Make sure
  the GitLab account used to add the project can manage webhooks. Open
  **Settings → Webhooks** in the GitLab project to see whether a webhook
  already exists, then retry with the same Hostenv project name.

### A push did not deploy

#### Check a webhook deployment

In the GitLab project, open **Settings → Webhooks**, select **Edit** for
the Hostenv webhook and check **Recent events** for the push.
[View webhook request history in GitLab](https://docs.gitlab.com/user/project/integrations/webhooks/#view-webhook-request-history)

- **No event listed.** Check that the webhook is enabled and listens for
  push events. If GitLab shows **Delivery logging**, check whether it
  records successful deliveries. Check the service log below if a
  successful delivery may have gone unrecorded.
  [GitLab delivery logging](https://docs.gitlab.com/user/project/integrations/webhooks/#turn-delivery-logs-on-or-off-for-a-webhook)
- **HTTP 401 or 404.** Check the webhook URL and use **Add project from
  GitLab** to refresh the registration under its existing Hostenv project
  name. The service can then set the webhook URL and token in GitLab again.
- **HTTP 503 with a message asking you to migrate.** Complete the
  [migration to Tack](#migrate-a-provider-to-tack) and send the webhook
  again.
- **HTTP 202.** The service accepted the delivery. Check the service log
  for the deployment result.

On the server, run this as the service account.

```sh
journalctl --user -u hostenv-provider.service -n 100
```

If the log says the service will retry, fix the reported problem. The
request is eligible for retry after 30 seconds. If the service was
interrupted during a deployment, check the affected servers before
starting another deployment by hand.

If the log says the project is missing or has no enabled environments,
correct the project configuration and send a new webhook. If the log
says the change needs a deployment across servers, follow the steps below.

#### Finish a move or removal by hand

Stop the service before working in its clone. If the log reports an
environment move, check the destination in the saved plan. If the move
is intended, follow the provider reference and deploy from the service's
clone across all servers. Then
[restart the service](#resume-webhook-processing).
[Stop the service for manual work](#stop-the-service-for-manual-work) ·
[Move an environment to another server](provider-reference.md#moving-an-environment-to-another-node)

#### Handle an environment removal from a webhook

Follow the [steps to stop the service](#stop-the-service-for-manual-work),
then preview the update from the directory containing the provider's
`flake.nix`. Replace `acme__website` with the project name under
`inputs.projects` in `.tack/pins.toml`.

```sh
nix run .#hostenv-provider -- plan --dry-run --update-projects acme__website
```

If the removal is unexpected, ask the project owner to correct the
configuration. Once the fix is pushed, restart the service and send a new
webhook.

If the removal is intended, save the plan and check the staged changes.
The project's revision may have changed since the preview.

```sh
nix run .#hostenv-provider -- plan --update-projects acme__website &&
  git diff --cached -- .tack/pins.lock.json generated/
```

Once planning succeeds and the saved plan contains the intended changes,
run `nix run .#hostenv-provider -- deploy` from the same directory to
deploy across all servers.

#### Approve a deployment node’s SSH host key

If SSH cannot verify a deployment node’s host key, provider-service keeps
the delivery in its queue. Sign in as an administrator and open **SSH host
keys**. The page recommends the offered key that comes first in the deployment
connection’s SSH preferences. Expand **Other host keys** to see any other
compatible keys. Compare the fingerprint for the key you want to approve
with a trusted copy. For an Ed25519 key, run this on the node’s console.

```sh
sudo ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
```

Select **Trust this key and retry** if the fingerprints match. When a node
rotates a key previously approved in the UI, review the old and new
fingerprints and select **Replace trusted key and retry**.

The service stores approved keys in its Unix account’s `~/.ssh/known_hosts`.
It checks SSH access using the deployment user and connections in the saved
plan before resuming queued deliveries. If authentication fails, set up the
service account’s deployment credential. Hostenv generates a deployment
key during setup if it needs one. On an existing installation without a
key, select **Generate deployment key**. The private key is stored alongside
the service’s Git configuration in the `deployment-ssh` directory and linked
to the service account’s default OpenSSH Ed25519 identity path.
[Authorise the key and verify deployment access](provider-service-quickstart.md#5-set-up-deployment-ssh)
Configure keys manually for connections through an SSH proxy or for entries
managed outside the account’s default host-key file, then use the same check
to resume the queue.

#### Resume webhook processing

After the manual work is complete, start each service instance again
as its service account.

```sh
systemctl --user start hostenv-provider.service hostenv-provider-worker.service
```

## Migrate a provider to Tack

The service can show the migration page for a provider that lists its
dependencies in `flake.nix`. To add projects and deploy after a GitLab
push, it needs Tack files in `.tack/` so it can update the revisions
automatically.

Tack imports the dependency declarations from `flake.nix` and resolves
their revisions again. Before deploying, compare the resulting revisions
in `.tack/pins.lock.json` with the versions in your current `flake.lock`
and `generated/flake.lock`. If something must stay at its current
revision, set that revision explicitly in `.tack/pins.toml` and update the
lock file again.

### Migrate in the provider service

Use the web page if the provider uses the standard `flake.nix` structure
from a Hostenv provider template. Sign in as an administrator. In the
service's Git clone, commit or set aside any local changes and check that
the branch tracks a remote branch the service account can push to. That
remote must have one push destination. If a private dependency uses a
`gitlab:` URL, set up the service's access first.
[Private GitLab repositories](#private-gitlab-repositories)

1. Select **Prepare migration**. The service generates Tack files and a
   deployment plan in a separate checkout.
2. Select **Refresh status** to see the migration log and diff. Check the selected
   revisions and the plan before publishing. If the log reports dependency
   settings it could not import, use the manual steps below to carry the
   settings you still need into Tack.
3. Select **Commit and push** to publish the reviewed changes to the
   branch shown on the page. Once the service has updated its clone,
   select **Set up deployment SSH**. Apply the reviewed plan from the
   provider checkout using your existing deployment access.
   [Verify deployment access](provider-service-quickstart.md#5-set-up-deployment-ssh)

On the **Projects** page, migrated GitLab projects start as **Not registered**.
Select **Set up automatic updates**, review the repository and confirm to
create its GitLab webhook. This uses the existing project pin and deployment
plan. If GitLab refuses to create the webhook, check that your GitLab account
can manage webhooks for the repository, then retry from **Projects**.

If publication fails, read the migration log to see whether the service
created the commit, pushed it or updated its clone. Compare
`git rev-parse HEAD` in the service's clone with the commit on the branch
shown on the migration page before retrying. If another change reached
that branch during review, update the clone and prepare a fresh migration.
If the migration commit is already on the remote but the clone stayed
behind, review any local changes before bringing the clone up to that
commit.

### Migrate manually

Use a separate clone or branch of the provider repository. Keep
`generated/plan.json` and `generated/state.json` so Hostenv can compare the
plan and keep existing accounts. Keep a copy of `flake.lock` and
`generated/flake.lock` for comparing revisions.

1. From the directory containing the provider's `flake.nix`, preview the
   changes, then run the conversion.

   ```sh
   nix run gitlab:woolwichweb/hostenv#hostenv-provider -- migrate-tack --dry-run
   nix run gitlab:woolwichweb/hostenv#hostenv-provider -- migrate-tack
   ```

   The preview shows the changes to `flake.nix` and the new `.tack` files.
   The conversion imports dependency declarations into `.tack/pins.toml`
   and updates a standard Hostenv `flake.nix` to use Tack. Inputs named
   `organisation__project` go in the Tack `projects` group. If you have
   a custom flake, add `--import-only` to both commands to handle
   `flake.nix` yourself.

2. Review the changes to `flake.nix`. If you used `--import-only`,
   move the settings from your flake-parts module into `provider.nix`, then
   replace `flake.nix` with the example below. Keep settings such as
   `systems`, `provider`, `perSystem` and custom imports. Remove the import of Hostenv's provider module, which
   `mkTackProvider` supplies. To refer to inputs in `provider.nix`,
   take `inputs` as a module argument.

   ```nix
   {
     outputs = { self }:
       let
         pins = import ./.tack;
       in
       pins.hostenv.lib.provider.mkTackProvider {
         inherit self;
         tackDir = ./.tack;
         modules = [ ./provider.nix ];
       };
   }
   ```

3. Review `.tack/pins.toml`. Check that it still lists `hostenv`,
   `nixpkgs`, `flake-parts`, `phps`, `deploy-rs` and `sops-nix` as
   infrastructure inputs. By default, imported projects use the
   provider's `hostenv`, `nixpkgs`, `flake-parts` and `phps` revisions
   unless their declarations say to follow a different input. If you used
   `provider.generatedFlake`, [move its input overrides](#move-generated-flake-input-overrides)
   before running the plan. For private `gitlab:`
   dependencies, [set up access for Tack](#private-gitlab-repositories).

4. If Tack 2.0.0 is unavailable in your shell, open a shell with the
   version bundled with Hostenv.

   ```sh
   nix shell gitlab:woolwichweb/hostenv#hostenv-provider-tack
   ```

   From the provider directory, lock and stage the revisions. For private
   `gitlab:` repositories, prefix `tack update` with
   `TACK_NIX_CONF_TOKENS=1`.

   ```sh
   tack update
   git add flake.nix .tack/default.nix .tack/pins.toml .tack/pins.lock.json
   git rm --ignore-unmatch flake.lock
   ```

   Stage any new module files, such as `provider.nix`, then run the plan.

   ```sh
   nix run .#hostenv-provider -- plan
   ```

   Check that `generated/plan.json` lists the expected projects and
   servers. Compare the state and locked revisions with the original
   checkout. Hostenv switches to the Tack lock file and removes
   `generated/flake.lock`. If a revision changed unexpectedly, correct
   `.tack/pins.toml`, update the lock file and generate the plan again.
   Commit the configuration and generated files together once reviewed.

5. If the provider service is already running, stop it before updating
   its clone to the reviewed commit. Remove any
   `services.hostenv-provider.flakeTemplate` setting from the service
   configuration and redeploy the service environment if you changed
   that configuration. You can remove the old `flake.template.nix` from
   the provider repository. Keep the service database and state directory
   when updating a service on the same server. They hold the GitLab
   registrations, credentials and saved deliveries. Start the service
   and check its log.

### Move generated flake input overrides

Look for `provider.generatedFlake` in the provider's Nix modules. The
migration command imports the inputs from the provider's root flake.
Use the old `generated/flake.nix` and `generated/flake.lock` to see
which overrides took effect and which revisions were locked.

- For `generatedFlake.inputs`, add the dependency under
  `inputs.infrastructure` in `.tack/pins.toml`. Use the URL from the old
  override. To keep the currently deployed revision, use the commit
  recorded for that input in the old `generated/flake.lock`.
- For `generatedFlake.envInputs.follows`, set `follows` on each project
  under `inputs.projects`. Use Tack pin names as targets. For example,
  `parent/nixpkgs` becomes `nixpkgs`. Compare the whole table with the
  old generated flake to see which dependencies should be shared.
- For `generatedFlake.envInputs.extra`, move settings such as `dir`,
  `submodules` or `follows` to the project pin if they should apply to
  the whole project. Hostenv copies those settings to its environment
  pins. If you need an override for just one environment, such as an
  exact app revision for a rollback, keep using the native provider.
  Hostenv regenerates the environment pin declarations during planning.

For example, if the environments for `acme__website` follow a separate
`nixpkgs` input, add an `app-nixpkgs` pin and edit the existing project
table as shown below. Replace `COMMIT` with the full `locked.rev` from
the old `generated/flake.lock`. Use the node that the root's
`inputs.app-nixpkgs` points to. Keep the project's own URL and directory.

```toml
[inputs.infrastructure.app-nixpkgs]
url = "github:NixOS/nixpkgs?rev=COMMIT"

[inputs.projects.acme__website]
url = "gitlab:acme/website?ref=main"
dir = ".hostenv"
follows = { hostenv = "hostenv", nixpkgs = "app-nixpkgs", flake-parts = "flake-parts", phps = "phps" }
```

Remove the migrated settings from `provider.generatedFlake`. Run
`tack update` and the plan as described above, then check that the
project and its environment pins use the expected dependencies.
