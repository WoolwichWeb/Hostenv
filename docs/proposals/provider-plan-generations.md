# Publish Hostenv deployment plans as Nix generations

Hostenv helps a hosting provider run client projects on NixOS servers. A
project might have a live website and a separate copy for testing. Hostenv
calls each copy an *environment*. The provider's Git repository lists the
servers it manages, the projects it hosts and the rules for placing
environments on those servers.

Hostenv's `plan` command works out what should be deployed. It assigns each
environment a server and a Unix account and records the versions of the
software to deploy. The `deploy` command applies the plan to the servers.
Nix reads configuration from files called `flake.nix`. A lock file called
`flake.lock` records the exact versions of the inputs to that configuration.

Today, `plan` writes several files under `generated/`. If the run stops
between writes, deployment can use new environment settings with old
application revisions. Deployment also reads the provider's working
checkout. For example, if a provider enables a service in a server's
configuration after planning, deploying the earlier plan can install that
service. This proposal saves each complete plan in the Nix store, where
Nix keeps read-only copies, and ties each deployment to one saved plan.

## What a generation would contain

A *generation* would contain the provider's `flake.nix`, server configuration
and two lock files. The provider lock at the root, `flake.lock`, selects the
project configuration used during planning. A single project configuration
can define several environments. The deployment lock,
`generated/flake.lock`, selects the application revision for each of those
environments, so production and testing can run different revisions.

| File under `generated/` | Purpose |
| --- | --- |
| `plan.json` | The planned servers and environments, including each environment's assigned server and Unix account. |
| `state.json` | Account names, numeric Unix user IDs (UIDs) and hostname reservations at the time of planning, including reservations for retired environments. |
| `flake.nix` | The Nix configuration used to build the server and environment packages for deployment. |
| `flake.lock` | The application revisions and other inputs used to build the deployment packages. |

The saved provider source would include the files Nix sees in the checkout,
including configured Git submodules and local edits to tracked settings.
Encrypted configuration can be included with those files. Deployment
would obtain private keys and decrypted credentials separately because
the Nix store is readable by other users of the machine.

## Where a generation would be published

Each provider would designate one checkout for publishing plans. Its
Nix profile would live at `.hostenv-provider/provider-plan`, outside the
files tracked by Git. The Unix account running Hostenv would own that
profile, the planning lock and the writable reservation file. Other
checkouts could be used for edits and previews against copies of the
publishing checkout's records. When publication moves to another checkout
or machine, the provider would transfer the latest reservations, provider
lock and selected generation before making that checkout the publisher.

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
using an older application revision.

## Preparing and publishing a plan

Hostenv would make a temporary writable copy of the provider source. It
would start from the provider lock in the checkout and the deployment lock
from the current generation. A preview with `plan --dry-run` would show
changes to the plan, locks and reservations while the current generation
stays selected.

With `plan --update-projects`, Hostenv would try project updates one at a
time. Rejected projects would keep their previous configuration and
application pins. If the combined plan passes the checks below, Hostenv
would publish the accepted updates together and report any rejections.
The command would return an error status if a project was rejected, so
a script that requires successful planning would stop before deploying.

### Checks before publication

For each project update, Hostenv would evaluate the activation packages
for that project's environments. A package that fails to evaluate would
reject that project's update. Before publication, Hostenv would check the
combined plan at its saved store path and reject it if any enabled health
check settings were invalid.

The comparison for server removals would use the plan in the current
generation, or the old `generated/plan.json` during an upgrade. Hostenv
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

The publishing checkout's lock would cover reading reservations, allocating
IDs and publishing the result. Before saving checkout files, Hostenv would
verify that `state.json` and `flake.lock` still match the versions it read
at the start. It would save `state.json` first, then `flake.lock`, replacing
each file as a unit. The profile would switch after both writes had
succeeded.

An interruption between the two writes can leave new reservations in
`state.json` while `flake.lock` still contains the revisions that were
there before the run. An interruption after the second write can leave
both checkout files ahead of the selected generation. If a write or the
profile switch returns an error, Hostenv would report the error, the
failed stage, which writes had succeeded and which generation is current.

After an abrupt interruption, recovery would compare checkout
`state.json` with the selected generation's `generated/state.json` and
checkout `flake.lock` with the selected generation's root `flake.lock`.
These comparisons show the inputs available for the next plan, including
edits that may predate the failed run. If this was the first publication,
the corresponding comparison is with the files used to initialise or
restore the checkout. The provider could review which project revisions
to use for the retry. Hostenv would carry forward any reservations already
saved and validate the next candidate before switching the profile.

### Records kept for recovery

After planning adds reservations, the provider would back up the updated
`state.json` and provider lock away from the planning machine, for example
by committing and pushing both files to its Git repository. Saving that
copy before deployment means the reservation record can be restored if
the machine is lost after the new accounts go live.

To preserve a particular plan, the provider could use `nix copy` to
archive the selected generation's store path in a separate Nix store or
cache. The archive includes both locks and the exact provider settings
Nix saw, including relevant uncommitted edits. Hostenv would report the
generation and store path when it publishes a plan. The backup would
record that path and the provider it belongs to. A copy held in another
garbage-collected Nix store would need a root there too. [Copying paths between Nix stores](https://nix.dev/manual/nix/2.28/command-ref/new-cli/nix3-copy)

## How deployment would use a generation

At the start of `deploy`, Hostenv would resolve the profile to one store
path and protect it from garbage collection before any changes to servers
or DNS. If the generation is pruned between selection and protection, or
protection fails for another reason, Hostenv would stop and report the
selected generation, its path and the error. A retry would select the
then-current generation. An archived generation could also be restored.

During the run, Hostenv would report and use the selected store path
throughout. It would open the generated flake as
`path:/nix/store/…?dir=generated`. The generated flake reads its parent
directory for provider settings and the provider lock. That parent stays
inside the generation alongside the generated files and their deployment
lock. A newer plan can become current while the deployment continues
using the generation it selected.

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
If the current plan cannot account for the requested change, Hostenv
would keep the delivery pending and ask the operator to review it.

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
root of the publishing checkout and use `generated/flake.lock` to
preserve application revisions. The old plan, where available, would be
the starting point for comparison. The provider could preview the result
and keep the old files during the switch to the first generation.

### An existing provider recovering after loss of the local store

The provider would restore the latest `state.json` from Git or its
backup. An archived generation could supply the provider configuration,
both lock files and the previous plan. With just the provider repository
and its state file, Hostenv would prepare a new deployment lock, and the
provider could review the application revisions it selects.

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

- After a handoff, a retry of an older deployment selects the current
  generation and updates its targets without moving the service back.
- A pending delivery survives publication, a handoff and a worker restart
  until its change succeeds or is explicitly superseded. A newer delivery
  remains queued when the earlier one finishes.
- Restoring an older generation requires operator confirmation and a
  successful placement check. An intentional move back can proceed
  through a new handoff.
- A generation uses its saved settings and both locks even when the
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
  accepted update, keeps the rejected project's pins and returns an error.
- A deployment whose selected generation is pruned before protection
  stops before changing servers or DNS. Once protected, its generation
  remains available through the end of deployment, even after pruning.
- A first plan uses empty reservations only after explicit initialisation.
  An upgrade imports existing UIDs, hostnames and application pins.
- A replacement machine can restore archived provider settings and both
  locks, including settings that were never committed. Recovery preserves
  retired reservations from the saved state and flags unresolved accounts
  and missing observations before accepting recovered state.
