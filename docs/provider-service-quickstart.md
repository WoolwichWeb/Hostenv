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
once you have set up administrator access in step 5.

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
Replace `provider.example.com` with the hostname you have
chosen. Point its DNS records to the server that will run the service.
If you use Hostenv's Let's Encrypt setup, Hostenv uses this hostname to
request the HTTPS certificate.

```nix
{ config, ... }:
{
  environments.main = {
    enable = true;
    virtualHosts."provider.example.com".canonical = true;
  };

  services.hostenv-provider.enable = true;

  services.postgresql = {
    enable = true;
    user = config.hostenv.userName;
    runtimeDir = config.hostenv.runtimeDir;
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

## 3. Prepare the repository and database on the server

On the server that runs the service, open a shell as the account from
step 2. If you are already signed in as an administrator with `sudo`, run
`sudo -iu SERVICE_USER` with the account name in place of `SERVICE_USER`.
Run the remaining server commands in that account's shell.

Replace `PROVIDER_REPO_URL` with the clone URL of your provider repository
and `PROVIDER_BRANCH` with the branch you pushed in step 2. Give this
account access to clone the repository and fetch any private dependencies.

```sh
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
mkdir -p "$HOME/.local/share"
git clone --branch 'PROVIDER_BRANCH' 'PROVIDER_REPO_URL' \
  "$HOME/.local/share/hostenv-provider"
systemctl --user start postgresql.service
nix shell nixpkgs#postgresql -c \
  createdb -h "/run/hostenv/user/$(id -un)" hostenv-provider
```

If you changed `hostenv.runtimeRoot`, use that path in place of
`/run/hostenv` in both PostgreSQL commands in this guide.

If your provider uses Tack, check that the clone contains
`generated/state.json` and `generated/plan.json`. If the state file is
missing, restore it from the last deployment so Hostenv keeps the same
environment accounts. If the plan is missing, run
`nix run .#hostenv-provider -- plan` from the clone.

## 4. Set up GitLab sign-in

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
systemctl --user restart hostenv-provider.service hostenv-provider-worker.service
```

Open `https://provider.example.com/ui/login` with your hostname and sign
in with GitLab. If the page fails to load, check the service log on the
server with `journalctl --user -u hostenv-provider.service -n 50`.
[Troubleshoot a service that does not load](provider-service-reference.md#the-sign-in-page-does-not-load)

## 5. Give your account administrator access

Your first sign-in creates your account in the service. If you see an
access denied page after signing in, your account is ready to be promoted.
In GitLab, open your profile and select **Actions → Copy user ID**.
[Find your GitLab user ID](https://docs.gitlab.com/user/profile/#find-the-user-id)

In the service account's shell, open the database.

```sh
nix shell nixpkgs#postgresql -c \
  psql -h "/run/hostenv/user/$(id -un)" -d hostenv-provider
```

At the `psql` prompt, paste the following statement with your GitLab user ID
in place of `12345`.

```sql
UPDATE users SET role = 'admin'
WHERE gitlab_user_id = 12345
RETURNING username, role;
```

Check that the result shows your username and the `admin` role. If it shows
no rows, check the ID and make sure you have signed in to the service.
Type `\q` to leave `psql`, then reload the page in your browser. You
should see **Projects**, or the migration page if your provider still uses
ordinary Nix flake inputs.

## 6. Check your first automatic deployment

Before adding a GitLab project, give the service account SSH access to your
provider's deployment account on each server it will deploy to. Add the
service account's SSH public key to `provider.deployPublicKeys`. To let
the service deploy without a Nix signing key, set
`provider.nodeRemoteBuild.SERVER_NAME = true;`, using the server name from
`provider.nodeSystems`. Plan, deploy and push these changes from your
provider checkout. In the service account's shell, check that SSH can
connect to the deployment account without prompting. Stop the service,
run `git pull --ff-only` in its clone of the provider repository, then
start the service again.
[Provider server and SSH settings](provider-reference.md#nodes-and-environment-placement)

On the **Projects** page, select **Add project from GitLab**. Choose a
repository with a Hostenv project in `.hostenv/`. You need permission to
manage that repository's webhooks. Select **Add project**. The service
adds the project to the provider's deployment plan and creates a webhook
in GitLab.

Push a change to a branch that the project is set up to deploy and check
the service log for the deployment result. If it did not deploy, check
the webhook in GitLab as well.
[Check a webhook deployment](provider-service-reference.md#check-a-webhook-deployment)
