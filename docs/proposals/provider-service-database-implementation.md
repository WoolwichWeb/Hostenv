# Stage 4b implementation plan

Begin with a deployment of the `shop` profile on `node-a`. Use the
[request pilot](evidence/stage-4b/README.md) to see how the worker can
save progress, recover from a failed write and return the same result
to a reconnecting client. Then implement that request in the service's
private database library.

The [Stage 4b proposal](provider-service-database-operations.md) defines
the schema, application rules and acceptance criteria. This plan
describes how to implement them in the
[service package](../../packages/provider/service). Paths beginning
with `db/` below are relative to that package. Existing source links
identify the code being replaced.

## Order of work

Use the Stage 4a revision as the working comparison throughout the
rewrite. Develop the library and its tests on a separate branch with
an empty database for schema version 2. Keep the existing executable
and fixtures on version 1 until the switch. A contributor can build
and test the new component without starting the old worker on its
database.

| Step | Work and prerequisite | Finish this step when |
| --- | --- | --- |
| 1. Establish the baseline | Record the [existing checks](#where-to-test) and the revision. Add the [private library](#package-layout), its integration test and the complete [version 2 schema](#the-fresh-schema). | An empty database installs twice without losing its fixture. Both versions reject the other's database before writing. The catalogue has the expected tables, keys, functions and triggers. |
| 2. Implement transactions | With the new component in place, implement [rollback, locking and reads](#transactions-and-locks). | A typed error, a cancelled worker and a failure at commit leave no partial changes. A reviewer has checked the runner and lock order. |
| 3. Implement one request | Use the fixture from step 1 and the runner from step 2 for the [worked deployment](#one-request-from-submission-to-replay). | The library passes the replay, claim, interruption and repair cases. Compare the parameter records and streaming reader with the pilot. Record the driver decision before adding more operations. |
| 4. Complete requests and publication | Extend step 3 to every task, pin and scope, preparation files, updates, holds, sharing, progress and recovery. | The request and history cases in 4b.02–04 and 4b.12–15 pass through the library, including a changed or withdrawn review. |
| 5. Install and administer a provider | Replace the fixture setup with real installation, membership, session, connection, project, consumer, path and grant operations. | First sign-in, renewals and concurrent registrations preserve the right identity and audit records. Check 4b.05, 4b.07 and 4b.11. Review token rotation before using the new code for moves. |
| 6. Complete automatic work | With publication and grants available, convert intake, scheduling, publisher checks, SSH decisions and both automatic queues. | Workers competing for the same delivery produce one outcome. A later push stays queued. Repeat the interruptions in 4b.06. |
| 7. Move and restore | Use the same request, credential and delivery operations to seal, copy, renew, transfer and recover. | The comparison includes every shared column. A changed copy rolls back. A reviewer has checked the handoff and recovery transactions in 4b.08–09. |
| 8. Switch the service | Connect all handlers, reporting, subscriptions, startup and external clients to the tested library. Replace the old baseline and fixtures together. | The executable has no driver dependency or direct database calls. Run all [Stage 4b criteria](provider-service-database-operations.md#stage-4b-acceptance-criteria), including 4b.01, 4b.10, both VM scenarios and the revised Stage 4a checks. |

While the old executable still builds, use a separate source directory
and test target for the new library. The test target can import the
library even though the old executable still has its own
`Hostenv.Provider.DB`. Never link both definitions into one component.
At the switch remove the old module, SQL scripts, driver dependencies
and temporary test setup. Keep the new component's integration tests.

This separation matters for every insert into `deployment.operations`.
The [old trigger](../../packages/provider/service/Hostenv/Provider/Database/001-02-operations.sql)
assigns an acceptance number to requests, membership and grant changes,
checks, automatic deployments, moves and standalone SSH reviews.
All those writers must allocate the number explicitly in version 2.
Do not add a transition mode, fall back to a view or run both paths
for comparison on the same data.

## Package layout

Add an internal library named `provider-db` to the
[Cabal file](../../packages/provider/service/hostenv-provider-service.cabal)
with `hs-source-dirs: db`. Give the executable a dependency on
`provider-db` at the switch. Keep shared domain types in the existing
core and operations libraries. Pass small settings and observed values
into the library so it never needs to import a handler or the executable's
`AppConfig`.

| Under `db/Hostenv/Provider/` | Responsibility |
| --- | --- |
| `DB.hs` | Open the database from settings. Export the opaque handle, typed errors and task interfaces. |
| `DB/Internal/Connection.hs`, `DB/Internal/Transaction.hs` and `DB/Internal/Types.hs` | Keep connections, field codecs, transaction runners, identifier constructors and checked claims private. List these as `other-modules`. |
| `DB/Schema.hs` and `DB/Schema/002-*.sql` | Install the embedded baseline and verify its version under the schema lock. |
| `DB/Requests.hs` and `DB/Progress.hs` | Submit, claim, record observations, finish, inspect and replay. |
| `DB/Accounts.hs` and `DB/Repositories.hs` | Sign in, renew, register, grant and withdraw. |
| `DB/Deliveries.hs` and `DB/Reviews.hs` | Manage checks, queue generations, decisions and holds. |
| `DB/Moves.hs` and `DB/Snapshot.hs` | Transfer ownership, export a snapshot and run PostgreSQL clients. |
| `DB/Reports.hs` | Read authorised snapshots and stream history. |

Expose the task modules needed by the executable. Put any transaction
fragments shared by two tasks in an unexposed module under
`DB.Internal`. A handler can call `finishRequest database claim result`.
It cannot call `runWrite`, supply SQL, construct a claim or borrow a
connection. Where the worker needs a value from a claim, expose a
read-only accessor.

Add `db/` to the [Nix source set](../../packages/provider/service/package.nix),
include the SQL in Cabal's `extra-source-files` and add `uuid-types`
to both dependency lists. Adjust the [test builds](../../packages/provider/service/test/default.nix)
that compile service sources directly. Build the library as a component
so these tests use its public interface. Keep an internal test target
for transaction failure injection. A test may compile the private
modules directly. The executable must never do so.

Check a deliberately invalid handler in a build test. Its driver import,
attempt to construct a claim and use of an operation ID as a request
ID must each fail independently. Also compile a valid handler against
the same package environment. Check the production source list for
SQL and invocations of `psql`, `pg_dump` and `pg_restore` outside
`Hostenv.Provider.DB` and its children. Include a failing example for
each check. Keep SQL fixtures and the standalone pilot out of that list.

## The fresh schema

Write the final definitions directly in dependency order. Start from
the [Stage 4a scripts](../../packages/provider/service/Hostenv/Provider/Database)
and the [proposed baseline](provider-service-database-operations.md#installing-the-new-baseline).
The pilot assembles an empty test database from a pinned export. Its
setup script is only for reproducing that experiment.

1. Define identities, repositories and consumers first, then operations,
   deployments, attempts, events, evidence, ownership and local state.
   For mutually dependent tables, add the referencing key after both
   tables exist. Remove defaults that call `repository.provider()`.
2. Apply the [consumer](provider-service-database-operations.md#store-the-project-on-its-repository-consumer),
   [request](provider-service-database-operations.md#keep-the-source-and-account-on-the-request)
   and [preparation](provider-service-database-operations.md#accept-a-preparation-once)
   changes. Include the submitted generation name and the initiating
   consumer for service work. Put the optional base revision on the
   plan. Drop the client change log. These changes leave 132 tables.
3. Apply the [five composite relationships](provider-service-database-operations.md#replace-the-nine-result-checks).
   Rebuild the history and status joins on provider, operation and
   attempt number. Add mandatory `result_sequence deployment.number`
   to `deployment.request_results`. Reference
   `deployment.events(provider_id, operation_id, sequence_number)`
   with the same provider and operation. Keep the primary key on
   provider and operation. This permits at most one result per request.
4. Rebuild the eligibility and reporting views. Install the
   [six transfer and recovery functions](provider-service-database-operations.md#transfer-and-recovery)
   and update the transfer list and version together. Check every
   table with `handoff.require_catalogue()`.
5. Replace the version and filename tests in
   [Schema.install](../../packages/provider/service/Hostenv/Provider/Schema.hs),
   [the database fixture](../../packages/provider/service/test/test-database.sh)
   and [the handoff fixture](../../packages/provider/service/test/test-handoff.sh).
   Compare both a new installation and a restart with pending work.

## Transactions and locks

The [pilot runner](evidence/stage-4b/Hostenv/Provider/DB.hs) uses
`ExceptT` for an expected refusal. Inside the private transaction
runner, turn a refusal into a private exception so the driver's
transaction bracket rolls back. Catch that exception **outside**
the bracket. A returned `Left` inside the bracket would commit.

```haskell
newtype Abort = Abort WriteError deriving Show
instance Exception Abort

runBody :: Connection -> Tx a -> IO (Either WriteError a)
runBody conn tx =
  (withTransactionMode (TransactionMode ReadCommitted ReadWrite) conn $ do
      result <- runReaderT (runExceptT tx) conn
      either (throwIO . Abort) (pure . Right) result)
  `catch` (\(Abort reason) -> pure (Left reason))
```

Keep this helper internal. `runWrite` brackets the configured connection
and handles recognised driver errors around the whole call, including
commit. Use the existing credential-key setup in
[DB.withDb](../../packages/provider/service/Hostenv/Provider/DB.hs).
Let asynchronous cancellation propagate after cleanup. A failed
rollback or uncertain connection must close that connection.
A committed refusal such as `ReconnectionRequired` is a successful
transaction result. It may include a saved credential withdrawal.

For a single expected row, match the whole result list and handle
zero, one and several rows explicitly. For a conditional update,
return the changed keys and compare them with the expected set.
Use the pilot's `RequestRow` as a model for parameter order and compare
the stored columns with distinct fixture values. In a batch, join
returned rows to their input keys. A query result without an explicit
order cannot establish the order of targets.

### Lock order

Acquire only the locks required by the operation, in this order.

1. Take the checkout lock before work that observes or changes the
   checkout. Never wait for that lock inside a database transaction.
   Installation and snapshots take the existing schema advisory lock
   before reading tables.
2. Lock the queue state for shared intake, or exclusively for a change
   of intake. Lock active installation authority before claiming,
   recovering, changing ownership or checking an active worker.
3. Lock the provider for submission or dependency changes. For
   repository and account work take the issuer, repository, account,
   membership and connection locks needed for that decision. A token
   refresh locks only the affected connection after the intake gate.
4. Lock the affected move or queue entries, then existing operations,
   attempts and their preparation, plan, target or hold rows. Acquire
   multiple rows of the same kind in ascending key order. A fleet
   completion must collect the affected project keys before locking.
5. Lock the counter when allocating order. It remains locked through
   commit. Acquire any competing parent locks before allocation.
   New rows created by this transaction are private until commit.

For ordinary writes use `READ COMMITTED`. After locking a common
parent, re-read the facts in a separate statement. A claim can skip
a busy row and return idle. A completion must check the exact claim
and cannot skip its locks. All writers of the same facts, including
administrative release and recovery, must use the same parent lock.

Use a read-only `REPEATABLE READ` transaction for a snapshot and its
counter. Keep the exported handoff snapshot open until the schema
and data dumps have finished. A read-only streaming fold must consume
its rows before the connection closes.

## One request from submission to replay

Use the existing [version 1 request](../../packages/provider/core/Hostenv/Provider/Protocol/V1.hs).
In the pilot the test provider has an active installation, an open
queue, a current service publisher and an administrator. The provider
branch is `main`. The submitted revision consists of 40 lower-case
`a` characters. The request is equivalent to the following value.

```haskell
V.Request "pilot" (V.Submit revision
  (V.Deploy Nothing (V.Environment "shop" (Just "node-a"))))
```

The caller has authorised one profile. There is no named generation.
Save the reviewed revision and pin the generation when the first plan
is recorded. Use the same request key throughout, including after a
restart.

| Event sequence | Action | Records visible after commit |
| --- | --- | --- |
| 1 | Accept the request | One `operations` row with its acceptance number, `client_requests` with owner, source, account, revision and digest, an `at_revision` deployment, one requested profile, the accepted event and the worker wake time. |
| 2 | Claim work | Attempt 1 with its installation, attempt input revision, active local worker run and claimed event. Return the work and claim together. |
| 3 | Record `DeploymentPlanned` | Pin `/nix/store/provider`. Save the plan, attempt link, target `node-a.shop`, expected output `/nix/store/shop` and ordered activation and verification requirements. The fixture publication is already confirmed at the submitted revision. |
| 4 | Record `DeploymentStarted` | Link the observed profile number 3 to the confirmed publication of this generation. |
| 5 | Record `ActivationStarted` | Save the intention against the activation requirement before calling the server. |
| 6 | Record `Activated` | Save the observed success and evidence for activation. A confirmation now must fail because verification is outstanding. |
| 7 | Record `VerificationFinished` with `ChecksPassed` | Save the verification result and its evidence. |
| 8 | Record `TargetConfirmed` | After checking the two requirements, save the confirmation and its order. The shared history fold now reports this target confirmed. |
| 9 and 10 | Finish | Stop the attempt and worker, append the attempt outcome, finish the operation and link its one client result to event 10 on attempt 1. Both events commit together after checkout work succeeds. |

Each event in rows 3–8 has a progress detail and one message sharing
its event ID. The other events need no message. A message sent on its
own takes a new event number. The numbers above apply to this fixture.
A real worker may emit other messages between events.

Read the request with `Follow "pilot" 0`. Expect six progress replies
and one `Finished True "Completed."`. Drop the connection after sequence
5. Both clients should request `Follow "pilot" 5` and receive messages
6–8 and the same result. Never use the provider counter or a count of
messages as this cursor.

To test a lost acknowledgement, end the writer after commit and read
the result in another process. Repeating submission with the same key,
user and inputs must find the same operation. Repeating completion
requires the same provider, operation, installation, attempt, outcome
and result. A later attempt with identical text cannot replay that
completion. A cancellation recorded between attempts has no worker
claim to replay.

### Request identity

Parse the command once. Compute the digest in Haskell over a stable
encoding of the provider URL, branch, submitted revision and typed
task, and check the user separately. Use a fixed-order JSON array
with explicit constructor names. Give each task a distinct encoding,
including `Prepare` and `PrepareReview`. Preserve the order of update
inputs, the preview flag, the generation name, the scope and an
optional expected server. Encode absent optional values as JSON null.
The pilot uses the array below for its one variant.

```json
["https://git.example.test/org/provider","main","aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","Deploy",null,"Environment","shop","node-a"]
```

Use the following fields after the URL, branch and revision. In the
table, append the fields of the target directly to the array. Use
`"Fleet"`, `"Server", name` or `"Environment", profile, expectedServer`.

| Task | Remaining fields in order |
| --- | --- |
| Prepare | `"Prepare"` |
| Preview | `"Preview"` followed by the target |
| Prepare a review | `"PrepareReview"` followed by the target |
| Deploy | `"Deploy"`, the submitted generation name or null, then the target |
| Update | `"Update"`, the preview boolean and the ordered array of input names |

For a named deployment use the exact name stored in
`client_requests.requested_generation_name`. Rebuild the original URL
and branch from the request's historical source. Test every variant
by encoding it before submission and again from its stored inputs.
Check that a different owner or one changed field causes a conflict.
A different spelling of the same wire object should replay. Never recompute
identity from the current profile link, current branch tip or new
repository path.

## Operations and their callers

Use the [internal signatures](provider-service-database-operations.md#the-haskell-interface)
inside the library. The public functions take a database handle,
start the transaction and return a typed result. A result that
requires work outside PostgreSQL must tell the caller what remains.

### Client requests

| Operation | Caller and contract |
| --- | --- |
| `submitRequest` | [API.hostedHandler](../../packages/provider/service/Hostenv/Provider/API.hs) supplies the administrator, public ID, revision and parsed task. [Queue.enqueue](../../packages/provider/service/Hostenv/Provider/Queue.hs) observes the selected link for a named deployment. Preserve a failed lookup separately from an absent selection. Check for replay before requiring a new lookup to succeed. Return `Created` or `Replayed` with the operation ID. |
| `claimRequest`, `holdIfUnreadable` | [Queue.processQueue](../../packages/provider/service/Hostenv/Provider/Queue.hs) calls `claimNext` under the checkout lock after checking the publisher. Load the key, owner and current role, historical URL and branch, submitted revision, task and scope, attempt number, accepted pin, update proposal and any initiating move. Return `Idle`, `Held` or `Ready`. Check the current owner, configuration and branch before execution. Only a verified move pin or recorded publication permits the corresponding change of revision. |
| `appendMessage` | Bind command output to the claim passed to [Publication.runInteractive](../../packages/provider/service/Hostenv/Provider/Publication.hs). Calls that share a result or begin a move save their own message in that transaction. Remove the lookup of the current attempt by public key. |
| `recordProgress` | [Publication.executeRequest](../../packages/provider/service/Hostenv/Provider/Publication.hs) receives the existing claim for a client deployment. Its output handler gathers the [observations](#recording-progress) before writing. Report a recording failure to the operations library and stop further effects. |
| `finishRequest` | Return the execution outcome from publication to the queue. The queue finishes after the checkout merge and submodule work, or records the failure. `PrepareReview` returns the stored review name as `Prepared`. A plain preparation, preview, update or deployment returns `Finished`. A failed cleanup also commits a provider-wide hold. A move or SSH wait already has its own transition. |
| `followRequest` | [API.stream](../../packages/provider/service/Hostenv/Provider/API.hs) supplies the owner, request key and event cursor. In one snapshot recheck access, read messages in sequence order and return the durable result after the last message. If reading a bounded page, withhold the result while messages remain. An empty active request can return `Accepted`. An inaccessible request returns `Missing`. |
| `resumeRequest` | [Administration](../../packages/provider/service/Hostenv/Provider/Administration.hs) passes the current administrator and key from `ResumeRequest`. Read the specific open hold under lock and apply its release rule. A repaired request only becomes eligible when its other holds clear. A completed cleanup failure stays terminal. |

A claim includes the provider, installation, operation, attempt ID and
attempt number. Only the library constructs it. Keep `ClaimedRequest`
separate so callers can inspect decoded work without constructing a
claim. Authorisation failures after claim are terminal client failures.
A broken stored relationship follows the inspection policy below.

### Recording progress

The existing [event type](../../packages/provider/core/Hostenv/Provider/Progress.hs)
has 19 constructors. Retain it for the operations library and replay.
Define an opaque `ObservedProgress` in the operations library. Export
a function that gathers the observations and a way for the database
library to inspect the checked result. Keep the constructors private.

```haskell
data ObservedProgress
  = Planned StorePath (Maybe Revision) [(E.Target, StorePath)]
  | Selected StorePath ProfileNumber
  | UsingTransferredPin TransferredPin StorePath
  | NoSelection
  | Recorded E.ProgressEvent

observeProgress :: Checkout -> Maybe TransferredPin -> E.ProgressEvent
                -> IO (Either E.Problem ObservedProgress)
```

Here `Revision` is a checked Git commit. Resolve it to a repository
revision ID inside the transaction. `TransferredPin` is the checked
original generation and restricted scope returned by move recovery.
`Planned` preserves the order supplied
by the deployment decision, including an empty list when there are
no targets. A non-empty plan must contain one path per target.
Every saved target needs a non-empty set of requirements.

| Event | Information to gather and persist |
| --- | --- |
| `DeploymentPlanned` | Use [the planning code](../../packages/provider/service/Hostenv/Provider/Publication.hs) to resolve the generation entry point and evaluate each target's output path. Pair each target with its own path as it is evaluated. Carry the store path, optional base revision and ordered pairs. Reject missing, extra or duplicate targets and a target outside the authorised scope. |
| `DeploymentStarted`, `SelectionNotMade` | Under the checkout lock, compare the selected store path with the saved plan and use [GenerationTransfer.selection](../../packages/provider/operations/Hostenv/Provider/GenerationTransfer.hs) for the numbered link. Record a number only for a matching, confirmed publication. Preserve an observed absence, a different selected generation and a failed inspection as distinct results. A transferred pin can refer to an earlier recorded selection. |
| `ProfileInspected`, `InspectionFailed` | Save the target and observation. Distinguish an installed path, a missing profile, an unreachable server and a failed inspection. An inspection can precede the plan. |
| `ActivationStarted`, `Activated`, `VerificationFinished`, `ApplicationVerified`, `DnsCompleted` | Resolve the target in this attempt's plan. Preserve intentions, outcomes, check details and the corresponding evidence. Apply the [confirmation rules](provider-service-database-operations.md#confirming-a-target). A general application observation cannot replace the required profile check. |
| `RestorePrepared`, `RestoreConfirmed`, `MigrationAccepted`, `MigrationCompleted` | Keep source and destination servers and ordered volume and snapshot pairs where supplied. Resolve the restore confirmation against the matching preparation. |
| `TargetFailed`, `TargetConfirmed` | Keep the typed problem and affected requirement on failure. Check all evidence and matching fulfilments before recording a confirmation. Resolve only matching reassessments. |
| `StepCompleted`, `RetiredDnsRecord` | Keep the step or the retired hostname and previous destination. |
| `GenerationPrepared` | Save the checked preparation, inputs and files through the review callback. Return the public name to the caller and record its message. This event has no `deployment.progress` tag. |

Use an exhaustive match to select the constructor. Reserve `Recorded`
for ordinary events that carry all their own facts. Route
`GenerationPrepared` through the preparation callback before calling
`observeProgress`. Derive `E.describeEvent` from the checked value when a
client is following the deployment. Send ordinary command output
separately. A single progress write owns both the detail and message.

When [applyTransferred](../../packages/provider/operations/Hostenv/Provider/Operation.hs)
starts deployment of an older authorised pin, the move's generation
remains selected. Use `UsingTransferredPin` with the observed current
path. Check the move receipt, original pin and scope again before
recording `DeploymentStarted`. Do not attribute the current profile
number to the old pin or create a second selection. Include this case
in the handoff test.

An evaluation failure before the transaction returns
`E.Failure E.Recording` with the affected target. A normal
`DeploymentStarted` needs the intended path and a verified number.
A missing or different link at that point requires reconciliation.
Use `NoSelection` only for a verified `SelectionNotMade` decision.
When a profile switch might already have happened, retain the intent
and reconcile the actual link before retrying. A failed lookup
cannot prove that no switch occurred.
Stream saved events in progress order through `E.advance`. Group target
and volume rows by event before advancing. A two-target plan is one
event, even if its query returns two rows.

### Automatic work and service moves

| Operation | Caller and contract |
| --- | --- |
| `claimDelivery` | [Webhook.runProjectIteration and runFleetIteration](../../packages/provider/service/Hostenv/Provider/Webhook.hs) supply the queue identity, generation and reviewed revision. Return a claim with the checks covered, original scope, input revision and any resumed publication. Bind it to the project entry or provider branch. A check with no deployment can finish directly with its reason. |
| `completeDelivery` | [Publication](../../packages/provider/service/Hostenv/Provider/Publication.hs) returns observed deployment and publication results. Use the [automatic completion transaction](provider-service-database-operations.md#completing-an-automatic-deployment). Return the committed outcome and proposal references to release after commit. Preserve the newer queued generation and its own blockers. |
| `retryAttempt` | The webhook worker supplies a delivery claim, classified failure and next eligible time. Save both timers and the closed attempt. If the branch check failed before a claim, update only that check and its matching generation. Do not invent an attempt. |
| `pauseForApproval` | Both queue workers can need SSH approval before deployment begins. Supply the existing claim or scheduled check and typed, ordered SSH connections and arguments. Save the hold and message, closing an attempt only if it exists. [HostKeys.resumeSshDeployments](../../packages/provider/service/Hostenv/Provider/HostKeys.hs) rechecks the approved comparison and releases only matching holds. |
| `recoverAttempt` | Replace the unconditional closure in [recover_claims](../../packages/provider/service/Hostenv/Provider/Database/001-11-workers.sql). Under the checkout lock, read the interrupted claim, plan and last intent. [Publication.loadProvider](../../packages/provider/service/Hostenv/Provider/Publication.hs) inspects external state. Recheck the attempt and last event under lock before saving the recovery decision. |
| `beginMove`, `cancelMove` | [Handoff.beginHandoffLocked and reopenSource](../../packages/provider/service/Hostenv/Provider/Handoff.hs) distinguish a manual move, interactive request and automatic generation. Pass the move ID, expected phase and reviewed decision about deploying the restored source. Recheck ownership, deadline and absence of transfer. Conclude the initiating request or delivery, replay buffered work and reopen intake together. Return any ticket and reference cleanup for after commit. |
| `runWrite`, `readSnapshot` | Only the private library starts these. Move schema installation, [reports](../../packages/provider/service/Hostenv/Provider/Records.hs), [credential renewal](../../packages/provider/service/Hostenv/Provider/Gitlab.hs) and [snapshot clients](../../packages/provider/service/Hostenv/Provider/HandoffSnapshot.hs) behind task functions. A callback performing token rotation receives the required inputs and returns a typed outcome, with no database handle. |

For a check created by registration or a move, persist the initiating
consumer on the deployment so its origin survives queue removal. Use
a nullable `initiating_consumer_id` with a provider-scoped reference
to `repository.consumers`. Only `ServiceInitiated` sets it. Use the
reviewed revision and explicit scope. For a webhook deployment keep
the delivery and subscription links. Never recover a lost project
association by assuming the deployment covers the fleet.

Carry the observed and deployed revisions, status and any covered
project entry and generation in the fleet result. Return the
committed decision before calling `confirmAdvance` or releasing Git
references. For project work distinguish an unpublished proposal
superseded by a new push from a published proposal that still needs
deployment. A superseded proposal must never report a successful
activation.

## Failure and recovery

A transaction protects the database. It cannot undo a Git push,
token rotation, profile switch or activation. Store the intention
first. Hold the checkout lock while carrying out deployment work,
with short database transactions on either side of the external action.

| Observation | Action |
| --- | --- |
| A request key already exists | Compare original inputs and owner. Return the saved operation on a match. A conflict ends this submission. Classify a constraint violation by SQLSTATE and the specific constraint. If the statement already failed, compare in a new transaction after rollback. |
| The worker cannot acquire a claim | Return idle and use the normal worker schedule. A heartbeat timeout alone never permits taking over another attempt. |
| A stored request fails a domain check | Roll back the claim and follow the [inspection procedure](provider-service-database-operations.md#when-a-request-cannot-be-read). Recheck the same provider, operation and defect under lock. Commit one hold and continue with the next eligible operation. |
| A connection fails, a lock times out or PostgreSQL aborts a transaction | Roll back when possible, discard a broken connection and use the existing worker delay. Recheck current state on the next poll. Retry only a database decision whose rollback is known. Never create an inspection hold for lock contention. |
| The query refers to the wrong column or its decoder expects the wrong type | Preserve the operation, stage, safe driver diagnostic and SQLSTATE. Report the implementation or schema mismatch and stop that path. Avoid holding every request the same decoder touches. |
| The commit reply is missing | Use a new connection. Look up the request key, attempt outcome, delivery generation or move receipt. Return the matching committed result. Reconcile any external effect before deciding whether unfinished work can continue. |
| A checkout or server action was interrupted | Compare the saved intention with the observed state below. Record a proven outcome, retry only the outstanding work or hold the operation with a specific next step. |
| A refresh was rejected | Under the connection lock commit withdrawal of the rejected credential and return the reconnection outcome. If the network outcome is unknown, re-read its current version and resolve the uncertainty before any new rotation. |

### Reconcile an interrupted attempt

1. With the checkout lock and active authority, read the open attempt,
   its installation, latest event sequence, pending publication and
   plan. Return an opaque `InterruptedAttempt`. Finish this read before
   inspecting Git, Nix or a server.
2. For a push, compare the remote branch with the original and proposed
   commits. A proven publication can continue. An unchanged original
   permits a retry after the normal checks. A different revision,
   failed fetch or uncertain ancestry requires review.
3. For a profile switch, compare the selected link with the intended
   generation and previous selection. Use the matching numbered link
   when recording success. A confirmed unchanged previous selection
   permits retry. A broken link or failed comparison leaves a recovery
   hold. For activation, compare installed paths and saved checks.
   Preserve confirmed work. A matching path alone cannot prove that
   DNS, migration or verification finished.
4. Reacquire the database locks and compare authority, attempt and
   last event with the recorded values. If they changed, discard the
   observation and reload. Otherwise record any verified observation,
   close the interrupted attempt and worker, and record the result,
   retry time or hold together. If a later inspection resolves a hold
   between attempts, record a separate resolution on the operation.
   Never reopen the prior claim or attribute new work to it.

Keep a request inspection separate from a queue-wide cleanup hold.
In [Queue.workerReady](../../packages/provider/service/Hostenv/Provider/Queue.hs)
and [Records](../../packages/provider/service/Hostenv/Provider/Records.hs),
do not count an unreadable profile request as a global pause. Show
its explanation without joining through the broken profile. A resume
action must revalidate the original inputs. Substituting a different
valid profile still changes the authorised work.

## Where to test

Use the [test guide](../../tests/README.md#deployment-access) for the
existing checks. Run commands from the repository root on x86-64 Linux.
Start by running the [pilot](evidence/stage-4b/README.md). It has its
own temporary PostgreSQL instance and requires no provider checkout.

| Check | Where to add cases |
| --- | --- |
| `hostenv-provider-service-tests` | [Spec.hs](../../packages/provider/service/test/Spec.hs) for parsing, input identity and pure decisions. Include the component visibility checks from step 1. |
| `provider-database` | Extend [the separate cluster fixture](../../packages/provider/service/test/test-database.sh). Call the new Haskell test executable for transactions and application rules. Keep plain SQL for catalogue assertions, keys, deliberate damage and independent observation. |
| `provider-service-api` | Extend [interactive requests](../../packages/provider/service/test/test-provider-requests.cjs) for submission, two workers, loss of a reply, hold and resume. Keep the CLI connected across a restart. |
| `provider-service-pwa`, `provider-service-browser` | Use [the browser fixture](../../packages/provider/service/test/test-provider-ui.cjs) for request and snapshot cursors, removals and permissions. Exercise the visible repair action. |
| `provider-repository-access`, `provider-repository-status` | Use [the access fixture](../../packages/provider/service/test/test-repository-access.sh) and [status fixture](../../packages/provider/service/test/test-repository-status.sh) for renewals, path changes, retries and competing grants. |
| `provider-webhook-queue`, `provider-publication` | Extend [the queue fixture](../../packages/provider/service/test/test-webhook-queue.sh) and [publication tests](../../packages/provider/service/test/test-publication.sh) for delivered generations, covered projects, delayed retries and stale workers. |
| `provider-handoff` and both [handoff VMs](../../tests/README.md#vm-tests) | Use [the move fixture](../../packages/provider/service/test/test-handoff.sh) and [copy comparison](../../packages/provider/service/test/compare-transfer.sql) for interruptions, changed data, renewal, ownership, buffered deliveries and resumption. |

During steps 1–7 give the new executable its own check in
[test/default.nix](../../packages/provider/service/test/default.nix),
named `provider-database-operations`. Keep the original
`provider-database` check running against version 1. At the switch
replace its old application fixtures with the new ones and keep the
name `provider-database`. Include both checks in CI during development.

For the first request, pause the worker with a test barrier between
closing the attempt and writing the result. In a second connection
try to claim it. Cancel the first worker, then verify the old claim
is still open. Repeat with a successful commit. Also inject a typed
failure after inserting an event, a deferred foreign key violation
at commit and an inspection race with an operator repair. Use the
pilot's separate connections and synchronisation points so the test
does not depend on how fast the worker runs.

After the switch, run the service, database and API checks together.

```sh
nix build --no-link -L \
  .#checks.x86_64-linux.hostenv-provider-service-tests \
  .#checks.x86_64-linux.provider-database \
  .#checks.x86_64-linux.provider-service-api
```

Run the remaining checks in the table and the
[full Stage 4b assessment](provider-service-database-operations.md#stage-4b-acceptance-criteria)
before merging. Record which checks used simulated services. Compare
query plans and costs on equivalent records in separate databases.
A successful pilot only covers the first request.

## Review and release

Ask an experienced reviewer to trace a typed refusal and cancellation
through the transaction runner, then trace the same request with two
competing workers. Review the order of locks, rechecks and durable
effects before reusing this pattern. Review credential rotation with
a concurrent service move and a lost reply. Review the ownership
transfer with each installation stopped in turn and a copy that fails
comparison. Include the review outcomes with the
[stage assessment](README.md#assessing-a-stage).

Build the executable and schema together. Start a fresh development
provider using the [empty database procedure](../provider-service-reference.md#start-with-an-empty-database).
If a check fails before deployment, keep the Stage 4a executable
paired with its own database. If the new worker has already started
work, stop intake and establish ownership and external effects before
replacing anything. Keep the database and checkout available for
reconciliation. Never run two workers from different releases against
one provider.
