# Stage 4a assessment

The [provider service database](provider-service-database.md) is verified
and awaiting merge. This assessment covers the changes to
`9ad56f4f9b9504637ab35da59ade7967b2e94f2f` on
`refactor/provider-service-database`. The implementation and test patch
has Git object ID `485d5eae9166459565c4c6c2531ca0c4bb87ce95`. To identify that patch from
the rebased branch, run this in the repository root.

```sh
git diff --binary 9ad56f4f9b9504637ab35da59ade7967b2e94f2f -- modules packages tests | git hash-object --stdin
```

## What ran

The assessment used the 106 Linux x86-64 flake checks whose names
start with `hostenv-provider-`, `provider-` or `provider_` and the
three integration tests `provider-service-handoff-vm-test`,
`provider-service-handoff-renewal-vm-test` and
`provider-tack-migration-vm-test`. The [test guide](../../tests/README.md)
describes the fixtures.

The [service tests](../../packages/provider/service/test) used private
PostgreSQL clusters, Git repositories and the actual client protocol.
They controlled external failures with fixture commands and local HTTP
servers. The VM tests used NixOS, Nix profiles, SSH, deploy-rs, the CLI
and Chromium. GitLab and DNS services were simulated. The reporting test
injected worker events to compare individual health, DNS and inspection
outcomes with both clients. The transfer test also followed a real
interrupted deployment through to its DNS change. No production database,
repository, server or public DNS zone was involved.

### Repeating the checks

Run the following in Bash from the repository root on x86-64 Linux
with Nix and virtualisation available. The assessment resolved the
derivations with the evaluation cache disabled. It built missing
outputs and used `--rebuild` for every existing output. The commands
below also repeat newly built checks.

```bash
git diff --check 9ad56f4f9b9504637ab35da59ade7967b2e94f2f
nix develop --command cabal build all --offline -j3
nix develop --command cabal test all --offline -j3 --test-show-details=direct
mapfile -t names < <(
  nix eval --option eval-cache false --json .#checks.x86_64-linux --apply builtins.attrNames |
    jq -r '.[] | select(test("^(hostenv-provider-|provider[-_])"))'
)
targets=()
for name in "${names[@]}"; do
  targets+=(".#checks.x86_64-linux.$name")
done
for name in provider-service-handoff-vm-test provider-service-handoff-renewal-vm-test provider-tack-migration-vm-test; do
  targets+=(".#packages.x86_64-linux.$name")
done
nix build --no-link --keep-going -L "${targets[@]}"
nix build --no-link --keep-going -L --rebuild "${targets[@]}"
```

All 109 Nix targets and all three Cabal suites passed. The assessment
also checked local documentation links and anchors, parsed changed
Nix files with `nix-instantiate --parse` and checked scripts with
`bash -n` and `node --check`. Both proposals retain their original
criteria.

Additional checks used disposable PostgreSQL databases. They compared
eligibility and confirmations before and after removing diagnostics,
tried conflicting dependencies in concurrent transactions, ran the
backup and recovery example and replayed the eight reporting states.
A separate run of the request fixture used the CLI over loopback TLS
in an isolated network with a temporary workstation registration.
The service and database were real. The fixture controlled the fleet
and simulated the failure on the second server.

A second worker run put the shop on the second server and simulated
an incorrect CNAME. A separate request checked the shop while DNS
was still wrong. Correcting the CNAME allowed the original request
to finish. The test repeated the retry with a failed HTTP check.
Both runs counted calls to deploy-rs. The first server activated
once per release. The second server repeated its system activation
when retrying the failed shop.

### Findings and limits

The assessment found four gaps. When a retry reused a plan,
the history credited both attempts with the same confirmation.
The database also allowed an extra server after a request was
accepted and an extra requirement after a target was confirmed.
The revised view checks the attempt that emitted the confirmation.
The database now refuses both additions. A separate application check
also hid an unresolved DNS failure. The status query now checks
pending DNS work for the same server, profile and generation.
The regression tests cover all four cases.

