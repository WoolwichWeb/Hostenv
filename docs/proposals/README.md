# Provider implementation roadmap

An operator can deploy applications from a workstation and set up
the hosted provider service to handle future deployments from GitLab.
If the service fails, the operator can switch back to local deployment
to repair it.

Both routes use the same rules to decide what can safely change on
the servers. A local command reports what it finds on the fleet. The
hosted service also keeps a record of each request, what succeeded and
what remains to be done. Operators can follow the same deployment from
the command line or the web interface.

## Progress

Use `[ ]` for work that has not started and `[~]` once work begins.
Mark a stage `[x]` when its changes have merged and every acceptance
criterion has been verified. Follow the links below for the scope,
dependencies and acceptance criteria of each stage.

| Stage | Deliverable | Suggested branch |
| --- | --- | --- |
| `[x]` 1a | [Extract the shared provider library](#1a-extract-the-shared-provider-library) | `refactor/provider-operations` |
| `[x]` 1b | [Improve deployment access](#1b-improve-deployment-access) | `feature/provider-service-deployment-access` |
| `[x]` 1c | [Show provider repository status](#1c-show-provider-repository-status) | `feature/provider-service-repository-status` |
| `[x]` 1d | [Repository access](#1d-repository-access) | `feature/provider-service-repository-access` |
| `[x]` 2 | [Save deployment plans as generations](#2-save-deployment-plans-as-generations) | `feature/provider-plan-generations` |
| `[x]` 2a | [Simplify the shared provider API](#2a-simplify-the-shared-provider-api) | `refactor/provider-core-api` |
| `[x]` 3 | [Deploy locally or through the hosted service](#3-deploy-locally-or-through-the-hosted-service) | `feature/provider-local-and-hosted-cli` |
| `[x]` 3a | [Move provider administration into a separate web application](#3a-move-provider-administration-into-a-separate-web-application) | `feature/provider-ui` |
| `[x]` 4 | [Move the hosted service between servers](#4-move-the-hosted-service-between-servers) | `feature/provider-service-handoff` |
| `[ ]` 4a | [Redesign the provider service database](#4a-redesign-the-provider-service-database) | `refactor/provider-service-database` |
| `[~]` 4b | [Write provider records through typed Haskell operations](#4b-write-provider-records-through-typed-haskell-operations) | `refactor/provider-database-operations` |
| `[ ]` 5 | [Complete automatic setup](#5-complete-automatic-setup) and [organise the administrator screens](provider-service-information-architecture.md) | `feature/provider-service-setup` |
| `[ ]` 6 | [Deploy Tack providers from the root flake](#6-deploy-tack-providers-from-the-root-flake) | `refactor/tack-deployment-entrypoint` |

## Assessing a stage

Each acceptance criterion has a stable identifier. For example, `1a.01`
belongs to stage 1a. Keep these identifiers when revising a proposal
so that earlier reviews remain easy to follow.

The table for each stage assigns the work to the components below.
The numbered criteria that follow the table describe how to test
each requirement.

| Component | Responsibility |
| --- | --- |
| `hostenv-provider-core` | Interpret provider data and decide what can change. From stage 3, define the messages shared by both clients and the service. |
| `hostenv-provider-operations` | From stage 3, inspect the checkout and servers and carry out the decisions made by core. |
| `hostenv-provider-cli` | Run a local operation or act as a hosted client. Present the result to the operator. |
| `hostenv-provider-service` | Serve the web application and handle client requests. In hosted mode, authorise requests, maintain the queue and deployment history, and run the worker. |
| `hostenv-ui` | Present the provider in the browser. Show progress and keep the operator's view up to date. |

Through stage 2a, `provider-core` includes the operations and the service
renders the administration pages. Stage 3 separates the libraries and
introduces the first screens in the independent web application.
The tables use shorter names. A dash means the component has no
separate task for that criterion.

In the implementation report or merge request, give the revision under
review and a result for every criterion. One test can cover several
criteria. Record which cases it exercised and check that each one passed.
For example, `1a.07` tests a retry for project A on a server it
shares with project B. The retry should proceed when B is unchanged
and stop when it would deploy B's pending changes.

| Result | Evidence to include |
| --- | --- |
| Implemented and verified | The code path, test or review and the observed outcome, including any state that had to stay unchanged. |
| Implemented, awaiting verification | Where the behaviour is implemented and which check remains. |
| Partially implemented | What works and which behaviour is missing or failed a check. |
| Outstanding | What remains to be built. |
| Blocked | What prevented implementation or verification and what would resolve it. |

Keep the evidence with the change. Distinguish tests with simulated
services from browser checks, virtual machine tests and live
integrations. For a structural requirement, trace the code as well
as testing its behaviour.

Keep the stage in progress until every criterion is **Implemented and
verified**. If they all pass before merge, report the stage as verified
and awaiting merge. When a later stage changes a requirement, repeat
the affected checks and keep the earlier assessment as a record of
what shipped.

## Dependencies and merge order

Stages 1a, 1b and 1c can start in parallel. Stage 1d uses the shared
library to identify the repositories needed for a provider check. It
can ship before the changes to the command line in stage 3.

| Stage | Prerequisites |
| --- | --- |
| 1a, 1b, 1c | None |
| 1d | 1a and 1c |
| 2 | 1a |
| 2a | 2 |
| 3 | 2a |
| 3a | 3 |
| 4 | 3 |
| 4a | 1d and 4 |
| 4b | 4a |
| 5 | 1b, 1c, 3a and 4b |
| 6 | 3 |

Stage 2 establishes how a saved plan behaves during deployment and
recovery. Stage 2a gives the CLI and service a common way to request
those operations and separates their storage needs. Stage 3 lets an
operator choose where a deployment runs and follow it from either
client. Stages 3a and 4 can then proceed in parallel. The first
completes the web application and the second keeps requests available
when the service moves between servers. Stage 4a brings repository
permissions, requests and deployment history together in PostgreSQL.
Stage 4b gives the service typed Haskell operations for reading and
changing those records. Stage 5 uses them during setup. Work on the
screens can proceed while stage 4b changes how the service saves the
results.

If work on a later stage exposes a gap in a prerequisite, verify the
fix before signing off the dependent stage.

The suggested release order leaves stage 6 until last so that the
existing deployment code provides a stable comparison. It can proceed
independently of stages 3a, 4, 4a, 4b and 5 once the new CLI can deploy a saved
generation.

### 1a. Extract the shared provider library

Move the deployment operations into [`hostenv-provider-core`](provider-operation.md#stage-1a-extract-the-shared-provider-library).
Build the CLI and provider service with Cabal. Both executables call
the library directly. Keep the existing commands and provider files
working throughout the extraction.

The [stage 1a checks](provider-operation.md#stage-1a-acceptance-criteria)
trace each deployment decision into the library, compare local and
hosted requests and exercise the packaged service and worker without
the provider CLI or a Haskell compiler at runtime.
The [implementation report](provider-operation-assessment.md) records
the results for the original criteria. Stages 2a and 3 cover the
move from local installation identities to a configured publisher.

### 1b. Improve deployment access

Use the [deployment access page](provider-service-setup.md#stage-1b-deployment-access)
to guide an administrator through a failed preview and server identity
checks. Show when a manual repair has restored access. The
[stage 1b checks](provider-service-setup.md#stage-1b-acceptance-criteria)
cover the browser, SSH and the existing retry controls. The
[stage 1b assessment](provider-service-deployment-access-assessment.md)
records the results and the administrator’s walkthrough.

### 1c. Show provider repository status

Add a [read-only repository check](provider-service-setup.md#stage-1c-repository-status)
to the access page and **Projects**. With automatic deployments off,
add Hostenv's public SSH key to one server's configuration and push the
change to a test repository on GitLab. Hostenv should identify that
server without changing its working copy, registering a webhook or
starting a deployment. Repeat the [stage 1c checks](provider-service-setup.md#stage-1c-acceptance-criteria)
from both pages, including when a check fails or finishes late.
The [stage 1c assessment](provider-service-repository-status-assessment.md)
records the results for the test repository and the deployment worker.

### 1d. Repository access

Follow the [provider service usability requirements](provider-service-usability.md)
and [interactive design](provider-service-usability.html) for the administrator
screens and recovery flows.

Let an administrator [approve access to private repositories](provider-service-repository-access.md)
with one GitLab sign-in. Review all the provider's pins together.
If a [project's own lock file](provider-service-repository-access.md#private-dependencies-declared-by-a-project)
reveals further private dependencies, ask only about the new uses.
Save a separate permission for each approved use. Fetch private sources
with the chosen account and keep its credentials out of evaluation and builds.

List the repositories before evaluating the provider configuration.
Show which ones Hostenv can read and which have automatic updates
enabled. Keep the branch comparison visible even when Hostenv cannot
read a server's list of authorised SSH keys.

The [stage 1d checks](provider-service-repository-access.md#stage-1d-acceptance-criteria)
cover new and existing providers, unattended renewal and the limits on
where Hostenv can use each account. Exercise Git, Nix and Tack with
private repositories and empty download caches.
The [stage 1d assessment](provider-service-repository-access-assessment.md)
records the results for each criterion. [1d.10 is complete](provider-service-repository-access-assessment.md#decision-on-1d10).
The operator struggled to follow a change through to deployment.
The existing pages can share [layout and action placement](provider-service-information-architecture.md#layout-and-actions)
in stage 1d. Moving the configuration check to Servers and following
a deployment through its history are part of stage 5.
The [stage 5 exercise](provider-service-information-architecture.md#how-to-test-the-design)
will verify the outstanding outcomes once the review and deployment
controls are available.

### 2. Save deployment plans as generations

Save each validated plan and its inputs in a read-only
[Nix generation](provider-plan-generations.md). Keep reservations for
active and retired accounts in `state.json` at the root of the provider
repository.
Each generation includes the locked revisions and a snapshot of the
reservations used to prepare it. A [restore](provider-plan-generations.md#restoring-a-previous-generation)
creates a new generation with the earlier configuration and current
reservations. It leaves the checkout and servers untouched.

The [stage 2 checks](provider-plan-generations.md#acceptance-criteria)
cover publication, deployment and recovery with the existing interfaces
and deployment flakes. Compare the selected generation with the profiles
actually installed. Check that an interrupted hosted deployment leaves
a retrievable request. The [stage 2 assessment](provider-plan-generations-assessment.md)
records the results for each criterion and retains the earlier review
for comparison.

### 2a. Simplify the shared provider API

Replace the positional arguments to `runDeploy` with a
[typed deployment request](provider-core-api.md#requesting-an-operation).
The library checks which profiles the request can cover and
[reports progress](provider-core-api.md#reporting-progress) as each step
finishes. The CLI prints the results. The hosted service saves each
event alongside the accepted request in PostgreSQL.

The [stage 2a checks](provider-core-api.md#stage-2a-acceptance-criteria)
exercise the same operation through both callers, including interruption
and retry. Remove the separate workstation identity, duplicate selection
records and local deployment history. Check that a fresh checkout with
current reservations can deploy without any of them.

The [stage 2a assessment](provider-core-api-assessment.md) records the
results for each criterion and [compares both publication orders](provider-core-api-assessment.md#publication-order).
The CLI [switches the Nix profile](provider-core-api.md#when-to-switch-the-profile)
to the new generation before copying its `state.json` into the checkout.
If an interruption leaves reservations missing from the checkout, Hostenv
stops planning until the operator [recovers them from the selected generation](../provider-reference.md#recover-a-provider).
The hosted service selects a generation only after confirming its
revision in Git.

### 3. Deploy locally or through the hosted service

Separate the [pure provider library from native operations](provider-operation.md#share-the-provider-types-and-decisions).
Use its versioned WebSocket protocol in the CLI, the service and the
first release of the Miso web application. Let an operator prepare a
generation, deploy it and follow the results from either client.

Introduce the [proposed commands](provider-operation.md#deploy-from-the-command-line).
Make planning part of `deploy`. Migrate existing callers before removing
the separate `plan` command. Update both provider templates, command
help and setup instructions together. The `hostenv serve`
command starts the provider service in [local mode](provider-operation.md#local-operation).
New providers default to [local deployment](provider-operation.md#where-the-work-runs).
The CLI suggests switching `provider.deployment.publisher` to
`"service"` once it confirms the service is ready for this provider.

Test [local and hosted operation](provider-operation.md#stage-3-acceptance-criteria)
separately. Use the CLI to repair a failed service without contacting
it. Push a change to local deployment and check that the worker pauses
even when other requests are waiting. Disconnect during a hosted
deployment and retrieve the original request on reconnection. Check
that **Deployments** shows the same request, attempts and results as
the CLI.

[Stage 3 assessment](provider-stage-3-assessment.md)

### 3a. Move provider administration into a separate web application

Move the remaining administration pages into [`hostenv-ui`](provider-ui.md).
Offer the hosted interface as a [progressive web application](provider-ui.md#opening-the-application)
that operators can install on a computer or phone. Use the same build
in a browser tab for temporary sessions opened by `hostenv serve`.

Keep the application files and a copy of projects, servers and
deployment results in the browser. Display saved results while the
service supplies changes since the last visit. Preserve the operator's
place during a review and ask for a fresh decision if its inputs
change. Download new releases in the background so the operator can
finish the review before restarting.

Run the [stage 3a checks](provider-ui.md#stage-3a-acceptance-criteria)
against the packaged local and hosted interfaces. Measure how soon an
operator can inspect a project on the first and subsequent visits.
Check recovery after a disconnection, an upgrade and the loss of
browser data, including a deployment whose first reply was lost.

The [stage 3a assessment](provider-stage-3a-assessment.md) records the
results and the two checks transferred to stage 5.

### 4. Move the hosted service between servers

[Move a running service](provider-service-handoff.md) with its Git
repository, PostgreSQL records, credentials and retained Nix generations.
Keep the same public address and preserve the work accepted during
the move.

The [stage 4 checks](provider-service-handoff.md#stage-4-acceptance-criteria)
also exercise [switching publishers](provider-operation.md#transfer-responsibility)
after a partial deployment. For a hosted move, interrupt the transfer
between [two virtual machines](../../tests/README.md#vm-tests). Check
which worker can resume, that accepted requests remain available and
that the new worker respects pending SSH approvals.

The [stage 4 assessment](provider-stage-4-assessment.md) records the
results and the two requirements carried forward to stage 4a.

### 4a. Redesign the provider service database

Give each [hosted deployment](provider-service-database.md) one
record, whether an operator requested it or GitLab reported a push.
Keep the original request, the results of each attempt and the
approvals still needed to finish the work.

The [stage 4a checks](provider-service-database.md#stage-4a-acceptance-criteria)
repeat the stage 4 moves with the new database. They also cover two
requirements transferred from stage 4. The new worker must resume an
interrupted client request for a published generation within its
original scope. Before taking over, it must detect any missing or
changed deployment hold or approval in the copy.

The [stage 4a assessment](provider-stage-4a-assessment.md) records the
database review, the results for each criterion and the repeated
stage 4 scenarios.

### 4b. Write provider records through typed Haskell operations

Follow the [Stage 4b implementation plan](provider-service-database-implementation.md).
Start with [one complete request](provider-service-database-operations.md#first-implementation-task)
in a fresh database. Use the tested transaction pattern for submission,
worker claim, progress, completion and rollback. Switch the service to
the new schema once all the writers are ready.
All service access to PostgreSQL goes through
[`Hostenv.Provider.DB` and its submodules](provider-service-database-operations.md#the-haskell-interface).
Commit each [attempt outcome](provider-service-database-operations.md#request-lifecycle)
with the decision to finish, retry or wait. For an
[automatic deployment](provider-service-database-operations.md#completing-an-automatic-deployment)
include the queue changes for the claimed generation in that transaction.

Move application behaviour into Haskell. Keep relational constraints
and [six transfer and recovery functions](provider-service-database-operations.md#transfer-and-recovery)
in PostgreSQL. Remove all Hostenv triggers. The private database library
[preserves history](provider-service-database-operations.md#preserving-history-and-repairing-records)
while operators retain direct SQL access for repairs.

[Store the project on its repository consumer](provider-service-database-operations.md#store-the-project-on-its-repository-consumer)
and keep the source, plan inputs and preparation acceptance with the
records they describe. [Replace the nine result checks](provider-service-database-operations.md#replace-the-nine-result-checks)
with five composite relationships and four Haskell decisions.
Preserve the order of accepted work and confirmations.
[Resume subscriptions](provider-service-database-operations.md#ordering-and-reconnection)
from snapshots and keep durable progress for individual requests.

The [stage 4b checks](provider-service-database-operations.md#stage-4b-acceptance-criteria)
start with a fresh database. Repeat the stage 4a scenarios through the
service, test the constraints independently and restore a backup with
work still pending. Existing development providers can be rebuilt.
The [Stage 4b assessment](provider-stage-4b-assessment.md) covers the
service switch, the comparison with Stage 4a and the move checks.

### 5. Complete automatic setup

Use the deployment and access records from stage 4a to
[organise the administrator screens](provider-service-information-architecture.md).
**Projects** distinguishes each environment's configured version from
its last confirmed release. **Deployments** shows each request and its
attempts. **Servers** shows the last confirmed configuration on each
server and [what happened to the latest push](provider-service-information-architecture.md#follow-a-change-from-gitlab).
**Repository access** identifies which deployments could resume when
an administrator grants access.
The [design preview](provider-service-information-architecture.html)
uses sample data.

Connect the [GitLab registration and deployment controls](provider-service-setup.md#connect-the-provider-repository)
to the hosted deployment history. Let an operator review a revision,
update the working copy or deploy the reviewed changes. Preserve the
provider's existing choice about automatic deployments.

Run the [stage 5 checks](provider-service-setup.md#stage-5-acceptance-criteria).
After verifying the servers' identities, close the browser and finish
setup from the CLI. Confirm that waiting work resumes only when the
branch selects the service and the required servers are accessible.
Deliver a delayed GitLab notification and check that the worker
recognises completed deployments and leaves them in place.

Include the [administration tasks from stage 3a](provider-service-usability.md#acceptance-tests)
in the [5.11 walkthrough](provider-service-setup.md#usability-acceptance-tests)
when setup, review and deployment work end to end.
Start with a push Hostenv can read but has yet to deploy. Check
whether the administrator can explain each server's status before
asking them to apply that one change. Earlier usability checks can
cover individual tasks that an operator can finish independently.
For [5.12](provider-service-setup.md#stage-5-acceptance-criteria), install
the application on a phone and launch it from the home screen.
Stage 6 is independent of these checks.

### 6. Deploy Tack providers from the root flake

Deploy new Tack generations from the [root flake](tack-deployment-entrypoint.md).
Keep the provider configuration, Tack resolver, declarations, lock and
root `state.json` in Git. Once the CLI, service and worker read plans
from saved generations, remove `generated/` from the Tack repository.
Native Nix providers keep their generated flake and application lock.

Start from a fresh clone and compare [activation packages and locked revisions](tack-deployment-entrypoint.md#acceptance-criteria)
before and after the switch. Run the [local and remote deployment tests](../../tests/README.md#vm-tests)
and restore an earlier configuration. Deploy the new generation through
the original entry point.
