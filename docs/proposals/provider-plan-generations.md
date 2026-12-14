# Publish Hostenv deployment plans as Nix generations

Hostenv helps a hosting provider run client projects on NixOS servers. A
project might have a live website and a separate copy for testing. Hostenv
calls each copy an *environment*. The provider's Git repository lists the
servers it manages, the projects it hosts and the rules for placing
environments on those servers.

A deployment plan assigns each environment a server, a Unix account and
an application revision. Today the CLI writes the plan and related files
under `generated/` in a separate planning step. An interruption can leave
new settings alongside old application revisions. Editing the provider
configuration after planning can also change what gets deployed.

Under the [proposed CLI](provider-operation.md#deploy-from-the-command-line),
`hostenv-provider deploy` would prepare, validate and save the complete
plan before applying it. Nix would keep the plan and the source used to
create it together in a read-only directory in the Nix store. Each saved
copy is a *generation*. This gives an operator a precise record of what
Hostenv selected, even if another plan is published during deployment.

## What a generation would contain

Each generation would include the provider's Nix entry point
(`flake.nix`), server configuration, `generated/plan.json` and
`generated/state.json`. The plan records the servers and environments to
deploy. The state file records account names, numeric Unix user IDs
(UIDs) and hostname reservations at the time of planning.

The remaining files depend on how the provider records its dependencies.
A lock file records the exact revisions selected for deployment.

| Provider | Files saved with the plan |
| --- | --- |
| Native Nix inputs | The root `flake.lock` for project configuration, `generated/flake.nix` for deployment and `generated/flake.lock` for application revisions. |
| Tack | The resolver, pin declarations, `.tack/pins.lock.json` and sources needed by the [root deployment entry point](tack-deployment-entrypoint.md). Retain the generated entry point in generations that use it. |

Record the entry point with the generation so that restoring an older
one uses the same deployment code and inputs.

The saved provider source would include the files Nix sees in the checkout,
including configured Git submodules and local edits to tracked settings.
Encrypted configuration can be included with those files. Deployment
would obtain private keys and decrypted credentials separately because
the Nix store is readable by other users of the machine.

## Where a generation would be published

The [active installation](provider-operation.md#where-the-work-runs)
would own the publishing checkout, the planning lock and the writable
reservation file. The selected plan would live in a Nix profile at
`.hostenv-provider/provider-plan`, outside the files tracked by Git.
The local CLI and temporary web interface share these records. For a
hosted provider, both clients use the records held by the service.

The operator can update the working copy while the previous generation
remains selected. For each target, Hostenv would keep the last confirmed
deployment and any incomplete attempt separate
from both the working copy and the current plan. On a transfer, the new
installation would verify the [transferred records](provider-operation.md#transfer-responsibility)
before publishing another plan.

A Nix *profile* has a link for each retained generation and one link that
selects the current generation. Inside `.hostenv-provider/`, it would look
like this.

```text
provider-plan         -> provider-plan-12-link
provider-plan-11-link -> /nix/store/abc…-hostenv-provider
provider-plan-12-link -> /nix/store/def…-hostenv-provider
```

Nix switches the current link in one operation. Deployment therefore
gets either the previous complete generation or the new one. The current
plan would be available through
`.hostenv-provider/provider-plan/generated/plan.json`. [Nix profiles](https://nix.dev/manual/nix/2.28/package-management/profiles)

### The reservations used when planning

An environment keeps its UID when it moves to another server. Hostenv
also keeps reservations after an environment is retired, so later plans
can recognise old accounts and avoid reassigning reserved IDs or hostnames.

The latest reservations would live in a tracked `state.json` at the root
of the publishing checkout. Each generation would contain its own copy.
A new planning run would read the latest reservations, including when
using an older application revision. Updating the checkout must preserve
reservations allocated since the incoming revision. Conflicting records
require review before the checkout can advance.

## Preparing and publishing a plan

Hostenv would prepare a candidate in a temporary writable copy of the
provider source. For a native provider it would read the provider lock
from the checkout and the application lock from the current generation.
For a Tack provider it would use the [saved Tack pins](tack-deployment-entrypoint.md#preparing-and-accepting-a-plan).
A routine deployment would resolve new inputs without refreshing
unrelated dependencies.

- `deploy --dry-run` shows changes to the plan, locks, reservations and
  deployment targets. It discards the preview and keeps the current
  generation selected.
- `deploy --prepare-only` retains the validated candidate for review,
  protected from garbage collection. Its proposed reservations become
  binding only on acceptance. `deploy --generation` with the returned
  identifier checks the [review conditions](provider-operation.md#review-an-exact-generation)
  and publishes that exact candidate.
- An ordinary `deploy` prepares and accepts the candidate in one operation.
  It can reuse a matching generation when the inputs and checks agree.

The service would use the same preparation steps for manual and automatic
deployments. A rejected candidate would leave the selected plan in place
and stop the requested deployment. Hostenv would identify the failing
stage and show the original error. A change that moves the hosted
service follows the [handoff procedure](provider-service-handoff.md).
The new server has to be ready before the move can be published.

### Updating projects without deploying

With `hostenv-provider update`, Hostenv would try the requested project
updates one at a time. A rejected project would keep its previous
configuration and application revisions. If the combined plan passes the
checks below, Hostenv would save the accepted locks and publish the
accepted updates together. It would list the accepted and rejected
projects and return an error status if any were rejected. The operator
could deploy the accepted result or retry the rejected projects by name.
`update --dry-run` would show the same comparison without saving it.

An update alone would leave servers untouched. If an update would move
the running provider service, keep that change for review and require a
deployment to complete the move. When the hosted service saves updated
locks and reservations to Git, it must recognise its own push so the
notification cannot turn this operation into a deployment.
A project webhook that requests deployment explicitly combines a project
update with deployment to the affected targets.

### Checks before publication

For each project update, Hostenv would evaluate the activation packages
for that project's environments. A package that fails to evaluate would
reject that project's update. Before publication, Hostenv would check the
combined plan at its saved store path and reject it if any enabled health
check settings were invalid.

The comparison for server removals would use the plan in the current
generation, or the old `generated/plan.json` during an upgrade. Where a
deployment was partial or is still outstanding, also check the last
confirmed placement and any unfinished work on that server. Hostenv
would reject a plan that removes a server with environments still
assigned to it in that previous plan. A removed server must have been
marked for retirement, its Hostenv accounts and runtime files must have
been cleared, and pending moves and Hostenv DNS records must no longer
refer to it. An unsafe removal or an error gathering the required evidence
would stop publication.

If the previous plan is unavailable, Hostenv would use its existing DNS
check for hostnames in the proposed plan. A failed lookup or a Hostenv
record pointing to a server outside the proposed inventory would stop
publication. For an existing provider, this check would be part of the
[recovery review](#an-existing-provider-recovering-after-loss-of-the-local-store).

### Saving the plan and handling an interruption

The publishing checkout's lock would cover reading reservations,
allocating IDs and publishing the result. For a proposal saved earlier,
Hostenv would repeat the checks under the lock. Before replacing files,
it would check that the reservations and locks still match the versions
it read. If accepting a saved generation would overwrite a later edit,
stop and show the difference.

Save `state.json` first, then the provider's lock files, replacing each
file as a unit. Record which writes have completed and switch the profile
only after all have succeeded. Keep a record of the generation selected
for the request before releasing the lock. If publication fails, report
the failed stage, completed writes and current selection. Deployment
must stop even if an earlier generation remains usable.

After an interruption, compare the latest reservations and locks with
the copies in the selected generation and the inputs to the interrupted
run. For a first publication use the records from initialisation or
recovery. Carry forward reservations already saved, identify any changes
to project revisions for review and validate the next candidate before
switching the profile. If a Git push was interrupted, check the remote
branch for the intended commit before repeating it.

### Records kept for recovery

When a plan adds reservations, the provider needs a copy of the updated
`state.json` and dependency locks away from the planning machine. Hostenv
should run any configured backup as part of publication, before new
accounts go live. A hosted service can commit and push the files to the
provider repository. A local operator can use a separate backup location
or publish them through the usual Git workflow. Show which records still
need backing up if the copy is incomplete.

To preserve a particular plan, the provider could use `nix copy` to
archive the selected generation's store path in a separate Nix store or
cache. The archive includes the locks and the exact provider settings
Nix saw, including relevant uncommitted edits. Hostenv would report the
generation and store path when it publishes a plan. The backup would
record that path and the provider it belongs to. A copy held in another
garbage-collected Nix store would need a root there too. [Copying paths between Nix stores](https://nix.dev/manual/nix/2.28/command-ref/new-cli/nix3-copy)

## How deployment would use a generation

A deployment would take the store path of the generation it accepted
and protect that path from garbage collection before any changes to
servers or DNS. If the generation is pruned before protection succeeds,
or protection fails for another reason, Hostenv would stop and report
the selected generation, its path and the error. A request to deploy a
specific generation must never silently select a replacement.

Hostenv would report the generation and store path and use them throughout
the run. For a native provider, Nix opens the generated flake as
`path:/nix/store/…?dir=generated`. Its parent directory contains the
saved provider settings and provider lock. A Tack provider uses the
entry point recorded in that generation. Publishing a newer generation
cannot alter a deployment already in progress.

Record the results of activation and verification for each requested
target. A partial deployment can leave different servers on different
generations. Publishing a plan alone leaves all these results unchanged.

Nix keeps a published generation in the store while its profile link
is retained. The deployment's own reference, called a *garbage collection
root*, would keep its generation available until the run finishes, even
if the provider prunes the corresponding profile link.
[Nix garbage collection roots](https://nix.dev/manual/nix/2.28/package-management/garbage-collector-roots)

### Retrying automatic deployments

Each automatic retry would select the current accepted generation. The
provider service would keep the original delivery and the change it
requested. Before retrying, it would check which servers and environments
still need that change. It would recalculate the targets if placement or
dependencies had changed and retain fleet scope for a fleet deployment.
If the current plan cannot account for the requested change, or applying
it would introduce unapproved changes outside the request, Hostenv would
keep the delivery pending and explain what needs review. A request for
an exact reviewed generation stays bound to that generation.

For example, a customer update could fail just before the provider
service moves to another server. The new server would retry the update
using the generation that places the service on the new server, even if
the failed deployment used an earlier plan. Publishing a generation,
transferring the queue or restarting the worker would leave deliveries
pending until their changes were deployed or explicitly superseded.
Completing an earlier delivery would preserve any later pushes.

### Restoring a previous generation

An operator would explicitly select and confirm the generation to
restore. Before switching the profile, Hostenv would show the differences
from the current plan and validate any change to the provider service's
placement against the running service and outstanding moves. A return to
a previous server would use the normal handoff procedure. If the placement
could not be reconciled, the current generation would remain selected.

## Creating the first generation

### A new provider

Starting with empty reservations would be an explicit setup choice for a
new fleet. The setup would create a `state.json` containing an empty
JSON object (`{}`). Hostenv could then prepare the first plan from the
declared servers and project inputs before deployment access to the
servers is set up. If Hostenv finds neither a profile nor a current or
legacy reservation file, it would ask the provider to initialise a new
fleet or recover its existing records. A missing reservation file beside
an existing profile would lead to recovery.

### An existing provider moving to generations

Hostenv would import `generated/state.json` into `state.json` at the
root of the publishing checkout. It would preserve application revisions
from the native deployment lock or the Tack lock, as appropriate. The
existing plan, where available, would be the starting point for comparison.
The provider could preview the result and keep the old files during the
switch to the first generation.

### An existing provider recovering after loss of the local store

The provider would restore the latest `state.json` from Git or its
backup. An archived generation could supply the provider configuration,
the locks and the previous plan. If only the repository and reservations
survive, Hostenv would show which locked revisions can be restored and
ask the provider to review any revisions it needs to select again.

Recovery would use the configured servers' Unix accounts, UIDs and
migration records, together with DNS records for configured hostnames,
to verify the restored reservations. If `state.json` is missing, these
observations would form a proposed reservation file. Accounts and DNS
records that have already been removed may still have reservations.
Those entries would have to come from backups or the provider's records.

Before accepting recovered reservations, the provider would confirm the
server inventory, including any servers that are being retired, and match
live accounts and hostnames to their environments. Hostenv would report
unreachable servers, conflicting assignments and accounts whose ownership
remains uncertain. Once the provider has resolved those cases and
reviewed the reservations, Hostenv would save them as `state.json` and
use them to prepare the first generation.

## Acceptance criteria

- A single deploy from an initialised provider produces and applies a
  validated generation. A failed plan check stops before changing servers.
  If a service move fails after setting up the destination, the recorded
  owner can recover the move.
- A dry run changes no provider records. A saved proposal survives a
  restart without selecting it. Deploying it uses the reviewed source
  and scope or explains why the review has expired.
- Changing the working copy leaves the selected plan and confirmed
  deployments intact. A deployment to one server updates only its results.
- After a handoff, a retry of an older deployment selects the current
  generation and updates its targets without moving the service back.
- A pending delivery survives publication, a handoff and a worker restart
  until its change succeeds or is explicitly superseded. A newer delivery
  remains queued when the earlier one finishes.
- Restoring an older generation requires operator confirmation and a
  successful placement check. An intentional move back can proceed
  through a new handoff.
- A generation uses its saved settings and locks even when the
  checkout changes later. The saved source includes files from configured
  submodules and local edits to tracked settings.
- Two planning runs in the publishing checkout cannot allocate IDs or
  publish at the same time. A preview leaves the current plan selected.
- A plan that would remove a server with assigned environments, outstanding
  migration work or DNS still pointing to it is rejected. The DNS check
  also applies if the previous plan is unavailable.
- An interruption after the reservation write leaves the old generation
  selected and the new reservations available to the next plan. An
  interruption after the lock write also leaves checkout revisions that
  the provider can compare with the selected generation.
- An update with one accepted and one rejected project publishes the
  accepted update, keeps the rejected project's pins and returns an error
  without starting a deployment.
- A deployment whose selected generation is pruned before protection
  stops before changing servers or DNS. Once protected, its generation
  remains available through the end of deployment, even after pruning.
- A first plan uses empty reservations only after explicit initialisation.
  An upgrade imports existing UIDs, hostnames and application pins.
- A replacement machine can restore archived provider settings and
  dependency locks, including settings that were never committed.
  Recovery preserves retired reservations from the saved state and flags
  unresolved accounts and missing observations before accepting recovered
  state.
