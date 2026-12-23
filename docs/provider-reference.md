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
  - [Choose where to deploy](#choose-where-to-deploy)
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
nix run .#provider-cli -- deploy --node=node-b --remote-build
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
`flake.nix`. Use `nix run .#provider-cli -- status` to check the current
deployment. In the provider's development shell, the same command is
`hostenv status`. A project's development shell supplies its own
`hostenv` command. Check `hostenv --help` for the heading
`Hostenv provider CLI` before deploying from a shell.

If your scripts use `nix run .#hostenv-provider`, change the app name to
`provider-cli`. In scripts that run inside the provider shell, replace
the `hostenv-provider` command with `hostenv`.

If you are working in the clone used by the provider service,
stop the service before editing the clone or deploying by hand.
[Stop the service for manual work](provider-service-reference.md#stop-the-service-for-manual-work)

### Choose where to deploy

`hostenv status` shows where deployments run, the selected generation and any
generations you have prepared for review. By default the workstation
prepares the plan and connects to the servers. Local status compares
their installed profiles with the selected generation and reports any
unfinished migrations. A matching profile tells you which build was
installed. Check the deployment output for the result of its health checks.

To work in a browser, run `nix run .#provider-cli -- serve`. Open
the private link in the terminal on that computer. Keep the link to
yourself. In **Projects**, choose a server, an environment or the whole
fleet and select **Preview changes**. Hostenv prepares a generation and
checks the chosen targets. **Deploy** uses that generation, including
the local edits it contained when you previewed it. To include later
edits, cancel the review and preview the changes again.

**Prepare generation** saves a generation without choosing deployment
targets. You can use its identifier in the
[deployment commands](#planning-and-deployment) below. Allow active
local work to finish, then press Ctrl+C to end the session. If the process
was interrupted, run `status` again and check any unknown results by
restoring SSH access before you retry.

#### Deploy through the service

[Set up the provider service](provider-service-quickstart.md) using
local deployment. Once `status` reports that the worker is ready,
add the following setting in the provider module that defines
`provider.nodeSystems`.

```nix
provider.deployment.publisher = "service";
```

Commit and push the change to the branch configured for the service.
If automatic deployment is enabled, a push can start a fleet deployment.
Check the service address, repository and branch printed by `status`
before confirming the destination. Follow the link from your terminal,
sign in as a Hostenv administrator and approve this workstation.
Run `status` again. Access renews while you use it and expires after
30 days of inactivity. To withdraw it, open **Workstation access** on
the service’s Projects page. Match the identifier at the end of the
approval link and select **Revoke access**.

The CLI and `serve` now send requests to the service. Its worker uses
the provider branch, its own deployment keys and its own saved
generations. You can also sign in on the service and choose **Prepare
and deploy a generation** on **Projects**. Check the branch revision
shown there before submitting a request. The managed checkout can
still be on an earlier revision. Selecting a prepared generation lists
the servers and environments from its plan.

If the branch and your workstation checkout differ, compare the
reported commits with `git log` and review `git status`. Bring your
checkout up to date or publish the intended changes through your
usual review process.

If the connection closes during deployment, the CLI and browser try
to follow the same request again. The worker can still finish it.
Use the identifier printed by the CLI or shown in
**Recent requests** on **Deployments** to retrieve the result.

```sh
nix run .#provider-cli -- status --request ID
```

Replace `ID` with the request identifier. In the browser, paste the same
identifier into **Request progress** and choose **Follow request**.
Check completed targets and the last failed step before starting
another deployment. A second `deploy` command starts a new request.

#### Return to local deployment

Set `provider.deployment.publisher = "local";` in the same module.
For a planned change, push it first and wait for current work to finish.
The worker keeps queued requests and checks the branch before starting
more work. If the service is unavailable, stop its worker or otherwise
prevent it from deploying concurrently. An unpublished edit affects
only your checkout.

Check your reservations and dependency locks against the last
publication. If `state.json` is missing, [recover the provider](#recover-a-provider)
before allocating accounts. You can repair or disable the service with
the local deployment commands below while its database is offline.
Commit and push the repaired configuration, reservations and locks.
Check the branch and waiting requests before choosing the service again.
When the worker resumes after a local pause, it checks both the system
profile and the running NixOS configuration. An installed application
profile alone cannot show whether its activation script finished. The
worker runs that script again if it has no record of success since the
pause, then repeats the required health checks.

### Planning and deployment

Work in the provider Git checkout as its owner. Before deploying from
another machine, make sure you have the latest reservations and locks.
Coordinate with anyone else who might deploy, including the operator
of the hosted worker. Hostenv locks each checkout separately.

If the provider uses Git submodules, run
`git submodule update --init --recursive` from the repository root.
Check any local edits before updating. The service checks out the pinned
commits in its managed worktrees. Its account needs read access to each
submodule.

- For a **new fleet**, run `nix run .#provider-cli -- initialise`.
  This creates an empty `state.json`. Stage new configuration files and
  encrypted secrets with Git so Nix can read them.
- To **adopt an existing provider**, compare the plan, locks and root
  `state.json` with your last deployment. Run
  `nix run .#provider-cli -- adopt` on the publishing machine.
  Hostenv checks that accounts in the plan have the reserved names and
  UIDs. It stages the reservations and selects the existing plan with
  its locks as the first generation. Adoption leaves the servers untouched.
  If the reservations are missing, [recover the provider](#recover-a-provider)
  first.
- For a **fresh clone** of an up-to-date provider, check that the root
  `state.json` and dependency locks match the last publication. If
  `generated/plan.json` is present, the first publication imports it
  as the starting generation. You can then deploy from this checkout
  with your usual SSH and signing keys.

For local deployment, choose one of the following commands to preview
a plan, publish it without deploying, or prepare and deploy in a single
operation. The service also accepts previews and deployments. Use
`--publish-only` in a local checkout when you need to commit a plan.

```sh
nix run .#provider-cli -- deploy --dry-run
nix run .#provider-cli -- deploy --publish-only
nix run .#provider-cli -- deploy
```

Each publication prints the generation and Nix store path. Review
`.hostenv-provider/provider-plan/generated/plan.json` to see the selected
plan. A normal deployment prepares a fresh plan from the tracked files,
including local edits and initialised submodules. Keep private keys and
decrypted secrets outside these files. Anyone on the machine can read
the Nix store.

To inspect the exact source before deploying, prepare a generation.
Hostenv shows which files and placements would change and prints the
generation identifier and read-only store path. The checkout and selected
generation keep their current reservations until publication. In a fresh
clone with an existing plan, Hostenv first selects that plan for comparison.
The generation you prepare remains unselected until you deploy it.

```sh
nix run .#provider-cli -- deploy --prepare-only
```

Check the source, account moves, removals and locked revisions. Replace
`ID` with the printed identifier and `node-a` with a server in the saved
plan. Omitting the target requests a fleet deployment.

```sh
nix run .#provider-cli -- deploy --generation ID --node node-a
```

The first deployment publishes the generation. While it remains selected,
you can use the same identifier to deploy to another server. Each command
checks that the changes can be made within its requested scope. For a
single application, replace `--node node-a` with `--environment PROFILE`.

An application deployment checks the installed system, activates the
application and runs its health checks. If an earlier server deployment
failed during DNS configuration or migration, repeat that wider deployment
to finish it. The service keeps its previous confirmation until that work
succeeds. The CLI reports only the checks it ran.

Before publication, a change to the provider branch, revision, selection,
reservations or locks requires a fresh comparison. Check the reported
differences and prepare the generation again. After an interruption,
[check the saved reservations](#recover-a-provider) first.

These files help you check what Hostenv will deploy and keep the same
environment accounts across deployments.

| File | What it records |
| --- | --- |
| `state.json` | Latest account names, UIDs and hostname reservations, including retired accounts. Commit this file and back it up with the locks. |
| `generated/plan.json` | The servers and environments to deploy. Keeping the last valid plan also lets Hostenv check which environments were assigned to a server you remove. |
| `generated/flake.nix` | The deployment configuration Hostenv generates. |
| `flake.lock` and `generated/flake.lock` | For ordinary Nix flake inputs, the provider's locked inputs and the application revisions used for deployment, respectively. |
| `.tack/pins.toml` and `.tack/pins.lock.json` | For Tack, the declared inputs and their locked revisions, including the application revisions used for deployment. Commit them with `generated/` so the revisions and plan stay in sync. |

A deployment can also change DNS, verify applications, move environments
and remove accounts for environments you have retired. If the command
reports a failure, check which stages completed before retrying.
[Troubleshoot a failed deployment](#a-plan-or-deployment-failed)

Keep `.hostenv-provider/` out of Git. It holds the Nix profile and links
for generations awaiting review. An ordinary `deploy` checks the starting
files during the command. Only `deploy --prepare-only` saves their hashes
for a later comparison.

In the publishing checkout, `.hostenv-provider/prepared/ID/` contains
two links to immutable objects in the Nix store. Replace `ID` with the
identifier printed by `deploy --prepare-only` or listed by `status`.

- `source` points to the generation you reviewed.
- `inputs` points to a JSON record of the starting selection, Git branch
  and revision, file hashes, files to publish and the generation's store path.

The links protect both objects from garbage collection. Hostenv checks
the record before first publication and removes both links once publication
succeeds. The Nix profile then protects the selected generation. If a link
is missing, restore the original preparation or prepare and review a new
generation. Hostenv imports older `inputs.json` records into the store
when deploying or transferring those preparations.

Save the CLI output if you need a record of past deployments. The hosted
worker saves each attempt in PostgreSQL. **Projects** shows recent events
under **Deployment status**.

If a command stops during deployment, check its output for the last
completed step. Repeat the command with the same targets. Hostenv
inspects the installed profiles over SSH before it stops services.
A local command can repeat activation. The worker can resume verification
when it recorded a successful activation and the expected profile is
still installed. A fresh migration backup always requires activation
to restore the new snapshot.

#### Recover a provider

Hostenv completes any configured backup, selects the generation, checks
the profile and copies its reservations into the checkout's `state.json`.
It then saves the locks and generated files and stages the changes.
A failure can leave the new plan selected before all files are saved.
Run `git status --short` and compare the working files with the selection.
For example, on a native provider use the following commands.

```sh
selected=.hostenv-provider/provider-plan
readlink "$selected"
diff -u "$selected/state.json" state.json
diff -u "$selected/flake.lock" flake.lock
diff -u "$selected/generated/flake.lock" generated/flake.lock
```

For Tack, compare `.tack/pins.toml` and `.tack/pins.lock.json` instead of
the two flake locks. Check `git diff` and `git diff --cached` for local edits.
On first publication use the initial records or backup for comparison.
A `diff` exit status of 1 means the files differ. A higher status means the
comparison failed.

Keep all reservations in the checkout's `state.json`. If a switch succeeded
before the copy or a checkout reset removed a known allocation, Hostenv
names the missing UID or hostname and the generation
that recorded it. Compare that generation's `state.json` with your backup
and use `recover` below to review and restore the missing reservations.
Once the reservations and locks are in order, check `deploy --dry-run`
before repeating `deploy --publish-only`.

Set `HOSTENV_PROVIDER_BACKUP` to a writable directory on a separate volume
to copy reservations and locks there before switching the profile. Check
the directory named after the store path and its `generation.json`.
To archive the complete source, replace `/mnt/backup/cache` with your
backup location. Record the printed store path with the provider name.

```sh
generation=$(readlink -f .hostenv-provider/provider-plan)
printf '%s\n' "$generation"
nix copy --to file:///mnt/backup/cache "$generation"
```

Local and hosted dry runs report a missing selection and leave the
profile links untouched. After an interrupted switch, compare the
newest numbered generation with the last publication before repairing
the selection.

To restore a broken link, run `hostenv repair` in the affected provider
checkout. If the service uses that checkout,
[stop the service first](provider-service-reference.md#stop-the-service-for-manual-work).
When only the `provider-plan` link is missing, Hostenv verifies the
newest numbered generation before selecting it again. Local planning
and deployment make the same repairs automatically. To fetch a missing
store path from your backup, supply the cache URL.

```sh
HOSTENV_PROVIDER_ARCHIVE=file:///mnt/backup/cache hostenv repair
```

The newest generation may contain reservations made after the selected
plan. If it is missing, Hostenv stops allocation and lists the generations
it can still read. Restore the exact path from the cache. If the selected
generation itself was lost, you can also recover from its reservation
backup. Set `HOSTENV_PROVIDER_BACKUP` to the original backup directory and
run `hostenv recover`. Hostenv checks that the backup belongs to
this checkout and generation, then combines its reservations with
those in the surviving generations. Review the placements, accounts and
locks before repeating the command with `--confirm`. This selects a new
generation with the reviewed plan.

Hostenv reports broken links to older generations separately. If it
offers to remove one, replace `2` below with the number it reported.

```sh
hostenv repair --remove 2
hostenv repair --remove 2 --confirm
```

The second command checks the link again and removes it only if it is
still broken and the profile can be read without it. Before doing this in
a managed checkout, check the hosted deployment history. If an outstanding
request or a confirmed deployment needs that generation, restore the exact
path from the archive. The reservation backup alone cannot supply the source
used for that deployment.

On a replacement machine, restore the latest `state.json` from backup.
For an archived generation, start in an empty directory with `git init`.
Use the installed CLI and replace `STORE_PATH` with the recorded store path.

```sh
nix copy --from file:///mnt/backup/cache STORE_PATH
hostenv recover --archive STORE_PATH
hostenv recover --archive STORE_PATH --confirm
```

Without an archive, run `hostenv recover` in the provider checkout.
If the plan is missing, Hostenv evaluates the tracked configuration using
the restored reservations. If a lock is missing, the preview shows the
revisions Hostenv resolved in a temporary checkout. Compare those revisions
and the proposed placements, UIDs and hostnames with your records. The
preview shows where each environment's CNAME record points or whether
the record is missing. If the destination differs from the proposed
server, check whether a move is still in progress before confirming.

Include retiring servers and restore any missing reservations for retired
accounts from backup. Those accounts may have disappeared from the servers.

Resolve unreachable servers and conflicting assignments before confirming.
Check the source and destination of each outstanding migration. Use
`getent passwd ACCOUNT` on the destination, replacing `ACCOUNT` with the
name in the plan. The name and UID must match the reservation. For an
unrelated account, supply `--unmanaged node-a=account` with its actual
server and account names. Repeat the command with `--confirm`, review the
restored files and run `deploy --publish-only`. If the profile was lost, Hostenv selects
a generation containing the plan you reviewed. The hosted service keeps
its deployment history and pending requests in PostgreSQL.

To compare a retained generation with the current plan, run
`nix run .#provider-cli -- restore 1`, replacing `1` with the number in
a retained `provider-plan-1-link`. Review the changes to the source,
placements and locks. If the earlier plan would remove a server, Hostenv
checks its accounts against the current reservations. Keep the server in
the plan until its [retirement](#retiring-or-removing-a-node) is complete.

At the terminal, answer `yes` to select the earlier configuration with
the current reservations. Press Enter to cancel. If the selection or
reservations change while you review them, run the command again.

Use `restore 1 --dry-run` to compare without a prompt. With redirected
input or output, `restore 1` also only shows the comparison. For unattended
use, `restore 1 --confirm` accepts the comparison made during that run.
A previous preview does not fix the inputs for this command.

Hostenv reports the selected generation and leaves the checkout, servers
and deployment results unchanged. To deploy that configuration, use the
`deploy --generation` command printed by `restore`. A plain `deploy`
prepares a new plan from the checkout.

After an interrupted switch, run `readlink -f .hostenv-provider/provider-plan`
and repeat the comparison. Selecting the same configuration and reservations
again keeps the same generation.

A service move requires a [handoff](provider-service-reference.md#move-or-remove-the-provider-service).

#### Deploy one existing environment

From the provider checkout, find the environment's profile name in the
`environments` keys of `generated/plan.json`. Use that name in place of
`PROFILE`. Preview the target, then deploy the profile to its assigned node.

```sh
nix run .#provider-cli -- deploy --environment PROFILE --dry-run
nix run .#provider-cli -- deploy --environment PROFILE
```

Add `--expected-node NODE` if the profile must be on a particular node. Use
the node name from the plan. If the names differ, deployment stops before
contacting the node. Use either `--environment` for a single profile or
`--node` to apply the provider plan to a whole node.

The environment account must already exist on its assigned node. Use the
full provider deployment for new accounts, system changes or moves.

### Update project revisions

From the provider directory, use the following command after preparing an
initial plan with the current project revisions. Omit the input names
to check every project.

```sh
nix run .#provider-cli -- update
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
nix run .#provider-cli -- update --dry-run acme__website
```

If some projects are rejected, the command reports them and exits with an
error after saving any accepted updates. When the service publishes
updates it pushes a commit to the provider branch. Review that commit
and update your checkout. For a local update, check the staged plan
and locked revisions before deploying. With ordinary flake inputs, Hostenv stages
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
that prepares the plan.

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
nix run .#provider-cli -- deploy --publish-only
```

```sh
nix run .#provider-cli -- deploy
```

If Hostenv finds more than one possible source, replace `ENVIRONMENT`
with the environment's Linux account name from `generated/plan.json`
and `NODE` with the source name from `provider.nodeSystems`. Choose
the source that holds the data you want to move.

```bash
nix run .#provider-cli -- deploy --migration-source ENVIRONMENT=NODE
```

If verification fails while the source is still running, a retry can take
a new backup. Hostenv runs the destination environment's activation script
again to process that backup, even if the package has not changed.
Before retiring the source, Hostenv checks that the destination consumed
the restore plan and recorded the requested snapshot. For example, a
backup named `drupal-migrate` has its receipt in
`~/.local/state/hostenv/restored/drupal` in the destination account.

The Drupal, Laravel and PHP application scripts keep an existing database.
If the destination already has data and the script cannot confirm that it
restored the requested snapshot, activation stops. Keep both servers in
the inventory. Compare the snapshot in the reported restore plan with the
source backup and check for writes to both copies. Back up any changes
before reconciling them. If the destination needs a fresh restore, use an
empty destination after preserving its data. Run the fleet deployment
again and check the result before retiring the source.

### Retiring or removing a node

Keep the node in `provider.nodeSystems` until its environments have
moved and the old accounts have been removed.

1. In `provider.nodeFor`, change any assignments that point to the node.
2. Mark the node as retiring. Replace `old-node` with its name in
   `provider.nodeSystems`.

   ```nix
   provider.nodeStatus.old-node = "retiring";
   ```

3. Run `deploy --dry-run`, check where its environments will move, then deploy
   across all nodes.
4. If Hostenv reports a migration or DNS problem, fix it and retry the
   deployment.
5. Once Hostenv finishes moving the environments and removing the old
   accounts, remove the node from `nodeSystems` and `nodeStatus`, remove
   its directory under `nodes/`, then run `deploy --dry-run` again.

A retiring node remains managed and reachable for migration and clean-up, but Hostenv will not schedule new environments onto it.

If an active environment's CNAME record still points to the node, Hostenv
blocks removal. Restore the node to `provider.nodeSystems`, complete the
move and try again. If a DNS lookup fails, restore DNS access and retry.

For a retired environment, Hostenv warns you if a hostname reserved
under the provider's domain still points to the departing node. You can
remove the node. Check the CNAME record and delete it if it is no longer
needed. Keep the UID and hostname in `state.json`.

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

For Let's Encrypt, the provider's nixpkgs revision must include the
[separate ACME account service](https://github.com/NixOS/nixpkgs/commit/e4a7457d347eb86ef0d8c55e455a4a64436fe65d).
If Hostenv reports a missing account service, update the provider's
`nixpkgs` input. From the provider directory, run
`nix run .#provider-cli -- deploy --dry-run` and review the changes
before [publishing the plan](#planning-and-deployment).

Hostenv no longer requests a certificate for the server hostname.
If another service needs one, configure it in the server's NixOS
configuration. During a system switch, nginx can start with a temporary
certificate. Hostenv resumes account registration and certificate
requests when the switch finishes.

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
  nix run .#provider-cli -- deploy --publish-only
```

For Tack, use `tack update -- INPUT` and stage the updated Tack files
before running `nix run .#provider-cli -- deploy --publish-only`.
[Client projects](#client-projects)

If you already have a saved plan and Nix can evaluate the locked revision,
retry the project update.

```sh
nix run .#provider-cli -- update INPUT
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
     nix run .#provider-cli -- deploy --dry-run
   ```

   The preview compares with the current `generated/plan.json`. Review the
   environment removals and node changes. Stop if a live environment would
   be removed or moved unexpectedly.

4. **Generate the plan and verify the pins.**

   ```sh
   nix run .#provider-cli -- deploy --publish-only &&
     locked_rev generated/flake.lock acme-prod &&
     locked_rev generated/flake.lock acme-test
   ```

   If the preview used a different plan from the one you deployed, also
   compare the `environments` and their `node` values in the new
   `generated/plan.json` with the deployed plan. Deploy once the placement
   changes are expected and each hash matches its pin.

When the fix lands, restore the project's branch in its `url` and remove
the temporary app pins. Then update the project input and run `deploy --publish-only` again.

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
- `--node NODE` restricts activation to one server. Both the preview and
  the deployment need SSH access to the other servers to check for
  accounts, runtime files and unfinished moves. If a move or removal is
  outstanding, review the full plan and run `nix run .#provider-cli -- deploy`
  without `--node`. This also applies if you have already published the plan.

During recovery, keep both nodes in `provider.nodeSystems` and retain
the saved state and environment accounts. Rerun `deploy` across all
nodes so Hostenv can finish the move.

### Provider service webhooks

If a GitLab push did not deploy, check the webhook delivery in GitLab and
the deployment result in the service log. The provider service reference
explains where to look and how to recover.
[Check a webhook deployment](provider-service-reference.md#check-a-webhook-deployment)
