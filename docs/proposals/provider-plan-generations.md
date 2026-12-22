# Publish Hostenv deployment plans as Nix generations

A provider's Git repository lists the servers it manages, the projects
it hosts and where each environment can run. A project might have two
environments, a live website and a copy for testing. A deployment plan
assigns each one a server, a Unix account and an application revision.

Suppose an operator reviews a plan, then edits a server module before
deploying it. If deployment reads the working copy, the server can
receive a change the operator has yet to review.

In [stage 2](README.md#2-save-deployment-plans-as-generations), Hostenv
saves the plan, source files and locked revisions together in the Nix
store. This read-only copy is a *generation*. Publishing a generation
selects it as the provider's current plan. A deployment uses the same
generation from start to finish, even if the operator edits the checkout
or publishes another plan in the meantime.

## What a generation contains

Each generation includes the provider's root `flake.nix`, server
configuration and the following records.

| File in the generation | Contents |
| --- | --- |
| `generated/plan.json` | The servers, environments, placements and application revisions to deploy. |
| `state.json` | The account names, numeric Unix user IDs (UIDs) and hostnames reserved in this plan, including new allocations and those retained after retirement. |

Hostenv saves the source Nix sees, including configured Git submodules
and local edits to tracked files. Other users of the machine can read
the Nix store, so the provider keeps sensitive settings encrypted and
supplies private keys and decrypted credentials at deployment.

In stage 2, Nix reads the deployment outputs from `generated/flake.nix`.
The other files saved with the plan depend on how the provider locks
its inputs.

- A native Nix provider uses the root `flake.lock` for project
  configuration and `generated/flake.lock` for application revisions.
- A Tack provider uses its resolver, pin declarations,
  `.tack/pins.lock.json` and the sources its declarations require.

In [stage 6](tack-deployment-entrypoint.md), new Tack generations
expose deployment outputs through the root flake. Each generation
records which flake to use so that older generations still work.

## How Hostenv selects a generation

The [publisher](provider-operation.md#where-the-work-runs) prepares
the next plan from a working copy of the provider repository, called
the *publishing checkout*. Its [Nix profile](https://nix.dev/manual/nix/2.28/package-management/profiles)
has a link for each retained generation and a link that selects the
current one. Inside `.hostenv-provider/` the links might look like this.

```text
provider-plan         -> provider-plan-12-link
provider-plan-11-link -> /nix/store/abc…-hostenv-provider
provider-plan-12-link -> /nix/store/def…-hostenv-provider
```

Nix switches the current link in one operation. With generation 12
selected, `.hostenv-provider/provider-plan/generated/plan.json` gives
its plan and `.hostenv-provider/provider-plan/state.json` gives the
reservations saved with it.

### The reservations used when planning

An environment keeps its UID when it moves to another server. After
retirement its account name, UID and hostnames stay reserved so that
Hostenv can recognise accounts and files left on a server and avoid
assigning them to someone else.

The provider keeps these reservations in a single Git-tracked file,
`state.json`, at the root of the publishing checkout. Every new plan
starts from this file, including any changes waiting to be committed.
Each generation keeps a snapshot of the reservations used to prepare it.

Before making a new allocation, Hostenv compares the root file with
the selected and newest snapshots. If a reservation is missing or belongs to
someone else, Hostenv shows both records and stops for recovery.
[Restoring an earlier configuration](#restoring-a-previous-generation)
carries all current reservations into a new generation, including
those for retired accounts.

## Preparing and publishing a plan

The CLI and the hosted worker use the [shared provider library](provider-operation.md#stage-1a-extract-the-shared-provider-library)
to prepare a generation in a temporary copy of the provider source.
For a native provider the library reads the provider lock from the
checkout and the application lock from the current generation. The
generated flake's `parent` input must resolve to the same provider
dependencies used for planning. A Tack provider uses the
[saved Tack pins](tack-deployment-entrypoint.md#preparing-and-accepting-a-plan).
When the provider changes dependency manager, Hostenv starts from the
incoming declarations and locks for that manager. It resolves new
inputs and keeps unrelated revisions locked.

A preview compares the proposed generation with the selected one.
It shows changes to placements, reservations, revisions and source
files, including changes inside submodules. It also shows which files
publication would update in the checkout. After a restore, for example,
a proposed move may already appear in the checkout. The comparison with
the selected generation still shows which environment would move.

A dry run discards the temporary copy. An operator who wants to
[review a generation before deploying](provider-operation.md#review-an-exact-generation)
can save it in the Nix store. Hostenv protects the generation from
garbage collection and records the starting inputs it needs to check
before publication. Selecting the generation protects new allocations
even if copying them to the checkout fails.

### Updating projects without deploying

Hostenv tries each requested project update in turn. It evaluates
the activation packages for that project's environments. If any of
them fail to evaluate, the project keeps its previous configuration
and application revisions. Once the combined plan passes the checks
below, Hostenv publishes the accepted changes together. It lists the
accepted and rejected projects and returns an error status if any
were rejected. The operator can retry those projects by name.

A project update leaves servers untouched. If it would move the
running provider service, Hostenv holds that change for a deployment.
When the hosted service pushes updated locks and reservations to Git,
it recognises the resulting notification as its own. A separate push
to a client project can trigger both an update and deployment to the
affected targets.

### Checks before publication

Hostenv checks the complete plan at its saved store path, including
the settings for each enabled health check. A failure at this point
stops publication for the whole plan.

Hostenv compares the proposed plan with the selected generation.
A provider can publish several plans before deploying any of them.
To decide whether a request can cover just one application or server,
Hostenv inspects the installed system and application profiles on each
affected server. The hosted service also supplies its confirmed results
and outstanding requests.

Before removal, a server must appear in the accepted plan as retiring,
with its environments moved or retired. Hostenv checks placements,
pending migrations, remaining accounts and runtime files, and DNS
records pointing to the server. It uses the latest `state.json` to
identify reserved accounts, including those added since the plan being
inspected. The hosted service also supplies accepted requests for that
server, even if the worker has yet to start them. Missing evidence or
unfinished work blocks removal.

Before removing a server and during recovery, Hostenv checks the DNS
records for active environments and the provider hostnames still
reserved for retired environments. If an active environment points to
a server outside the proposed inventory, Hostenv stops. For a retired
environment, it warns the operator and names the record and its
destination. Removal can proceed and the UID and hostname stay
reserved. A failed lookup stops the check in either case.

Moving the running provider service requires a
[handoff](provider-service-handoff.md#publish-the-plan-and-hand-over-deployments).

Until the first profile switch succeeds, each attempt checks DNS for
the proposed hostnames, even if a previous attempt wrote the plan to
the checkout. A lookup failure or an active environment pointing outside
the proposed inventory stops publication. If an existing profile or
its plan cannot be read, Hostenv reports the error and directs the
operator to [recovery](#an-existing-provider-recovering-after-loss-of-the-local-store).

### Saving the plan and handling an interruption

Hostenv locks the publishing checkout before reading `state.json`.
It holds the lock through publication unless the operator saves the
generation for review. In that case Hostenv releases the lock while
the operator inspects the changes.

When the operator accepts the plan, Hostenv takes the lock again and
compares the selected generation, provider branch and revision, locks
and root `state.json` with the inputs used for the preview. Someone
could have reset the checkout to those exact files after a later
publication reserved a UID. Hostenv therefore also checks the
reservations in the selected and newest generations. If an input has
changed or a reservation would be lost, Hostenv shows the difference
and stops.

1. Hostenv completes any configured backup and rechecks the inputs.
2. It selects the prepared generation and reads back the profile to
   check that it points to the intended store path.
3. The CLI copies the selected generation's `state.json` into the root
   of the publishing checkout. It writes the locks and generated files,
   checking for intervening edits before replacing each file atomically.
4. The CLI stages the files and verifies the result. Deployment can
   start once the checks have passed.

The hosted worker prepares provider commits in separate Git worktrees.
It confirms the push before selecting a generation. The accepted revision
already contains the reservations and locks. Before a deployment switch,
the worker records the intended store path and targets in PostgreSQL.

Suppose generation 11 is selected and an operator prepares a plan
that adds `shop-test` with UID 10042. The prepared generation already
contains the new UID. The following example shows when the allocation
becomes visible in the checkout and through the profile.

| Step | UID 10042 in the checkout | Selected generation | UID 10042 in that generation |
| --- | --- | --- | --- |
| Prepare the new plan | Absent | 11 | Absent |
| Select generation 12, then stop before copying `state.json` | Absent | 12 | Present |
| Write `state.json`, then stop during a lock update | Present | 12 | Present |
| Retry and finish publication | Present | 12 | Present |
| Restore the configuration from generation 11 | Present | 13 | Present |

Generation 13 uses generation 11's configuration and locked revisions.
It keeps UID 10042 for `shop-test`, so the next new environment gets
a different UID. Both earlier generations remain available for comparison.

### Resuming an interrupted publication

If publication fails, Hostenv reports the failed step, underlying
error, completed writes and current selection. On first publication
the profile remains absent until the switch succeeds. Any requested
deployment waits for publication to finish.

After a lost switch reply, Hostenv reads the profile to see which
generation is selected. In the example above, if generation 12 is
selected but the checkout lacks UID 10042, further planning stops for
[recovery](#an-existing-provider-recovering-after-loss-of-the-local-store).
Resetting the checkout in Git cannot make this UID available again.

An operator compares the checkout, the index and the selected generation
before retrying. A difference in a lock may be deliberate, particularly
after a restore. Hostenv does not copy the old locks back simply because
the files differ. The operator can check the next plan with `hostenv deploy --dry-run`.

If the reply to a Git push was lost, the worker checks the remote branch
before repeating the push. A competing revision requires review.

### Publishing a revision already in Git

The hosted worker can deploy from a temporary worktree at a confirmed
branch revision. It checks the reservations and locks in that revision
and saves the revision and selected generation with the request. The
service can then wait until deployment succeeds before advancing its
managed checkout.

If verification fails before that update, the operator can still
inspect the partial results. The library checks reservations against
the confirmed revision while the checkout is waiting to advance. An
unrelated reset that loses a reservation still requires review.

### Records kept for recovery

A backup of the checkout's `state.json` and dependency locks lets the
provider resume planning after losing the publishing machine. A hosted
service can commit and push those files to the provider repository.
A local operator can use the usual Git workflow or configure a separate
backup location. If a configured backup fails, Hostenv identifies the
missing records and waits for a successful backup before selecting the
generation.

To preserve the exact plan, including any uncommitted settings, the
provider can [copy the generation](https://nix.dev/manual/nix/2.28/command-ref/new-cli/nix3-copy)
to another Nix store or cache. Hostenv reports the generation and store
path at publication so the provider can record which archive belongs to
each installation. A store that runs garbage collection also needs a
root to keep the archived path available.

If a profile link breaks, Hostenv can repair it when the records identify
one store path and Nix can verify its contents. A trusted archive can
supply the missing path. If the selection is uncertain, Hostenv shows
which generations remain available and waits for the operator to confirm
a replacement. The hosted service keeps the affected requests queued.

If the newest generation is missing, an older snapshot may omit
reservations made since it was saved. Allocation and restoration stop
until Hostenv can account for those reservations. The operator can
remove a broken link to an older generation once Hostenv has checked
that no deployment needs it.

## How deployment uses a generation

The CLI or service tells `hostenv-provider-core` which generation
to deploy and [which targets the request covers](provider-core-api.md#from-a-request-to-a-decision).
The library checks the saved plan, the installed profiles and any
hosted results and outstanding requests. It uses current reservations
to identify accounts on every affected server, including those added
since the generation was prepared. If deployment requires changes
outside the requested scope, the library stops and identifies the
additional targets needed.

The first deployment of a prepared generation publishes it after the
[publication checks](#saving-the-plan-and-handling-an-interruption).
While it remains selected, the operator can deploy it to further
servers. Each deployment checks its own targets and uses the same
saved source and locked revisions.

The deployment uses its chosen store path throughout evaluation,
activation and verification. For a native provider, Nix opens the
generated flake as `path:/nix/store/…?dir=generated`. Its
parent directory contains the saved provider settings and provider
lock. A Tack provider uses the entry point recorded in the generation.

Before changing servers or DNS, Hostenv protects the path with a
[garbage collection root](https://nix.dev/manual/nix/2.28/package-management/garbage-collector-roots).
This keeps the generation available even if the operator prunes the
profile link during deployment. If the path has already been collected
or protection fails, Hostenv stops and reports the generation, path
and error. It releases temporary roots as work finishes and retains
the generations needed for pending work, comparison and recovery.

### Keeping track of deployments

A local command reports each step as it runs. If it stops after
selecting a plan but before contacting a server, the operator can
repeat it. Local [status](provider-operation.md#local-operation)
shows the selected generation and what the library can establish
from the servers. If a server is unreachable, the command identifies
the profiles it could not inspect and reports their state as unknown.

Before stopping services on a retry, the library inspects the affected
system and application profiles. If a required inspection fails, it
reports the error and leaves services running. A matching installed
profile may allow verification to resume. When a retry prepares a new
migration backup, the destination profile's activation script must run
again to restore that backup. Hostenv verifies which snapshot was
restored and runs the required health checks before retiring the
source account.

A hosted deployment can outlive the client that requested it. The
service saves each request in PostgreSQL before acknowledging it.
The [shared library](provider-core-api.md#reporting-progress) reports
the steps completed for each target. The service uses those reports
to keep the following history.

| Step | What the service saves |
| --- | --- |
| Pending | The requested change, generation when known and permitted targets, including targets awaiting a first attempt. |
| Before selection | The intended generation and the system and application profiles to deploy on each server. |
| Activating | The outcome of each profile's activation script. |
| Verifying | Which required checks ran and their results. |
| Finishing the deployment | Any outstanding DNS changes, migration acknowledgements or required clean-up. |
| Confirmed | The generation that completed all required steps for this target. |

If a health check passes and a DNS update fails, the service retains
both results and the previous confirmation. The target stays pending
until the work succeeds or the operator explicitly supersedes it.
Deploying the application alone can verify its health again. Only a
deployment that completes the outstanding server work advances the
confirmation.
Registering a project or deploying another target leaves that request
intact. Backups and [hosted moves](provider-service-handoff.md#records-required-at-the-destination)
preserve the requests, results and generations they depend on.

### Retrying automatic deployments

The worker saves the notification from GitLab and the change it
requested. Before retrying, it [checks the publisher](provider-operation.md#checking-the-publisher-before-hosted-work).
The library then uses the selected generation to work out which
servers and environments still need the change.

For example, an application deployment might fail just before the
provider service moves. The worker on the new server retries the
application update using the plan that places the service on that
server. Completing the retry leaves any later pushes in the queue.

The library checks placement and dependencies again. A fleet request
still covers the fleet. If a retry would exceed the authorised scope
or the plan no longer includes the requested change, the service
keeps the request pending and explains what needs review.

An operator can also request a [specific generation](provider-operation.md#review-an-exact-generation).
For that request the service supplies the original generation and
authorised scope on every retry.

### Restoring a previous generation

An operator can return to an earlier configuration without giving up
accounts or hostnames allocated since then. Suppose the profile selects
generation 12 and the operator asks to restore generation 11. Hostenv
prepares generation 13 from two sources.

| Source | What goes into generation 13 |
| --- | --- |
| Generation 11 | The saved source, deployment plan, locked revisions and deployment entry point. |
| Current checkout | All reservations in the root `state.json`, including uncommitted additions and retired accounts. |

Before showing differences, Hostenv checks that the retained link and
required files exist. The current reservations must preserve the claims
in both generations. If an account has lost its UID or hostname, or
another account now claims it, Hostenv reports the conflict and stops
for [recovery](#records-kept-for-recovery).

Hostenv prepares the candidate with the current root `state.json` in a
temporary directory. It evaluates the candidate from its own store path
and checks the plan, including account ownership,
retirement and any move of the running provider service. It shows the
source, placement and revision changes from generation 12 and identifies
the reservations carried forward since generation 11.

At a terminal, `restore 11` displays the changes and asks whether to select
them. Pressing Enter cancels. With `--dry-run`, or with redirected input
or output and no `--confirm`, the command only displays the changes.
For unattended use, `--confirm` accepts the changes computed in that run.

On confirmation Hostenv rechecks the selection and reservations under
the checkout lock. A change requires a fresh comparison. Hostenv selects
generation 13, reads back the profile and reports the new number and
store path. A retry after a lost reply recognises a completed switch
without adding another generation.

Restoration leaves the original generations, working files, Git index
and servers untouched. Hosted requests and results keep their original
generation references. To deploy the restored plan, the operator uses
[the identifier for generation 13](provider-operation.md#review-an-exact-generation).
An ordinary deployment prepares a plan from the working configuration.
Both commands use the current choice of [publisher](provider-operation.md#where-the-work-runs).

## Creating the first generation

### A new provider

When setting up a new fleet, the operator explicitly initialises
`state.json` with an empty JSON object (`{}`). Hostenv can then prepare
the first plan from the declared servers and project inputs before
the operator sets up deployment access. Until the first profile
switch succeeds, every retry repeats the first publication checks.

If the checkout has neither a profile nor a reservation file, Hostenv
asks the operator to initialise a new fleet or recover an existing one.
A missing `state.json` beside an existing profile requires recovery.

### An existing provider moving to generations

An existing provider needs the root `state.json` with all current and
retired reservations. The library checks the names and UIDs of accounts
in the plan against those reservations before selecting it. Missing
reservations require recovery. Conflicting claims require review.

When the publishing checkout contains an existing plan, Hostenv imports
it as the first generation. The generation includes the tracked source,
the root reservations and the application revisions from the native
deployment lock or the Tack lock. The hosted worker completes this import
before it advances the publishing checkout or applies an incoming
revision. Selecting the imported plan leaves deployment results and
outstanding requests unchanged.

### An existing provider recovering after loss of the local store

The provider restores the latest `state.json` from Git or a backup.
An archived generation can supply the provider configuration, locks
and previous plan. If the plan is missing, Hostenv uses the restored
reservations and locked inputs to prepare one in a temporary checkout.
It shows any revisions that need to be selected again.

The operator confirms the server inventory, including servers being
retired. Before contacting the fleet, Hostenv parses each environment's
server assignment and the hostnames needed for DNS checks. A missing
server or hostname stops recovery. Hostenv compares the plan and
reservations with actual accounts, UIDs, migration records and DNS.
An account the operator has marked as unmanaged cannot also supply a
Hostenv identity.

Hostenv reads the migration directory with sufficient privileges to
distinguish an empty directory from a failed listing or read. Each
record must refer to an active environment assigned to the destination
where the record was found. The source must be another server in the
inventory and the destination must have the expected account and UID.
A failed inspection, conflicting assignment or uncertain account
ownership leaves recovery on hold for review.

If observations correct a provisional UID, Hostenv prepares the plan
again with the reconciled reservations. Before confirmation it shows
the proposed server and UID for each environment alongside the observed
accounts, placements and DNS destinations. It lists the revisions
chosen for any missing locks. Retired accounts and hostnames may
have disappeared from the fleet, so an operator recovering a missing
`state.json` also needs to check backups and provider records.

Immediately before saving, Hostenv checks for intervening edits and
new files. If `state.json` was absent, Hostenv creates it exclusively
so that it cannot overwrite a backup restored during the checks.
Archive extraction preserves files added under any directory the
archive would populate. Hostenv stages only the reviewed paths.

If the profile was lost, Hostenv selects a generation containing the
reviewed plan and reservations for the next comparison. The service
keeps any earlier deployment confirmations separate. Both callers
inspect the fleet to establish what is running.

## Acceptance criteria

Assess stage 2 through the library, using the existing CLI and hosted
worker where available. Include the starting plan, selected
store path, reservation and lock changes, affected servers and recorded
outcomes in the [stage assessment](README.md#assessing-a-stage).
The [stage 3 checks](provider-operation.md#stage-3-acceptance-criteria)
cover the command syntax. The [stage 4 checks](provider-service-handoff.md#stage-4-acceptance-criteria)
cover retries across a transfer of responsibility.

| Criterion | provider-core | provider-cli | provider-service |
| --- | --- | --- | --- |
| 2.01 | Distinguish initialisation from loss of reservations. | Request initialisation explicitly. | Hold work if reservations are missing. |
| 2.02 | Import reservations and locked inputs. | Upgrade a local provider. | Import the managed provider before an update. |
| 2.03 | Compare claims and preserve retired identities. | Explain conflicts. | Hold conflicting imports. |
| 2.04 | Compare against the accepted plan. | — | Supply the existing checkout and incoming revision separately. |
| 2.05 | Check retirement against reservations and live observations. | Show any blocking condition. | Include requests still awaiting a first attempt. |
| 2.06 | Resolve native locks consistently. | Show changed inputs. | Use the same resolved inputs. |
| 2.07 | Select the correct locks after migration. | Inspect the retained plan. | Handle an incoming Tack migration. |
| 2.08 | Check individual updates and the combined plan. | Report accepted and rejected changes. | Publish the accepted changes within scope. |
| 2.09 | Select the confirmed registration. | — | Confirm the push and preserve deployment results. |
| 2.10 | Compare plans, source, reservations and revisions. | Show differences before acceptance. | Show the reviewed revision and its effects. |
| 2.11 | Save inputs and check for changes. | Choose targets for each deployment. | Keep authorisation with each request. |
| 2.12 | Lock one checkout and guard file replacements. | Report concurrent edits. | Serialise writes to the managed checkout. |
| 2.13 | Recover interrupted writes without losing allocations. | Show completed writes and remaining steps. | Keep the accepted request recoverable. |
| 2.14 | Reconcile a push with the observed revision. | — | Check the remote branch and recognise own commits. |
| 2.15 | Save and use the exact source tree. | Include edits and submodule contents. | Pin the source of a running request. |
| 2.16 | Protect the store path through deployment. | Report a missing generation. | Retain paths required by pending work. |
| 2.17 | Inspect profiles and complete verification and migration. | Report live observations and failures. | Save attempts, confirmations and unfinished work. |
| 2.18 | Reassess the request against the plan. | — | Preserve deliveries, targets and later pushes. |
| 2.19 | Build a generation from earlier inputs and current reservations. | Show the comparison and report the new generation. | Preserve requests and history and require handoff for a move. |
| 2.20 | Reconcile a backup with fleet observations. | Present and confirm the recovery. | Hold work while records are incomplete. |
| 2.21 | Apply the same rules to equivalent inputs. | Show current results without a database. | Reopen partial results against the confirmed revision. |
| 2.22 | Check retirement against supplied pending targets. | — | Keep accepted requests until resolved. |

### Initialisation and upgrades

- **2.01** Start with no provider records. Only explicit initialisation
  of a new fleet creates empty reservations. Remove the root `state.json`
  after publishing a generation. Planning stops for recovery without
  writing an empty file, even if an old snapshot is available.
- **2.02** Start from an existing provider with the root `state.json`
  and a plan. Include active and retired accounts. Adoption and the first
  hosted deployment preserve their UIDs and hostnames and the locked
  application revisions. Trace the next allocation and check that the
  root file is the only writable source of reservations. Neither the
  checkout nor the generation needs another copy under `generated/`.
- **2.03** Leave an account out of the reservations or omit its name or
  UID from the plan. Adoption must stop before selecting a generation.
  Test conflicting claims to a UID and hostname separately. Each error
  identifies the affected accounts and leaves the reservations intact.
  Change the root file during adoption. Retry and check that the first
  generation includes the new reservation and all retained claims.
- **2.04** On the first hosted publication, give the worker a candidate
  that omits a server with an assigned environment in the publishing
  checkout's previous plan. Publication fails even when the candidate
  already contains a generated plan. Repeat with a selected generation
  and a newer checkout. The selected plan remains the basis for comparison.
- **2.05** Attempt removal with a missing retirement declaration, a
  remaining account or runtime file, a pending move, an unfinished
  deployment or an active environment's DNS record pointing at the
  server. Each blocks removal. A clean, verified retirement can proceed.

  Retire an environment and keep its provider hostname in `state.json`.
  Once the environment has disappeared from both plans, leave its DNS
  record pointing at the departing server. Hostenv must warn the operator,
  show the hostname and destination and allow removal. The UID and
  hostname stay reserved. Remove the record and check that the warning
  disappears. Repeat the DNS checks during recovery without a previous
  plan. An active environment pointing outside the inventory or a failed
  lookup stops publication.

  Interrupt a new provider's first publication before Hostenv selects
  the generation. Make a DNS lookup fail on retry. Hostenv must repeat
  the first publication checks and leave the profile unselected.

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
  a changed revision in the checkout. A dry run and a generation prepared
  for review both show the old and new placements and revisions even
  when no file needs rewriting. Change only a server module, then only
  a submodule. Each comparison identifies the changed source. A dry
  run leaves all provider records unchanged.
- **2.11** Prepare a generation for review and restart. Its `state.json`
  includes the proposed allocations. The checkout and selected generation
  still have their original reservations. Use the library to deploy
  that generation to one server and then a second. Both requests use
  the prepared generation's store path and the profile selects it once.
  Repeat with a change to the selection, a lock, the provider branch
  or the checkout's `state.json` before first publication. Each change
  stops publication and Hostenv reports the difference. Include an
  unrelated reservation added since preparation and check that it
  survives the failed attempt. Repeat after a later publication writes
  a new reservation and a Git reset restores the original checkout
  files. The saved generation cannot overwrite that reservation.

### Publication and interruption

- **2.12** Start two publications in one checkout that would allocate
  the same free UID. Only one can allocate and publish at a time.
  The second reads the latest reservations or stops for a fresh
  comparison. An intervening edit to a lock or reservation file survives.
- **2.13** Stop before selection, immediately after it, after copying
  `state.json` and after each lock write. Before the switch, the previous
  selection and checkout remain intact. After the switch, the selected
  generation protects the new UID even if the checkout lacks it. In that
  case planning stops for recovery. Reset the checkout during a retry,
  then plan for another account. Hostenv identifies the missing
  reservation before allocating its UID or hostname. No failed
  publication starts a deployment.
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

- **2.17** Publish without activating and then deploy one server.
  Simulate a verification failure after activation. In a separate run,
  interrupt deployment just before verification. Run a new local command
  and check that it inspects the installed profiles. In hosted mode,
  retrieve the attempted and previously confirmed generations.

  Prevent inspection of a system profile, then an application profile.
  Neither failure may stop services or activate the system. Prepare a
  fresh migration backup on retry and confirm that activation consumes
  it before source clean-up.

  After verification succeeds, simulate a DNS failure, then a failed
  migration acknowledgement in a separate run. Both callers report
  which checks passed and which step failed. The service keeps the
  target pending and its previous confirmation intact.
- **2.18** Leave a delivery pending, publish a newer plan and restart
  the worker. The retry uses the current generation and the original
  request, including the [scope checks](provider-operation.md#stage-1a-acceptance-criteria).
  Unsafe work remains pending. Finishing the retry preserves a later push.
  When retrying a request for a specific generation, the service
  supplies the same generation and permitted scope.
- **2.19** After generation 12 reserves UID 10042 and a hostname, add
  an uncommitted reservation for a retired account. Preview a restore
  of generation 11 with `restore 11 --dry-run`. Check that previewing
  or pressing Enter at the `restore 11` prompt leaves 12 selected.
  Run `restore 11` again and accept the changes shown in that command.
  Repeat separately with `--confirm` and check that it uses the current
  reservations even when they have changed since a preview. The profile
  selects generation 13 with generation 11's source, plan, entry point
  and locked revisions. Its reservation snapshot matches the current root
  `state.json`. Check that both earlier generations, the checkout, Git
  index, servers and hosted requests and results are unchanged. Lose
  the switch reply and retry. The profile still selects 13.

  Deploy generation 13 with an unrelated account using UID 10042 on a
  retained server. The conflict stops activation. A subsequent plan
  cannot reuse either reservation. In separate runs lose an earlier
  reservation, change `state.json` during review or attempt to remove a
  server with a newer retired account. Each stops restoration before
  selection. A move of the running service requires a handoff. A pruned
  generation is reported missing before comparison.
- **2.20** Make the configured backup destination unavailable and
  check that new accounts remain inactive. Restore access and retry.
  Recover the archive on a replacement machine and evaluate its
  tracked edits and locked revisions. Repeat with only a backup of the
  root `state.json` and a missing plan. Retired reservations must survive.
  If server observations correct a UID, check that the preview, saved
  plan and `state.json` all show the corrected value. Show each proposed
  placement alongside the observed DNS destination and list any newly
  resolved revisions before confirmation. Point a hostname at another
  server in the inventory. The preview must show the new destination
  and the unchanged placement. Remove the CNAME record and check that
  the preview reports its absence.

  The next publication uses the recovered plan. A reset that loses a known
  allocation stops planning before another UID is allocated.

  In separate runs omit a server or hostname, declare a required account
  unmanaged, interrupt an inspection and supply a contradictory migration
  record. Check that invalid plans stop before remote inspection and
  that each failure leaves the records untouched. During recovery, add
  a source file, a file under an archived directory and a new `state.json`
  in turn. Preserve their contents and the Git index. Lose the profile
  switch reply during archive recovery and reopen the provider. Verify
  the selection without repeating extraction.

  Break the newest generation link while an older plan is selected.
  Allocation must stop until Hostenv can account for the latest
  reservations. Test repair from a trusted archive and check that the
  path survives garbage collection. Without the archive, the CLI shows
  the remaining generations and the service keeps affected work pending.

- **2.21** Trace preparation, selection, deployment and recovery from
  both callers into `hostenv-provider-core`. Repeat a partial deployment
  locally without PostgreSQL and through the worker. Given the same
  inputs and observations, compare plans, reservations, targets, remote
  actions and reported outcomes. In a hosted run add a reservation on
  the branch, fail verification before the managed checkout advances
  and restart. Retrieve the partial results and confirmed revision.
  Distinguish the pending checkout update from a separate reset that
  loses the allocation.
- **2.22** Interrupt a hosted deployment after the profile switch and
  before the first activation. On restart the service finds the original
  request, selected generation and all pending targets. Publish a plan
  without deploying, then deploy a different target. The original work
  remains outstanding and prevents removal of its server until completed
  or explicitly superseded. In a separate local run, interrupt the
  command at the same point. The operator can repeat it without
  recovering an earlier request.