No numbered criterion remains open. The checks cover a fresh version 1
installation and recovery from its backup. They do not establish an
upgrade path from the discarded prototype or test a live provider.

## Database review

The [baseline](../../packages/provider/service/Hostenv/Provider/Database)
contains 137 tables. The catalogue check compares the classification and
primary keys with PostgreSQL. The transfer test populates every table
and compares the restored rows independently of the transfer digest.

| Group | Tables | Key and dependency review |
| --- | ---: | --- |
| Identity | 10 | Users, issuers, external accounts, connection periods and credentials have separate identities. Membership is specific to a provider. Grants refer to the approved connection. Token renewal changes its one credential record. |
| Repository | 21 | Provider and Git directories have independent keys. A repository keeps its external identity through a rename. Paths, revisions, consumers, grants, hooks, subscriptions and deliveries have distinct lifetimes. A hook and external delivery ID identify a notification. |
| Deployment | 78 | An operation owns its request, scope and numbered attempts. Pins, preparations and selections are separate. A plan owns the concrete targets and their requirements. Events, evidence, confirmations and fulfilments preserve the facts used in each decision. Holds refer to the work they stop. One comparison identifies the subject of a review. |
| Handoff | 13 | Installations, moves, manifests, steps, receipts and row comparisons refer to the provider and the relevant move. Numbered links and starting files are individual records. A receipt authorises selection at the new owner. |
| Local | 15 | Authority, claims, transfer credentials, checks and forwarding buffers belong to one installation. No shared row needs a local parent. These tables remain outside a move. |

The provider comes first in scoped keys and references. Partial unique
indexes protect current records such as active grants. Deferred checks
cover restrictions and evidence spanning several rows. The public views
translate between the service and these records. The mutable branch and
project queues keep scheduling information for each delivery group.
The attempt history and observed profiles remain separate from those
summaries. Stored review inputs identify the files in an immutable
preparation. The worker compares them before using it.

## Stage 4a results

