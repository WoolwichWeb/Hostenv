# Hostenv provider service reference

The Hostenv provider service accepts deployment requests from the CLI,
the browser and GitLab webhooks. It uses the provider repository, which records the servers,
projects and versions to deploy. Use this page to configure the service,
manage deployments and resolve problems.
[Set up the provider service](provider-service-quickstart.md)

## Contents

- [Configure the service](#configure-the-service)
  - [Change the service hostname](#change-the-service-hostname)
  - [Private GitLab repositories](#private-gitlab-repositories)
- [Run and maintain the service](#run-and-maintain-the-service)
  - [Use the web application](#use-the-web-application)
  - [Update the web application](#update-the-web-application)
  - [Add a project](#add-a-project)
  - [Publish changes to the provider repository](#publish-changes-to-the-provider-repository)
  - [Check the provider branch](#check-the-provider-branch)
  - [Deploy changes to the provider branch](#deploy-changes-to-the-provider-branch)
  - [Stop the service for manual work](#stop-the-service-for-manual-work)
  - [Review changes and update the provider checkout](#review-changes-and-update-the-provider-checkout)
  - [Update the provider service through a project webhook](#update-the-provider-service-through-a-project-webhook)
  - [Move or remove the provider service](#move-or-remove-the-provider-service)
    - [Move between servers](#move-between-servers)
    - [Recover a provider service handoff](#recover-a-provider-service-handoff)
    - [Disable the service and keep its environment](#disable-the-service-and-keep-its-environment)
    - [Remove the service](#remove-the-service)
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
`.hostenv/hostenv.nix`. Deploy the project again after changing the
configuration.

| Setting | What it controls |
| --- | --- |
| `dataDir` | The path to the provider repository clone. It defaults to `$HOME/.local/share/hostenv-provider` for the service account. |
| `repository` | The required HTTPS clone URL, deployment branch and GitLab host of the provider repository. Hostenv reads and pushes updates to this branch. |
| `initialAdmin` | The GitLab username of the first Hostenv administrator. If you set `issuer`, use the HTTPS address of `repository.identity.host`, including its port if set. Include that host in `gitlabHosts`. |
| `flakeRoot` | The directory within that clone containing the provider's `flake.nix`. It defaults to `.`. |
| `uiBasePath` | The web interface path. It defaults to `/ui`. |
| `uiScheme` | The protocol in the address GitLab sends you to after sign-in. It defaults to `https`. The callback uses the service's canonical hostname. |
| `gitlabHosts` | The GitLab hosts allowed for sign-in. The default is `[ "gitlab.com" ]`. |
| `gitlabOAuthSecretsFile` | The required path to the private file with the GitLab application's ID and secret. The default is `$HOME/.local/state/hostenv-provider/gitlab-oauth` for the service account. Set a different path if you provision the file elsewhere. |
| `dbUri` | The PostgreSQL connection string. By default it uses the local socket, the `hostenv-provider` database and the service's Linux account. Keep passwords out of this option because Nix writes it to the store. |

The service saves pending deployments in PostgreSQL. By default, Hostenv
creates the `hostenv-provider` database on the same server and starts
PostgreSQL before starting the service. To use a PostgreSQL database you
manage separately, create the database and give the service account
access to it. In the service project's `.hostenv/hostenv.nix`, set
`services.hostenv-provider.dbUri` to its connection string and
`services.postgresql.enable = false` to turn off the local database service.
The [automatic move between servers](#move-between-servers) requires a
local PostgreSQL connection on both servers.

### Start with an empty database

For a new service, give its PostgreSQL account an empty database where
it can create schemas and the `pgcrypto` extension. Hostenv installs
the schema at startup. Restarting with the same schema keeps the records.
This release requires schema version 2. If the database uses version 1
or has no `local.schema_version`, keep it with the matching release.
Use a separate database for the new installation.

For an existing provider, plan a maintenance window. Stop submissions
and pause GitLab deliveries. Account for accepted requests and deliveries
on **Deployments**, including pending approvals. Finish or explicitly
resolve them first. Defer the change while a migration, retirement or
[service move](#recover-a-provider-service-handoff) depends on that history.
Keep the previous release, a [backup](#restore-the-service-database), its
checkout, secrets and retained Nix generations available for inspection.

Keep the old service stopped. Point `services.hostenv-provider.dbUri` at
a separate empty database. Check the repository, branch, publisher,
`state.json` reservations and selected generation against the running
servers. Follow the [setup guide](provider-service-quickstart.md) to
restore repository access and check the SSH fingerprints independently.
Keep automatic updates off until the checks pass. Treat profiles without
a recorded confirmation as unconfirmed. Before accepting work or changing
servers you can return to the stopped installation. After that, account
for new requests, pushes and changes on the servers before switching back.

### Restore the service database

Use a complete backup of the installation that last owned the queue.
For a move in progress, follow [handoff recovery](#recover-a-provider-service-handoff)
on both servers. An older backup cannot establish the current owner.

Run the following in the service account's shell with PostgreSQL client
tools for your server version. The examples use the default socket and
database. For a different configuration set `PGHOST` and `PGDATABASE` to
match `services.hostenv-provider.dbUri`. Work in a private backup directory
outside the checkout. Stop incoming requests and allow active work to
finish before taking a maintenance backup.

```sh
umask 077
export PGHOST="/run/hostenv/user/$(id -un)" PGDATABASE=hostenv-provider
systemctl --user stop hostenv-provider.service hostenv-provider-worker.service
psql -XAt -v ON_ERROR_STOP=1 -c 'SELECT b.installation_id, b.checkout_path, a.ownership_epoch, a.mode FROM local.webhook_queue_checkout b CROSS JOIN local.authority a' > owner
pg_dump -Fc -f provider.dump
```

Check that the commands succeeded and that `owner` contains one active
installation. Back up the managed checkout including its Git metadata,
reservations, service state and secrets separately. Preserve the Nix
store paths and closures referenced by the numbered profiles, pending
requests and saved preparations. Symlinks alone cannot restore collected
objects. The service needs the original GitLab application secret to read
its encrypted credentials. Protect the archive as carefully as the service
account. Keep the application secret separately from it.

If the database is lost, a complete provider checkout with current
reservations and deployment access can still deploy with
`provider.deployment.publisher = "local"`. Review the changes with
`hostenv deploy --dry-run` before running `hostenv deploy`. Keep the
resulting commits, allocations and selected paths for comparison.

For recovery keep both service units stopped. Restore the matching release,
checkout at its original path, store objects and secrets. Restore into an
empty database. Use a new name in place of `hostenv-recovered` if it already
exists. Stop after any error and inspect the PostgreSQL output.

```sh
createdb hostenv-recovered
export PGDATABASE=hostenv-recovered
pg_restore --no-owner -f restore.sql provider.dump
psql -X -1 -v ON_ERROR_STOP=1 -f restore.sql -c 'SELECT local.pause_restore()'
psql -X -c 'TABLE local.authority' -c 'TABLE deployment.pending_operations'
```

The restore transaction closes the queue. Compare the checkout and
ownership number with `owner`, the latest move receipt and the actual
servers. Check for accepted work after the backup, including GitLab
deliveries that may need resending. Compare the live branch, allocations,
installed profiles and DNS with any local repairs. Stop any other workers
that can publish for the provider. Leave the queue paused if ownership or
the outstanding work is uncertain.

Once these checks agree, read the verified binding from the backup and
resume the restored installation.

```sh
IFS='|' read -r binding checkout epoch mode < owner
psql -X -v ON_ERROR_STOP=1 -v binding="$binding" -v checkout="$checkout" -v epoch="$epoch" <<'SQL'
SELECT local.resume_restore(:'binding', :'checkout', :'epoch'::bigint);
SQL
```

Only `t` opens the queue. For `f`, check the installation, path, ownership
number and any unfinished move. Keep the original database and worker
offline. Configure the service to use the recovered database, start both
units and check **Deployments** before restoring automatic delivery.
The worker checks the publisher again and verifies outstanding targets
against the servers.

### How the worker resumes a deployment

The service saves a request from the CLI or **Projects** under one
operation ID. Each accepted webhook delivery records its subscription
and the check it triggered, or why no work was needed. Several deliveries
can lead to the same deployment. The service keeps the original generation
policy and scope alongside each deployment.

Each attempt has its own plan, targets and results. On **Deployments**,
compare the configured generation with the last confirmed release and
the most recent inspection. A failed check or DNS update leaves the
previous confirmation visible. A missing profile and a server that
Hostenv could not reach require different checks.

During a [move between servers](#move-between-servers), Hostenv compares
each shared record in PostgreSQL, including pending reviews, approvals
and holds. A missing or changed record stops the transfer. Each server
keeps its own authority, worker claims and forwarding queue. A request
for a published generation can resume on the destination under the same
ID if its original targets remain authorised. An expired unpublished
preparation needs a new review.

If you request a deployment while another is running, the worker
checks which targets the running deployment confirms for the same
revision and generation. Suppose you ask to deploy `node1` during a
fleet deployment. If the fleet deployment succeeds on `node1` and
fails on `node2`, your request completes without activating `node1`
again. The fleet retry deploys `node2`. To redeploy `node1`, submit
a new request after the first deployment finishes.

When the worker restarts, it checks the publisher on the provider
branch before resuming a deployment. For a CLI or browser request, it
also checks the operator’s access and the requested revision. If the
branch has advanced, review the new revision before submitting again.

The worker compares the intended store path with the selected Nix
profile and inspects installed profiles before attempting activation.
If the worker stopped before it could record the result, activation
may run again. A successful application check alone cannot finish a
server deployment that still needs DNS or migration work. Follow the
[original request](provider-reference.md#deploy-through-the-service)
to check its progress before starting another deployment.

If the worker stopped while pushing a project update, check the commit
shown in the request against the provider branch. The worker keeps the
record of the proposed push so its webhook can recognise the update.
Review the branch and any rejected projects before repeating `update`.

### Change the service hostname

When you change the service's public hostname, GitLab may still send
push notifications to the old address. Keep that address working
while Hostenv updates the webhooks in GitLab.

Make the changes below in `.hostenv/hostenv.nix` in the Git repository
for the project that runs the service. The example uses
`environments.main`. If your service uses a different entry under
`environments`, use that entry instead. Push each change to the
service project's Hostenv configuration branch. If you deploy the
service by hand, update the project's revision in the provider
repository and deploy from there.
[Update and deploy a project manually](provider-reference.md#update-project-revisions)

1. Add the new hostname alongside the current one under `virtualHosts`.
   Set `canonical = true` on the current hostname so it stays the main
   address while you set up the new one. If you manage the new hostname's
   DNS record, point it at the server running the service. Deploy the
   change and check that the new hostname resolves and has a valid HTTPS
   certificate.
2. Move `canonical = true` to the new hostname. Keep the old hostname
   in `virtualHosts` without a redirect so it can still receive
   webhooks. For a change from `provider.example.com` to
   `new-provider.example.com`, the two entries look like this.

   ```nix
   environments.main.virtualHosts = {
     "provider.example.com" = { };
     "new-provider.example.com".canonical = true;
   };
   ```

   If the service was using a hostname generated by Hostenv, set
   `globalRedirect = lib.mkForce null;` in the old hostname's entry to
   keep it serving webhooks. Include `lib` in the arguments at the
   top of `.hostenv/hostenv.nix` if it is missing there.
3. Deploy the change and update the redirect URI in the GitLab OAuth
   application to use the new canonical hostname before signing in.
   With the default web interface path, use
   `https://new-provider.example.com/ui/oauth/gitlab/callback`.
   If you changed the web interface path, use that path in place of
   `/ui`.
   [GitLab sign-in settings](provider-service-quickstart.md#3-set-up-gitlab-sign-in)
4. Open **Deployments** at the new address. Hostenv updates the webhooks
   it can manage and lists the remaining repositories under **Webhooks
   awaiting an address update**. If GitLab revoked access, sign in
   again with the account shown for that repository. Hostenv retries
   that account's pending updates. If the account has lost permission
   or the webhook has been deleted, sign in with a GitLab account that
   can manage the repository's webhooks. For the repository that defines
   your servers and projects, open **Manage automatic deployments** and
   select **Refresh provider webhook**. For a registered project, open
   **Projects**, select **Add project from
   GitLab** and enter its existing organisation and project names.

Keep the old hostname in `virtualHosts` for as long as you want it to
receive webhooks. Before removing it, check **Deployments** for pending
updates and confirm in GitLab that deliveries are reaching the new
address. [Check a webhook delivery](#check-a-webhook-deployment)

### Private GitLab repositories

Sign in as an administrator with a GitLab account that can read the
repositories. Hostenv offers a review when you connect a provider.
Open **Repository access** to see what the provider and each project
can read. Expand **Provider revision and project names** to check the
commit and match the names in the provider configuration to repositories.
To approve several uses together, choose **Review all repositories**.

1. Check the GitLab account and the selected repositories. Expand
   **Provider revision** to see the commit under review.
   **Show repositories** lists all the repositories,
   including shared libraries and server settings. It shows which
   projects use each repository and the revisions recorded in their
   lock files. Public repositories need no approval. Public HTTPS
   archives with `type = "fetch"` have lock entries but no repository
   permission to review.
2. Leave the new uses selected or clear the ones you want to exclude.
   Select **Allow access**. Hostenv checks each selection with GitLab
   and saves the successful permissions, even if another check fails.
3. After Hostenv reads a project, it may ask about additional private
   inputs. Review these with the same account. For example, the shop
   may need `example/shop-data` for `myProjectDep` in both production
   and test. Approve the shop's use once for both revisions.
   If Hostenv saves access but cannot check the project's inputs,
   open **Show technical details** for the revision and the original
   error. Check the commit and the project's `flake.lock`, then choose
   **Refresh review**. The permission you granted still applies.
4. **Projects** shows the last recorded read access for each project.
   Open **Repository access** for a fresh review. Check **Automatic
   updates** separately. Select **Set up automatic updates** if you
   want GitLab pushes to trigger updates.

If a GitLab project replaces another at the same path, the new project
has a different ID. This also applies to public projects. If automatic
updates show **Unconfirmed**, open **Repository access** to check the
ID again. Hostenv shows **Off** for the replacement even if
the previous project had a webhook. Choose **Set up updates for this
project** and compare the new ID with the project ID in GitLab.
**Create GitLab webhook** gives the new project its own address and
secret. Hostenv stops accepting the previous webhook. Remove it under
**Settings → Webhooks** in the old project if you still have access.

To approve one project, select **Review access** beside it on **Projects**.
When a deployment needs a permission, **Review repository access** on
**Deployments** opens that use. To see all the inputs from the same
push, go to **Repository access** and select **Review all repositories**.
Check the repository, who needs it and the GitLab account.
**Pins and revisions** shows the GitLab project ID.
Choose **Back without changes** to leave the permission unchanged.

To approve, select **Allow read access** for the named repository.
Hostenv renews access automatically until you remove it. It checks
waiting work again and deployments can start automatically once all
checks pass. Review the outcome on **Deployments**.

To withdraw a permission, open **Repository access**, follow the review
link for that use and select **Remove access**.
Other projects using the same source keep theirs. The webhook stays
registered. A delivery can wait for access to be restored. To change
accounts, remove the affected permission and approve it again while
signed in as the new administrator. When projects share a private
download, use the same account for each of them. Under **Permissions
outside this configuration**, check for permissions left by a previous
revision or an incomplete registration. You can remove these too.

When adding a private input to a project's `.hostenv/flake.nix`, commit
the matching `.hostenv/flake.lock` in the project. Hostenv reads the
lock at each selected revision. You can leave that input out of the
provider's Tack pins. Hostenv also checks the locks of provider flakes
and flakes that projects follow. It skips inputs omitted by Tack and
checks those retained with `keep_inputs`. Later revisions of an
approved repository need no further approval. Changing the repository
requires a new review, even when the input name stays the same.

Use explicit `follows` on each affected pin in `.tack/pins.toml`.
The service cannot determine which projects need access under global
`[all_follow]` rules. When replacing these rules, leave out any inputs
excluded by `exclude_follow`. [Set the follows for a project](#move-generated-flake-input-overrides).
Local files such as `url = "path:./vendor"` with `type = "fetch"` need
no repository permission.

If the provider also uses a project dependency directly, give that
input the group `provider` in `.tack/pins.toml`.
For example, the following declaration lets Hostenv review a server
settings repository separately from any projects that follow it.

```toml
[inputs.provider.settings]
url = "gitlab:example/server-settings"
```

Replace `settings` with the pin name and `example/server-settings`
with the GitLab path. Move the existing declaration, keeping its
other settings. Run `tack update -- settings` in your provider checkout
with the actual pin name. Review the lock, stage both Tack files and
run `nix run .#provider-cli -- deploy --publish-only`. Review the plan before
publishing the change. Approve the provider's use separately. A
cached copy of a project's input does not allow the server configuration
to use it through Tack.

The service uses the approved GitLab sign-in for private `gitlab:` and
`git+https:` pins on hosts in `services.hostenv-provider.gitlabHosts`.
If your GitLab HTTPS address includes a port, use a clone URL such as
`git+https://gitlab.example.org:8443/example/shop.git`. Replace the host,
port and project path. Regenerate the affected lock and review the
change before pushing it. Nix cannot use a port in a `gitlab:` archive
address.

Hostenv checks the project identity and repository access before using a
cached revision. It supplies credentials only to the download commands.
For a [local deployment](provider-reference.md#client-projects), your
own Git and Nix credentials still apply.

If a branch comparison succeeds but Hostenv needs access to read the
server settings, select **Review repository access** beside the
blocked check on **Projects** or **Servers**.
This opens the affected use at the latest branch revision. Approving access
repeats the check and takes you to the result. **Server configuration
checked** means Hostenv could check which servers include its public
key. To see whether Hostenv can connect, open **Servers** and check
**Server sign-in**. Check **Deployments** for the result of any waiting work.

- If the provider or its generated deployment flake lacks
  `lib.provider.deploymentKeys`, check the Hostenv revision in
  `.tack/pins.lock.json`. From your local provider checkout,
  check that `.tack/pins.toml` selects a branch or release containing
  that output. Run `tack update -- hostenv`, stage both Tack files and
  run `nix run .#provider-cli -- deploy --publish-only`. Review the lock and generated
  changes before committing and pushing to the provider branch. Select
  **Check configuration again**.
- If GitLab replaces a project at the same path, check the new ID
  in GitLab before approving the replacement. A different project using
  the same library needs its own permission.
- If GitLab is temporarily unavailable when the review opens, Hostenv
  leaves the affected repositories out of the selection. Leave the page
  open to check again in a minute. Moving focus to a control or changing
  the selection pauses the refresh. Choose **Refresh review** when ready.
- If a first approval shows a retry time, keep the administrator signed
  in. Hostenv checks the repository again before saving the permission.
  During migration to Tack, a successful retry lets Hostenv prepare
  the preview. Review the changes before choosing to publish them.
  Signing out cancels a pending approval. Existing permissions continue
  to work while you are signed out.
- If GitLab refuses access or returns 404, check the full project path
  and account membership in GitLab. A private project can appear to be
  missing. Open the affected use and select **Refresh review**. For an
  existing permission, select **Check again** to test access.
- If GitLab revoked access, [sign in again](#renew-gitlab-credentials)
  with the named account. A temporary outage can show a retry time and
  the date of the last successful check.
- If a pin or revision is missing, compare `.tack/pins.toml` and
  `.tack/pins.lock.json` with the repository history at the reported
  revision. Correct the declaration or regenerate and review the lock
  locally, push the correction and select **Check configuration again**.

## Run and maintain the service

The worker checks `provider.deployment.publisher` on the configured
branch before starting a deployment. The service can report that it is
ready once the worker has checked the current revision, even if the
publisher is still `local`. This lets you check readiness before
[switching to the service](provider-reference.md#deploy-through-the-service).

A local setting pauses the queue. If the worker cannot check the
branch or evaluate the setting, the queue also pauses and the publisher
appears as `unknown`. Review the cause on **Projects** under **Prepare
and deploy a generation**. Correct the branch or restore access and
check the waiting requests.

The CLI and browser use a secure WebSocket at `/api/v1` on the service's
canonical host. The Nginx module forwards it to the same Unix socket as
the administration pages. If you use an additional reverse proxy, forward
`/api/` to that host and allow WebSocket upgrades. Keep this route when
changing `uiBasePath`. The browser uses its signed-in administrator
session. Each workstation needs [separate authorisation](provider-reference.md#deploy-through-the-service).

The service serves the same application files for every administrator.
The Miso application handles sign-in prompts, navigation, reviews and
recovery instructions. After sign-in it uses the WebSocket to request
provider records and submit decisions. The service checks the account
and the details of each decision before applying it. For example, when
you approve an SSH host key, it checks that the server still offers the
key you compared.

### Use the web application

Open the service's HTTPS address followed by `uiBasePath`, normally
`/ui`. Sign in with your GitLab administrator account. **Projects**
shows which repositories Hostenv can read, which receive updates and
which servers need attention. Choose **Prepare and deploy a generation**
to review the provider revision, generation and deployment targets.

Choose a target and select **Preview changes**. Hostenv saves a generation
for review. Check the changes, generation identifier and target before
selecting **Deploy**. To change the scope, select **Cancel review** and
start a new preview. The generation remains available for later use.

The browser remembers the generation and target in your account's
saved records. If you close the tab, choose **Resume review** when you
return. **Show preview output** retrieves the comparison from the service.
Reopening a review does not deploy anything. If a new version
of the application is ready, finish or cancel the review before restarting.

Hostenv saves project, server and deployment summaries in this browser.
Check the date beside the connection status. If the connection drops,
the last results remain available until your session expires. Opening
a new window needs a connection to confirm your account. Sign out
before leaving a shared computer.

If the connection failed during a deployment, check **Deployments**
for the request identifier. You can also run `hostenv status --request ID`
in your provider checkout, replacing `ID` with the identifier shown
when you submitted the request. Compare the confirmed targets with
any outstanding work before retrying. Reconnecting follows the original
request. If the service has no record of it, check the provider and
revision before submitting the same request again.

When **Reconnect** keeps appearing, check that both proxies forward
WebSocket upgrades at `/api/v1`. If the browser cannot save results,
you can continue online. Clearing the site's stored data removes your
local copy. Sign in again to retrieve the service's deployment history.

### Update the web application

The service includes a compatible web application. To use a different
release, add a separately pinned Hostenv input named `uiRelease` to
the project flake, then set this option in the provider environment
module, where `inputs` contains the project flake inputs.

```nix
services.hostenv-provider.uiPackage =
  inputs.uiRelease.packages.${pkgs.stdenv.hostPlatform.system}.hostenv-ui;
```

Deploy the environment and open Hostenv or return to the open tab.
Choose **Later** to keep working. Finish or cancel any reviews in other
windows before choosing **Restart now**. If the protocol versions do
not match, record the outstanding request identifiers. Restore the
previous pin or remove `uiPackage` to use the bundled release, then
redeploy the environment and check the requests on **Deployments**.

### Add a project

Sign in to the service as an administrator and select **Add project from
GitLab**. Choose a repository with at least one enabled Hostenv
environment in `.hostenv/`. The GitLab account you sign in with needs
permission to manage the repository's webhooks.
For a private project, tick **Allow Hostenv to read this repository**
to approve access through the account shown.

In **Hostenv configuration branch**, choose the branch whose `.hostenv/`
directory defines the project's environments, such as its live and test
sites. The form starts with the repository's default branch. Protect the
chosen branch to control who can change those definitions. Each environment
can run application code from a branch specified in its own configuration.

Leave the organisation and project names blank to use the names from the
repository path. If you have already set up the project in Hostenv, enter
its existing names. Select **Add project**. Hostenv sets up a GitLab
webhook and saves the repository, branch and deployment plan in the
provider repository.

If Hostenv discovers another private input while adding a project,
select **Review repository access**. Check the project, the input and
the locked revisions before granting access. Return to **Add project
from GitLab** in the same session and use the same name and branch.
Hostenv checks the project again before setting up its webhook.

When GitLab reports a push, Hostenv checks for updates using the saved
configuration branch and the application branches it defines. Hostenv
deploys the servers needed to apply the change. For instance, a redirect
change deploys the server that handles it. Moving an environment to another
server or removing it triggers a deployment across the provider's servers
so Hostenv can carry out the move or retire the old account. Check the
result on **Deployments**.
[Check a webhook deployment](#check-a-webhook-deployment)

### Publish changes to the provider repository

When you add or update a project, Hostenv commits the project revision
and deployment plan to the provider repository, which defines your
servers and projects. Set the repository and branch in the service
project's `.hostenv/hostenv.nix`.

```nix
services.hostenv-provider.repository = {
  url = "https://gitlab.com/example/hosting.git";
  branch = "main";
  identity.host = "gitlab.com";
};
```

Use the provider repository's HTTPS clone URL. Set `identity.host` to
the hostname in its GitLab address, including the port if it has one.
Connect the repository using a GitLab account with permission to push
to the configured branch.
[Connect the provider repository](provider-service-quickstart.md#4-connect-the-provider-repository)

If Git rejects a push, check **Deployments** for the error. Make
sure the account that connected the repository can still push to the
branch. If GitLab rejected the project changes themselves, correct the
project and push again. If the earlier update reached the provider
branch, Hostenv deploys that revision before it handles the new push.

If someone pushed to the provider branch while Hostenv was preparing a
project update, Hostenv waits for that provider change to deploy before
planning the update again. If you were adding a project, add it again
after the provider deployment finishes.
[Deploy changes to the provider branch](#deploy-changes-to-the-provider-branch)

### Check the provider branch

After pushing a change, open **Projects** or **Servers**.
Under **Server configuration**, check the project and branch, then select
**Check configuration**. Hostenv fetches the branch into a temporary
directory. This works with automatic deployments on or off. The check
leaves the service’s working copy, deployment queue and webhooks alone.

**Server configuration checked** means Hostenv read the settings on
GitLab and checked for its SSH deployment key. If the result says no
further action is needed, you can stop here. On **Projects**, select
**View server details** to open the same result on **Servers**.

Open **Check details** on either page to compare Hostenv’s working copy
with GitLab. You can see the latest change, both commit IDs and the
automatic deployment setting. GitLab can be ahead even after a successful
check because Hostenv read the change in a temporary copy.

If Hostenv has commits missing from GitLab or the histories have diverged,
compare the two revisions before updating either copy. Preserve any work
that appears in only one of them.

If Hostenv generated the deployment key, open **View individual server
results** on **Servers** to see each result.

- **Key missing** means the configuration on GitLab omits the key. Even
  if SSH works now, the next deployment could remove access. Follow
  **View key instructions** for the affected servers and push the correction.
- **Key configured** means the server configuration includes the key.
  If SSH still refuses the connection, check whether you deployed that
  revision and whether the account allows sign-in. Keep any restrictions
  shown beside the key when editing the configuration.
- **Unrestricted copy of the same key** means a second entry allows
  sign-in without the restrictions on the first. Review both entries
  and keep the intended restrictions before deploying.

**Preview deployment key change** checks the same server settings on
the latest provider branch. If the key is already present or the list
needs a manual edit, the preview can report that without reading unrelated
projects. An automatic edit needs a new plan, which can require access to
project repositories. Hostenv checks the proposed plan with each server’s
overrides before offering the change for review. If the key is missing,
compare `provider.deployPublicKeys` with the affected server’s key list in
`generated/plan.json` and check its server configuration.

If the preview needs access to a project, select **Review repository access**.
After granting access, select **Prepare again** on **Servers** to retry
the plan. Signing in to the running servers does not clear a plan error.
Select **Check configuration** to see which servers still need the key.
The error stays visible until you retry the preview or the comparison
confirms that every server lists the key.

You can also select **Copy public key** and **View manual setup instructions**
to prepare the change on your workstation. If the comparison fails,
select **Check configuration again** before editing any keys. Add the
key only for the servers where it is missing and keep any existing SSH
restrictions.

**Server sign-in** shows whether Hostenv can connect now. Open
**Deployments** to see whether the last successful server deployment
used the revision Hostenv checked on GitLab. A successful connection
alone cannot confirm which revision is running.

If a check fails, Hostenv labels the last successful comparison
**Historical result** under **Check details**. Check the configured
branch name if the branch is missing.
For a connection failure, check GitLab access and try again. If the
configuration failed to evaluate, open **Check details**, fix
the reported revision in your own copy and push the correction. Select
**Check configuration again**.

When a provider push arrives, Hostenv allows ten seconds for the
automatic repository comparison after fetching the branch. If the check
times out, the worker continues processing deployments. Select **Check
configuration again** to check the latest settings without that time
limit. If you need to identify the version that timed out, open **Check
details** and look for the GitLab commit Hostenv tried to check.

### Deploy changes to the provider branch

Sign in to Hostenv with a GitLab account that is a Hostenv administrator
and can manage webhooks for the provider repository. On **Deployments**,
select **Manage automatic deployments**. Check the repository and branch.
Select **Back without changes** to leave the settings as they are.
Select **Enable automatic deployments** to register a GitLab webhook.
If automatic deployments are already enabled, **Refresh provider webhook**
updates the registration. Both actions check the branch immediately and
can deploy outstanding changes to all servers. To inspect a change
without enabling deployments, use [Check configuration](#check-the-provider-branch).

When you push or merge a change to the branch set in
`services.hostenv-provider.repository.branch`, GitLab tells Hostenv to
deploy all the provider's servers using the committed plan. Protect that
branch and restrict who can push or merge to it.

To control when changes go live, prepare them on a separate branch. Before
preparing a release, bring in any project updates Hostenv has committed to
the deployment branch. In your working copy, change to the directory
containing the provider's `flake.nix` and run
`nix run .#provider-cli -- deploy --publish-only`. Review `generated/plan.json` to check
which environments will run on each server. Commit the configuration,
project revisions and generated files together, then merge into the
deployment branch when ready.
[Plan and deploy the provider](provider-reference.md#planning-and-deployment)

**Deployments** shows the revision and any errors. If the problem was
temporary, check the retry time. To try again sooner, open **Retry
deployment…** and check which deployments it lists. Hostenv offers to
retry the provider deployment first if it is eligible. Otherwise, it
offers to retry all eligible failed project deployments. Select **Retry
deployment** to confirm.

If the plan or configuration caused the failure, correct it, regenerate the plan
and push the fix to the deployment branch. Hostenv picks up the new
revision and resumes waiting project updates after a successful deployment.

If no deployment appears, open **Settings → Webhooks** in the provider
repository on GitLab. Check **Recent events** for the Hostenv webhook and
resend the push if delivery failed. If you find a missing webhook or an
incorrect address, open **Manage automatic deployments** on **Deployments**
to set it up again.
[Check a webhook deployment](#check-a-webhook-deployment)

### Stop the service for manual work

Before editing the provider clone or deploying from it by hand, check
the service log and wait for any current deployment to finish. Stop every
service instance using that clone. On each server, run this as the
account that runs the service.

```sh
systemctl --user stop hostenv-provider.service hostenv-provider-worker.service
```

### Review changes and update the provider checkout

Make changes in your own copy of the provider repository and push them
to the configured branch when they are ready to deploy.
[Deploy changes to the provider branch](#deploy-changes-to-the-provider-branch)

If you deploy by hand and project updates are still waiting, check
**Deployments**. The service records the deployments it runs
itself. If GitLab could not deliver the push that tells the service to
deploy the provider branch, resend it from the provider repository's
webhook in GitLab.

### Update the provider service through a project webhook

Add the project that runs the provider service from **Projects**, as
you would any other project. Push to its configuration branch to deploy
updates to the service itself. If a change moves it to another server,
follow the move notice on **Projects**.
[Add a project](#add-a-project)
[Move the service between servers](#move-between-servers)

Hostenv runs deployments in a separate process. A deployment can finish
and record its result while the web interface restarts. Check
**Deployments** once the web interface is available again. For more
detail, run the following on the server as the account that runs the service.

```sh
journalctl --user -u hostenv-provider-worker.service -n 100
```

Before registering the service's own project, make sure the installation
runs the separate `hostenv-provider-worker.service` unit and the provider
checkout uses a Hostenv revision that supports
`deploy --environment PROFILE --expected-node NODE`. If the project uses
the Hostenv revision pinned by the provider, update that pin when you want
to upgrade the service code.

### Move or remove the provider service

#### Move between servers

Start a fleet deployment of a plan that assigns the provider service
to the new server. Hostenv transfers the managed checkout, reservations,
retained and prepared generations, registrations, deployment history
and pending requests. You can follow a request at the same public
address once the new server takes over.

Keep `services.hostenv-provider.repository.url` and
`services.hostenv-provider.repository.branch` the same on both servers.
The new server needs them to finish pending deployments. Hostenv checks
the proposed settings before pausing the queue and checks the new
server's settings before asking the old server to publish the move or
transfer ownership. If the plan lacks `providerServiceRepository`, update
Hostenv in the provider checkout and regenerate the plan.

Leave the service running on the old server. Hostenv copies the SSH key
it generated for deployments. If you set up the service's deployment SSH
key yourself, give the service account on the new server SSH access to
the servers it deploys to before starting the move.

The move carries the GitLab connections and repository permissions to
the new server. Hostenv checks that it can read the pinned sources there.
If this check fails, review the account and repository named in the move
notice on **Projects**.
[Private GitLab repositories](#private-gitlab-repositories)

If you also need to move or remove another environment on either
server, do that in a separate project update.

To move the service through a project webhook, first
[register the project](#add-a-project) that runs it. To deploy a change
already on the provider branch, skip to step 3.

1. Check the server assignments in the provider repository. In the
   service project's `.hostenv/hostenv.nix`, set the service environment's
   `type` to the type assigned to the new server in `provider.nodeFor`.
   For example, set `environments.main.type = "testing";` to move the
   `main` environment to the server already assigned to `testing`.
   If you are changing the service's hostname at the same time, keep
   any old hostnames that GitLab still uses in `virtualHosts` without a
   redirect so they can receive webhooks on the new server.
   [Assign environment types to servers](provider-reference.md#nodes-and-environment-placement)
   [Change the service hostname](#change-the-service-hostname)
2. Sign in to the service and open **Projects**. Then commit the change
   and push it to the service project's configuration branch. If Hostenv
   asks you to review an SSH host key, verify it and approve it so the
   move can continue.
   Once the move starts, continue at step 4.
   [Check and approve SSH host keys](#approve-a-deployment-nodes-ssh-host-key)
3. If you have already pushed the plan to the provider branch, check
   **Projects** first. An automatic deployment may have started the move.
   Otherwise, from a clean checkout of that commit configured for
   [hosted deployment](provider-reference.md#deploy-through-the-service),
   preview the fleet and save the plan for review.

   ```sh
   nix run .#provider-cli -- deploy --dry-run
   nix run .#provider-cli -- deploy --prepare-only
   ```

   Both commands leave the service in place. Check the proposed
   assignments and the store path. Replace `ID` with the generation
   identifier printed by the second command. Deploy the whole fleet
   so Hostenv can retire the old account.

   ```sh
   nix run .#provider-cli -- deploy --generation ID
   ```

4. Open **Move details and recovery** on **Projects**. Hostenv
   pauses deployments and gives the new server an hour to take over.
   The old server keeps accepting GitLab notifications. After the new
   server takes over and passes its required health checks, Hostenv
   points the DNS records it manages to the new server. If you manage
   any of the records yourself, wait for the notice that tells you
   which hostnames to point at the new server. While the DNS
   changes take effect, the old server forwards the notifications it
   saved and any it still receives.
5. Open **Projects** at the service's main address once it points to
   the new server. Before removing the old service account, Hostenv
   checks DNS and any Let's Encrypt certificates for the main hostname
   and any old hostnames you kept for webhooks. It also makes sure the
   new server has saved the forwarded notifications, can read its
   `gitlab:` pins and still passes its required deployment health
   checks. When the notice confirms removal of the old account, the
   new server can finish the deployment that started the move, including
   updates to other environments in the project.

Keep the request identifier printed by the CLI. If the connection
closes, the CLI and browser try to follow the same request again. To
retrieve the result later, replace `REQUEST` with that identifier.

```sh
nix run .#provider-cli -- status --request REQUEST
```

Earlier preparations keep their identifiers. Hostenv copies the prepared
source and its starting inputs as separate Nix store objects and restores
both [preparation links](provider-reference.md#planning-and-deployment) on
the new server. If the selected generation, revision or starting files
have changed, review a fresh preparation before deploying it. To return
to the old server after a transfer, review a new plan and move the service
again.

If the move drops or redirects a hostname that GitLab still uses,
Hostenv lists the affected hostnames on **Deployments** and stops before
pausing deployments. If you are handling delivery for those hostnames
separately, you can allow the move. As the provider service account on
the old server, run the following with the full commit ID shown in the
deployment notice.

```sh
hostenv-provider-handoff --allow-dropped-webhook-hosts REVIEWED_REVISION
```

This applies to that pending revision. GitLab deliveries to the dropped
hostnames may fail until the hooks use an address that can receive them.

#### Recover a provider service handoff

If the move stalls, open **Move details and recovery** on **Projects**
on the old server. It gives the handoff ID, both server names and the
commit Hostenv prepared for the move. In GitLab, open the provider repository on the
branch set in `services.hostenv-provider.repository.branch`. Check the
latest commit ID and use `generated/plan.json` in that commit to see
which server the plan assigns to the service.

The database copy includes the reviewed move and its list of generations.
Each server keeps its own record of whether it may deploy. Keep the move
files in place while recovering the transfer. Check `hostenv.stateDir`
and `hostenv.runtimeDir` for the service account in `generated/plan.json`
on each server. The state directory is normally `~/.local/state`.

- The old server keeps the credential for continuing the move in
  `hostenv-provider/handoff-reservation.json.source` under its state directory.
- The new server uses `hostenv-provider/handoff-reservation.json` under
  its state directory to recognise the move on startup, even after a reboot.
  It holds the handoff ID, commit and credential hashes. The private ticket
  lives in `hostenv-provider-handoff.json` under its runtime directory.

If Hostenv refuses to read a move file, check its owner and permissions
with `ls -l` before retrying. Each file must be a regular file owned by
the service account, with no access for other users. If you find a
symbolic link or an unexpected owner, check how the file was replaced
and recover the original file for this move.

To check the deployment log, run the following as the Linux account that
runs the service on the server you are checking.
[Find the service account](#the-sign-in-page-does-not-load)

```sh
journalctl --user -u hostenv-provider-worker.service -n 100
```

- **The copy is incomplete.** Check the file, commit, approval or
  generation named in the log against the source. Recover the exact
  missing store path from the source or a trusted archive. If
  `state.json` is missing, [recover the reservations](provider-reference.md#recover-a-provider)
  before allocating any accounts. Keep both workers paused until the
  destination has verified the copy. A failed transfer can leave files
  and a restored database on the destination.
- **Hostenv cancelled the move.** The old server has resumed deployments
  and kept the notifications it saved. Correct the problem reported in
  the notice. If the new server still holds a copy of the service set up
  for that handoff, ask the hosting provider to set up a clean service
  account and local database there. Give them the handoff ID and confirm
  that the old server has resumed before they clear the copy. If a saved
  push would repeat the cancelled move, Hostenv waits for confirmation.
  Open **Retry move…** on **Deployments**, check the destination and
  select **Retry move**. A corrected push that keeps the service
  in place can proceed without confirmation. If there is no saved push,
  resend the original notification from the service project's webhook in
  GitLab. [Find and resend a webhook delivery](#check-a-webhook-deployment)
- **Hostenv started publishing the move.** Check the old server's
  deployment log to see whether Hostenv published the commit. Leave
  deployments paused until you know which server is responsible.
- **The new server is responsible for deployments.** Check the deployment
  log on the new server. If selection failed, compare the selected
  `.hostenv-provider/provider-plan` link in its checkout with the store
  path in the log. A new numbered link may already exist even if
  `provider-plan` still selects the previous generation. Keep both links
  in place. Restore any missing store path and let the new worker retry.
  Leave the old worker paused even if the deadline has passed.
  If the move is still in progress, check the old
  server's log for errors updating DNS or forwarding notifications. If the
  branch has changed, check that it still contains the commit in the
  notice. The latest plan must assign the service to the new server,
  keep the same provider repository URL and branch, and preserve the
  webhook addresses prepared for the move. If any have changed, correct the service
  project's configuration and generate a new plan. Commit and push
  the plan to the provider branch so Hostenv can retry.
  [Plan and deploy the provider](provider-reference.md#planning-and-deployment)
- **The new server cannot read a repository.** On the new server, open
  **Projects** and select **Review the move commit** or **Review the latest
  branch**. Check both revisions if the branch has advanced. Approve the
  missing use or ask the administrator whose account is listed to sign
  in again. Deployments stay paused until the move finishes.
- **Forwarding stopped after the old server closed webhook intake.**
  Check that every authoritative nameserver points each webhook hostname
  to the new server. Hostenv checks DNS again before it retries final
  delivery and leaves the records alone at this stage. Correct any records
  that still point to the old server. Check GitLab for failed deliveries
  and [resend them](#check-a-webhook-deployment) once DNS has converged.

If the new account and database were set up but the copy failed,
correct the reported problem before the deadline. While the notice
still shows preparation, run this as the service account on the old
server with `jq` available. Match the handoff ID, commit and destination
to the notice first. Keep the ticket private. If the service uses a
different state directory, replace `$HOME/.local/state` with that path.

```sh
ticket="$HOME/.local/state/hostenv-provider/handoff-reservation.json.source"
jq '{handoff, revision, destination}' "$ticket"
```

If all three match, retry the copy. The command reads the credential
from the ticket and sends it to the local command through a pipe.

```sh
jq -er .token "$ticket" | hostenv-provider-handoff --stage-handoff-data \
  "$(jq -er .handoff "$ticket")" "$(jq -er .revision "$ticket")" \
  "$(jq -er .destination "$ticket")"
```

Check **Projects** for confirmation that the new server has taken over.
If the move is still paused after the deadline and the old server is
still responsible for deployments, you can continue the move or keep the
service there. Run the relevant command below as the service account on
the old server.

To continue, first check that the latest commit on the provider branch
is the commit in the notice. If the move is still in preparation, that
commit must already have been on the branch when the move began.
Replace `HANDOFF_ID` and `REVIEWED_REVISION` with the handoff ID and
full commit ID from the notice.

```sh
hostenv-provider-handoff --renew-published-handoff HANDOFF_ID REVIEWED_REVISION
```

Renewal gives the new server another hour to take over. Check the notice
on **Projects**. If it still shows preparation, use the renewed ticket
at the same path on the old server and repeat the copy command above.
The first copy may have finished even if the old server lost the reply.
The new server must still verify the copy before taking over.

To keep the service on the old server, prepare and push a new commit to
the provider branch with the service enabled on that server. Check that
`generated/plan.json` assigns it to the old server and that
`providerServiceRepository` retains the original URL and branch. Prepare the change in a separate checkout of the
provider repository. Use the handoff ID from the notice and replace
`RESTORED_REVISION` with the full ID of the new commit on the provider
branch. [Generate and review the deployment plan](provider-reference.md#planning-and-deployment)

```sh
hostenv-provider-handoff --resume-restored-handoff-source HANDOFF_ID RESTORED_REVISION
```

Hostenv checks the plan and confirms that the old server is still
responsible for deployments. It then puts the saved GitLab notifications
back in the deployment queue and schedules deployment of the new plan.

The new server may still have a paused copy of the service. The worker
excludes that copy from migration. If the account or its runtime files
remain, Hostenv skips the entire server, including unrelated applications.
Other servers may already have received the update. The deployment command
returns exit status 4 and **Deployments** shows **Deployment incomplete after
a cancelled move**. Hostenv keeps saving incoming pushes and waits for
you to resume deployments.

1. Confirm on **Projects** that the old server has resumed. On
   **Deployments**, open **Deployment output** to identify the skipped server and account.
2. Give the hosting provider the handoff ID and ask them to remove the
   abandoned account, its runtime files and its local database on the
   skipped server. Avoid deploying by hand during recovery. A separate
   checkout cannot see the worker's record of cancelled moves.
3. Once the copy is gone, open **Deployments**. For an automatic
   deployment, choose **Retry deployment…**, check the affected servers
   and confirm the retry. Hostenv checks the latest branch revision and
   may redeploy servers that already succeeded.
4. If the page names a failed request from the CLI or **Projects**, check
   the request identifier and choose **Resume deployments**. This releases
   the queue. Check which targets are still outstanding before submitting
   a new request for them.

#### Disable the service and keep its environment

Setting `services.hostenv-provider.enable = false` stops webhook processing
and automatic deployments. The worker cannot confirm the result after it
stops. When **Deployments** shows **Deploy this change from another machine**,
follow these steps if you intended to disable the service. Otherwise,
restore the setting and push the correction to the same branch.

1. Wait for any running deployment to finish. Review queued updates on
   **Deployments** and arrange to deploy them manually if still needed.
   [Stop the service for manual work](#stop-the-service-for-manual-work)
2. On the machine taking over deployments, open the provider checkout
   in the directory containing `flake.nix`. Check the plan, reservations
   and locks against the last deployment. If this is a new checkout,
   [adopt the existing provider](provider-reference.md#planning-and-deployment)
   before publishing or deploying.
3. If the change came from a project webhook,
   Hostenv stopped before publishing the project update. Run
   `nix run .#provider-cli -- update INPUT`, replacing
   `INPUT` with the service environment's `providerInput` in
   `generated/plan.json`. If the change is already on the provider branch,
   check out that revision.
4. Review `generated/plan.json`. The service environment should still be
   on its original server and should no longer have a
   `providerServiceRepository` entry. Check for other changes before
   running `nix run .#provider-cli -- deploy`. Confirm that deployment
   succeeded from the command output.

#### Remove the service

Remove the service from another machine that can deploy to the provider's
servers. This lets deployment finish after Hostenv removes the Linux
account that runs the service.

1. Wait for any deployment to finish, then stop the provider service and
   its worker on the server that runs them.
   [Stop the service for manual work](#stop-the-service-for-manual-work)
2. Use the checkout authorised to deploy after the worker stops.
   For a new checkout, [check the records and adopt the existing
   provider](provider-reference.md#planning-and-deployment) first.
   Prepare the change that removes the service environment. If this is the only
   environment in its project, remove the project's entry under
   `inputs.projects` in `.tack/pins.toml`. Generate the plan and check
   `generated/plan.json` to confirm that it now omits that environment.
   [Generate and review the deployment plan](provider-reference.md#planning-and-deployment)
3. From that checkout, run `nix run .#provider-cli -- deploy` in the
   directory containing the provider's `flake.nix`. Check the deployment
   result to confirm that Hostenv removed the old account.

### Renew GitLab credentials

Hostenv renews GitLab access automatically when it needs to use the
connection. An installation upgrading from a version that did not save
refresh tokens needs a fresh GitLab sign-in for each connected account.

If you replace the GitLab application's secret, update the private file
named by `gitlabOAuthSecretsFile`, restart the service and sign in again to
check the new secret.
[GitLab sign-in settings](provider-service-quickstart.md#3-set-up-gitlab-sign-in)

If GitLab has revoked access, sign in again with the administrator
account that connected the provider repository. Hostenv uses the renewed
access when it retries the deployment.

During a move, check the **Projects** notice and deployment logs to find
the server where GitLab refused access. Sign in to Hostenv on that
server while deployments are paused. If the usual sign-in address still
points to the other server, find the IP address of the server that needs
access. In the hosts file on your computer, temporarily point the
canonical hostname of the server you need to sign in to at that IP
address. Open Hostenv at that hostname and sign in, then remove the
hosts file entry.

For a private project or shared dependency, choose **Review connection**
on **Projects**. Check which repositories use the account and sign in
once to restore access for all of them. You can also sign in from
**Repository access**. Follow the review link for the affected use and
select **Check again** if needed. This keeps the existing webhook settings.

## Troubleshoot the service

### The sign-in page does not load

On the server that runs the service, open a shell as the Linux account
Hostenv created for that environment. You can find the account in
`state.json` by looking for the service hostname. Check the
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
  `state.json` beside the provider's `flake.nix`. Restore
  missing state from the last deployment to keep the existing environment
  accounts and hostname reservations. If the plan is missing, run
  `nix run .#provider-cli -- deploy --publish-only` from that directory as the service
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

- **GitLab refuses repository access.** Check the account shown in
  **Repository access** and compare the pin with the GitLab project path.
  For `git+https:`, use the HTTPS clone address with the `git+` prefix.
  [Private GitLab repositories](#private-gitlab-repositories)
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
  already exists, then retry with the same Hostenv project name. If
  GitLab lost the reply, Hostenv looks for the attempted address and
  updates the matching hook. If several match, keep one in GitLab and
  retry setup. For the provider repository,
  [review automatic deployments](#deploy-changes-to-the-provider-branch)
  before trying again.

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
- **HTTP 202.** The service accepted the delivery. Open **Deployments** in
  the provider service for the result.

On the server, run this as the service account.

```sh
journalctl --user -u hostenv-provider.service -u hostenv-provider-worker.service -n 100
```

If **Deployments** shows **Provider generation needs recovery**,
open **Deployment output** to find the missing path. Hostenv keeps the
requests queued and pauses deployments. Check the publication record
and the retained generations on the worker's server. The worker can
recreate a missing link when it can verify the recorded generation.

If you have a [Nix archive](provider-reference.md#recover-a-provider),
set `HOSTENV_PROVIDER_ARCHIVE` in the worker's environment to the trusted
cache URL. The worker must have access to the cache. Once the worker
has the setting, sign in as an administrator, open **Retry deployment…**
on **Deployments** and confirm the retry. The worker fetches the exact
store path and verifies it before resuming the request.

If the log says the service will retry, fix the reported problem. Hostenv
can try again after 30 seconds. To request an earlier retry, open
**Retry deployment…** on **Deployments** and confirm the retry. If the
service was interrupted during a deployment, check the affected servers
before starting another deployment by hand.

If Hostenv reports that it cannot find the project, check its entry in
`.tack/pins.toml` in the provider repository. It should point to the right
repository and configuration branch. If Hostenv reports that there are no
enabled environments, check the project's `.hostenv/` configuration on
that branch. After correcting the problem, push a change to the
configuration branch and check **Deployments**.

#### Approve a deployment node’s SSH host key

Sign in as an administrator and open **Servers**. Select **Verify server
identities** and choose the server you want to check. Confirm its name,
address and port. The list includes servers in waiting deployments, even
before their plans reach the service’s working copy.

A server’s SSH host key lets Hostenv check which machine it has reached.
Trusting the wrong key could let another machine impersonate that server.
Always use a trusted console, such as your hosting provider’s control
panel, to obtain an independent copy of the fingerprint.

1. Choose **Copy command** for the server you’re checking. Run the command
   on the server console. For Ed25519 the command is
   `sudo ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`. For another
   compatible type, expand **Other host keys** and use its command.
2. Paste the full line the command prints, or just its complete
   `SHA256:` fingerprint. Select **Verify fingerprint**. Hostenv compares
   it with the key it received from the server. If you cannot copy from
   the console, choose **Can’t copy? Compare manually** and check every
   character.
   If the values differ, check the address, port and key type. Leave
   the key unapproved until you can explain the difference.
3. For a match, select **Trust** followed by the server name. Hostenv
   saves the key in the service account’s `~/.ssh/known_hosts` and checks
   sign-in. Check which deployments Hostenv may retry before you approve
   the key. It queues a retry only if all the required connections work.
   If the review expires or the connection changes, reopen the page and
   compare the fingerprints again.

The confirmation names the server whose key Hostenv saved. If there are
more keys to check, follow the link to the next server. Use that server’s
own console for the next comparison. The page updates automatically.
To check a server you’ve already approved, return to **Server identities**
and expand **Verified identities**.

For a request from the CLI or **Projects**, follow the original request
on **Deployments**. Once access is verified, the worker checks the
revision and any remaining holds before resuming it.

If **Projects** reports a changed key, follow **Review key for** the
named server. Check the address. If several keys changed, expand the list
first. Check the saved and new fingerprints. If you only need to check
the server settings on GitLab, follow **check the server configuration**
and leave the key unchanged.

Before replacing a key, confirm the reason for the change, such as a
planned rebuild, through an independent channel. Expand **I know why the
key changed**. Use the server console to verify the new fingerprint and select
**Replace trusted key** for that server. For an SSH proxy or a host key
managed outside the service account’s default file, verify and configure
the key there.

If sign-in is refused, the approval still stands. Authorise the service
account’s deployment key on the server. On an existing installation
without an identity, use **Generate deployment key**. Hostenv keeps the
private key in `deployment-ssh` beside its Git configuration and links
it to the service account’s default Ed25519 identity path.
[Authorise the key and deploy the configuration](provider-service-quickstart.md#5-set-up-deployment-access)

For an unreachable server, check the address, SSH service and last
successful sign-in. Hostenv repeats failed sign-in checks in the
background after a restart and stops once access works. On **Servers**,
open **Check deployment access**. You can test the connections again
there without approving keys or retrying deployments. Use **Retry ready
deployments** to release the listed work. Deployments that still need
access to another server stay on hold. **Deployment access verified**
confirms SSH sign-in. Once there
are no more deployments waiting for access, select **View deployment
status** to see whether deployment succeeded.

#### Resume webhook processing

After the manual work is complete, start each service instance again
as its service account.

```sh
systemctl --user start hostenv-provider.service hostenv-provider-worker.service
```

If GitLab could not deliver a provider branch push while the service was
stopped, resend it from **Recent events** on the provider repository's
webhook once the service is running.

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
remote must have one push destination. For private repositories select
**Review repository access** and approve the inputs before downloading
them. Hostenv prepares the migration after a successful review. If a
project's lock reveals another private input during preparation, open
**Review repository access** again. Approve the new use to resume the
preview.
[Private GitLab repositories](#private-gitlab-repositories)

1. If preparation has not started, select **Prepare migration**. The service generates Tack files and a
   deployment plan in a separate checkout.
2. Select **Refresh status** to see the migration log and diff. Check the selected
   revisions and the plan before publishing. If the log reports dependency
   settings it could not import, use the manual steps below to carry the
   settings you still need into Tack.
3. Select **Commit and push** to publish the reviewed changes to the
   branch shown on the page. Once the service has updated its clone,
   select **Set up deployment access**. Apply the reviewed plan from the
   provider checkout using your existing deployment access.
   [Verify deployment access](provider-service-quickstart.md#5-set-up-deployment-access)

On **Projects**, newly migrated GitLab projects show **Off** under
**Automatic updates**.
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
`generated/plan.json` and `state.json` so Hostenv can compare the
plan and keep existing accounts. Keep a copy of `flake.lock` and
`generated/flake.lock` for comparing revisions.

1. From the directory containing the provider's `flake.nix`, preview the
   changes, then run the conversion.

   ```sh
   nix run gitlab:woolwichweb/hostenv#provider-cli -- migrate-tack --dry-run
   nix run gitlab:woolwichweb/hostenv#provider-cli -- migrate-tack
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

   From the provider directory, lock and stage the revisions. If you use
   private `gitlab:` repositories outside the provider development shell,
   prefix `tack update` with
   `TACK_NIX_CONF_TOKENS=1`.

   ```sh
   tack update
   git add flake.nix .tack/default.nix .tack/pins.toml .tack/pins.lock.json
   git rm --ignore-unmatch flake.lock
   ```

   Stage any new module files, such as `provider.nix`, then publish the plan.

   ```sh
   nix run .#provider-cli -- deploy --publish-only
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

In this example, `?rev=COMMIT` fixes `app-nixpkgs` to one commit.
When you run `tack update`, Tack records that commit in the `rev` field
of `app-nixpkgs` in `.tack/pins.lock.json`. If the two values disagree,
check the intended commit in `.tack/pins.toml`, run
`tack update -- app-nixpkgs` and review the lock file changes.
The website uses `?ref=main`, so its locked commit can stay the same
while the branch moves on.
