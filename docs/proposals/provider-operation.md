# Run Hostenv locally or as a hosted provider service

A provider repository describes the servers and the projects they
host. Each project can have several environments, such as a live site
and a test site. A deployment plan assigns each environment to a
server and a Unix account and records the revision to install.

An operator can deploy that plan from a workstation or ask the hosted
service to do it. The two can have different copies of the repository.
For example, an operator might deploy a new SSH key from a laptop
while the hosted service still has the old configuration. The next
automatic deployment could remove the key.

To see what a deployment would change, the operator needs to know
[where it will run](#where-the-work-runs), which revision it will use
and what is already installed. The command-line interface (CLI) and
the hosted service share the library that answers those questions.

The [roadmap](README.md#dependencies-and-merge-order) begins with the
library in stage 1a. Stage 2 saves plans as generations. [Stage 2a](provider-core-api.md)
gives both callers the same way to request work and follow its progress.
Stage 3 introduces the [commands](#deploy-from-the-command-line), the
choice of publisher and the [protocol shared by both clients](#how-clients-communicate-with-hostenv).
Stage 3a completes the [web interface](provider-ui.md). Stage 4 covers
[moving the hosted service](provider-service-handoff.md).

## Stage 1a. Extract the shared provider library

A project update can affect one application, its entire server or several
servers. The same rules must determine what Hostenv can safely apply,
whether an operator requests the change or GitLab reports a push. Those
rules must also hold when a failed request is retried against a newer plan.

Extract the deployment operations into `hostenv-provider-core`, a library
in the [Cabal project](../../cabal.project). The `hostenv-provider-cli`
package builds the `hostenv-provider` command. The `hostenv-provider-service`
package builds the executable used by the web service and its worker.
Both executables declare a direct Cabal dependency on the library.
Calling it directly lets the service run every provider operation
without installing the CLI or invoking it through `nix run`.

Nix builds the production service from its Cabal package, as it does
for the CLI. The web service, worker and handoff commands all use the
compiled executable. Keep GHC and `runghc` available for development and
testing and remove the compiler from the service's runtime requirements.

### Responsibilities

The CLI parses options and presents progress and results. The service
checks permissions, saves requests and schedules work. The library
decides what the requested change requires, even when the caller
prepares it in a temporary worktree. It compares the proposed plan
with the accepted plan and checks the effects on the servers.

The library can use Git, Nix, SSH and deploy-rs with the operator's
existing access. Local operations work independently of PostgreSQL,
GitLab and the web service. The existing provider configuration,
generated files and commands remain usable in stage 1a.

### Requests and results

A request identifies the provider, the intended change and the
permitted scope. For example, moving an environment can require work
on two servers. If the operator asked to deploy to just one of them,
the library explains why the move needs wider permission.

The library returns a `Report`. Its `Outcome` distinguishes publication,
deployment and a request held for review. For a deployment, `Targets`
identifies the profile, servers or fleet involved. `Progress` records
the plan and the steps completed. Expected failures include the
failing step and the underlying error. Both callers can act on these
values independently of the wording of a log message. An unreadable
plan or an unknown request stops the operation before any changes.

The CLI reports the result and sets the exit status. The worker saves
the result and can continue with another request. On retry the library
checks what each activation would change, including application
revisions, system settings and required secret files. Even on the same
servers, an unrelated change may now fall outside the original scope.

[Stage 2a](provider-core-api.md#reporting-progress) extends this
interface so that each caller can handle a result as soon as it is
available, even if the operation stops before the final report.

### Stage 1a acceptance criteria

Use two projects with environments on the same server and a second
server available for moves. Exercise equivalent local and hosted requests
against identical starting records. Where a route has no public command,
exercise that case directly through the library. Simulate GitLab and
server connections as needed, but run the real planning and scope
decisions. Check each route against the expected result.

| Criterion | provider-core | provider-cli | provider-service |
| --- | --- | --- | --- |
| 1a.01 | Make scope, placement and publication decisions. | Submit the local change. | Submit registrations, pushes and retries. |
| 1a.02 | Plan, update, publish, deploy and verify. | Run locally with existing tools. | — |
| 1a.03 | Keep previews read-only. | Preview from a separate checkout. | Provide the comparison plan for a hosted preview. |
| 1a.04 | Check application, system and secret changes. | Request a profile or server. | Apply the same limits to queued work. |
| 1a.05 | Include the source of a move or removal. | Explain insufficient scope. | Retain the limit on retry. |
| 1a.06 | Check publication without activation. | — | Confirm the Git push and complete registration. |
| 1a.07 | Detect changes to unrelated projects. | — | Hold or resume the original request. |
| 1a.08 | Reassess profile and fleet scope. | Check each new command. | Keep retries within their authorised scope. |
| 1a.09 | Check service placement and retirement. | Disable the service locally. | Coordinate moves and refuse self-removal. |
| 1a.10 | Return failures and completed work. | Report the cause and exit status. | Save the result and continue processing. |
| 1a.11 | Return typed decisions and reject malformed plans. | Use the decision directly. | Reject unknown requests and use typed decisions. |
| 1a.12 | Build and test independently. | Link directly to the library. | Link directly to the library. |
| 1a.13 | — | — | Package the web service, worker and handoff commands. |
| 1a.14 | Provide the operations used by the worker. | — | Exercise them without the CLI or compiler. |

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
- **1a.03** Preview the same change from a second checkout and a
  temporary service worktree. Use a change that proposes a new UID.
  Both previews show the proposed allocation and leave reservations,
  the accepted plan and the servers unchanged.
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
- **1a.07** Simulate a failed server deployment for project A. On the
  same server, accept a new revision of project B without deploying it.
  Leave B's environment settings unchanged. A retry that would activate
  B's new revision stays pending, identifies B and changes neither
  project. Repeat with B unchanged to show that an eligible retry proceeds.
- **1a.08** After a failed profile deployment, change only the system
  configuration, then repeat with only the required secret files changed.
  Each retry must reapply the checks in 1a.04 and hold the request if
  the original scope is insufficient. A retry of a fleet request retains
  fleet scope. An unrelated change cannot satisfy the original request.
- **1a.09** Ask a running service to move or remove itself. A move
  requires the existing handoff procedure. The service refuses to
  remove itself and explains how to [disable it locally](../provider-service-reference.md#disable-the-service-and-keep-its-environment).
  With the worker stopped, an operator using local deployment can
  disable the service while keeping its environment. Removing
  the environment still requires the usual retirement checks.
- **1a.10** Supply a plan that fails validation. Both routes report
  the failing step, preserve the accepted plan and perform no activation
  or DNS changes. Next, let activation succeed and make a health check
  fail. The result identifies completed activations and leaves failed
  targets unconfirmed. In both cases the library returns a typed
  failure with the underlying cause and leaves its caller running.
  The CLI exits with an error and the same worker process can handle
  the next valid request.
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

Run the [CLI tests](../../packages/hostenv-provider/test/default.nix) and
[service tests](../../tests/unit/hostenv-provider-service.nix) alongside
the library tests. Exercise the [production package](../../packages/hostenv-provider-service/package.nix)
used by the [service units](../../modules/features/hostenv-provider-service.nix)
and check the [package override](../../tests/integration/flake-api.nix).
Include the call paths for 1a.01 and the observed results for each
route in the [stage assessment](README.md#assessing-a-stage). To check
how the library selects targets, start with the original request.
Supplying preselected targets tests only the worker's execution.

The [original assessment](provider-operation-assessment.md) tested
installation identities under 1a.03. The revised check covers preview
isolation. [Stage 2a](provider-core-api.md#stage-2a-acceptance-criteria)
tests deployments from independent checkouts.

## Deploy from the command line

Stage 3 gives operators the same commands locally and through the
hosted service. With the proposed CLI, an operator can deploy from
the directory containing the provider's `flake.nix`.

```sh
hostenv-provider deploy
```

These examples assume `hostenv-provider` is on the command search
path. The equivalent command using the provider flake is
`nix run .#hostenv-provider -- deploy`.

Hostenv prepares and validates the plan as part of deployment. It saves
the plan together with the exact configuration and dependency versions
used to prepare it. This read-only copy is a
[generation](provider-plan-generations.md). Publishing it selects the
provider's current plan. Deployment applies that plan to the requested
servers and checks the result.

This replaces the separate `plan` command. Operators can choose how much
to review before deploying.

| Task | Proposed command | Result |
| --- | --- | --- |
| See what would change | `hostenv-provider deploy --dry-run` | Show the proposed changes and targets. Leave the selected plan, reservations, repository and servers untouched. |
| Prepare a generation for review | `hostenv-provider deploy --prepare-only` | Save the complete plan and its inputs. Show the proposed changes and the generation identifier. |
| Deploy a saved generation to one server | `hostenv-provider deploy --generation ID --node node-a` | Use the identifier from preparation or `status` and a server name from the saved plan. |
| Update project revisions | `hostenv-provider update` | Check all project updates and save the accepted revisions without deploying them. |
| Preview one project update | `hostenv-provider update --dry-run acme__website` | Show the proposed revisions and effects for the named project. Use its input name from the provider configuration. Omit `--dry-run` to save the update. |
| Check progress | `hostenv-provider status` | Show the publisher, prepared and selected generations and installed profiles. For hosted deployments, include pending requests and previous results. |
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

Hostenv checks whether the requested deployment can be carried out
on the chosen targets. For example, moving an environment may also
require work on its previous server. If the request excludes that
server, Hostenv explains which work is needed and stops. A dry run
with the same options shows the same decision and discards the plan.

### Review an exact generation

To roll out a change one server at a time, prepare a single generation
for the whole provider. Run this command from the directory containing
the provider's `flake.nix`.

```sh
hostenv-provider deploy --prepare-only
```

Hostenv prints the generation identifier and shows which environments
would be added, moved or removed, together with changes to source files,
reservations and locked revisions.

After reviewing the changes, deploy to the first server. Replace `ID`
with the printed identifier and `node-a` with the server's name in
the saved plan.

```sh
hostenv-provider deploy --generation ID --node node-a
```

Before publishing the generation, Hostenv checks that the
[starting inputs](provider-plan-generations.md#saving-the-plan-and-handling-an-interruption)
still match. If the selected plan, reservations, dependency locks or
provider branch have changed, it shows the difference and asks the
operator to prepare the change again.

Once the first server passes its checks, repeat the command with the
same `ID` and another server's name. Hostenv uses the selected generation
directly. The `--node` and `--environment` options apply to the current
deployment. As with an ordinary deployment, omitting both options
requests the whole fleet.

The identifier refers to the same saved inputs after a restart or a
move between hosted servers. If the generation is missing or has
expired, Hostenv stops and explains why. To return to an earlier plan,
[restore its configuration](provider-plan-generations.md#restoring-a-previous-generation).
Hostenv creates a new generation with the latest reservations and
reports its identifier. Use that identifier for the next deployment.

## Where the work runs

The *publisher* prepares and publishes plans and carries out deployments.
New providers default to `"local"`. An operator can deploy from a
workstation or automation runner without configuring a hosted service.
Installing the service leaves this choice unchanged.

An operator can make that choice explicit in the module that defines
`provider.nodeSystems`.

```nix
provider.deployment.publisher = "local";
```

Once the [service is ready](#setting-up-the-service), the operator
can choose it in the same module and push the change to the provider
branch.

```nix
provider.deployment.publisher = "service";
```

The CLI reads the working configuration before consulting saved
generations, service credentials or hosted records. The choice takes
effect on the next command, even when deploying a restored configuration.
The temporary browser interface checks it before each operation. If
evaluation fails, Hostenv identifies the setting or input to correct
and stops before publication or deployment.

### Local operation

With `"local"` the CLI uses the operator's working copy, Nix and
deployment credentials. It can run from a fresh clone with current
reservations and locks. [Initialisation and recovery](provider-plan-generations.md#creating-the-first-generation)
distinguish a new fleet from a missing reservation file. Operators
coordinate deployments from independent checkouts themselves.

The CLI [prints progress](provider-core-api.md#reporting-progress)
as each step finishes. Local `status` compares the selected plan
with the installed system and application profiles.
It shows failed inspections, discrepancies and any outstanding migration
steps. Operators who want a history can save the command output.
After an interruption they can repeat the command. The library checks
the servers and [migration evidence](provider-plan-generations.md#keeping-track-of-deployments)
before repeating work.

For an operator who prefers a browser, `hostenv-provider serve` starts
the packaged `hostenv-provider-service` executable in local mode for
the chosen provider. It uses the same checkout lock, generations and
deployment access as the CLI. It starts no hosted worker, registers
no webhook and needs no PostgreSQL server.

Restrict the interface to the local machine. Authenticate the session
and protect changes against cross-site submission. On orderly shutdown,
stop accepting requests, let active work finish and invalidate the session.
After an interruption the next session checks the fleet again.

### Hosted operation

With `"service"` both the CLI and the temporary browser session submit
requests to the hosted service. It executes them only when its configured
provider branch also selects `"service"`. If the change exists only
on the workstation, show the two revisions and explain how to publish
the setting through the provider's usual Git workflow.

The CLI shows the provider, service address, branch and revision
before applying changes. On first connection the operator confirms
the destination, then follows a link to the service to sign in and
authorise access. The service checks permissions on every request.
The CLI renews access automatically while the authorisation remains
valid. If the operator needs to sign in again, the CLI gives them
the sign-in address and the service keeps their outstanding requests.

The service compares the requested revision with its configured
branch. The CLI compares the same revision with the working copy.
If the branch has advanced or the working copy differs, the CLI
shows the changes, including any unpublished edits. The operator can
review the branch version or publish the intended changes through
the provider's usual Git workflow. The CLI preserves local edits and
explains whether a push would start a deployment.

For requests from the CLI and the [browser](provider-service-setup.md#check-review-and-apply-changes),
the hosted service records the generation and requested targets. The
service manages approvals and passes the generation and permitted
scope to the shared libraries. They check the placement and determine
which profiles need activation.

For example, if an operator requests a deployment to `node-a`, the
service can retry that deployment on `node-a`. Deploying the same
generation to a second server is a new request. The service checks
the operator's permissions for that server separately.

Once the service accepts a request, it gives the client an identifier
and continues the work even if the client disconnects. After a lost
reply the CLI can use `status` to find the request, follow its progress
or retrieve its result. If the service is unreachable, the CLI reports
the outage and explains how to reconnect or [switch to local deployment](#returning-to-local-deployment).
The operator decides whether to switch.

## How clients communicate with Hostenv

An operator can prepare a generation in the browser, deploy it from the
command line and follow the result in either place. Both clients need
to understand the same requests and results. The browser also needs
to show changes made by other operators while a page is open.

### Share the provider types and decisions

The [stage 2a library](provider-core-api.md) combines decisions such as
whether a move needs two servers with operations such as reading the
plan and connecting to those servers. Its [Cabal dependencies](../../packages/hostenv-provider-core/hostenv-provider-core.cabal)
include native process and file handling even for a caller that imports
only the type definitions.

Stage 3 separates that code into two libraries so the web application
can use the same Haskell types and calculations as the CLI and service.

- `hostenv-provider-core` contains pure functions and data types. It
  parses provider data, checks deployment scope and placement and works
  out what remains to be done from the results so far. Its
  `Hostenv.Provider.Protocol.V1` modules define the public requests,
  replies and events and their JSON representations.
- `hostenv-provider-operations` depends on core. It takes the checkout
  lock, reads files and installed profiles, runs Git, Nix and SSH,
  and carries out the decisions made by core. Both the local CLI and
  the service call this library directly.

For example, a client can request a generation and a server. The service
checks the operator's permissions and supplies the credentials and
records of cancelled moves needed for that attempt. These remain
internal to the operation. The reply describes the work Hostenv accepted
or explains which check stopped it.

### Open a connection

The CLI and web application connect to the hosted service over a
secure WebSocket at `/api/v1` on its canonical host. Nginx forwards
the connection to the existing Unix socket. The path stays the same
if the provider changes the location of the administration pages.
GitLab sign-in and webhook deliveries continue over HTTPS.

The browser uses its signed-in session. The service checks the browser's
origin and protects changes against cross-site submission. The CLI uses
the [access granted to the workstation](#hosted-operation). The service
checks permissions for each request and limits subscriptions to records
the operator may see. Expiry or withdrawal stops further access, even
on an open connection.

The temporary service started by `serve` offers the same protocol to the
local browser through its private session. It checks the publisher before
each operation. With the hosted publisher it uses the workstation's
authorisation to contact the service. The workstation keeps its
credentials and unpublished files local.

### Submit a request and follow its progress

The client generates an identifier before submission. Replies carry
that identifier so a status check can finish while a deployment is
running. The service parses each message into a typed request before
acting. It rejects unknown operations, invalid target combinations and
unsupported versions with an explanation the client can display.

The hosted service saves each accepted change and its identifier before
acknowledging it. If the reply is lost, the same operator can look up
the request or repeat the same submission with that identifier. The
service returns the existing request. Reusing the identifier with
different inputs fails. An intentional redeployment gets a new
identifier and a fresh permission check.

The worker records progress as each step finishes. A client following a
request supplies the last event it received. The service sends the
missing events and continues with new ones in order. The final result
includes any work that succeeded before a failure. The CLI uses that
result to set its exit status. If it loses contact before it can confirm
the result, it reports the identifier and how to use `status` to check
it.

Stage 3 also provides a [subscription to provider changes](provider-ui.md#saving-a-consistent-view)
so that the first Miso screens can show projects, servers and deployment
results together. These screens support preparation, deployment and
recovery through `serve` and the hosted service. Stage 3a moves the
remaining administration tasks into the same application, adds
persistent browser storage and lets operators [install the hosted
interface](provider-ui.md#opening-the-application) on a computer or phone.

## Keep the repository and deployment records distinct

An operator needs to know what is available, what Hostenv has accepted
and what each server has received. For example, GitLab might have a
newer revision while one server is still waiting for approval to deploy
the current generation. Show these facts separately in `status` and in
the hosted service. [Servers](provider-service-information-architecture.md#follow-a-change-from-gitlab)
shows the most recent configuration check and the time of the last
successful check. **Deployments** shows the requests and their results.

The [repository controls](provider-service-setup.md#check-for-provider-updates)
let an operator fetch and review changes on demand. **Update working
copy** brings the provider configuration in from GitLab and leaves the
selected generation and deployment history intact. The CLI's `update`
command refreshes project revisions. Keep the last deployed configuration
available for comparisons, including checks for moves and retired accounts.

An automatic deployment uses the same checks as a deployment requested
by an operator. When the branch selects the hosted service and automatic
deployment is enabled, a provider change can affect all servers. A push
to a project repository covers the affected environments and the changes
needed to run them. If a project deployment would also apply an unrelated
provider change, hold it for review and show which change is blocking it.

For each hosted attempt, record the generation and source, requested targets,
completed stages and verification results for the affected servers and
environments. If an environment passes its health checks but the DNS
update fails, show both results and keep the previous deployment as
the last confirmed one. Show the later failure alongside it. A single
commit can cover several servers at different stages of deployment.

Use the confirmed targets to distinguish an environment's release from
a server's configuration. Deploying Café alone changes its release on
`node-a`. If the same request also updates the web server, report that
result separately. The source of the request alone cannot tell the
operator which settings changed.

When a CLI request and a notification refer to the same work, use the
running operation or its confirmed result for the targets it covers.
Preserve later changes and unfinished targets. An explicit request to
redeploy remains possible. If someone has applied changes independently,
show what Hostenv can verify. For example, a successful login confirms
access. Leave the wider deployment unconfirmed unless the installed
profiles and required checks establish that the requested work completed.

## Transfer responsibility

### Setting up the service

The operator deploys the service locally using their existing access.
Hostenv finds the environment with `services.hostenv-provider.enable`
set to `true`. The operator can [connect its repository and configure
SSH access](provider-service-setup.md#connect-the-provider-repository)
while the publisher remains `"local"`.

After a successful local deployment of the service, or on `status`, the CLI
checks whether the intended service is ready. In a read-only response,
the service identifies its provider repository and branch and reports
whether it can accept, save and process requests once chosen. It can
report readiness while local deployment is selected. Show missing
access to individual servers separately.

Only a positive reply for this provider prompts the CLI to suggest
changing `provider.deployment.publisher` to `"service"`. If deployment
fails, the service is still starting or the check is inconclusive,
the operator can continue locally without a prompt. The CLI leaves
editing and publishing the setting to the operator. A failed readiness
check cannot change the outcome of a completed local deployment.

### Checking the publisher before hosted work

Before publishing a plan, starting a deployment or retrying work, the
worker fetches the configured provider branch. The same check applies
after a pause or restart. Evaluating the publisher at the fetched
revision in a temporary worktree leaves the managed checkout and
selected generation in place. This check also applies to queued project
updates and requests for older generations. A failed fetch or evaluation
holds the work and reports the cause. The operator can retry after
correcting the problem.

With a provider webhook configured, a push selecting `"local"` prompts
the service to check the branch straight away. Once it sees that setting,
the worker pauses new deployments and plan publication. It lets
active work finish and reports when it is idle. The service stays available
for status, repository checks and notifications. It retains accepted
requests and any outstanding approvals. A delayed notification cannot
override the current branch setting.

When the branch selects `"service"` again, the worker checks any
[hosted move](provider-service-handoff.md), the original requests,
current placement, installed profiles and required access before
resuming eligible work. Changing publisher leaves the provider's
automatic deployment preferences intact.

### Returning to local deployment

For a planned change, the operator pushes `"local"` to the provider
branch and checks that the worker has finished any active deployment.
Without a webhook, the service can discover the change on its next
branch check. The operator can leave the web service running.

During an outage the operator can set `"local"` in the working copy
and immediately deploy a repair or disable the service. The CLI runs
the usual checks on reservations, scope, migration and retirement
without contacting the service or waiting for the worker to confirm
it has stopped.

A worker cannot see an unpublished workstation edit. If the branch
still selects `"service"`, the operator is responsible for stopping
the worker and keeping it stopped while it could conflict with local
work. They can publish the local setting when the branch is available.
Once the service can check the branch, it can remain running with
deployments paused.

Changing publisher leaves the hosted queue and history with the
service. Operators decide which saved generations to take to another
workstation. [Stage 4](provider-service-handoff.md#stage-4-acceptance-criteria)
covers switching after partial deployments and transferring the full
history when the hosted service itself moves.

## Stage 3 acceptance criteria

Use equivalent providers with two servers in each mode. For each
command record its exit status, revisions, selected generation, targets
and actual activations. A request that fails must return an error to
the caller, including when some work succeeded.

| Criterion | Core and operations | provider-cli | provider-service |
| --- | --- | --- | --- |
| 3.01 | Apply the local default and deploy one generation. | Run locally unless the operator selects the service. | Execute the hosted request when selected. |
| 3.02 | Compare plans without side effects. | Show the preview and reread local inputs. | Preview the hosted revision. |
| 3.03 | Retain a generation and check its starting inputs. | Choose targets for each use. | Keep each request's scope. |
| 3.04 | Enforce scope and expected placement. | Parse server and profile options. | Authorise the requested targets. |
| 3.05 | Evaluate project updates in isolation. | Show accepted and rejected updates. | Submit hosted updates without activating. |
| 3.06 | Share the checkout lock and selection. | Launch the temporary session. | Serve the local interface without a worker. |
| 3.07 | — | Confirm the destination and renew access. | Authenticate and authorise each request. |
| 3.08 | Compare the relevant revisions. | Explain unpublished edits. | Check the provider branch before deployment. |
| 3.09 | Reassess the original scope. | Reconnect to the accepted request. | Save requests and results and prevent duplicate work. |
| 3.10 | Provide operations independently of command syntax. | Replace the plan command in templates and help. | Call the library for all operations. |
| 3.11 | Inspect installed profiles on reopening. | Show current observations. | Protect and close local browser sessions. |
| 3.12 | Read the publisher setting. | Route requests and report outages. | Handle both hosted clients. |
| 3.13 | Identify the configured service. | Suggest a switch after a successful check. | Report repository identity and readiness. |
| 3.14 | Read the working configuration and check the fleet. | Deploy locally during an outage. | — |
| 3.15 | Inspect the publisher at a specific revision. | — | Check the branch before starting or resuming work. |
| 3.16 | Reassess scope and remaining changes. | Show the service's current status. | Pause on a local setting and preserve the queue. |
| 3.17 | Build core for the browser and native callers. | Run local operations directly. | Use the same operations in the worker. |
| 3.18 | Define versioned messages. | Exchange requests alongside the browser. | Authenticate the connection and authorise each action. |
| 3.19 | Report completed steps. | Recover a lost acknowledgement. | Match repeated submissions and resume progress. |
| 3.20 | Describe snapshots and changes. | Show the same status as the browser. | Supply the first Miso screens with live results. |

- **3.01** Start a new provider from each of the native Nix and Tack
  templates. Omit `provider.deployment.publisher`, then set it explicitly
  to `"local"`. In both cases `status` shows local deployment. Run
  `deploy` with the service unavailable. It prepares, validates, publishes,
  activates and verifies the same generation locally. Existing locked
  inputs stay fixed. Enabling the service leaves local deployment
  selected. Break the configuration and repeat. The error identifies
  the failing check and neither servers nor DNS change.
- **3.02** Compare `deploy --dry-run` with a subsequent deployment from
  unchanged inputs. The targets and proposed changes agree. Only the
  deployment changes provider records or servers. Edit the source between
  runs and confirm that an ordinary deployment reads it again.
- **3.03** Use `deploy --prepare-only`, restart and find the generation
  with `status`. Use `deploy --generation` with its identifier and
  `--node` to deploy to one server, then another. Both commands use the
  saved store path. The first publishes the generation and the second
  uses it directly. Observe activation only on the requested server.
  In hosted mode check each request's separate results.
  Repeat with an expired identifier, a change to the selected generation
  or a new reservation before publication. Each stops deployment and
  explains why.
- **3.04** Deploy one server with `--node` and one profile with
  `--environment`. Check that other targets are untouched. A mismatched
  `--expected-node` or a change requiring wider scope stops before
  activation.
- **3.05** Preview a named project with `update --dry-run`, update it
  alone, then run `update` for all projects with one invalid revision.
  Only requested, accepted revisions change. The last command lists
  both outcomes and returns an error. None of the commands deploys.
- **3.06** Run `serve` from the packaged CLI without GitLab or PostgreSQL.
  Check that it starts the packaged service in local mode and opens
  the chosen provider. Prepare a generation in one interface and deploy
  it from the other. Both show the same selection and installed profiles.
  Competing writes cannot allocate the same UID. No hosted worker starts, no
  webhook is registered and the configured publisher stays local.
- **3.07** Connect a workstation to a hosted provider. Confirm the
  destination before sending credentials. Let the credentials expire.
  A successful renewal needs no further sign-in. Revoke access and
  repeat. The CLI directs the operator to sign in again. Any request
  the service has accepted remains available there. Only authorised
  requests execute. If the service becomes unreachable, the workstation
  remains a client.
- **3.08** With unpublished edits on the workstation, request a hosted
  deployment. Repeat with a concurrent push to the provider branch.
  The operator sees the revision difference before proceeding. No local
  files are uploaded, discarded or pushed automatically.
- **3.09** Disconnect after the service accepts a deployment. Retry the
  request and inspect `status` and **Deployments** after one target fails.
  Both identify the same request, generation, successful target and
  outstanding work. Reconnecting causes no duplicate activation.
  Retry a request approved for one server. The service preserves that
  restriction and checks a new request for another server separately,
  even when both use the same generation.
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
  `status` and a new session inspect the installed profile. Withhold
  access and confirm both report an unknown outcome. Neither claims
  verification succeeded.
- **3.12** For a hosted provider, submit equivalent requests through
  the CLI and `serve`. Trace both requests to the hosted worker.
  Only the worker publishes, activates and updates deployment
  records. Make the service unreachable and repeat. Both clients report
  the outage and leave the local selection, reservations and servers
  untouched.
- **3.13** Deploy the service locally. Simulate an activation failure.
  Repeat with a service still starting, the wrong repository, the
  wrong branch and a worker unable to process requests. None prompts
  the operator to switch. With the intended service ready, check for the
  suggestion at the end of setup and when `status` discovers it later.
  The setting and branch remain unchanged until the operator acts.
- **3.14** Set `provider.deployment.publisher = "local";` in the
  working configuration and deploy from the workstation. Test separately
  after failed initial setup, with the service and its database offline,
  with expired hosted credentials, from a fresh clone with current
  reservations and with a selected generation that says `"service"`.
  Check that planning and deployment use no hosted API or service
  credentials. Repair the service in one run and disable it in another.
  Check the resulting profiles and repeat with a change outside
  the requested scope to confirm the usual checks still apply.
- **3.15** Queue a deployment and change the publisher on the branch
  while the worker is stopped. Restart with a stale managed checkout.
  Repeat on retry, after a pause and before a new project deployment.
  The worker checks the fetched revision each time. A local setting,
  missing branch, failed fetch or failed evaluation holds the request.
  Reading the setting leaves the checkout, selected generation and
  servers unchanged.
- **3.16** Push `"local"` with a provider webhook configured while one
  deployment is running and another is waiting. Allow the active
  operation to finish. The service shows the pause, accepts further
  notifications and starts no new publication or deployment. Deliver
  an older notification and verify the pause persists. Switch back to
  `"service"`, recheck outstanding work and verify that each eligible
  request runs once. Repeat without a webhook and check the worker
  observes the setting before its next deployment.
- **3.17** Build core for native Haskell and WebAssembly. Trace the
  dependencies of the packaged CLI, service and Miso application. Only
  the native applications use `hostenv-provider-operations`. Repeat the
  [stage 2a operation checks](provider-core-api.md#stage-2a-acceptance-criteria)
  through the two libraries and locate the single implementation of
  each scope, placement and retry decision in core.
- **3.18** Exchange the same versioned JSON examples between the native
  and browser builds through the packaged proxy. Change the UI path and
  repeat. Try an unsupported version, malformed request, unauthorised
  target and untrusted browser origin. Revoke access while subscribed.
  Check that refused requests cause no changes and updates stop on
  revocation.
- **3.19** Lose the reply after acceptance, repeat the submission, then
  change its targets using the same identifier. Only the first request
  enters the queue. Interleave a status check, reconnect part-way
  through verification and compare the resumed events and result with
  the worker's records. Submit an intentional redeployment separately.
- **3.20** Open **Projects** in the first packaged Miso application and
  start work from the CLI. Change a server's access during the initial
  load. Check that the browser sees both changes and recovers after a
  service restart. Use this build for 3.06, 3.09, 3.11 and 3.12.

Include the local and hosted results separately in the
[stage assessment](README.md#assessing-a-stage). Exercise the hosted
client against a single hosted service. [Stage 4](provider-service-handoff.md)
tests continuity during a move between servers.