| Criterion | Result | Evidence and outcome |
| --- | --- | --- |
| 4a.01 | Implemented and verified | The composite key in `pinned_generations`, the unique attempt number and deferred `check_request` protect deployments. `register_project` retires a project. `database.sql` and `integrity.sql` rejected a foreign generation, duplicate attempt and empty server restriction, including checks deferred to commit. Retiring the project preserved its results. |
| 4a.02 | Implemented and verified | `RepositoryAccess.checkGrant` follows the consumer's grant to its connection. `identity.save_credential` updates the shared credential. `test-repository-access.sh` renewed the shared connection, signed in with another account and withdrew one consumer's access. Only the remaining consumer could fetch the private library with the original account. |
| 4a.03 | Implemented and verified | `API.hostedHandler` calls `Queue.enqueue`. `deployment.submit` compares the owner and request digest under a provider lock. `test-provider-api.cjs` dropped the reply after commit. The browser and workstation protocols recovered one operation. Reusing the ID with different inputs or a different user failed. A new ID allowed another deployment. |
| 4a.04 | Implemented and verified | `DB.receiveDelivery` calls `repository.receive`. The worker resolves subscriptions through `schedule`, `checked` and `delivery_operations`. `test-webhook-queue.sh` and `test-publication.sh` checked duplicates, a newer push during deployment and a shared library used by two projects. The failing project retained its revision. A publication callback caused no extra activation. An unmatched ref retained its reason without scheduling work. |
| 4a.05 | Implemented and verified | `deployment.prepare` preserves the inputs. `Publication.checkAcceptedReview` and `Generation.checkedPreparation` check them before selection. `test-provider-requests.cjs` prepared the same store object twice, restarted the worker and used a saved generation separately on two servers. Each request kept its scope. The database round trip also covered browser reviews of a fleet, a server and an environment. Chromium reopened a saved single-server review after a restart. Changed reservations and expiry prevented selection of an unpublished preparation. |
| 4a.06 | Implemented and verified | `Publication.runInteractive` and `runPublication` keep the proposal until a branch lookup and ancestry check establish the result. `test-publication.sh` resumed a pushed proposal after a failed lookup. It distinguished an unavailable branch from a competing commit and preserved the old selection in both cases. The worker checked the published commit before continuing. |
| 4a.07 | Implemented and verified | `Operation` emits separate verification, DNS and confirmation events. `progress_event` links each to an attempt and `confirm_target` checks the evidence. The VM [reporting fixture](../../tests/integration/provider-reports.sql) supplied the system activation, successful verification and failed DNS results to the worker's progress writer. The CLI and browser retained the previous release and the DNS failure through a separate application check. The shop on `node-b` gained a confirmation only on retry. The fleet operation kept both attempts and one recorded system activation on `node-a`. The history attributed each confirmation to the correct attempt. |
| 4a.08 | Implemented and verified | `local.observe_publisher` opens reassessments. `Decision` and `Operation` check the running closure and activation evidence. `progress_event` resolves each confirmed target. With automatic deployment disabled the worker checked the running system closure, finished application activation despite an installed link, and recorded the reassessment. A later explicit deployment activated those targets again. |
| 4a.09 | Implemented and verified | `HostKeys` compares offers through `deployment.compare_keys`. `blocked_operations` keeps unrelated holds and `claim` serialises workers on the authority row. Two workers followed the held request in `test-provider-requests.cjs`. Releasing repository access left SSH pending. The old comparison returned HTTP 409 after rotation. Approving the new key produced one successful attempt after the pause. Two independent database connections also raced for one eligible operation and obtained one claim. |
| 4a.10 | Implemented and verified | `Queue.reportOn` reads the change number and history in one snapshot. `API.hostedView` and `Subscription.watch` supply the browser with a saved summary and subsequent changes. `Queue.follow` checks the owner and resumes after the supplied sequence. Chromium held the first view until the next result committed. The subscription delivered the change. After a project rename with an unchanged clone URL, a second tab received all 13 changes in order. Both clients resumed from their cursors after interruption. The API tests denied replay after access was withdrawn. |
| 4a.11 | Implemented and verified | `handoff.inventory` and `discrepancy` compare complete rows. `GenerationTransfer.checkPaths` forces the profiles. `Handoff.reopenSource` releases temporary roots. `requests.sql` tested missing comparisons, a pause, the clean-up flag, cancelled destination, generation under review and independent changes to the last two. Each discrepancy identified the affected relation. `resumption.sql` checked the restored holds independently. The move tests rejected an unevaluable profile and checked temporary and retained roots after cancellation and garbage collection. |
| 4a.12 | Implemented and verified | `Client.remote` submits the request. `deployment.transferred_pin`, `Decision.checkPinnedScope` and `Operation.applyTransferred` bind the retry to the published path and authorised targets. The [handoff VM](../../tests/integration/provider-service-handoff-vm.nix) interrupted a CLI request for the published generation on `shop`. The branch advanced during a separate move. After expiry, renewal, lost replies and an interrupted switch, one destination owned the queue. The original request kept its store path and only the system and storefront on `shop`. DNS completed, the move remained selected and the initiating operation kept both attempts. Both clients followed their original IDs. Repeated delivery IDs occurred once. |
| 4a.13 | Implemented and verified | `Schema.install` checks the baseline. `local.pause_restore` and `resume_restore` require a verified binding and ownership number before reopening. Service startup installed version 1 in an empty database and preserved existing records on restart. Separate backup and restore tests compared access, history, pending work and generation references. The restored worker stayed paused with a wrong epoch. This is the first baseline. There is no preceding numbered version to upgrade. |
| 4a.14 | Implemented and verified | `Publication.checkProviderBranch` tests the ancestry of each revision in `delivery_work`. `deployment.automatic` links covered changes. The publication test submitted three branch revisions before starting the worker. All three retained their revision and referred to one deployment. The worker kept an unreachable revision separate and recorded why a different branch was ignored. |
| 4a.15 | Implemented and verified | `Publication.unfinished` checks overlap and installed targets. `deployment.share` and `check_fulfilment` compare policy, scope, generation and committed change numbers. The request test blocked confirmation after the health check. The overlapping client waited. A separate run used `hostenv deploy --node node1` at the same point and matched its request ID to the waiting operation. Confirmation satisfied it once, with one activation on the first server and a fleet failure on the second. A new request ran again. `integrity.sql` rejected weaker evidence and checked both commit orders at equal timestamps. |
| 4a.16 | Implemented and verified | `progress_event` records failed verification. `confirmed_profiles` keeps the previous release. `deployment_history` joins the confirmation event to its own attempt. The reporting test left the previous release visible alongside a failed mandatory check, then recorded success on retry. The earlier failure remained in history. The database rejected incomplete evidence for fulfilment and a new requirement for an already confirmed target. |
| 4a.17 | Implemented and verified | `check_request`, `lock_request`, `new_plan` and `check_plan` enforce the requested scope, generation policy and plan lineage. The integrity and request tests kept exact and revision pins through a placement change. Compatible work could replan the original change and kept both plans. Missing and replacement pins, extra servers after acceptance, mixed restrictions, client project scope and an expired unpublished preparation were rejected. |
| 4a.18 | Implemented and verified | `retain_history` protects decisions. `repository.reserve_path` closes old grants. The partial unique index limits current grants. The integrity tests prevented changes and deletions of events, decisions, plans and confirmations, and deletion of a referenced parent. Concurrent grants could not duplicate a permission, even with different paths. Renaming and reusing the old path conferred no access. Removing diagnostic documents did not alter eligibility or confirmation. |
| 4a.19 | Implemented and verified | `check_dependency` locks the provider. `eligible_operations` orders runnable work. `Queue.processQueue` checks ownership and the branch before execution. `scheduling.sql` and the claim tests rejected a cycle, skipped a blocked priority and a future retry, and found the released dependency from a new connection without a wake-up. Publisher and authority tests kept the checkout and activations unchanged while paused. |
| 4a.20 | Implemented and verified | `handoff.require_catalogue` checks the transfer policy. `HandoffSnapshot` exports four schemas. `local.restore_tables` verifies the copy before takeover. `test-database.sh` and `compare-transfer.sql` checked all 122 shared and 15 local tables. An unclassified table stopped the check. A single changed column broke the comparison. Authority, claims, credentials for the move and unacknowledged deliveries stayed local. |
| 4a.21 | Implemented and verified | `Publisher.publisherAt` selects the local CLI path. `Generation` checks tracked reservations. `local.resume_restore` and `Publication` gate hosted resumption. With the database and service stopped, the CLI used an independent checkout for a local repair. UID 2100 and the retired name stayed reserved. The restored service verified ownership and checked the repaired fleet before resuming saved work. |
| 4a.22 | Implemented and verified | `Operation.inspectProfile` and `deployment.observe_profile` distinguish observation failures. `Queue.describeRequests` reads `server_status` for both clients. Chromium checked the failed stage in the saved summary and the full CLI diagnostic on the live Deployments page. The VM compared `server_status` with CLI and browser output through success, failure, failed inspection and recovery. An unreachable server and a missing profile on a reachable server gave distinct outcomes and retained the same prior confirmation. The query plans follow below. |

