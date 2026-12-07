# Provider reference

Start with the [Provider Quickstart](provider-quickstart.md) if you are setting up a provider for the first time. This page covers the configuration and operational tasks you are likely to need afterwards.

## Nodes and environment placement

`provider.nodeSystems` is the inventory of provider nodes. Each entry maps a node name to its Nix system:

```nix
provider.nodeSystems = {
  node-a = "x86_64-linux";
  node-b = "aarch64-linux";
};
```

`provider.nodeFor` decides where environments are placed. Set a default node, then add overrides by environment type where required:

```nix
provider.nodeFor = {
  default = "node-a";
  production = "node-b";
};
```

`testing` and `development` can be configured in the same way.

Each node should have a matching directory under `nodes/` containing its `configuration.nix` and `hardware-configuration.nix`.

If Hostenv must connect to a node using an address other than its node name, use the relevant per-node overrides:

- `provider.nodeAddresses` for the SSH hostname or IP address;
- `provider.nodeSshPorts` for a non-standard SSH port;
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

## Client projects

Add each client project to the provider's `flake.nix` as an input named `organisation__project`:

```nix
inputs.acme__website = {
  url = "gitlab:acme/website?dir=.hostenv&ref=main";

  inputs.nixpkgs.follows = "nixpkgs";
  inputs.hostenv.follows = "hostenv";
  inputs.flake-parts.follows = "flake-parts";
};
```

Use `dir=.hostenv` when the project's Hostenv flake is in its standard `.hostenv` directory. Change `ref=main` if the Hostenv configuration should come from another branch.

After adding, removing, or changing a project input, regenerate the provider plan.

## Planning and deployment

The normal workflow is:

```bash
nix run .#hostenv-provider -- plan
nix run .#hostenv-provider -- deploy
```

Use `--dry-run` with either command to preview what Hostenv intends to do without changing generated files or remote systems:

```bash
nix run .#hostenv-provider -- plan --dry-run
nix run .#hostenv-provider -- deploy --dry-run
```

The `generated/` directory contains four files with different purposes:

- `generated/state.json` contains durable environment identity and hostname reservations. **Commit this file to version control.**
- `generated/plan.json` describes the desired provider inventory and environment placement. It is generated output rather than persistent state. Keeping a valid previous copy gives Hostenv an additional safety check when nodes are removed, but the file can be regenerated. You may choose to commit this file to version control, but doing so is optional.
- `generated/flake.nix` is generated from the current provider and project configuration. You may choose to commit this file to version control, but doing so is optional.
- `generated/flake.lock` records the application revisions used for deployment.

A normal deployment may update DNS, move environments between nodes, verify applications, and remove obsolete environment accounts as part of the same operation.

