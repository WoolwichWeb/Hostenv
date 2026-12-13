# Set up the Hostenv provider service

The provider service lets you add GitLab projects through a web page and
deploy them automatically when you push changes. It sets up a webhook in
GitLab so GitLab can tell the service when to deploy.

You need a Hostenv provider with a NixOS server you can deploy to, a hostname
for the service, and a GitLab.com account. You will deploy the service as its
own Hostenv project, then give it a copy of the provider repository that
describes your servers and projects.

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
generate a fresh plan with `nix run .#hostenv-provider -- plan`.

### Deploy the service environment

Find the service hostname in the `environments` section of
`generated/plan.json`. The `node` field in that entry names the server
that will run the service. Deploy from the provider repository.
[Deploy to your server](provider-quickstart.md#6-deploy)

Commit and push the provider configuration, dependency locks and
`generated/` files to the branch the service will clone. In
`generated/state.json`, find your service hostname in `virtualHosts` and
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

## 4. Connect the provider repository

Sign in as the GitLab user named in `initialAdmin`. Hostenv makes this
account its first administrator. The account needs permission to push to
the provider branch so Hostenv can save changes there.

Select **Connect repository**. Hostenv clones the configured branch into
the service account's home directory at `.local/share/hostenv-provider`.
The branch needs the `generated/state.json` and `generated/plan.json`
files from step 2. For an existing provider, use the files from the last
deployment so Hostenv keeps the existing environment accounts.

Continue to **SSH host keys**. If Hostenv asks you to move the project
revisions from Nix flake inputs to Tack, finish the migration before
selecting **Set up deployment SSH**.

## 5. Set up deployment SSH

On **SSH host keys**, compare any fingerprints shown with a trusted copy
from each deployment node before approving them. Hostenv generates a
deployment key if the service account needs one. An existing SSH identity
can be used if it is authorised on the nodes.
[Verify a deployment node's fingerprint](provider-service-reference.md#approve-a-deployment-nodes-ssh-host-key)

If Hostenv generated a key, select **Preview provider configuration change**,
review the diff and select **Commit and push deployment key**. If someone
pushes to the provider branch during your review, select **Prepare again**
and review the updated preview.

If the preview reports that a node's plan is missing the key, check whether
another provider module overrides `provider.deployPublicKeys`. Update the
list that supplies the node's deployment keys, regenerate the plan and push
the changes. If the keys are defined outside the template's list, add the
displayed key to the appropriate list manually. If the deployment key
already has an entry with OpenSSH options,
keep that entry and check that its options allow the service to sign in.

To let the service deploy without a Nix signing key, set
`provider.nodeRemoteBuild.SERVER_NAME = true;` for each server that needs
to build remotely. Use the names in `provider.nodeSystems`. Regenerate the
plan and push any changes to the provider branch.
[Provider server and SSH settings](provider-reference.md#nodes-and-environment-placement)

Pull the updated provider branch in your operator checkout and apply the
node configurations with your existing deployment access. Back on **SSH host
keys**, select **Check access and retry**, then open **Projects**.
[Deploy to your server](provider-quickstart.md#6-deploy)

## 6. Check your first automatic deployment

To deploy all servers when the provider branch changes, open **Projects**
and select **Set up provider webhook** under **Deployment status**. Use a
GitLab account that can manage webhooks for the provider repository.
[Deploy changes to the provider branch](provider-service-reference.md#deploy-changes-to-the-provider-branch)

On the **Projects** page, select **Add project from GitLab** and choose a
repository you can manage webhooks for. In **Hostenv configuration branch**,
enter the branch whose `.hostenv/` directory defines the environments you
want to host, or leave the field blank to use that repository's default
branch. Select **Add project** to save your choice and set up GitLab to
notify Hostenv of pushes.

To check that deployment works, push a small application change to the
branch used by one of the project's environments. For example, if its test
site runs from `testing`, push to `testing`. Open **Projects** and look
under **Deployment status** for the result. If no deployment appears,
check whether GitLab sent the webhook.
[Check a webhook deployment](provider-service-reference.md#check-a-webhook-deployment)
