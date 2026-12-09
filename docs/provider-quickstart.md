# Hostenv provider quickstart

Use this guide to set up a Hostenv provider and deploy your first project
to a NixOS server. Run the commands from the directory where you keep the
provider configuration.

## 1. Initialise the provider

Create the provider configuration from the template.

```bash
nix flake init -t gitlab:woolwichweb/hostenv#provider
```

### Set the provider hostname and server

Open `flake.nix` and edit the `provider` block near the bottom:

```nix
provider = {
  hostenvHostname = "hosting.example.com";
  deployPublicKeys = [ "ssh-ed25519 AAAA..." ]; # replace with your key

  # Put environments on node-a unless configured otherwise.
  nodeFor.default = "node-a";

  # node-a is an x86_64 Linux machine.
  nodeSystems.node-a = "x86_64-linux";

  letsEncrypt.adminEmail = "admin@hosting.example.com";
  letsEncrypt.acceptTerms = true;
};
```

Use `aarch64-linux` instead if the node is ARM64.

## 2. Configure the node

Copy the sample node configuration:

```bash
cp -r nodes/sample nodes/node-a
```

Edit `nodes/node-a/configuration.nix` and
`nodes/node-a/hardware-configuration.nix` for the machine you are deploying to.
The directory name must match the node selected by `nodeFor` in `flake.nix`.

## 3. Add a client project

Add the client project as an input in `flake.nix`:

```nix
inputs.acme__website = {
  # Point at the Hostenv flake in the client project.
  url = "gitlab:acme/website?dir=.hostenv&ref=main";

  inputs.nixpkgs.follows = "nixpkgs";
  inputs.hostenv.follows = "hostenv";
  inputs.flake-parts.follows = "flake-parts";
};
```

Name project inputs `organisation__project`. Change `ref=main` if the project's
Hostenv configuration lives on another branch.

## 4. Configure secrets

Create the encrypted provider secrets file at `secrets/secrets.yaml`.

See [Managing Provider Secrets](provider-secrets.md) for a complete example
using SOPS and age on NixOS or Ubuntu with Nix installed.

## 5. Generate the plan

If you have yet to initialise the provider repository, run `git init`.
Stage the configuration and encrypted secrets before running the plan so
Nix can read them from the Git checkout.

```bash
git add flake.nix nodes/ .sops.yaml secrets/secrets.yaml
nix run .#hostenv-provider -- plan
```

This writes configuration files necessary for deployment under `generated/`.

Commit `generated/state.json` to the provider repository. Hostenv uses it to
keep persistent state between deployments, including UIDs and hostname
reservations between deployments.

`generated/plan.json` is a snapshot of the inventory's Nix configuration,
which may be committed to git or deleted, depending on your auditing needs.

`generated/flake.nix` tracks every project environment as a separate input,
as opposed to `flake.nix` with one input per-project.

## 6. Deploy

Review `generated/plan.json` to check that your project will go to the
server you chose. Then run the deployment.

```bash
nix run .#hostenv-provider -- deploy
```

If you have yet to set up a Nix signing key, add `--remote-build` to build
on the server for this deployment.

## 7. Deleting a server / Migrating environments to a new server

Before deleting a server from the inventory, or if moving environments to
a new server, remove the old server from `provider.nodeFor` but keep it in
`provider.nodeSystems` and set:

```nix
provider.nodeStatus.old-node = "retiring";
```

Hostenv will manage moving the environments on that server to another one
with the same role.

## Next steps

- [Set up the provider service for automatic GitLab deployments](provider-service-quickstart.md).
- [Manage provider secrets](provider-secrets.md).
- [Use multiple nodes](provider-reference.md#nodes-and-environment-placement).
- [Add more client projects](provider-reference.md#client-projects).
- [Configure runtime secret scopes](provider-reference.md#provider-managed-application-secrets).
- [Share NixOS configuration between nodes](provider-reference.md#shared-nixos-configuration).