### Reporting queries

[`reporting.sql`](../../packages/provider/service/test/reporting.sql)
adds 1,500 completed deployments, runs `ANALYSE` and records
`EXPLAIN (ANALYSE, BUFFERS, TIMING OFF)` in the database check log.
These are the access paths for that history.

| Query | Observed plan |
| --- | --- |
| First eligible operation | Index-only scan of `ready_order` with eligibility checks before the limit |
| Progress after a cursor | Index scan of `events_provider_id_operation_id_sequence_number_key` for the provider, operation and sequence |
| Latest confirmation | Backward scan of `confirmations_provider_id_change_number_key`, with primary key lookups on targets and plans |

## Stage 4 scenarios repeated

The [original assessment](provider-stage-4-assessment.md) describes
the earlier release. These results use the new database.

| Criterion | Result | Evidence and outcome |
| --- | --- | --- |
| 4.01 | Implemented and verified | `Publication.branchPublisher` and `Webhook.runWebhookIteration` check the branch before resuming deliveries. The worker followed the committed publisher, retained queued pushes during a pause and repeated a failed health check on resumption. |
| 4.02 | Implemented and verified | `Publisher.publisherAt` reads the workstation. `Client.checkRevision` compares its revision with the service. A stale client reported the revision mismatch. A working edit allowed a local repair without changing the publisher seen by the hosted worker. |
| 4.03 | Implemented and verified | `Operation` checks the running system and application evidence against the selected generation. The local CLI repaired the second server while the database was offline. The worker compared the running closure, retained reservations and verified each application before confirming it. |
| 4.04 | Implemented and verified | `Client.remote` reports an unreachable endpoint. The local path uses `Generation.ledger`. An unreachable service caused no activation. The local path required the tracked reservations before it could allocate an account. |
| 4.05 | Implemented and verified | `Publication.startMove` calls `Handoff.beginHandoffLocked` only on deployment. The pause is recorded in PostgreSQL. Preparation compared the committed and evaluated placements. Mismatched placement and stale inputs stopped the move before takeover. |
| 4.06 | Implemented and verified | `HandoffSnapshot.restoreHandoffSnapshot` and `GenerationTransfer.verify` check the database and paths. The service refused a different schema, missing generation and missing preparation inputs. It checked every shared column, including holds, before permitting transfer. |
| 4.07 | Implemented and verified | `Handoff.recoverExpiredHandoff` checks the live branch before `reopenSource`. Failed preparation and cancellation released the temporary roots. Expiry checked the original placement before reopening the source. |
| 4.08 | Implemented and verified | `Handoff.renewPublishedHandoff` permits a verified retry of `stageHandoffDataLocked`. A move already on the branch survived a lost checkout import reply and expiry. Renewal allowed another copy. The destination still needed verification before taking responsibility. |
| 4.09 | Implemented and verified | `Handoff.takeOverHandoff` checks the receipt before `GenerationTransfer.verifySelection` and `select`. `Publication` reassesses earlier project and client requests. An extra link before transfer stopped the move. After the receipt, retry completed the numbered switch once and resumed the earlier CLI deployment with the original pin and scope. |
| 4.10 | Implemented and verified | `Handoff.drainHandoffLocked` forwards saved IDs and `receiveHandoffDelivery` records them transactionally. The source waited for an active write, buffered deliveries during the snapshot and retried a lost acknowledgement. The destination recorded each delivery once. |
| 4.11 | Implemented and verified | `Client.remote` and the browser resume through `API` using their request identifiers and cursors. Both clients followed the move through the new endpoint. `Connection.ready` kept the request output in memory and sent the previous cursor while the new worker checked the publisher. The previous result and preparation were still available. Progress appeared once. |
| 4.12 | Implemented and verified | `GenerationTransfer.capture`, `restore` and `verifySelection` preserve the numbered links and the selected generation. The VM tests refused an out-of-scope input file, preserved generations 11 and 12 and exercised the restored selection numbered 13. Retained profile evaluation failed when a deployment input was unavailable. |
| 4.13 | Implemented and verified | `Handoff.checkHandoffDestination`, `Operation.checkMoveMigrations` and `handoff.discrepancy` check the proposed takeover. Missing reservations, a pending generation, migration evidence or SSH approval stopped takeover. The transfer tests also checked the restored review and clean-up conditions before execution. |
