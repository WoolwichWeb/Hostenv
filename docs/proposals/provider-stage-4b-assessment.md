# Stage 4b implementation assessment

This assessment covers the working tree on
`refactor/provider-database-operations` based on
`8b5cb4cd9d46c9bd66d92f7034fd7bca3fe807cf`. The cost comparison uses Stage 4a
revision `f39196f92960a9f35f528cba5c44c1505195e6c0`.
The assessment covers 15 Stage 4b criteria, 22 Stage 4a criteria and
13 Stage 4 criteria. It covers the switch in the packaged service.
No live provider was upgraded.

The executable now calls the private database library for installation,
authorisation, queueing, publication, reporting, recovery and moves.
The package checks the handlers for database access before building.
The tests add views and fixture helpers only in disposable databases.

Use the [fresh installation procedure](../provider-service-reference.md#start-with-an-empty-database).
Version 2 requires an empty database. Keep the previous executable with
its own database. If the new worker has already run, pause intake and
check ownership, Git publication, profile selections and remote effects
before replacing anything. Preserve both the checkout and the database.

## Repeating the checks

Run these commands at the repository root on x86-64 Linux. The handoff
tests need a host that can run the [NixOS VMs](../../tests/README.md#vm-tests).

```sh
bash docs/proposals/evidence/stage-4b/run.sh
nix develop --command cabal build all --offline
nix develop --command cabal test all --offline --test-show-details=direct
nix build --no-link -L .#checks.x86_64-linux.hostenv-provider-service-tests \
  .#checks.x86_64-linux.provider-database .#checks.x86_64-linux.provider-service-api
nix build --no-link -L .#checks.x86_64-linux.provider-database-operations \
  .#checks.x86_64-linux.provider-service-{browser,pwa,migration} \
  .#checks.x86_64-linux.provider-repository-{access,status} \
  .#checks.x86_64-linux.provider-{webhook-queue,publication,handoff}
nix build --no-link -L .#provider-service-handoff-vm-test \
  .#provider-service-handoff-renewal-vm-test .#provider-tack-migration-vm-test
```

These are the main service checks. Use Bash for brace expansion. The assessment also covers the other
provider checks, including the local CLI. The [database suite](../../packages/provider/service/test/database/Main.hs)
uses real PostgreSQL connections. It can inject faults between writes.
The [client replay](../../packages/provider/service/test/database/clients.sh)
uses the CLI and Chromium with recorded replies and simulated transports.
The [request tests](../../packages/provider/service/test/test-provider-requests.cjs)
and [browser tests](../../packages/provider/service/test/test-provider-ui.cjs)
use the packaged service and a separate worker. The fixtures control
external failures, including lost replies, SSH observations and DNS.
The [handoff VMs](../../tests/integration/provider-service-handoff-vm.nix)
use separate installations, PostgreSQL, Git, SSH, Nix profiles and a
TLS proxy. They use local substitutes for GitLab and public DNS.

## Review of the switch

An independent Codex reviewer traced the transaction runner, competing
claims, credential rotation and transfer before the switch and reviewed
the switched paths again. The review used private PostgreSQL clusters,
separate processes and controlled responses from external services.

* A typed refusal unwinds through the driver's rollback handler. The
  caller receives the typed result outside the transaction. Cancellation
  still propagates. A competing claimant stayed idle between closure of
  the original attempt and insertion of its result. Cancelling the writer
  preserved the open attempt. A committed reply could be read again.
* The reviewer reproduced lock inversions during publisher changes and
  retries. The corrected writers lock authority, provider and queue in
  the same order, and advance the counter before waking the worker.
  The competing transactions then completed.
* Reserving a refresh version before contacting GitLab prevents reuse
  after a lost or ambiguous reply. A rejected refresh commits the need
  to reconnect. A pending rotation stops sealing or exporting the copy.
  A sealed source compares the full inventory before renewing access
  and checks it again after recording the new credentials.
  Later credentials survive a move even when
  both installations have authorised the account again.
* Killing each process during its receipt transaction left the source
  responsible until it committed. After that commit the destination
  stayed paused until it recorded the matching receipt. Repeating the
  exchange left one receipt at each installation.
* The reviewer reproduced an automatic scope change, a failed second
  preparation of the same store, stale evidence after a failed check
  and a completed target appearing as outstanding. Rechecks found that
  the saved publication limits progress, both published names resolve
  the same pin, a failed check invalidates earlier evidence and the
  dashboard uses the latest plan.
* A delayed webhook reply after a new sign-in left the new retry
  intact. A project with two servers retained its first confirmation
  across a move. After an interruption the worker finished the second
  server and a subsequent restart found no outstanding target. An
  independent operator hold stayed in force when recovery cleared
  the pause for the interrupted attempt.
* A later application deployment could replace an earlier confirmation
  that covered DNS. The planner then omitted the server and failed to
  record the partial deployment. It now requires a matching policy and
  DNS coverage before omitting a server. An application request can
  still reuse a confirmation for that application alone.

Supplementary checks forced failures before a write and at commit,
compared the affected databases with their pre-transaction contents and
read successful changes from separate connections. They also raced
opposing dependencies, approval and withdrawal, inspection and repair,
and acceptance and confirmation. Additional move checks used disposable
databases to vary a single copied record at a time. The retained project
test used real numbered links with simulated Nix output paths. A separate
Git and Nix fixture evaluated a real output and distinguished absent,
valid and broken profile links. It did not build that output.

## Driver and cost comparison

The library uses the pinned `postgresql-simple` driver for transactions,
row codecs and streaming, with `postgresql-libpq` for configuring the
credential key and identifying the socket. The private component hides
connections, the transaction constructor and the identifier constructors
used by workers. Keeping the existing driver allowed the same transaction
and cursor behaviour as the pilot without requiring a running database
during compilation.

Enter `nix develop` at the repository root with the Stage 4a commit
available locally. Replace `cost-results` with a new directory outside
the checkout.

```sh
cabal build test:provider-database-operations --offline
suite=$(cabal list-bin test:provider-database-operations --offline)
cd packages/provider/service
bash test/database/costs.sh "$suite" "$HOME/cost-results"
```

The [comparison](../../packages/provider/service/test/database/costs.sh)
runs 20 one-profile deployments per database and checks for 120 progress
events, 120 messages, 20 confirmations and 20 results. The table gives
mean top-level statement counts and total statement time per operation
in one instrumented run. It includes transaction and cursor commands
and excludes connection setup. The database logged query plans, including
nested calls in the earlier functions.

| Operation | Version 1 statements | Version 2 statements | Version 1 ms | Version 2 ms |
| --- | ---: | ---: | ---: | ---: |
| Submit | 1 | 16 | 39.4 | 23.9 |
| Claim | 2 | 17 | 34.8 | 37.7 |
| Record plan | 2 | 18 | 30.5 | 26.5 |
| Confirm publication | — | 10 | — | 14.5 |
| Select | 2 | 12 | 22.8 | 16.6 |
| Start activation | 2 | 12 | 21.1 | 17.4 |
| Record activation | 2 | 13 | 17.3 | 18.9 |
| Verify | 2 | 14 | 15.5 | 18.7 |
| Confirm | 2 | 15 | 17.8 | 22.8 |
| Finish | 1 | 16 | 23.1 | 21.7 |
| Follow | 2 | 4 | 5.6 | 27.6 |
| Rebuild history | 1 | 7 | 15.2 | 60.5 |

Version 2 separately confirms publication. Deployment indexes occupied
1,531,904 and 1,589,248 bytes respectively in this sample, including
the new index on active recovery holds in version 2. History fetched
up to 256 records at once. With 4,216 events the reader used 18 fetches
per replay, including the final empty batch. Reading history and following
a request cost more in this sample. Ordinary progress no longer plans
the ownership transfer query for an already selected publication.
The measurements depend on instrumentation, connection lifetimes,
database size and machine load. They are unsuitable for forecasting
production latency.

## Stage 4b criteria

The following tables pair each [criterion](provider-service-database-operations.md#stage-4b-acceptance-criteria)
with the path exercised and the state checked. Read these results together with the final run's revision,
exit statuses and tree fingerprint. A failed check or a changed tree
requires a fresh assessment before the stage can be declared verified.

| Criterion | Evidence and outcome |
| --- | --- |
| 4b.01 | The package and Cabal built the private component. The boundary tests rejected SQL, database programs, driver imports, internal constructors and swapped identifiers. Catalogue checks found 132 classified tables, six transfer and restore functions and no application triggers. A conflicting key and an unrelated constraint failure produced distinct outcomes. |
| 4b.02 | The pilot and service exercised typed refusal, cancellation, a deferred foreign key, lost replies and reconnection. Failed writes left neither event nor message. Both clients recovered one ordered result. A superseded claim could not finish the retry. |
| 4b.03 | Request decoding reconstructed the digest for every task and both profile variants. Duplicate submissions and competing acceptances had one winner. Another caller, changed inputs and closed reviews failed. The published review name and store basename resolved to the same generation at the matching revision. |
| 4b.04 | The progress and DNS cases preserved health evidence, earlier confirmations and separate attempts. Bad outputs and failed lookups stopped work. The clients distinguished outstanding from confirmed targets. Shared work retained its original confirmation and a later deployment activated again. |
| 4b.05 | Concurrent sign-in and renewal, logout, revocation, replacement paths and a failed audit write preserved the original identities and grants. Repeating a role decision added no audit entry. A rejected refresh required reconnection. A late webhook reply could not override a newer authorisation. |
| 4b.06 | Both automatic queues survived rollback during completion and replay after commit. The original consumer and scope survived queue retirement. A newer push remained pending after fleet coverage. Stale SSH comparisons could not release a hold. |
| 4b.07 | The library checked grants, grant closure, push identity, dependencies, claims, scope, pinning and fulfilments under lock. The interface exposes no editor for past events. An operator corrected a message in SQL and read it back. PostgreSQL rejected deletion of the referenced operation. Removing diagnostics preserved the decisions. |
| 4b.08 | The move, renewal and recovery tests preserved the restricted request and acknowledged deliveries. Changed copies stopped takeover. A damaged import rolled back and the original succeeded with linked plans and all foreign keys active. The old credential could not replace the newer one. |
| 4b.09 | Concurrent startup and restart preserved data. A failed install rolled back. Version 1 stayed unchanged. A schema mismatch stopped import. A restored worker waited for the correct owner, checkout and epoch before reconciling the local repair. |
| 4b.10 | The comparison above used equal event and result counts, captured costs and plans, compared index sizes and checked bounded cursor reads with a longer history. |
| 4b.11 | The catalogue and direct constraint cases excluded the old project link and rejected missing, duplicate and cross-provider consumers. Concurrent registration returned one consumer. A source change, webhook and transfer preserved the project ID, consumer, grant, source history and completed delivery scope. |
| 4b.12 | Fault injection covered acceptance, claim, isolation, progress, both completions, retry, SSH, cleanup, move, cancellation and recovery. No partial transition became visible. Interrupted pushes and profile switches required an observation. Unavailable observations retained the hold. |
| 4b.13 | Cross-provider, account, repository and missing input cases failed. Competing inspections left one explanation and no abandoned claim. A valid request could pass the damaged one. Chromium resumed the original preview once after repair. Only the original inputs allowed resumption. Acceptance, expiry, withdrawal and subsequent transfer preserved the accepted files, time, operation and pin. |
| 4b.14 | The [relationship tests](../../packages/provider/service/test/database/relationships.sql) checked all five composite relationships before and after restore and transfer. The library refused invalid SSH decisions, unconfirmed selections, incomplete requirements and stale verification. Confirmation racing a failure could not credit an incomplete target. |
| 4b.15 | Source and catalogue checks found no old change table or notification channel. Counter rollback and equal-time races retained commit order after restore and transfer. Follow, Subscribe and Watch handled concurrent changes, removals, replacement, restart and lost access. Polling resumed eligible work. |

## Earlier stages

The [Stage 4a criteria](provider-service-database.md#stage-4a-acceptance-criteria)
use the updated Stage 4b rules for application checks, recovery and fresh
installation. There is no version 1 migration.

| Criterion | Evidence and outcome |
| --- | --- |
| 4a.01 | PostgreSQL rejected cross-provider pins and duplicate attempts. The request decoder refused an empty server selection. Project retirement retained earlier decisions. |
| 4a.02 | Two consumers shared one renewed connection. Another sign-in did not replace that grant. Withdrawing one permission left only the authorised fetch available. |
| 4a.03 | The CLI and browser recovered after a lost reply. The same identifier found one operation. A different user or payload failed and a new identifier permitted a redeployment. |
| 4a.04 | The queue accounted for duplicate and later pushes, shared hooks, failed project evaluation, its own push and an unmatched ref. It retained the failed project's prior revision. |
| 4a.05 | A published generation remained available for separate server requests across restart. A changed reservation, expired review or unselected alias could not authorise a new deployment. |
| 4a.06 | After a lost push acknowledgement the worker checked the remote revision. Divergence and lookup failure left the previous selection intact. |
| 4a.07 | Health success alone did not confirm a release with outstanding DNS. Retry kept both attempts and the earlier confirmation without repeating a completed system activation. |
| 4a.08 | After a local repair the worker inspected the running system and completed the interrupted application. A fresh request activated again. |
| 4a.09 | Two workers waited while repository and SSH holds overlapped. Resolving one left the other in force. An old key failed and only one worker reclaimed the approved request. |
| 4a.10 | Loading, disconnect, cursor replay, service restart and revocation retained one result. The browser replaced stale snapshots and removed retired items. |
| 4a.11 | Damaged copies exposed omissions and changed reviews, approvals, holds, cleanup and retained inputs. Valid holds survived import. Cancellation released temporary roots while keeping pending work available through garbage collection. |
| 4a.12 | The hosted CLI, browser and two installations retained request identity, numbered selections, a restricted store path and the later push through expiry, renewal, lost transfer and interruption before selection. The new owner resumed the interrupted request, activated the application once and confirmed its DNS on both nameservers. |
| 4a.13 | Fresh installation, restart and a separate paused restore preserved shared history and pending work. The wrong installation or epoch could not resume the queue. |
| 4a.14 | Three pushes retained their distinct revisions and shared one covering deployment. A change outside that coverage remained separate. |
| 4a.15 | The automatic fleet and a client shared only completed work accepted before confirmation. A stricter policy, incomplete target or later submission required separate work. |
| 4a.16 | A failed health check remained visible with the previous confirmation in both clients. No fulfilment used the incomplete target. The failure remained in history after retry. |
| 4a.17 | Exact and revision-bound work retained its pin. A compatible retry preserved the earlier plan and checked placement and inputs. Malformed client scopes and replacement pins failed. |
| 4a.18 | The key, history and interface review covered the application tables and their dependencies. Conflicting grants, renamed paths, parent deletion and diagnostic removal preserved the earlier decisions. |
| 4a.19 | Priority, delayed retry, pending dependency, cycle, restart, changed publisher and withdrawn authority cases allowed only eligible work to run. |
| 4a.20 | Catalogue comparison rejected an unclassified table. Row digests detected individual column changes. Local authority, worker records and outstanding forwards stayed local. |
| 4a.21 | A fresh clone deployed with the hosted database unavailable. Retired names and UIDs stayed reserved. Restore required ownership checks and verification of the repair. |
| 4a.22 | Reports and clients agreed on the previous confirmation, failed release, unreachable server and absent profile. The comparison captured pending work, progress and confirmation query plans. |

The [Stage 4 criteria](provider-service-handoff.md#stage-4-acceptance-criteria)
cover publisher changes and moves in both directions.

| Criterion | Evidence and outcome |
| --- | --- |
| 4.01 | Switching to hosted deployment preserved the notification, checked the unfinished target and kept workstation credentials out of the hosted checkout. |
| 4.02 | The CLI used the working publisher setting and the worker checked the branch after restart. A disagreement stopped submission. The saved delivery ran once. |
| 4.03 | Local repair without PostgreSQL preserved reservations and the other project's queued push. The hosted worker checked the installed system on return. |
| 4.04 | The unreachable service and missing reservations each stopped the fresh clone. Restoring the reservations and selecting local deployment allowed the repair. |
| 4.05 | Preview and save did not transfer ownership. The preparation pause survived restart, allowed status reads and blocked competing changes. |
| 4.06 | A missing path or damaged restore prevented takeover. A complete copy preserved the reviewed revision, approval and history. |
| 4.07 | Late credentials, changed placement and competing pushes failed. Only the original owner could cancel an unpublished move. |
| 4.08 | Both installations paused after publication. Renewal, lost receipt and replay retained one transfer and the later push. |
| 4.09 | Only the destination resumed an interrupted switch. The automatic retry used the current placement. A pinned retry kept its original scope and left the current selection intact. |
| 4.10 | Buffered and duplicate notifications and a lost forwarding acknowledgement produced one delivery per identity. Retirement waited for DNS and drain. Closed intake returned HTTP 503. |
| 4.11 | The original CLI and browser recovered through the proxy switch without resubmitting. Existing results and preparations remained available. Returning required a new review and ownership epoch. |
| 4.12 | Both profile layouts retained their numbered paths across collection. The restored generation retained its later reservations. Earlier preparations required the original starting inputs. |
| 4.13 | Missing reservations, generation and migration evidence and a changed approval each prevented takeover. The complete copy still required approval before deployment. |
