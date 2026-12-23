# Set up the Hostenv provider service

The provider service lets you add GitLab projects through a web page and
deploy them automatically when you push changes. It sets up a webhook in
GitLab so GitLab can tell the service when to deploy.

You need a Hostenv provider with a NixOS server you can deploy to, a hostname
for the service, and a GitLab.com account. You will deploy the service as its
own Hostenv project, then give it a copy of the provider repository that
describes your servers and projects.

If you have run an earlier provider service, check the
[database requirements](provider-service-reference.md#start-with-an-empty-database)
before deploying a new release.

## 1. Prepare the provider repository

If you are setting up a new provider, create it from the `provider-tack`
template in an empty directory. Replace `HOSTENV_REF` with the Hostenv
release or commit you want to use.

```sh
nix flake init -t "gitlab:woolwichweb/hostenv/HOSTENV_REF#provider-tack"
```

Follow **Configure the servers** in the generated README, then continue
to step 2 below to create the first project. The template uses Tack to
record which revisions Hostenv deploys.

If your existing provider uses ordinary Nix flake inputs, follow the
[manual migration steps](provider-service-reference.md#migrate-manually) to switch it
to Tack. You can also
[review the migration in the web interface](provider-service-reference.md#migrate-in-the-provider-service)
once you have set up repository access in step 4.

## 2. Deploy the project that runs the service

Create a Git repository for the service project. In that repository, run
the command below, using the same `HOSTENV_REF` as your provider. In
`.hostenv/flake.nix`, set the Hostenv input to that release or commit and
fill in `organisation`, `project` and `hostenvHostname`. Use the hosting
domain from `provider.hostenvHostname` in your provider's `flake.nix`.

```sh
nix flake init -t "gitlab:woolwichweb/hostenv/HOSTENV_REF#project"
```

Replace the contents of the service project's `.hostenv/hostenv.nix` with
the example below. It deploys a single environment from the `main` branch.
Replace `provider.example.com` with the hostname you want to use for the
service. Point its DNS records to the server that will run it. If Hostenv
manages your Let's Encrypt certificates, it requests one for this hostname.
Under `repository`, enter the provider repository's HTTPS clone URL and
the branch you deploy from. Set `identity.host` to the hostname in that
repository's GitLab address and include the port if it specifies one.

Replace `hosting-admin` with the username
shown on your GitLab profile, without the `@` prefix. If you rename the
account before its first sign-in to Hostenv, update the configured username.

```nix
{ ... }:
{
  environments.main = {
    enable = true;
    virtualHosts."provider.example.com".canonical = true;
  };

  services.hostenv-provider = {
    enable = true;
    repository = {
      url = "https://gitlab.com/example/hosting.git";
      branch = "main";
      identity.host = "gitlab.com";
    };
    initialAdmin.username = "hosting-admin";
  };
}
```

Commit and push the service project to its `main` branch. In the provider
repository, add it to `.tack/pins.toml` under `inputs.projects`, using the
example in that file. Use the same organisation and project names you set
in `.hostenv/flake.nix`. If you are migrating through the web interface, add
it first as a [project input in `flake.nix`](provider-reference.md#client-projects).

For a new provider, follow **Lock the inputs and prepare a plan** in
the template README. Once you have reviewed and committed the plan,
continue with deployment below.

For an existing provider that uses Tack, run
`tack update -- ORGANISATION__PROJECT` from the provider repository, using
the name you added to `.tack/pins.toml`. For any existing provider,
generate a fresh plan with `nix run .#provider-cli -- deploy --publish-only`.

### Deploy the service environment

Find the service hostname in the `environments` section of
`generated/plan.json`. The `node` field in that entry names the server
that will run the service. Deploy from the provider repository.
[Deploy to your server](provider-quickstart.md#6-deploy)

Commit and push the provider configuration, dependency locks, root `state.json`
and `generated/` files to the branch the service will clone. In
`state.json`, find your service hostname in `virtualHosts` and
note the corresponding `userName`. This is the Linux account Hostenv
created to run the service.

## 3. Set up GitLab sign-in

On the server that runs the service, open a shell as the Linux account
from step 2. For example, if you are signed in as an administrator with
sudo access, run `sudo -iu SERVICE_USER` with that account name. Run the
remaining server commands in that shell.

Create a confidential OAuth application on GitLab.com. Set the redirect URI
to `https://provider.example.com/ui/oauth/gitlab/callback`, using your
service hostname, and select the `api` and `read_repository` scopes. When
you save the application, GitLab gives you an application ID and secret.
[GitLab OAuth application instructions](https://docs.gitlab.com/integration/oauth_provider/#create-a-user-owned-application)

The service reads the OAuth credentials from
`$HOME/.local/state/hostenv-provider/gitlab-oauth` by default. In the
service account's shell, create that file so only this account can read
and write it. The service needs the file before it can start.

```sh
(
  umask 077
  mkdir -p "$HOME/.local/state/hostenv-provider"
  touch "$HOME/.local/state/hostenv-provider/gitlab-oauth"
  chmod 600 "$HOME/.local/state/hostenv-provider/gitlab-oauth"
)
```

Open `$HOME/.local/state/hostenv-provider/gitlab-oauth` in an editor. Save
these two lines with the values from GitLab.

```text
client_id=YOUR_APPLICATION_ID
client_secret=YOUR_APPLICATION_SECRET
```

Start the service.

```sh
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
systemctl --user restart hostenv-provider.service hostenv-provider-worker.service
```

Open `https://provider.example.com/ui/login` with your hostname and sign
in with GitLab. If the page fails to load, check the service log on the
server with `journalctl --user -u hostenv-provider.service -n 50`.
[Troubleshoot a service that does not load](provider-service-reference.md#the-sign-in-page-does-not-load)

Once you have signed in, bookmark the provider address ending in
`/ui`. If your browser offers **Install** or **Add to Home Screen**,
you can open Hostenv from its icon. The installed application uses
the same account and provider settings as the browser. See
[using the web application](provider-service-reference.md#use-the-web-application)
for saved results and connection problems.

## 4. Connect the provider repository

Sign in as the GitLab user named in `initialAdmin`. Hostenv makes this
account its first administrator. The account needs permission to push to
the provider branch so Hostenv can save changes there.

Select **Connect repository**. Hostenv clones the configured branch into
the service account's home directory at `.local/share/hostenv-provider`.
The branch needs the `state.json` and `generated/plan.json`
files from step 2. For an existing provider, use the files from the last
deployment so Hostenv keeps the existing environment accounts.

If **Review all repositories** opens, check the GitLab account and
the names of the selected repositories. Choose **Allow access** to approve
them together. To leave out a repository or one of the projects using it,
expand **Show repositories** first. Hostenv saves each successful approval
and renews access automatically.

Once Hostenv can read a project, it checks the project's own lock file.
If this reveals more private repositories, check which project needs
each one and approve the new uses with the same GitLab sign-in.
To finish later, open **Repository access**. Choose **Review all
repositories** to review several permissions together.

On **Projects**, check **Hostenv read access** and **Automatic updates**
for each project. GitLab can notify Hostenv of a push even if Hostenv
still needs permission to read the project. Select **Review access**
beside that project to inspect the request. Check the account and any
waiting deployments before approving it. **Back without changes** leaves
the request open.
[Manage private repositories](provider-service-reference.md#private-gitlab-repositories)

If Hostenv asks you to move the project revisions from Nix flake inputs
to Tack, finish the migration before setting up deployment access.

## 5. Set up deployment access

Open **Servers**. **Server configuration** shows which servers list
Hostenv’s deployment key in GitLab. **Server sign-in** shows whether
Hostenv can connect now.
Choose either of these tasks under **Server sign-in** to begin.

- **Authorise Hostenv’s deployment key.** Each server needs the public key
  for the service account to sign in. Hostenv uses an existing SSH identity
  or generates a key during setup. If you see **View deployment key**,
  check whether the servers already list it. If the configuration check
  is blocked, review access to the server settings first. To add a
  generated key, select **Preview deployment key change**. Hostenv checks
  each server’s settings before editing the key list. If it can make the
  edit, it generates a deployment plan and checks the keys again.
  If a repository blocks the preview, select **Review repository access**.
  Check the repository and its use before granting access, then repeat
  the preview. Review the branch, configuration and plan before selecting
  **Commit and push deployment key**. If the branch changes, select
  **Prepare again** and review the new preview.
- **Verify server identities.** Select a server. On its trusted console,
  run the command shown for the preferred host key. Paste the fingerprint
  or the full output line and select **Verify fingerprint**. Only approve
  the key if the complete fingerprints match. If a key has changed,
  establish why before replacing it.
  [Compare a server’s fingerprint](provider-service-reference.md#approve-a-deployment-nodes-ssh-host-key)

If Hostenv cannot edit the key list, select **Copy public key** and look
for **Public key copied**. If your browser blocks copying, copy the
selected text. Open **View manual setup instructions** for the repository,
branch and exact line to add.

On your workstation, update your copy of that branch. Open the file
Hostenv names. For example, if `flake.nix` sets
`provider.deployPublicKeys = import ./keys.nix;`, edit `keys.nix` in the
same directory. Paste the key in double quotes on a new line between the
square brackets. Keep the other keys. If the key is already there, leave
its line intact. Adding a second copy could bypass SSH options that limit
what the key can do.

To let the service deploy without a Nix signing key, set
`provider.nodeRemoteBuild.SERVER_NAME = true;` for each server that needs
to build remotely. Use the names in `provider.nodeSystems`. Regenerate the
plan and push any changes to the provider branch.
[Provider server and SSH settings](provider-reference.md#nodes-and-environment-placement)

If Hostenv pushed the key, pull the reviewed commit onto your workstation.
Run the following commands from the directory containing the provider’s
`flake.nix`. If the root `state.json` is missing,
[recover the latest reservations](provider-reference.md#recover-a-provider)
before continuing. Compare the plan, locks and reservations with the last
deployment. To select that plan as the first generation in a fresh checkout,
run `nix run .#provider-cli -- adopt`.

Preview the changes with `nix run .#provider-cli -- deploy --dry-run`. Check that
the key appears on the intended servers. Resolve any unexpected changes,
such as a site moving to another server. Then run this once in the same
directory to [deploy to all servers](provider-reference.md#planning-and-deployment).

```sh
nix run .#provider-cli -- deploy
```

Commit and push any manual changes with the updated plan and locks.
If you already have a provider webhook for automatic deployments, a push
can deploy all servers.

On **Servers** or **Projects**, select **Check configuration** under
**Server configuration**. Hostenv checks the latest settings on GitLab
for the SSH key it uses to sign in. If every server includes the key
and there are no restrictions to review, the check is complete.
You can leave automatic deployments off.

From **Projects**, follow **View server details** to **Servers**.
Open **View individual server results** to compare the settings on
GitLab with the current SSH connection to each server.
[Check the provider branch](provider-service-reference.md#check-the-provider-branch)

Hostenv tries to connect over SSH to each server whose identity you’ve
verified, even after you close the page. **Deployment access verified**
means it can connect to every server. Open **Check deployment access**
to see which connections still need attention. You can run the check
again there. Approving a host key can retry the deployments listed in
its review. If any are still waiting, review the required servers and
select **Retry ready deployments** when available.

Once setup is complete, select **View deployment status** on **Servers**
to see which deployments have finished and which still need attention.

## 6. Choose the service for deployment

Run `nix run .#provider-cli -- status` from your provider checkout.
When it reports that the worker is ready for the intended repository
and branch, set `provider.deployment.publisher = "service";` alongside
`provider.nodeSystems`. Commit and push that change. Keep the default
local setting if you want to continue deploying from your workstation.
With local deployment selected the service holds incoming requests.

Run `status` again and [authorise your workstation](provider-reference.md#deploy-through-the-service).
You can now request deployments from the terminal or from **Projects**.
Continue below if you also want deployments to start when you push.

## 7. Check your first automatic deployment

To deploy all servers when the provider branch changes, open **Deployments**
and select **Manage automatic deployments**. Check the repository and
branch. **Enabling automatic deployments can deploy outstanding changes
to all servers immediately.** When you are ready, select **Enable automatic
deployments** with a GitLab account that can manage the repository’s webhooks.
[Deploy changes to the provider branch](provider-service-reference.md#deploy-changes-to-the-provider-branch)

If the project already appears on **Projects**, find its
**Automatic updates** setting. If it is **Off**, select **Set up
automatic updates** and review the webhook.

For a new project, open **Projects**, select **Add project from GitLab**
and choose a repository you can manage webhooks for. In **Hostenv
configuration branch**,
enter the branch whose `.hostenv/` directory defines the environments you
want to host, or leave the field blank to use that repository's default
branch. For a new private repository, tick **Allow Hostenv to read this
repository**. Select **Add project** to save your choice and set up
GitLab to notify Hostenv of pushes.

To check that deployment works, push a small application change to the
branch used by one of the project's environments. For example, if its test
site runs from `testing`, push to `testing`. Open **Deployments** to see
the result. If no deployment appears, check whether GitLab sent the webhook.
[Check a webhook deployment](provider-service-reference.md#check-a-webhook-deployment)