If `deploy` fails, check which targets succeeded before retrying. A failed
application build leaves its previous profile selected if one exists. Other
applications on the node can still deploy. A failed system deployment skips
application deployments on that node. Correct the reported error and rerun
`deploy`. For an interrupted move, see the
[migration instructions](#moving-an-environment-to-another-node).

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

To update one project, add its input name from the provider's `flake.nix`.
Add `--dry-run` to preview the plan and lock changes without writing them.

```sh
nix run .#hostenv-provider -- plan --dry-run --update-projects acme__website
```

If some projects are rejected, the command reports them and exits with an
error after saving any accepted updates. Hostenv stages the plan files and
both lock files together, including any unstaged changes to `flake.lock`
that the plan used. Check them with `git diff --cached -- flake.lock generated/`.
You can deploy the saved plan after reviewing it, or fix the failed projects
and retry them by name first.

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

### Fix a rejected health check

Ask the project owner to fix the health check in the project's
`.hostenv/hostenv.nix` and publish the fix. Run the following commands from
the provider directory, replacing `INPUT` with the input name from the error.

If you do not have a saved provider plan yet, or Nix cannot evaluate the
project revision in the provider lock file, refresh the project input and
run plain `plan`.

```sh
nix flake update INPUT &&
  nix run .#hostenv-provider -- plan
```

If you already have a saved plan and Nix can evaluate the locked revision,
retry the project update.

```sh
nix run .#hostenv-provider -- plan --update-projects INPUT
```

If the project has been deployed before and other updates cannot wait, you can
[pin the project temporarily](#keep-a-project-on-its-previous-revision).

### Keep a project on its previous revision

This workaround changes the settings for every environment in the project.
Start from a confirmed deployment so you know which environments and commits
are live. If you cannot establish what was deployed, fix the health check first.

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

Checks may use POSIX extended regular expressions; the attributes for this
are named `stdoutRegexMustMatch` and `stderrRegexMustNotMatch`. These match
using the response body and curl error output respectively.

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

## Moving an environment to another node

Change `provider.nodeFor` so that the environment type is assigned to the new node.

For example:

```nix
provider.nodeFor.production = "node-b";
```

Hostenv discovers the existing source node from the live Hostenv account and its reserved UID. It then moves any configured backup data, deploys and verifies the destination, moves DNS, and removes the old account only after the destination is ready.

### Prepare a custom HTTPS health check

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
`nix flake update INPUT` in the provider directory, replacing `INPUT` with
the project input name. Run `nix run .#hostenv-provider -- plan` again before
the next deployment.

### Run the deployment

In the provider directory, generate the plan and deploy without a node filter.

```bash
nix run .#hostenv-provider -- plan
nix run .#hostenv-provider -- deploy
```

If more than one possible source is found, specify the source explicitly:

```bash
nix run .#hostenv-provider -- deploy --migration-source ENVIRONMENT=NODE
```

If a migration stops before it finishes, correct the reported problem and run the `deploy` command again. Migrations are designed to be resumed safely.

## Retiring or removing a node

Do not remove a node from `provider.nodeSystems` while it still hosts Hostenv environments.

To retire a node safely:

1. remove the node from any `provider.nodeFor` assignment;
2. keep it in `provider.nodeSystems` and mark it as retiring:

   ```nix
   provider.nodeStatus.old-node = "retiring";
   ```

3. run `plan`, then run an unfiltered `deploy` so that environments can move and old accounts can be cleaned up;
4. repeat the deployment if Hostenv reports a recoverable migration or DNS problem; and
5. once the node is clean, remove it from `nodeSystems`, `nodeStatus`, and `nodes/<name>/`, then run `plan` again.

A retiring node remains managed and reachable for migration and clean-up, but Hostenv will not schedule new environments onto it.

Hostenv performs additional checks before allowing a node to disappear from the inventory. If it refuses the change, restore the node to `provider.nodeSystems`, complete the required migration or clean-up, and try again.

## DNS and HTTPS during deployment

Hostenv expects vanity domain names to point to environment subdomains, which in turn point to server subdomains, which are `A` or `AAAA` records pointing to the IP address of the server handling the request.

To visualise:

```
www.example.com  ← the customer's vanity domain (CNAME record)
|
|- Cloudflare proxy
   |
   |- environment-name-c123abc.hostenv-hosting-company.com ← environment hostname on hostenv (CNAME record)
   |
   |- server01.hostenv-hosting-company.com ← hostenv server handling the request (A or AAAA record)
```

This allows Hostenv to repoint `environment-name-c123abc.hostenv-hosting-company.com` to a different server, and to change the IP addresses of individual servers easily (or switch between IPv4 or IPv6).

If Cloudflare credentials are configured, Hostenv can update required Hostenv-managed DNS records automatically. Otherwise, it stops at a safe point and tells you what DNS change is required. Make the change, then rerun `deploy`. For the time being, Hostenv-managed records are DNS-only: if an existing record is proxied by Cloudflare, Hostenv updates it to disable proxying. If Cloudflare proxying is needed for a provider's hostenv environments, our advice is to add that Cloudflare proxying to customers' vanity domains instead. We expect to improve support for proxying Hostenv-managed hostnames in the future.

DNS reconciliation for Hostenv-managed hostnames is part of `deploy`. Vanity domains not managed by Hostenv are not changed or checked when performing DNS resolution.

Hint: Hostenv-managed hostnames are your provider's subdomains that point to your customers' environments. That is, any subdomain of your provider's `hostenvHostname` is a Hostenv-managed hostname.

For a new environment, or an environment staying on the same node, Hostenv deploys the desired configuration before changing DNS.

For a migration, Hostenv first deploys and verifies the destination, then stops the source environment before moving DNS. The old source account is removed only after Hostenv-managed DNS points to the destination and, if Let's Encrypt is enabled, the destination presents a publicly trusted certificate.

After DNS has moved during a migration, Hostenv may wait for up to 20 minutes for a trusted HTTPS certificate to become available. If DNS or certificate verification fails, Hostenv keeps the old source rather than removing it prematurely. Fix the reported problem and rerun `deploy`.

## Provider-managed application secrets

See [Managing Provider Secrets](provider-secrets.md) for the SOPS and age setup, key management, and editing workflow.

Application secrets may be defined at three scopes, from most specific to least specific:

```text
<environment-user>
<organisation>_<project>
<organisation>
```

A more specific value overrides a broader one. Use the narrowest practical scope, particularly for production credentials and application keys.

Laravel requests `laravel_env` automatically. Applications using Hostenv backups may also request `backups_secret` and `backups_env`.

## Shared NixOS configuration

Use `provider.nodeModules` for NixOS configuration that should apply to every provider node:

```nix
provider.nodeModules = [ "nodes/common.nix" ];
```

Paths are relative to the provider repository. Keep machine-specific settings in each node's own `nodes/<node>/configuration.nix`.

## Recovery and exceptional deploy options

Most deployment failures are recoverable: fix the cause, then rerun `deploy`. In particular, interrupted migrations retain enough provider-owned state for Hostenv to continue without treating the destination as a new environment.

The following options are intended for exceptional cases:

- `--migration-source ENV=NODE` selects a source when Hostenv finds more than one possible migration source.
- `--skip-migrations ENV` deliberately skips migration for an environment for that run. Hostenv preserves the source rather than finalising its removal.
- `--skip-verification` bypasses post-deployment verification checks.
- `--ignore-migration-errors` continues after migration errors and may deploy with stale data. Use it only when you have deliberately accepted that risk.
- `--node NODE` restricts deployment to one node. It is useful for ordinary node-scoped work, but not for migrations that need another node to participate.

When in doubt during a failed or interrupted migration, keep both nodes in `provider.nodeSystems` and rerun an unfiltered deployment rather than deleting state or manually removing Hostenv accounts.

## Provider-service webhooks

A GitLab webhook tells the provider service to fetch the latest project
revision and deploy to the nodes that host its environments. The service
uses the Git clone in `services.hostenv-provider.dataDir`. If you need to
create the clone, do so as the account that runs the service.

Before starting the service, check that `generated/plan.json` and
`generated/state.json` exist under the directory containing `flake.nix`
(set by `services.hostenv-provider.flakeRoot`). For an existing provider,
restore any missing state from version control. If the plan is missing,
run `nix run .#hostenv-provider -- plan` from that directory as the service
account.

### Check a webhook deployment

Check **Recent events** in the GitLab webhook settings for the response.
HTTP 202 means the service accepted the request. The deployment runs
afterwards. To see whether it succeeded, check the journal as the account
that runs the service.

```sh
journalctl --user -u hostenv-provider.service
```

If the log says the service will retry, fix the reported problem and check
again after 30 seconds. If the service stops before recording the result,
it may repeat the deployment. Check the affected nodes after an interruption.

If the log says the project input is missing or has no enabled environments,
the service stops retrying that request. If the project should still be
deployed, correct its configuration and send a new webhook. The service
also stops retrying when a move or removal needs a deployment across nodes.
Follow the steps below to handle it.

### Stop the service for manual work

Before editing the provider checkout or deploying from it by hand, stop
every service instance using that checkout. Run this command as the account
that runs each instance.

```sh
systemctl --user stop hostenv-provider.service
```

If the log asks you to finish a move, follow the
[migration instructions](#moving-an-environment-to-another-node) and deploy
without `--node` from the service checkout. For a removal, use the steps below.

### Handle an environment removal from a webhook

The service stops automatic deployment if an update would remove an
environment. With the service stopped, preview the project update from the
directory containing the service's `flake.nix`. Replace `acme__website` with
the input name from that file.

```sh
nix run .#hostenv-provider -- plan --dry-run --update-projects acme__website
```

Review which environments would be removed. If a removal is unexpected,
ask the project owner to correct the configuration. Once the fix is pushed,
restart the service and send a new webhook.

If the removal is intended, save the updated plan and review the staged
changes. The project revision may have changed since the preview.

```sh
nix run .#hostenv-provider -- plan --update-projects acme__website &&
  git diff --cached -- flake.lock generated/
```

Once planning has succeeded and you have confirmed that the saved plan
contains the intended changes, deploy across all nodes.

```sh
nix run .#hostenv-provider -- deploy
```

### Resume webhook processing

Once the manual work is complete, start each instance again as its service
account to resume saved requests.

```sh
systemctl --user start hostenv-provider.service
```
