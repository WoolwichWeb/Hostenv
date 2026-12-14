# Run Hostenv locally or as a hosted provider service

A hosting provider uses Hostenv to deploy applications and manage the
servers they run on. An operator might start with a single server and a
copy of the provider configuration on a laptop. Later, several people
might share responsibility for deployments and want GitLab to trigger
them automatically.

Today the command line and the hosted service work from separate copies
of the provider repository. An operator can grant the service access to
a server from their laptop and still find the old configuration in the
service's copy. The operator then has to work out which changes have
gone live and whether the next deployment will undo them.

This proposal gives each provider one place to publish plans and run
deployments. It can be a local working copy, including one on a dedicated
automation runner, or a hosted installation of the provider service.
The same commands work in both cases. Hosting the service remains optional.

## Deploy from the command line

The provider repository describes the servers and the projects to host.
A project can have several environments, such as a live site and a test
site. A deployment plan assigns each environment to a server and a Unix
account and records the application revision to install.

With the proposed CLI, an operator who has edited the configuration can
deploy it from the directory containing the provider's `flake.nix`.

```sh
hostenv-provider deploy
```

The examples assume the provider CLI is on the command search path.
From the provider flake, the equivalent command is
`nix run .#hostenv-provider -- deploy`.

Hostenv prepares and validates the plan as part of deployment. It saves
the plan together with the exact configuration and dependency versions
used to prepare it. This read-only copy is a *generation*. Publishing a
generation selects it as the provider's current plan. Deployment applies
that generation to the requested servers and checks the result.

This replaces the separate `plan` command. Operators can choose how much
to review before deploying.

| Task | Proposed command | Result |
| --- | --- | --- |
| See what would change | `hostenv-provider deploy --dry-run` | Show the proposed changes and targets. Leave the selected plan, reservations, repository and servers untouched. |
| Save a plan for review | `hostenv-provider deploy --prepare-only` | Retain a proposed generation and print its identifier and the changes to review. |
| Apply the reviewed plan | `hostenv-provider deploy --generation 42` | Check and apply the exact saved generation. Replace `42` with the identifier from preparation or status. |
| Update project revisions | `hostenv-provider update` | Check all project updates and save the accepted revisions without deploying them. |
| Preview one project update | `hostenv-provider update --dry-run acme__website` | Show the proposed revisions and effects for the named project. Use its input name from the provider configuration. Omit `--dry-run` to save the update. |
| Check progress | `hostenv-provider status` | Show where deployments run, the source in use, saved proposals, the current generation, outstanding work and the last results. |
| Open a temporary local interface | `hostenv-provider serve` | Start a private web session for this provider and print how to open it. |

A normal deployment keeps locked revisions. Hostenv resolves newly
declared inputs and shows any changes needed to their locks. Refreshing
existing project revisions requires an explicit update or a configured
project notification. A planning failure stops deployment before any
changes to servers or DNS. The [generation proposal](provider-plan-generations.md)
covers partial project updates, publication and recovery.

### Choose what to deploy

By default a provider deployment covers all its servers. To deploy just
one, use `hostenv-provider deploy --node=node-a`, replacing `node-a` with
a name from `provider.nodeSystems`. To deploy an existing application
profile, use `hostenv-provider deploy --environment site-test`, replacing
`site-test` with the profile name shown by `status`. Add
`--expected-node node-a` to stop if the profile is assigned elsewhere.

The preview and the deployment must respect the same scope. If a change
needs a new account, a move or work on another server that the requested
scope excludes, explain what else needs to change and stop. A successful
deployment to one server leaves the results for the others intact.

### Review an exact generation

A dry run is a preview. A later ordinary deployment reads the inputs
again. For a separate approval step, `--prepare-only` saves the proposed
generation, the provider it belongs to, the starting generation and
reservations, the source revision and the requested scope. The web
interface's **Review changes** uses the same operation.

Show additions, moves, removals, affected servers and changes to locked
revisions, with the full comparison available for inspection. The
identifier should keep referring to the same proposal after a restart
or a move. `--generation` uses the saved source and scope. A later edit
in a working copy cannot enter that deployment.

