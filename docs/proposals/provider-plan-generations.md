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

In [stage 2](README.md#2-save-deployment-plans-as-generations), the
[shared provider library](provider-operation.md#stage-1a-extract-the-shared-provider-library)
saves each complete plan with the source used to create it in a read-only
directory in the Nix store. Each saved copy is a *generation*. A
deployment uses the generation it selected even if another plan is
published while it runs.

The current planning and deployment commands can exercise these operations
separately. Stage 3 combines them in [one command](provider-operation.md#deploy-from-the-command-line).
Stage 4 transfers generations between installations. Stage 6 changes
the [Tack deployment entry point](tack-deployment-entrypoint.md). Until
then both native Nix and Tack deployments use the generated flake.

## How the library manages provider records

`hostenv-provider-core` prepares and checks generations, saves proposals
for review, allocates reservations and selects the accepted generation.
It also records deployment attempts, decides which work is still
outstanding and recovers interrupted operations. The CLI and service
use these operations for every change to the provider's records.

Each installation supplies the storage operations the library needs.
Local deployments can use files and the Nix store. The hosted service
also uses PostgreSQL for its queue, registrations and coordination
between processes. It supplies the original request and the outcome of
any Git push. The library decides when publication is complete and
which results count towards that request. After a restart, both local
and hosted installations must be able to answer three questions.

| Question | Record |
| --- | --- |
| What has Hostenv accepted? | The selected generation and its saved inputs. |
| Which names and numbers are reserved? | The latest reservations, including retired accounts and allocations saved during an interrupted publication. |
| What has reached each server? | The last confirmed result for each server and profile, plus any later attempt that still needs verification or recovery. |

Keep the inputs and results needed to answer these questions and
finish pending requests. The [transfer requirements](provider-service-handoff.md#records-required-at-the-destination)
explain which older records must follow the provider to another
installation in stage 4.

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
| Tack | The resolver, pin declarations, `.tack/pins.lock.json`, their sources and the deployment entry point used by this generation. |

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
deployment and any incomplete attempt separate from both the working
copy and the current plan. On a transfer, the new
installation would verify those records before publishing another plan.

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

The Git-tracked `state.json` at the root of the publishing checkout
holds the latest reservations. Each generation's `generated/state.json`
records the reservations at the time it was prepared. Restoring a
generation changes the selected plan. It must never rewind the root
file. For example, if generation 12 reserved UID 10042, that UID stays
reserved after restoring generation 11, even if the account has since
been retired.

Before allocating another UID, reconcile the latest reservations with
any incoming records and completed writes from an interrupted publication.
Keep compatible reservations from every source. If two accounts claim
the same UID or hostname, or one account has conflicting UIDs, identify
the records and stop for review before overwriting either source.

## Preparing and publishing a plan

Hostenv would prepare a candidate in a temporary writable copy of the
provider source. For a native provider it would read the provider lock
from the checkout and the application lock from the current generation.
The generated flake's `parent` input must resolve to the provider
dependencies used for planning. For a Tack provider, use the
[saved Tack pins](tack-deployment-entrypoint.md#preparing-and-accepting-a-plan).
When preparing the first plan after a change of dependency manager,
use the incoming declarations and locks for that manager. Resolve new
inputs without refreshing unrelated dependencies.

A preview compares the candidate with the selected generation and shows
the affected targets. Show changes to working files separately. For
example, after restoring an older generation the checkout might already
contain a proposed move which is absent from the selected plan. The
operator must still see that move.

Discard a dry run. For a saved proposal, protect the validated candidate
from garbage collection and keep its proposed reservations provisional.
Acceptance repeats the [review checks](provider-operation.md#review-an-exact-generation)
and publishes that exact candidate. Publication selects the plan even
when the request calls for no activation, as when registering a project.

The service would use the same preparation steps for manual and automatic
deployments. A rejected candidate would leave the selected plan in place
and stop the requested deployment. Hostenv would identify the failing
stage and show the original error. A change that moves the hosted
service follows the existing handoff procedure. Stage 2 must prevent
ordinary publication from bypassing it. [Stage 4](provider-service-handoff.md#publish-the-plan-and-hand-over-deployments)
adds transfer of the saved generation and selection by the new owner.

### Updating projects without deploying

Hostenv would try the requested project updates one at a time. A rejected
project would keep its previous configuration and application revisions.
If the combined plan passes the checks below, Hostenv would save the
updated locks and publish the accepted changes together. It would list
the accepted and rejected projects and return an error status if any
were rejected. The operator could deploy the accepted result or retry
the rejected projects by name. A dry run would show the same comparison
without saving it.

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

The comparison for server removals uses the selected generation.
Before the first publication, use the publishing installation's last
accepted `generated/plan.json`. Capture it before applying an incoming
revision, even if the worker prepares the candidate in a different
checkout. Comparing the candidate with itself would hide removals.
Where a deployment was partial or is still outstanding, also check the last
confirmed placement and any unfinished work on that server. Hostenv
would reject a plan that removes a server with environments still
assigned to it in that previous plan. A removed server must have been
marked for retirement, its Hostenv accounts and runtime files must have
been cleared, and pending moves and Hostenv DNS records must no longer
refer to it. An unsafe removal or an error gathering the required evidence
would stop publication.

If there is no previous plan to restore, Hostenv would use its existing DNS
check for hostnames in the proposed plan. A failed lookup or a Hostenv
record pointing to a server outside the proposed inventory would stop
publication. For an existing provider, this check would be part of the
[recovery review](#an-existing-provider-recovering-after-loss-of-the-local-store).
If a selected generation is unreadable, stop and identify what must
be restored. A failed read cannot establish that this is a new provider.

### Saving the plan and handling an interruption

The publishing checkout's lock would cover reading reservations,
allocating IDs and publishing the result. For a proposal saved earlier,
Hostenv would repeat the checks under the lock. Before replacing files,
it would check that the reservations and locks still match the versions
it read. If accepting a saved generation would overwrite a later edit,
stop and show the difference.

Save `state.json` first, then the provider's lock files, replacing each
file as a unit. Record which writes have completed. Where publication
requires a Git push, confirm the intended revision on the remote branch.
Switch the profile only after those steps succeed. Record the generation
selected for the request before releasing the lock. If publication fails,
report the failed stage, completed writes and current selection. Deployment
must stop even if an earlier generation remains usable.

After an interruption, compare the latest reservations and locks with
the copies in the selected generation and the inputs to the interrupted
run. For a first publication use the records from initialisation or
recovery. Carry forward reservations already saved, identify any changes
to project revisions for review and validate the next candidate before
switching the profile. If a Git push was interrupted, check the remote
branch for the intended commit before repeating it. If the profile
switch succeeded but the request record is incomplete, use the saved
publication steps and current selection to recover the result. A later
publication must never be overwritten during recovery. Confirm activation
and verification separately.

### Records kept for recovery

When a plan adds reservations, the provider needs a copy of the updated
`state.json` and dependency locks away from the planning machine. Hostenv
should run any configured backup as part of publication, before new
accounts go live. A hosted service can commit and push the files to the
provider repository. A local operator can use a separate backup location
or publish them through the usual Git workflow. If a configured backup
fails, identify the missing records and withhold activation of new
accounts until the backup succeeds.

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

Record the request, source, scope and chosen generation before activation.
For each server and profile, record activation and verification separately.
Keep its previous confirmed result until activation and all required
checks succeed. An interruption can leave the outcome uncertain. Check
the installed profile and outstanding verification before deciding which
steps to repeat. Publishing a generation alone leaves these results
unchanged.

Nix keeps a published generation in the store while its profile link
is retained. The deployment's own reference, called a *garbage collection
root*, would keep its generation available until the run finishes, even
if the provider prunes the corresponding profile link.
[Nix garbage collection roots](https://nix.dev/manual/nix/2.28/package-management/garbage-collector-roots)

### Retrying automatic deployments

The worker keeps the original delivery and the change it requested.
When it schedules a retry, `hostenv-provider-core` selects the current
accepted generation and checks which servers and environments still
need that change. It recalculates targets if placement or dependencies
have changed and retains fleet scope for a fleet deployment. If the
current plan no longer accounts for the requested change, or if a retry
would exceed the authorised scope, Hostenv keeps the delivery pending
and explains what needs review. A request for an exact reviewed
generation stays bound to that generation.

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
root of the publishing checkout. If both files exist, reconcile them
before the first allocation, even if one contains only `{}`. Preserve
retired accounts and hostnames as well as active ones. Keep application
revisions from the native deployment lock or the Tack lock, as appropriate.
The existing plan, where available, is the starting point for comparison.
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

Assess stage 2 through the library, using the existing CLI and hosted
worker where available. Include the starting plan, selected
store path, reservation and lock changes, affected servers and recorded
outcomes in the [stage assessment](README.md#assessing-a-stage).
The [stage 3 checks](provider-operation.md#stage-3-acceptance-criteria)
cover the command syntax. The [stage 4 checks](provider-service-handoff.md#stage-4-acceptance-criteria)
cover retries across a transfer of responsibility.

### Initialisation and upgrades

- **2.01** Start with no provider records. Only explicit initialisation
  of a new fleet creates empty reservations. Remove the root `state.json`
  after publishing a generation. Planning stops for recovery without
  writing an empty file, even if an old snapshot is available.
- **2.02** Upgrade with only the legacy reservation file, then with
  only the root file. Include active and retired accounts. The tracked
  root file and the first generation preserve their UIDs and hostnames.
  The upgrade keeps the locked application revisions.
- **2.03** Supply both files with different, compatible reservations.
  The first allocation honours their union. Repeat with an empty root
  file and a retired UID in the legacy file. The UID stays reserved.
  Introduce conflicting UID and hostname ownership separately. Each
  conflict names both claims and prevents publication or replacement
  of either file.
- **2.04** On the first hosted publication, give the worker a candidate
  that omits a server with an assigned environment in the publishing
  checkout's previous plan. Publication fails even when the candidate
  already contains a generated plan. Repeat with a selected generation
  and a newer checkout. The selected plan remains the basis for comparison.
- **2.05** Attempt removal with a missing retirement declaration, a
  remaining account or runtime file, a pending move, an unfinished
  deployment or a DNS record pointing at the server. Each blocks removal.
  Repeat with no previous plan during recovery. An unexpected DNS
  destination or failed lookup stops publication. A clean, verified
  retirement can proceed.

### Preparing and accepting a plan

- **2.06** Change a native provider input and leave an unrelated
  application locked. Evaluate that input through both the root and
  generated flakes in the candidate. Both see the new revision and
  the unrelated application keeps its old revision.
- **2.07** Start with a selected native generation. Fetch a migration
  to Tack that already removed the native deployment lock. Publication
  uses the Tack revisions without restoring the obsolete lock or trying
  to stage its deletion twice. The previous generation still evaluates.
- **2.08** Update two projects, one with an activation package that
  fails to evaluate. Publish only the accepted change, retain both pins
  for the rejected project, report the rejection and return an error.
  No deployment starts. If validation of the combined plan fails, for
  example on invalid health check settings, neither change is published.
- **2.09** Register a project with an existing generation selected.
  After Git confirms publication, the library selects the generation
  containing the project before completing the request. No target's
  deployment result changes. Process an unrelated project update next.
  It must recognise the registration as part of the accepted plan.
- **2.10** Restore an earlier generation but leave a proposed move and
  a changed revision in the checkout. Both a dry run and a saved review
  show the old and new placements and revisions even when no file needs
  rewriting. A dry run leaves all provider records unchanged.
- **2.11** Save a proposal, restart and accept it. Only acceptance
  selects the exact saved inputs and commits the proposed reservations.
  Repeat after changing the selected generation, reservations or reviewed
  branch. Each stale review stops with the reason and preserves later work.

### Publication and interruption

- **2.12** Start two publications that would allocate the same free UID.
  Only one can allocate and publish at a time. The second reads the
  latest reservations or stops for a fresh comparison. An intervening
  edit to a lock or reservation file survives.
- **2.13** Interrupt publication after the reservation write and after
  each lock write, including on first publication. Before the profile
  switch, the old selection or absence of one survives. A retry preserves
  written reservations, reports which locks changed and rechecks the
  candidate. No failed publication starts a deployment.
- **2.14** Lose the reply to a Git push. Check the remote revision
  before retrying. A confirmed push is recorded once, an unknown result
  remains pending and a competing revision is preserved. A notification
  of Hostenv's own publication cannot turn a registration or update into
  a deployment.
- **2.15** Publish a generation with a tracked local edit and a configured
  submodule. Change both sources and publish a newer plan while the first
  deployment runs. Evaluation, activation and verification for the first
  deployment use its original store path and saved locks throughout.
- **2.16** Select a generation for deployment, publish a newer one and
  prune the earlier one. If garbage collection removes the chosen path
  before the deployment can protect it, the deployment stops before
  changing servers or DNS. Repeat with the path protected first. It
  remains available until the deployment finishes.

### Results, retries and recovery

- **2.17** Publish without activating, then deploy to just one server.
  Only that server's result changes. Fail verification after activation,
  then repeat with an interruption before verification. After restart
  the library reports the attempted and last confirmed generations for
  each affected profile. It verifies the installed profile before
  repeating work. Unfinished work prevents retirement of that server.
- **2.18** Leave a delivery pending, publish a newer plan and restart
  the worker. The retry uses the current generation and the original
  request, including the [scope checks](provider-operation.md#stage-1a-acceptance-criteria).
  Unsafe work remains pending. Finishing the retry preserves a later push.
  An exact review cannot silently follow the newer plan.
- **2.19** Restore generation 11 after generation 12 reserved UID 10042
  and a hostname. Require confirmation, retain the latest root
  reservations and verify that a new account receives neither reservation.
  Restoration alone leaves confirmed server results unchanged. A restore
  that would move the running service stops for a handoff.
- **2.20** Fail a configured backup. Hostenv identifies the missing
  records and leaves the new accounts inactive. Retry successfully and
  restore the archive and latest reservations on a replacement machine.
  The saved settings, including uncommitted edits, and locked revisions
  still evaluate. Missing observations, conflicting accounts and
  unreachable servers prevent unreviewed recovery. Retired reservations
  absent from live servers survive the recovery.
- **2.21** Trace preparation, selection, deployment recording and
  recovery from the CLI and worker into `hostenv-provider-core`. Repeat
  the same partial deployment locally without PostgreSQL and through
  the hosted worker. Reopen each installation's records. The library
  reports equivalent plans, reservations, confirmed targets and pending
  work. Neither caller calculates those results independently.
- **2.22** Interrupt publication after the profile switch but before
  recording the selection for the request. On restart, recover the
  selected generation once, with its original reservations. The request
  still requires deployment if it called for activation. No target is
  reported as deployed on the strength of the profile switch.
