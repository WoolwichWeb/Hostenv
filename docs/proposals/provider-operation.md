# Run Hostenv locally or as a hosted provider service

A hosting provider uses Hostenv to deploy applications and manage the
servers they run on. An operator might start with a single server and a
copy of the provider configuration on a laptop. Later, several people
might share responsibility for deployments and want GitLab to trigger
them automatically.

The provider repository describes the servers and the projects to host.
A project can have several environments, such as a live site and a test
site. A deployment plan assigns each environment to a server and a Unix
account and records the application revision to install.

Today the command-line interface (CLI) and the hosted service work from
separate copies of the provider repository. An operator can grant the
service access to a server from their laptop and still find the old
configuration in the service's copy. The operator then has to work out
which changes have gone live and whether the next deployment will undo
them.

This proposal gives each provider one place to publish plans and run
deployments. It can be a local working copy, including one on a dedicated
automation runner, or a hosted installation of the provider service.
The same commands work in both cases. Hosting the service remains optional.

The [roadmap](README.md#dependencies-and-merge-order) starts by extracting
a shared Haskell library in stage 1a. Stage 2 adds saved plans and
deployment records to the library. Stage 3 introduces the commands below
for providers already managed locally or by a hosted service. Stage 4
adds the ability to [transfer responsibility](#transfer-responsibility).

## Stage 1a. Extract the shared provider library

A project update can affect one application, its entire server or several
servers. The same rules must determine what Hostenv can safely apply,
whether an operator requests the change or GitLab reports a push. Those
rules must also hold when a failed request is retried against a newer plan.

Extract the deployment operations into `hostenv-provider-core`, a library
in the [Cabal project](../../cabal.project). The `hostenv-provider-cli`
package builds the `hostenv-provider` command. The `hostenv-provider-service`
package builds the executable used by the web service and its worker.
Both executables declare a direct Cabal dependency on the library
and link it into their builds. The service calls the library for every
provider operation. It must never invoke the provider CLI, either
directly or through `nix run`.

Nix builds the production service from its Cabal package, as it does
for the CLI. The web service, worker and handoff commands all use the
compiled executable. Keep GHC and `runghc` available for development and
testing and remove the compiler from the service's runtime requirements.

### Responsibilities

An installation is a local or hosted copy of Hostenv. Only the
installation that controls the provider may publish a plan or deploy
it. The library checks that authority against the installation's records.
It compares a proposed change with the owner's accepted plan even when
the proposed configuration is in a temporary directory.

| Responsibility | `hostenv-provider-core` | Hosted service |
| --- | --- | --- |
| Requests | Check which installation may act, the requested change and its permitted scope. | Authenticate the caller or delivery, check permissions and save the request. |
| Preparation | Resolve revisions, allocate accounts, compare plans and validate the result. | Fetch the requested source and supply the current installation's records. |
| Deployment | Select profiles and servers, check service placement and retirement, apply the plan and verify the result. | Supply connection details, collect approvals and display progress. |
| Publication | Decide whether a proposal may become the accepted plan and record the outcome. | Perform Git operations with the provider's credentials and report the confirmed revision or failure. |
| Retries | Reassess the original change and its effects against the current plan and confirmed results. | Decide when to try again, preserve later deliveries and report outstanding work. |

The CLI parses command options and presents progress and results. Each
installation supplies access to its storage, credentials and external
tools. The library must work with local files, Nix and the operator's
existing access, independently of PostgreSQL, GitLab and the web service.
It can run tools such as Git, Nix and deploy-rs. The existing provider
configuration, generated files and commands remain usable in stage 1a.

### Requests and results

The library accepts typed requests and returns typed results. A request
identifies the provider, the intended change and the permitted scope.
The result distinguishes publication without activation, deployment of
specific profiles or servers, deployment of the whole fleet and a hold
for review. Include the plan used, the affected targets and the outcome
of each completed step. The worker can schedule a retry but cannot choose
different targets or turn a failure into permission to deploy more widely.

Return expected failures to the caller with the failing step, underlying
error and any work already completed. The CLI sets the exit status.
The worker records the outcome and can continue with another request.
Neither caller infers a decision from log messages, a process exit code
or an empty list of servers. Reject unreadable or unknown input before
acting on it.

A request's scope limits what the operation can do. For example, moving
an environment may require work across the fleet. An automatic request
that permits the move can cover all those servers. An operator who
requested only one server must see why that request cannot proceed.
When planning a retry, check what activating each target would actually
change, including application revisions, system settings and required
secret files. A match on server names alone cannot establish this.

### Stage 1a acceptance criteria

Use two projects with environments on the same server and a second
server available for moves. Exercise equivalent local and hosted requests
against identical starting records. Where a route has no public command,
exercise that case directly through the library. Simulate GitLab and
server connections as needed, but run the real planning and scope
decisions. Check each route against the expected result.

- **1a.01** Trace local deployment, project registration, provider and
  project pushes, service updates and retries. Identify the single
  implementation of each deployment decision in `hostenv-provider-core`.
  A worker that recalculates targets, treats a failure as permission
  to deploy the fleet or independently approves publication fails this
  check, even if the examples happen to produce identical targets.
- **1a.02** Plan, update a project, publish, deploy and verify a local
  provider through the library and through the CLI using local test
  repositories without PostgreSQL, GitLab credentials or a running
  service. Existing commands, provider settings and generated file
  layouts still work for native Nix and Tack providers.
- **1a.03** Preview the same change from a second checkout. It can read
  the supplied records but cannot allocate lasting reservations, publish
  or deploy on the owner's behalf. Missing or conflicting ownership stops
  those operations before any write to provider state or server.
- **1a.04** Change only the application code of an existing profile that
  can deploy independently. A profile request affects only that profile
  on its expected server. Change the server settings or required secret
  files and repeat. The profile request stops with the reason. A request
  permitting the required server changes selects the affected server.
- **1a.05** Move an environment between servers, then test removal.
  An authorised fleet deployment includes the work on the old server.
  A request limited to one server stops before activation or DNS changes.
  The worker cannot expand it after an error.
- **1a.06** Register a project without requesting deployment. Once the
  provider commit is confirmed, the accepted plan includes the project
  and no server has been activated. A subsequent update to another
  project starts from that plan. An unconfirmed push leaves the request
  recoverable and cannot be reported as a successful registration.
- **1a.07** Fail a server deployment for project A. On the same server,
  accept a new application revision for project B without deploying it.
  Leave B's environment settings unchanged. A retry that would activate
  B's new revision stays pending, identifies B and changes neither
  project. Repeat with B unchanged to show that an eligible retry proceeds.
- **1a.08** After a failed profile deployment, change only the system
  configuration, then repeat with only the required secret files changed.
  Each retry must reapply the checks in 1a.04 and hold the request if
  the original scope is insufficient. A retry of a fleet request retains
  fleet scope. An unrelated change cannot satisfy the original request.
- **1a.09** Ask a running service to move or remove itself. A move
  requires the existing handoff procedure. Self-removal stops and
  directs the operator to the [external procedure](../provider-service-reference.md#disable-the-service-and-keep-its-environment).
  With the worker stopped and the external installation authorised,
  disabling the service while keeping its environment succeeds. Removing
  the environment still requires the usual retirement checks.
- **1a.10** Fail plan validation. Both routes report the failing step,
  preserve the accepted plan and perform no activation or DNS changes.
  Separately, fail verification after activation. The result identifies
  completed activations and leaves failed targets unconfirmed. In both
  cases the library returns a typed failure with the underlying cause
  and leaves its caller running. The CLI exits with an error and the
  same worker process can handle the next valid request.
- **1a.11** Compare a registration, a scoped deployment and an authorised
  fleet deployment with a request held for review. Changing progress
  and error messages leaves all four outcomes and their targets intact.
  Supply a truncated plan, then a queued request with an unknown type.
  Each stops before publication or activation.
- **1a.12** Build the library and both executables from the Cabal
  project. Confirm that both executable components list
  `hostenv-provider-core` in `build-depends` and call it on the paths
  in 1a.01. The library builds and its operation tests run independently
  of either executable.
- **1a.13** Start the web service and worker from the production Nix
  package without access to GHC, `runghc` or Hostenv's Haskell sources.
  Exercise the configured handoff command too. Verify that all three
  use the compiled service binary and that a configured service package
  override still takes effect.
- **1a.14** Run a key preview, migration, project registration, provider
  push, project update, failed deployment and retry through the service
  with the provider CLI absent from its search path. Trace the commands
  it starts, including Nix applications. No route invokes
  `hostenv-provider` or parses its output. Verify the changes to the
  accepted plan and servers for each request.

Run the [CLI tests](../../packages/hostenv-provider/tests.nix) and
[service tests](../../tests/unit/hostenv-provider-service.nix) alongside
the library tests. Exercise the [production package](../../packages/hostenv-provider-service/package.nix)
used by the [service units](../../modules/features/hostenv-provider-service.nix)
and check the [package override](../../tests/integration/flake-api.nix).
For the [stage assessment](README.md#assessing-a-stage), include the
call paths for 1a.01 and the observed results for each route. A test
that supplies preselected targets to the worker can check command
execution only.

## Deploy from the command line

Stage 3 uses the [generations saved in stage 2](provider-plan-generations.md)
to give operators the same commands locally and through the hosted
service.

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
| Apply the reviewed plan | `hostenv-provider deploy --generation review-EXAMPLE` | Check and apply the exact saved generation. Replace `review-EXAMPLE` with the identifier from preparation or status. |
| Update project revisions | `hostenv-provider update` | Check all project updates and save the accepted revisions without deploying them. |
| Preview one project update | `hostenv-provider update --dry-run acme__website` | Show the proposed revisions and effects for the named project. Use its input name from the provider configuration. Omit `--dry-run` to save the update. |
| Check progress | `hostenv-provider status` | Show where deployments run, the source in use, saved proposals, the current generation, outstanding work and the last results. |
| Open a temporary local interface | `hostenv-provider serve` | Start `hostenv-provider-service` in local mode and print how to open the private session. |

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
reservations, the source revision and the requested scope. The
[repository review in stage 5](provider-service-setup.md#check-review-and-apply-changes)
uses the same operation.

Show additions, moves, removals, affected servers and changes to locked
revisions, with the full comparison available for inspection. The
identifier must keep referring to the same proposal after a restart
or a move. `--generation` uses the saved source and scope. A later edit
in a working copy cannot enter that deployment. An expired identifier
can never be reused for a different proposal.

The installation applying the proposal must control this provider.
If the accepted plan, reservations or reviewed provider branch have
moved on, show what changed and offer a fresh review. If the proposal
is missing or unsafe to apply, stop. Returning to an earlier plan requires a
[deliberate restore](provider-plan-generations.md#restoring-a-previous-generation).

## Where the work runs

One installation controls each provider. It uses `hostenv-provider-core`
to prepare, publish and apply plans. It owns the working copy used for
publication, called the publishing checkout, and keeps the provider's
generations, deployment results and reservations. Operators can use
other copies to edit the configuration or preview changes against a
copy of those records.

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

For an operator who prefers a browser, `hostenv-provider serve` starts
the packaged `hostenv-provider-service` executable in local mode for the
chosen provider. The operator sees that provider immediately, without
having to connect a GitLab account. The temporary service uses the
operator's permissions and credentials and calls the same library against
the same checkout, locks and records as an ordinary local command.
It starts no hosted worker, registers no webhook and needs no PostgreSQL
server. Starting or stopping a session leaves deployment authority with
the same installation.

Restrict the interface to the local machine. Authenticate the session
and protect requests that change state against cross-site submission.
On an orderly shutdown, stop accepting requests, let active work finish
and invalidate the session. If the process is interrupted, the next
session and `status` must show the last recorded step and any uncertain
outcome before offering a retry.

### Hosted operation

When the hosted service controls the provider, both the CLI and the
temporary browser session submit requests to it. The hosted installation
alone runs the deployment operations and records the results. The
workstation can show progress and request a retry. Losing the connection
never authorises local execution. The hosted service can also receive
GitLab notifications and continue work after the operator disconnects.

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

Stage 4 applies these rules to every change of installation. Its
[acceptance criteria](provider-service-handoff.md#stage-4-acceptance-criteria)
cover transfers involving a workstation and moves between servers.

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

1. Pause new publications and deployments. Record the pause and the
   proposed destination so both survive a restart. Let active operations
   finish before copying their results.
2. Transfer the [records required at the destination](provider-service-handoff.md#records-required-at-the-destination).
   The hosted service receives the retained history and keeps any
   notifications it has already accepted. The operator's personal
   credentials stay on their workstation.
3. Verify the destination's copy and record the transfer on the current
   installation. Only after the destination confirms that record can it
   take responsibility. Keep the former installation in client mode
   across restarts.
4. Check which requests the local deployments already fulfilled. Keep
   outstanding work and any approvals it still needs. The administrator
   can finish verifying server identities in the hosted interface.
   [Automatic resumption during setup](provider-service-setup.md#resume-each-deployment-when-its-servers-are-ready)
   follows in stage 5.

When [returning to local operation](provider-service-handoff.md#returning-to-local-operation),
the operator can leave older history behind after seeing what would
be unavailable. Before removing the hosted service, stop new automatic
deployments, account for outstanding notifications and transfer control
to a machine that can finish the removal. A [move between hosted servers](provider-service-handoff.md#save-the-proposed-generation-and-pause-deployments)
also transfers the database, credentials and full retained history.

If a transfer is interrupted, check the ownership records on both sides.
Until the outcome is known, keep deployments paused. For recovery after
loss of the active installation, the operator must first prevent it from
resuming, restore the latest records, check outstanding work against the
servers and explicitly authorise the replacement. Missing records require
[recovery of the provider's reservations](provider-plan-generations.md#an-existing-provider-recovering-after-loss-of-the-local-store).
A new checkout or a network failure alone cannot authorise a takeover.

## Stage 3 acceptance criteria

Use equivalent providers with two servers in each mode. For each
command record its exit status, revisions, selected generation, targets
and actual activations. A request that fails must return an error to
the caller, including when some work succeeded.

- **3.01** From a fresh, initialised provider, run `deploy` once. It
  prepares, validates, publishes, activates and verifies the same
  generation. Existing locked inputs stay fixed. Break the configuration
  and repeat. The error identifies the failing check and neither servers
  nor DNS change.
- **3.02** Compare `deploy --dry-run` with a subsequent deployment from
  unchanged inputs. The targets and proposed changes agree. Only the
  deployment changes provider records or servers. Edit the source between
  runs and confirm that an ordinary deployment reads it again.
- **3.03** Use `deploy --prepare-only` for one server, restart and find
  the proposal with `status`. Use `deploy --generation` with its identifier.
  The saved source and scope are used. Test an expired proposal, a changed
  base and a conflicting target option. Each stops without silently
  preparing a replacement.
- **3.04** Deploy one server with `--node` and one profile with
  `--environment`. Verify that other targets retain their previous
  results. A mismatched `--expected-node` or a change requiring wider
  scope stops before activation.
- **3.05** Preview a named project with `update --dry-run`, update it
  alone, then run `update` for all projects with one invalid revision.
  Only requested, accepted revisions change. The last command lists
  both outcomes and returns an error. None of the commands deploys.
- **3.06** Run `serve` from the packaged CLI without GitLab or PostgreSQL.
  Check that it starts the packaged service in local mode and opens
  the chosen provider. Save a review from one interface and apply it
  from the other. Both show the same selection and results. Competing
  writes cannot allocate the same UID. No hosted worker starts, no
  webhook is registered and the installation retains control.
- **3.07** Connect a workstation to a hosted provider. Confirm the
  destination before sending credentials. Let the credentials expire.
  A successful renewal needs no further sign-in. Revoke access and
  repeat. The CLI preserves the request and directs the operator to
  sign in again. Only authorised requests execute. If the service
  becomes unreachable, the workstation remains a client.
- **3.08** With unpublished edits on the workstation, request a hosted
  deployment. Repeat with a concurrent push to the provider branch.
  The operator sees the revision difference before proceeding. No local
  files are uploaded, discarded or pushed automatically.
- **3.09** Disconnect after the service accepts a deployment. Retry the
  request and inspect `status` and **Projects** after one target fails.
  Both identify the same request, generation, successful target and
  outstanding work. Reconnecting causes no duplicate activation.
- **3.10** Exercise project updates, registration, migration, deployment
  key previews and automatic deployments after removing the separate
  `plan` command. Both provider templates, help, examples and recovery
  instructions use the new commands. No service operation invokes the
  retired command.
- **3.11** Try to use the temporary interface from another machine,
  then locally without a valid session. Submit a change without the
  session's security token. Each attempt is refused and leaves records
  and servers untouched. Stop `serve` during a deployment. Orderly
  shutdown waits for the result and expires the session. Force a stop
  after activation and before verification in a second run. Both
  `status` and a new session show the interrupted attempt and the
  last confirmed result.
- **3.12** For a hosted provider, submit equivalent requests through
  the CLI and `serve`. Trace each to the hosted installation. Only the
  hosted installation publishes, activates and updates deployment
  records. Make the service unreachable and repeat. Both clients report
  the outage and leave the local selection, reservations and servers
  untouched.

Include the local and hosted results separately in the
[stage assessment](README.md#assessing-a-stage). Exercise the hosted
client against a service that already controls its provider so the checks
can run before transfers are available.