The installation applying the proposal must still control this provider.
If the accepted plan, reservations or reviewed provider branch have
moved on, show what changed and offer a fresh review. If the proposal
is missing or unsafe to apply, stop. Returning to an earlier plan requires a
[deliberate restore](provider-plan-generations.md#restoring-a-previous-generation).

## Where the work runs

The CLI, web interface and deployment worker should call the same
operations for planning, updating, publishing, deploying and checking
results. Each provider has one active installation responsible for those
operations. It owns the working copy used for publication, called the
publishing checkout. It also keeps the generation history, deployment
records and reservations that prevent reassignment of account numbers
and hostnames. Operators can use other copies to edit the configuration
or preview changes against a copy of those records.

On first use, distinguish [creating a new provider](provider-plan-generations.md#creating-the-first-generation)
from connecting to an existing one. Record the provider's identity
and the authorised installation separately from the Git checkout.
For a new clone, show where the provider is managed and require the
operator to confirm the destination before sending credentials. Copying
the repository must never grant permission to publish or deploy.

### Local operation

The CLI runs the operations directly and exits when the command finishes.
A local provider can use the operator's existing repository, Nix and SSH
access without setting up PostgreSQL, GitLab sign-in, a public hostname
or a permanent web service. Store the installation's identity, locks and
history locally and keep them between invocations.
A runner that starts with a fresh checkout needs access to the same
persistent records before it can publish.

For an operator who prefers a browser, `serve` runs the same operations
temporarily with the operator's permissions. Restrict access to the
local machine, authenticate the session and protect requests that
change state. Open the local provider directly, with no GitLab connection
screen or public webhook address. Stopping the interface leaves the
provider's records in place.
Allow an active deployment to finish before shutting down. After an
interruption, report the last completed stage before offering a retry.

### Hosted operation

Once the operator transfers responsibility to the hosted service, the
CLI sends requests to it. A temporary local interface for that provider
uses the same connection. The hosted service can also receive GitLab
notifications and continue work after the operator disconnects.

The CLI should show the provider, service address, branch and revision
before applying changes. On first connection, direct the operator to
the hosted service to sign in and authorise the CLI. Check permissions
on the service for every request and renew access automatically while
the authorisation remains valid. If the operator needs to sign in again,
give them the sign-in address and retain the outstanding request.

For a hosted deployment, the service checks the configured provider
branch and uses the revision identified in the request. If the branch
has advanced since the request, show the changes before proceeding.
If a workstation contains unpublished changes or is on a different
revision, explain the difference before proceeding. Offer to review the
branch version or publish the intended changes through the provider's
normal Git workflow. Never silently discard local edits, upload the
working directory or push to a branch that can trigger a deployment.
Show the effect of a push before the operator makes it.

The CLI should display progress and return the result of the requested
operation. Give each request an identifier so that a disconnected client
can find it again with `status`. A retry after a lost response should
recover the original result or follow the running operation. If the
service is unreachable, report the last known state and how to reconnect.
The workstation remains a client.

## Keep the repository and deployment records distinct

An operator needs to know what is available, what Hostenv has accepted
and what each server has received. For example, GitLab might have a
newer revision while one server is still waiting for approval to deploy
the current generation. Show these facts separately in `status` and on
**Projects**. Include the time of the last successful check.

The [repository controls](provider-service-setup.md#check-for-provider-updates)
let an operator fetch and review changes on demand. **Update working
copy** brings the provider configuration in from GitLab and leaves the
selected generation and deployment history intact. The CLI's `update`
command refreshes project revisions. Keep the last deployed configuration
available for comparisons, including checks for moves and retired accounts.

An automatic deployment uses the same checks as a deployment requested
by an operator. A push to the provider branch covers all servers. A push
to a project repository covers the affected environments and the changes
needed to run them. If a project deployment would also apply an unrelated
provider change, hold it for review and show which change is blocking it.

For each attempt, record the generation and source, requested targets,
completed stages and verification results for the affected servers and
environments. Record partial success even when the command fails.
A matching commit alone cannot establish success because a local
generation can include edits and a deployment can cover only one server.

When a CLI request and a notification refer to the same work, use the
running operation or its confirmed result for the targets it covers.
Preserve later changes and unfinished targets. An explicit request to
redeploy remains possible. If someone has applied changes independently,
show what Hostenv can verify. For example, a successful login confirms
access. Leave the wider deployment unconfirmed unless the installed
profiles and required checks establish that the requested work completed.

## Transfer responsibility

The first deployment of the hosted service runs locally, using the
operator's existing access. The service is itself a Hostenv project.
Installing it starts [repository and SSH setup](provider-service-setup.md).
It can save notifications and prepare previews while the local installation
still controls deployments. This lets the operator deploy the service's
public key locally before the service can sign in to the servers.

Offer **Move deployments to the hosted service** on the current
installation during setup. Show the provider, destination and pending
work. The operator can authorise the transfer when deploying the key
or later through the local interface. Keep local control until the key
deployment succeeds or the destination confirms it already has access.
Hostenv should then complete the following steps.

1. Finish any active operation. Pause new publications and deployments
   and record the proposed destination so the pause survives a restart.
2. Transfer retained generations, the current selection, review records,
   latest reservations and locks, deployment history and pending work.
   Preserve any notifications the destination has already accepted.
   Keep the operator's personal credentials on their workstation.
3. Verify the destination's copy and record the transfer on the current
   installation. Only after the destination confirms that record can it
   take responsibility. Keep the former installation in client mode
   across restarts.
4. Check which requests the local deployments already fulfilled. Resume
   outstanding work as each server becomes accessible. The administrator
   can finish verifying server identities in the hosted interface.

Use the same transfer rules when changing local machines or returning
to local operation. Before removing the hosted service, stop new automatic
deployments, account for outstanding notifications and transfer control
to a machine that can finish the removal. The
[handoff proposal](provider-service-handoff.md) describes the additional
steps for moving a running service between servers.

If a transfer is interrupted, check the ownership records on both sides.
Until the outcome is known, keep deployments paused. For recovery after
loss of the active installation, the operator must first prevent it from
resuming, restore the latest records, check outstanding work against the
servers and explicitly authorise the replacement. Missing records require
[recovery of the provider's reservations](provider-plan-generations.md#an-existing-provider-recovering-after-loss-of-the-local-store).
A new checkout or a network failure alone cannot authorise a takeover.

## Implementation and acceptance tests

1. Extract the shared operations from the provider CLI and worker.
   Replace calls to the separate planning command in project updates,
   project registration, migration, deployment key previews and automatic
   deployments. Update both provider templates, command help, examples,
   recovery messages and tests when the new CLI ships.
2. Test local deployment from a fresh provider, then repeat through
   `serve`. Check that both see the same generations and history, that
   concurrent requests cannot publish conflicting reservations and that
   previewing a change leaves the provider untouched.
3. Install the hosted service from that provider. Transfer control, run
   the same commands from the workstation and compare the results with
   **Projects**. Test a disconnected client, a simultaneous push, a
   partial deployment and an unavailable service. Confirm that only the
   active installation can change servers.
4. Transfer control back, remove the hosted service and deploy locally
   again. Verify that the operator can still inspect earlier results,
   recover pending work and use the original account reservations.
