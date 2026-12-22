# Hostenv provider with Tack

This template uses Tack to record the revisions that Hostenv deploys.

## Configure the servers

Set the provider hostname, deployment keys and server names in `flake.nix`,
then copy and edit the sample server configuration. Use the same settings
as in the ordinary provider quickstart. [Provider settings](https://gitlab.com/woolwichweb/hostenv/-/blob/main/docs/provider-quickstart.md#set-the-provider-hostname-and-server) · [Server configuration](https://gitlab.com/woolwichweb/hostenv/-/blob/main/docs/provider-quickstart.md#2-configure-the-node)

## Add projects

Set the Hostenv release or commit in `.tack/pins.toml`. Add your projects
under `inputs.projects`, using the example in that file. If you are
setting up the provider service, add the project that runs it first.
[Create the service project](https://gitlab.com/woolwichweb/hostenv/-/blob/main/docs/provider-service-quickstart.md#2-deploy-the-project-that-runs-the-service)

## Lock the inputs and prepare a plan

From the provider directory, open a shell with Tack. Replace `HOSTENV_REF`
with the same release or commit you set in `.tack/pins.toml`.

```sh
nix shell "gitlab:woolwichweb/hostenv/HOSTENV_REF#hostenv-provider-tack"
```

In that shell, prepare the files Tack uses and lock the input revisions.

```sh
tack init --resolver
tack update
```

Create `.sops.yaml` and the encrypted `secrets/secrets.yaml`. Make
`backups_secret` and `backups_env` available to each environment and
add any other secrets your projects need. [Provider secrets guide](https://gitlab.com/woolwichweb/hostenv/-/blob/main/docs/provider-secrets.md)

If you have yet to initialise the provider repository, run `git init`.
Stage the configuration and generate the first plan for a new fleet.

```sh
git add flake.nix nodes/ .tack/ .sops.yaml secrets/secrets.yaml
nix run .#provider-cli -- initialise
nix run .#provider-cli -- deploy --publish-only
```

Install direnv, then run `direnv allow` from the provider directory.

Review `generated/plan.json` and the deployment revisions in
`.tack/pins.lock.json`. Commit the provider configuration, `state.json`, Tack files and
`generated/` together so the plan, revisions and account reservations
stay in sync.

To start the provider service, continue with [deploying the service environment](https://gitlab.com/woolwichweb/hostenv/-/blob/main/docs/provider-service-quickstart.md#deploy-the-service-environment).
For a manual deployment, follow the [deployment step in the provider quickstart](https://gitlab.com/woolwichweb/hostenv/-/blob/main/docs/provider-quickstart.md#6-deploy).
