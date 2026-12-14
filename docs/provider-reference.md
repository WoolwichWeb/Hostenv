# Provider reference

Use this reference to configure a Hostenv provider, deploy projects and
recover when a deployment fails. A provider is the configuration that
tells Hostenv which projects to host and which NixOS servers to deploy
them to. For a first deployment, see the
[provider quickstart](provider-quickstart.md).

## Contents

- [Configure the provider](#configure-the-provider)
  - [Nodes and environment placement](#nodes-and-environment-placement)
  - [Client projects](#client-projects)
  - [Provider-managed application secrets](#provider-managed-application-secrets)
  - [Shared NixOS configuration](#shared-nixos-configuration)
  - [Deployment health checks](#deployment-health-checks)
- [Run and maintain the provider](#run-and-maintain-the-provider)
  - [Planning and deployment](#planning-and-deployment)
    - [Deploy one existing environment](#deploy-one-existing-environment)
  - [Update project revisions](#update-project-revisions)
  - [Moving an environment to another node](#moving-an-environment-to-another-node)
  - [Retiring or removing a node](#retiring-or-removing-a-node)
  - [DNS and HTTPS during deployment](#dns-and-https-during-deployment)
- [Troubleshoot deployments](#troubleshoot-deployments)
  - [A plan or deployment failed](#a-plan-or-deployment-failed)
  - [Fix a rejected health check](#fix-a-rejected-health-check)
  - [Keep a project on its previous revision](#keep-a-project-on-its-previous-revision)
  - [Recovery and exceptional deploy options](#recovery-and-exceptional-deploy-options)
  - [Provider service webhooks](#provider-service-webhooks)

## Configure the provider

The `provider` settings below belong in the provider repository, where
you keep `flake.nix` and the server configurations. Application health
checks belong in the project repository.

### Nodes and environment placement

`provider.nodeSystems` lists the servers that Hostenv manages. Hostenv
calls these servers nodes. For each node, give its name and Nix system
type.

```nix
provider.nodeSystems = {
  node-a = "x86_64-linux";
  node-b = "aarch64-linux";
};
```

`provider.nodeFor` decides which node hosts each environment. Set a
default node, then choose a different node for an environment type if
needed.

```nix
provider.nodeFor = {
  default = "node-a";
  production = "node-b";
};
```

`testing` and `development` can be configured in the same way.

Each node should have a matching directory under `nodes/` containing
its `configuration.nix` and `hardware-configuration.nix`.

If Hostenv needs different SSH connection settings for a node, use the
following options.

- `provider.nodeAddresses` for the SSH hostname or IP address.
- `provider.nodeSshPorts` for a non-standard SSH port.
- `provider.nodeSshOpts` for additional SSH options.

To build on the target node, set `provider.nodeRemoteBuild.node-b = true;`
in the provider configuration. Replace `node-b` with a name from
`provider.nodeSystems` and regenerate the plan. This is useful when the
node and workstation have different architectures. Hostenv connects over
SSH as the provider deployment account and builds in the node's Nix store.

For a one-off remote build on that node, use an up-to-date plan and run this
from the provider flake directory:

```bash
nix run .#hostenv-provider -- deploy --node=node-b --remote-build
```

### Client projects

For a provider using ordinary Nix flake inputs, add each project to the
provider's `flake.nix` under a name such as `acme__website`. The name
combines the organisation and project names with two underscores.

```nix
inputs.acme__website = {
  url = "gitlab:acme/website?dir=.hostenv&ref=main";

  inputs.nixpkgs.follows = "nixpkgs";
  inputs.hostenv.follows = "hostenv";
  inputs.flake-parts.follows = "flake-parts";
};
```

Use `dir=.hostenv` when the project's flake is in that directory.
Change `ref=main` if its Hostenv configuration lives on another branch.

For a provider using Tack, add the project to `.tack/pins.toml`. Use the
same naming convention and set `dir` to the directory with the project's
flake.

```toml
[inputs.projects.acme__website]
url = "gitlab:acme/website?ref=main"
dir = ".hostenv"
follows = { hostenv = "hostenv", nixpkgs = "nixpkgs", flake-parts = "flake-parts", phps = "phps" }
```

From the provider directory, lock the new input with Tack. If you need
Tack, run `nix shell "gitlab:woolwichweb/hostenv/HOSTENV_REF#hostenv-provider-tack"`
first. Replace `HOSTENV_REF` with the Hostenv release or commit in
`.tack/pins.toml`.

For private `gitlab:` inputs, the provider development shell lets Tack
use your Nix credentials by default. In a standalone `nix shell`, prefix
the update command with `TACK_NIX_CONF_TOKENS=1`.
[Configure private GitLab access or opt out](provider-service-reference.md#private-gitlab-repositories)

```sh
tack update -- acme__website &&
  git add .tack/pins.toml .tack/pins.lock.json
```

After adding, removing or changing a project input, generate a new plan.
If you want GitLab pushes to trigger deployments, register the project
through the service.
[Add a project through the provider service](provider-service-reference.md#add-a-project) ·
[Access private GitLab repositories with Tack](provider-service-reference.md#private-gitlab-repositories)

### Provider-managed application secrets

See [Managing Provider Secrets](provider-secrets.md) for the SOPS and age setup, key management, and editing workflow.

Application secrets may be defined at three scopes, from most specific to least specific:

```text
<environment-user>
<organisation>_<project>
<organisation>
```

A more specific value overrides a broader one. Use the narrowest practical scope, particularly for production credentials and application keys.

Laravel requests `laravel_env` automatically. Applications using Hostenv backups may also request `backups_secret` and `backups_env`.

### Shared NixOS configuration

Use `provider.nodeModules` for NixOS configuration that should apply to every provider node:

```nix
provider.nodeModules = [ "nodes/common.nix" ];
```

Paths are relative to the provider repository. Keep machine-specific settings in each node's own `nodes/<node>/configuration.nix`.

### Deployment health checks

Hostenv modules like Drupal and Laravel check their health on the
deployment node using the environment's canonical hostname. They use HTTPS
when Let's Encrypt is enabled for that hostname. The machine running
`deploy` needs access to the node on port 80 for HTTP or port 443 for HTTPS.

Hostenv projects can provide their own checks in `.hostenv/hostenv.nix`,
with each check requesting one URL.

#### Health check limitations

- When performing health checks, Hostenv does not follow redirects.
- Built-in checks usually require a HTTP status code between 200 and 299.
- Redirects can pass your custom checks by setting a constraint. Set
  `{ rule = "maxHttpStatus"; value = 304; }` to its constraints.
  See the example below for a complete health check.
- Choose a page with a response body no larger than 1 MiB. Encode spaces in
  the path as `%20`.

#### Example health check

Add the following inside the attribute set in the project's
`.hostenv/hostenv.nix`, replacing `main`, the hostname and the path with the
environment name and its health URL. This check accepts HTTP 200 to 299 and
requires the destination to serve a trusted certificate for the hostname.

```nix
environments.main.deploymentVerification.checks = [
  {
    name = "health";
    request = {
      scheme = "https";
      virtualHost = "www.example.test";
      path = "/up";
    };
    constraints = [
      { rule = "minHttpStatus"; value = 200; }
      { rule = "maxHttpStatus"; value = 299; }
    ];
  }
];
```

If you plan to move this environment, see how to
[prepare its HTTPS health check](#prepare-a-custom-https-health-check).

#### Regex checks

Checks may use POSIX extended regular expressions. Use
`stdoutRegexMustMatch` to match the response body and
`stderrRegexMustNotMatch` to reject a match in curl's error output.

Hostenv checks each line of the response body or curl's error output
separately. Use `|` or put patterns on separate lines to match alternatives.
Character classes such as `[[:alpha:]]` use ASCII.
Use `[[:space:]]` and `[[:word:]]` for whitespace and word characters.

##### Regex check limitations

- Hostenv rejects unsupported constructs such as backreferences (`\1`),
  collating elements (`[[.a.]]`) and equivalence classes (`[[=a=]]`).
- Use `*` for zero or more repetitions and `{0,2}` for zero to two.
- Hostenv warns when it sees the GNU forms `{,}` and `{,2}`, which are
  unsupported. If these are used in checks then they are matched as
  literal text.
- Each repetition count must be at most 128. Keep repeated groups small and
  character ranges narrow so the whole pattern stays within the size limit.
- If matching uses too much memory, Hostenv reports a failed check.

## Run and maintain the provider

Run provider commands from the directory containing the provider's
`flake.nix`. If you are working in the clone used by the provider service,
stop the service before editing the clone or deploying by hand.
[Stop the service for manual work](provider-service-reference.md#stop-the-service-for-manual-work)

### Planning and deployment

Run the following commands in the provider Git checkout. Choose the
installation that will publish and deploy for this provider. A clone
without the local installation records can preview changes.

- For a **new fleet**, run `nix run .#hostenv-provider -- initialise`.
  This creates an empty `state.json`. Stage new configuration files and
  encrypted secrets with Git so Nix can read them.
- To **upgrade an existing provider**, check the latest
  `generated/state.json`, plan and locks against your last deployment.
  Run `nix run .#hostenv-provider -- adopt` on the publishing machine.
  The first publication imports the reservations and retains the locked
  application revisions. If a machine or records were lost, follow
  [Recover a provider](#recover-a-provider) first.

Run these commands as the Unix user that owns the publishing checkout.
Hostenv keeps the local installation ID under
`$XDG_STATE_HOME/hostenv-provider/checkouts` (by default,
`~/.local/state/hostenv-provider/checkouts`). A hosted worker uses the
service account's installation ID. Copying the Git repository alone
does not transfer deployment control.

Choose one of the following commands to preview a plan, publish it
without deploying, or prepare and deploy in a single operation.

```sh
nix run .#hostenv-provider -- plan --dry-run
nix run .#hostenv-provider -- plan
nix run .#hostenv-provider -- deploy
```

Each publication prints the generation and Nix store path. Review
`.hostenv-provider/provider-plan/generated/plan.json` to see the selected
plan. A normal deployment prepares a fresh plan from the tracked files,
including local edits and initialised submodules. Keep private keys and
decrypted secrets outside these files. Anyone on the machine can read
the Nix store.

Use `deploy --dry-run` to preview deployment without publishing a plan.

These files help you check what Hostenv will deploy and keep the same
environment accounts across deployments.

| File | What it records |
| --- | --- |
| `state.json` | Latest account names, UIDs and hostname reservations, including retired accounts. Commit this file and back it up with the locks. |
| `generated/state.json` | Reservations used by the generated deployment entry point. |
| `generated/plan.json` | The servers and environments to deploy. Keeping the last valid plan also lets Hostenv check which environments were assigned to a server you remove. |
| `generated/flake.nix` | The deployment configuration Hostenv generates. |
| `flake.lock` and `generated/flake.lock` | For ordinary Nix flake inputs, the provider's locked inputs and the application revisions used for deployment, respectively. |
| `.tack/pins.toml` and `.tack/pins.lock.json` | For Tack, the declared inputs and their locked revisions, including the application revisions used for deployment. Commit them with `generated/` so the revisions and plan stay in sync. |

A deployment can also change DNS, verify applications, move environments
and remove accounts for environments you have retired. If the command
reports a failure, check which stages completed before retrying.
[Troubleshoot a failed deployment](#a-plan-or-deployment-failed)

Keep `.hostenv-provider/` out of Git. The files under its `results/`
directory record activation, verification and the last confirmed generation
for each target. Publishing a plan alone leaves those results unchanged.

#### Recover a provider

If publication stops, read `.hostenv-provider/publication.json` for the
previous and proposed paths, completed writes and next step. Run
`git status` and compare the working files with the selected generation.
For example, on a native provider use the following commands.

```sh
selected=.hostenv-provider/provider-plan
readlink "$selected"
diff -u "$selected/generated/state.json" state.json
diff -u "$selected/flake.lock" flake.lock
diff -u "$selected/generated/flake.lock" generated/flake.lock
```

For Tack, compare `.tack/pins.toml` and `.tack/pins.lock.json` instead of
the two flake locks. Also compare with the candidate named in the journal.
On first publication use the initial records or backup for comparison.
A `diff` exit status of 1 means the files differ. A higher status means the
comparison failed. Preserve newly allocated reservations, review any
changed revisions and run `plan --dry-run` before repeating `plan`.

#### Deploy one existing environment

From the provider checkout, find the environment's profile name in the
`environments` keys of `generated/plan.json`. Use that name in place of
`PROFILE`. Preview the target, then deploy the profile to its assigned node.

```sh
nix run .#hostenv-provider -- deploy --environment PROFILE --dry-run
nix run .#hostenv-provider -- deploy --environment PROFILE
```

Add `--expected-node NODE` if the profile must be on a particular node. Use
the node name from the plan. If the names differ, deployment stops before
contacting the node. Use either `--environment` for a single profile or
`--node` to apply the provider plan to a whole node.

The environment account must already exist on its assigned node. Use the
full provider deployment for new accounts, system changes or moves.

### Update project revisions

From the provider directory, use the following command after preparing an
initial plan with the current project revisions.

```sh
nix run .#hostenv-provider -- plan --update-projects
```

Hostenv tries each project input separately and checks its configuration
and deployment packages. If a project update fails, its configuration and
application revisions stay at their previous values. Hostenv continues
with the other projects and validates the combined plan before saving it.

To update one project, use its input name from the provider's
`flake.nix` or from `inputs.projects` in `.tack/pins.toml`. This example
uses `--dry-run` to preview the changes without saving them. Run the same
command without `--dry-run` when you are ready to save the update.

```sh
nix run .#hostenv-provider -- plan --dry-run --update-projects acme__website
```

If some projects are rejected, the command reports them and exits with an
error after saving any accepted updates. Check the staged plan and locked
revisions before deploying. With ordinary flake inputs, Hostenv stages
any unstaged changes to `flake.lock` that the plan used.

```sh
git diff --cached -- state.json flake.lock .tack/ generated/
```

You can deploy the saved plan after reviewing it, or fix the rejected
projects and retry them by name first.

If an environment's package is missing, check that the project provides it
for the node's system. Publish a revision with the correct package and retry
that project.

#### Checking several environments at once

When a project has several enabled environments, Hostenv can check their
packages at the same time during planning. Each check asks Nix to evaluate
the package that environment would deploy.

The number of environments Hostenv will check at once is determined by Nix's
`max-jobs` setting.

To check your current limit, run `nix config show max-jobs` on the machine
where you run `plan`.

A positive value limits how many checks Hostenv can run at once for a project.
It also limits how many local builds Nix can run at once. Hostenv uses four
checks at a time when the setting is zero or cannot be read.

To change the limit for the user running Hostenv, set `max-jobs` in
`~/.config/nix/nix.conf`. This example sets it to two.

```ini
max-jobs = 2
```

Run `nix config show max-jobs` again to check the new value, then rerun the
plan.

Choose a value that leaves enough memory for builds and evaluations on that
machine. The value `auto` uses the CPU count.

[Nix reference for max-jobs](https://nix.dev/manual/nix/stable/command-ref/conf-file#conf-max-jobs)

### Moving an environment to another node

Change `provider.nodeFor` to assign the environment type to the new node.
This example moves production environments to `node-b`.

```nix
provider.nodeFor.production = "node-b";
```

Hostenv finds the source by matching the environment's Linux account and
its reserved numeric user ID. It transfers data covered by the backup
configuration, deploys and checks the destination, then moves DNS and
removes the old account once the destination is ready.

#### Prepare a custom HTTPS health check

If the environment uses a custom HTTPS health check, make sure it can pass
on the new node before you deploy. Hostenv runs the check before changing DNS.
The new node may still serve a temporary self-signed certificate, which can
cause the check to fail and stop the move.

If the new node will serve a self-signed certificate, add
`tlsMode = "insecure";` to the check's `request` block in the project's
`.hostenv/hostenv.nix` before generating the plan. This skips certificate
verification for that request. After changing DNS, Hostenv checks that the
new node serves a trusted certificate for the HTTPS hostnames it manages.

Once the destination serves a trusted certificate for the health check
hostname, remove the override from `.hostenv/hostenv.nix` to restore strict
certificate verification. Publish the project change, then run
the project update from the provider directory to plan the next
deployment. Use the project input name from your provider configuration.
[Update project revisions](#update-project-revisions)

#### Run the deployment

In the provider directory, check that the destination node is
listed in `provider.nodeSystems`. Generate the plan and confirm the
environment's destination in `generated/plan.json`. Then deploy
across all nodes.

```sh
nix run .#hostenv-provider -- plan
```

```sh
nix run .#hostenv-provider -- deploy
```

If Hostenv finds more than one possible source, replace `ENVIRONMENT`
with the environment's Linux account name from `generated/plan.json`
and `NODE` with the source name from `provider.nodeSystems`. Choose
the source that holds the data you want to move.

```bash
nix run .#hostenv-provider -- deploy --migration-source ENVIRONMENT=NODE
```

If a migration stops before it finishes, correct the reported problem and run the `deploy` command again. Migrations are designed to be resumed safely.

### Retiring or removing a node

Keep the node in `provider.nodeSystems` until its environments have
moved and the old accounts have been removed.

1. In `provider.nodeFor`, change any assignments that point to the node.
2. Mark the node as retiring. Replace `old-node` with its name in
   `provider.nodeSystems`.

   ```nix
   provider.nodeStatus.old-node = "retiring";
   ```

3. Run `plan`, check where its environments will move, then deploy
   across all nodes.
4. If Hostenv reports a migration or DNS problem, fix it and retry the
   deployment.
5. Once Hostenv finishes moving the environments and removing the old
   accounts, remove the node from `nodeSystems` and `nodeStatus`, remove
   its directory under `nodes/`, then run `plan` again.

A retiring node remains managed and reachable for migration and clean-up, but Hostenv will not schedule new environments onto it.

Hostenv performs additional checks before allowing a node to disappear from the inventory. If it refuses the change, restore the node to `provider.nodeSystems`, complete the required migration or clean-up, and try again.

### DNS and HTTPS during deployment

A customer's custom domain can point to the environment's Hostenv
hostname with a CNAME record. The environment hostname points to the
server hostname, which resolves to the server's IP address.

```text
www.example.com                 CNAME  website.hosting.example.net
website.hosting.example.net     CNAME  node-a.hosting.example.net
node-a.hosting.example.net      A      192.0.2.10
```

The server hostname can also have an AAAA record for IPv6. The CNAME
lets Hostenv move the environment by changing which server it points to.

Hostenv manages its environment records under `provider.hostenvHostname`.
With Cloudflare configured, `deploy` can update those records. Hostenv needs
these records to be DNS-only and disables proxying on them when it
updates them through Cloudflare. If you need Cloudflare proxying, apply
it to the customer's custom domain. Manage custom domains separately
in their own DNS zones.

Without Cloudflare configuration, Hostenv reports which DNS records you
need to change. Make those changes, then run `deploy` again. For a new
environment or one staying on its current server, Hostenv deploys the
configuration before changing DNS.

For a move, Hostenv deploys and checks the destination before stopping
the source environment and moving DNS. It removes the old account once
Hostenv-managed DNS points to the destination and, if Let's Encrypt is
enabled, the destination serves a trusted certificate. Hostenv can wait
up to 20 minutes for that certificate after moving DNS. If either check
fails, correct the reported problem and rerun `deploy`. Hostenv keeps the
old account while those checks are outstanding.

## Troubleshoot deployments

### A plan or deployment failed

Check the error for the affected project, server or stage. Use these
cases to decide what to do next.

- **The plan rejected a project update.** Review the saved plan and lock
  changes to see which other updates Hostenv accepted. Correct the
  rejected project and retry it by name.
  [Update project revisions](#update-project-revisions)
- **A plan or state file is missing.** If the state file is missing from
  an existing provider, restore it from the last deployment so Hostenv
  keeps the existing account identities and hostname reservations. If
  the plan is missing, generate it again once the state is in place.
  [Planning and deployment](#planning-and-deployment)
- **A server or application failed to deploy.** If a server's system
  configuration failed, Hostenv skips application deployments there. If
  an application build failed, the previous deployed version can stay
  active while other applications deploy. Check which deployments
  succeeded, then fix the reported error and rerun `deploy`.
- **DNS or HTTPS verification failed during a move.** Check the target
  records and certificate. Keep both servers configured while you
  correct the problem and resume the deployment.
  [DNS and HTTPS during deployment](#dns-and-https-during-deployment)
- **A GitLab push did not deploy.** Check the
  webhook delivery and service log.
  [Check a webhook deployment](provider-service-reference.md#check-a-webhook-deployment)

### Fix a rejected health check

Ask the project owner to fix the health check in the project's
`.hostenv/hostenv.nix` and publish the fix. Run the following commands from
the provider directory, replacing `INPUT` with the input name from the error.

If you do not have a saved plan yet, or Nix cannot evaluate the locked
project revision, refresh the project input and generate the plan. For
ordinary flake inputs, use this command.

```sh
nix flake update INPUT &&
  nix run .#hostenv-provider -- plan
```

For Tack, use `tack update -- INPUT` and stage the updated Tack files
before running `nix run .#hostenv-provider -- plan`.
[Client projects](#client-projects)

If you already have a saved plan and Nix can evaluate the locked revision,
retry the project update.

```sh
nix run .#hostenv-provider -- plan --update-projects INPUT
```

If an update is rejected, Hostenv keeps the previously accepted
revisions for that project. If you use ordinary flake inputs and need
to set particular deployed revisions explicitly, you can
[pin them temporarily](#keep-a-project-on-its-previous-revision).

### Keep a project on its previous revision

Use these steps with ordinary Nix flake inputs when you need to hold
the project settings and each environment's application code at known
revisions. This affects every environment in the project. Start from a
confirmed deployment so you know which environments and commits are live.
If you cannot establish what was deployed, fix the health check first.

1. **Find the deployed commits.** In the saved `generated/plan.json`, find
   the project's environments and their Unix account names. Match the
   `hostenv.organisation` and `hostenv.project` fields to the project in
   the error. This example uses input `acme__website` and accounts
   `acme-prod` and `acme-test`.

   From your provider directory, use `jq` to read the project commit from
   the deployed `flake.lock` and each app commit from the `generated/flake.lock`
   used for its last successful deployment. If the files were saved in Git,
   replace `DEPLOYED_COMMIT` with the provider commit used for that deployment.

   ```sh
   locked_rev() {
     jq -er --arg input "$2" \
       '.nodes as $nodes | $nodes[$nodes[.root].inputs[$input]].locked.rev' "$1"
   }
   git show DEPLOYED_COMMIT:flake.lock | locked_rev - acme__website
   git show DEPLOYED_COMMIT:generated/flake.lock | locked_rev - acme-prod
   git show DEPLOYED_COMMIT:generated/flake.lock | locked_rev - acme-test
   ```

   Pass a lock file directly to `locked_rev` if you have confirmed it
   matches the deployment record.

2. **Pin the project settings and app code.** In `flake.nix`, edit the `url`
   line inside the existing `acme__website` input. For the GitLab example, replace
   `ref=main` with `rev=PROJECT_COMMIT`. Use the commit from `flake.lock`.

   ```nix
   url = "gitlab:acme/website?dir=.hostenv&rev=PROJECT_COMMIT";
   ```

   In the `provider = { ... }` block, pin every affected app to its own
   commit from step 1. If you already set `extra`, add the pins to that function.

   ```nix
   generatedFlake.envInputs.extra = env:
     let
       pins = {
         acme-prod = { rev = "PROD_COMMIT"; };
         acme-test = { rev = "TEST_COMMIT"; };
       };
     in pins.${env.hostenv.userName} or { };
   ```

3. **Preview the changes.** If the preview rejects the check, try an earlier
   project commit. Fix the check first if none passes.

   ```sh
   nix flake update acme__website &&
     nix run .#hostenv-provider -- plan --dry-run
   ```

   The preview compares with the current `generated/plan.json`. Review the
   environment removals and node changes. Stop if a live environment would
   be removed or moved unexpectedly.

4. **Generate the plan and verify the pins.**

   ```sh
   nix run .#hostenv-provider -- plan &&
     locked_rev generated/flake.lock acme-prod &&
     locked_rev generated/flake.lock acme-test
   ```

   If the preview used a different plan from the one you deployed, also
   compare the `environments` and their `node` values in the new
   `generated/plan.json` with the deployed plan. Deploy once the placement
   changes are expected and each hash matches its pin.

When the fix lands, restore the project's branch in its `url` and remove
the temporary app pins. Then update the project input and run `plan` again.

Note: the above is a temporary workaround. Future versions of Hostenv will
automatically roll back to a known-good revision rather than making providers
fix these issues manually.

### Recovery and exceptional deploy options

After correcting an interrupted move, run `deploy` again. Hostenv
uses the saved account reservations and checks both servers to resume
the move.

Use these options when a deployment needs an explicit operator decision.

- `--migration-source ENV=NODE` selects a source when Hostenv finds more than one possible migration source.
- `--skip-migrations ENV` deliberately skips migration for an environment for that run. Hostenv preserves the source rather than finalising its removal.
- `--skip-verification` bypasses post-deployment verification checks.
- `--ignore-migration-errors` continues after migration errors and may deploy with stale data. Use it only when you have deliberately accepted that risk.
- `--node NODE` restricts deployment to one node. It is useful for ordinary node-scoped work, but not for migrations that need another node to participate.

During recovery, keep both nodes in `provider.nodeSystems` and retain
the saved state and environment accounts. Rerun `deploy` across all
nodes so Hostenv can finish the move.

### Provider service webhooks

If a GitLab push did not deploy, check the webhook delivery in GitLab and
the deployment result in the service log. The provider service reference
explains where to look and how to recover.
[Check a webhook deployment](provider-service-reference.md#check-a-webhook-deployment)
