# Stage 4b. Write provider records through typed Haskell operations

When the hosted worker finishes a request, it needs to save the result,
close any outstanding attempt and let the operator see the final message.
Today [Queue.processQueue](../../packages/provider/service/Hostenv/Provider/Queue.hs)
updates two columns of `public.provider_request`. The
[`change_request` trigger](../../packages/provider/service/Hostenv/Provider/Database/001-10-requests.sql)
interprets those columns, updates the operation and records the result.
Updating the operation fires [`stop_client`](../../packages/provider/service/Hostenv/Provider/Database/001-11-workers.sql),
which in turn calls [`stop_attempt`](../../packages/provider/service/Hostenv/Provider/Database/001-06-queue.sql).
A contributor changing how the worker finishes a request has to discover
that sequence before they can tell which records will survive a restart.

[Stage 4b](README.md#4b-write-provider-records-through-typed-haskell-operations)
gives the worker one operation, `finishRequest`, whose Haskell definition
shows those steps in order. The service issues the SQL to lock the
operation, update its records and append the events in one transaction.
The same approach applies to sign-in, registration, webhook delivery,
publication and moving the service between servers.

The [implementation plan](provider-service-database-implementation.md)
gives the order of work, the callers of each operation and the checks
to run. It includes a [worked deployment](provider-service-database-implementation.md#one-request-from-submission-to-replay)
and a [runnable example](evidence/stage-4b/README.md).

Stage 4b builds on the [stage 4a data model](provider-service-database.md).
The service keeps the original request, each attempt and the evidence
for each confirmed target. The CLI and web application continue to use
the same [version 1 protocol](../../packages/provider/core/Hostenv/Provider/Protocol/V1.hs).
A workstation can still deploy with the hosted database offline.

## Which behaviour belongs where?

Stage 4b puts all application behaviour in Haskell. Every service
read and write goes through [`Hostenv.Provider.DB` or one of its
submodules](#the-haskell-interface). PostgreSQL stores the records,
enforces their structure and serialises concurrent writes. Operators
can still [repair records directly](#preserving-history-and-repairing-records).

| Question | Where to answer it |
| --- | --- |
| Which targets does this request authorise? Can this confirmation cover another request? | The shared provider library applies the deployment rules. The operations library checks Git, the selected Nix generation and the actual servers. |
| Which records does this action create, close or reuse? What happens on a retry? | A typed Haskell operation checks the current state under lock and groups the writes into a transaction. |
| Which rows match? Can another writer change them before commit? | The operation's SQL joins the records, takes locks and makes updates conditional on the expected state. |
| Can an attempt belong to another provider's operation? Can two attempts share a number? | PostgreSQL enforces keys, foreign keys, uniqueness, domains and simple checks on individual rows for every writer. |
| Can the worker rewrite a past decision? | The database library exposes operations for recording a new decision and reading the history. It offers no operation for rewriting that history. |

The [version 1 scripts](../../packages/provider/service/Hostenv/Provider/Database)
declare 30 views and 56 triggers directly. Loops bring the installed
totals to 51 views and 152 non-internal triggers, alongside 137 tables,
217 foreign keys and 88 Hostenv functions. Of those triggers, 74 call
`retain_history` and 13 call `close_once`. Two functions protect a
large part of the history.

Stage 4b leaves **zero application functions and zero application
triggers in PostgreSQL**. It removes 82 Hostenv functions and all 152
Hostenv triggers, including the ones that only check records. The six
remaining functions handle [transfer and recovery](#transfer-and-recovery).
PostgreSQL's own enforcement of foreign keys and functions provided
by extensions such as `pgcrypto` remain available.

| Stage 4a functions | Count | Stage 4b treatment |
| --- | ---: | --- |
| Service operations, queries and adapters | 63 | [Move the operations into Haskell](#replacing-the-write-paths) and remove the adapters. |
| Triggers that combine checks with writes | 5 | [Move the checks and writes together](#writes-currently-hidden-in-triggers) into typed operations. |
| `repository.check_consumer` | 1 | [Store the project on its repository consumer](#store-the-project-on-its-repository-consumer) and enforce the link with constraints (4b.11). |
| `deployment.check_result` | 1 | [Replace five relationships with composite keys and four decisions with Haskell](#replace-the-nine-result-checks). |
| Remaining integrity checks | 12 | [Move the application rules into Haskell](#integrity-checks). Keep ordinary relational constraints. |
| Database transfer and recovery | 6 | [Retain the database operations](#transfer-and-recovery) needed to inspect, compare and restore the records. |

Remove all 12 `INSTEAD OF` triggers, eleven in `public` and one in
`identity`. PostgreSQL can also [write through a simple view](https://www.postgresql.org/docs/18/sql-createview.html)
without a trigger. For example, `provider_publication` intercepts inserts
but accepts updates and deletes automatically. All three operations
should name the underlying table.

## Choosing a PostgreSQL library

Keep [`postgresql-simple`](https://github.com/haskellari/postgresql-simple)
for queries and transactions. Keep `postgresql-libpq` for the two places
that already need the underlying connection. [DB.withDb](../../packages/provider/service/Hostenv/Provider/DB.hs)
binds the credential key separately from the SQL text.
[HandoffSnapshot](../../packages/provider/service/Hostenv/Provider/HandoffSnapshot.hs)
uses the local socket and connection settings selected by libpq for
the PostgreSQL tools. Confine access to driver internals to these adapters.

The first implementation can reuse the service's existing connection
setup inside the private library. Switching drivers would also affect
startup, snapshots, credential renewal and reporting.

| Option | What the compiler can check | Consequence for Hostenv |
| --- | --- | --- |
| [`postgresql-simple`](https://github.com/haskellari/postgresql-simple/blob/master/src/Database/PostgreSQL/Simple.hs) with typed parameter and result records | The operation's input and output types and the availability of field encoders and decoders. SQL placeholders are positional. The SQL string is checked when run. | We can reuse the existing transaction and streaming support. Check parameter order, column order, nulls and row counts in the adapter and its tests. |
| [Hasql](https://github.com/nikita-volkov/hasql) with [`hasql-transaction`](https://github.com/nikita-volkov/hasql-transaction) | Each `Statement params result` carries its encoders and result decoder. The decoder can require exactly one row. [`hasql-th`](https://github.com/nikita-volkov/hasql-th) can derive these from annotated SQL and check syntax. A misspelt column can still compile. | The strongest alternative for keeping handwritten SQL. It offers [explicit rollback](https://hackage-content.haskell.org/package/hasql-transaction-1.2.2/docs/Hasql-Transaction.html) and [control over retries](https://hackage-content.haskell.org/package/hasql-transaction-1.2.2/docs/Hasql-Transaction-Sessions.html). A switch would need to cover every statement in a transaction together. |
| [Rel8](https://github.com/circuithub/rel8) or [Squeal](https://github.com/morphismtech/squeal) | Rel8 types relational expressions against Haskell table descriptions. Squeal also represents schemas and changes to them at the type level. | Useful for composing queries. For these writes we would have to maintain another description of the relations involved alongside the SQL schema and still test the locks and deferred checks. |
| [`postgresql-typed`](https://github.com/dylex/postgresql-typed) | It can check queries against a PostgreSQL database during compilation. | That would bring a matching database into the Nix build of the service. The current build embeds SQL files and starts PostgreSQL separately for tests. |

### First implementation task

Implement a hosted deployment of one profile on its expected server.
Use a fresh Stage 4b database, a fixture that supplies an administrator
and a provider, and the private Haskell library. Follow the
[worked request](provider-service-database-implementation.md#one-request-from-submission-to-replay)
from submission to replay in both clients. Review this code before
converting the other writers.

The [pilot](evidence/stage-4b/README.md) supports keeping
`postgresql-simple`. Its UUID codecs, transaction runner and streaming
fold cover this request. A small private adapter can roll back a typed
failure. The longest statements still need care with positional
arguments. Keep named records and their encoders beside these queries.
If the full set of request variants needs substantial repetitive
encoding or decoding, compare the same request and failures in Hasql
before extending the library. Use one driver for ordinary queries.
Keep the SQL schema authoritative and avoid a general-purpose ORM.

Keep the existing service on its own baseline during this work.
The [ordering trigger](../../packages/provider/service/Hostenv/Provider/Database/001-02-operations.sql)
allocates a second number if the new insert supplies one. Removing it
early breaks other writers, including [membership changes](../../packages/provider/service/Hostenv/Provider/Database/001-07-accounts.sql).
The first task tests the new library independently. The service
switches once, after all writers and readers have been converted.

## The Haskell interface

Group operations by task under `Hostenv.Provider.DB` in the service
package. For example, `Hostenv.Provider.DB.Requests` owns submission,
messages and completion. Keep its SQL beside the functions that use it.
A caller should be able to follow a write from the handler to the
transaction and its statements without going through a generic update
function or an interface for each table.

Give the database modules a private Cabal library with its own source
directory. Expose task operations, domain types and typed failures.
Keep the connection, SQL, row codecs and transaction constructors in
unexposed modules. Only this component depends on the PostgreSQL
packages. Move the schema installer, reports, streaming reads and
snapshot adapters inside it. This includes the service's invocations
of `pg_dump`, `pg_restore` and `psql`. Include its sources and SQL in
the Nix build. The service passes its database settings at startup
and receives an opaque `Database` handle.

Handlers call complete operations. Only database modules compose
transactions. For example, the public `finishRequest` takes a database
handle, a claim and a result. It calls `runWrite` on the internal
operation below. The public interface offers no arbitrary query
function or callback that receives a connection. A stream can expose
decoded events to a fold.

Enforce this boundary in the build. Only `Hostenv.Provider.DB` and its
submodules may import the drivers. Check the service sources for SQL
and calls to PostgreSQL clients outside these modules. Cabal alone
cannot prevent a handler from invoking `psql`. Direct database fixtures
and operator maintenance are separate from the service.

These signatures illustrate the internal operations.

```haskell
newtype OperationId = OperationId UUID
newtype AttemptId   = AttemptId UUID
newtype RequestId   = RequestId Text

data Submission = Created OperationId | Replayed OperationId
data RequestResult = Succeeded Text | Prepared ReviewName | Failed Failure
                   | CleanupFailed Failure
data Completion = Completed | AlreadyFinished
data ClaimOutcome = Idle | Ready ClaimedRequest | Held Inspection

submitRequest :: Administrator -> RequestId -> SubmissionInputs -> Tx Submission
claimRequest :: Tx (Maybe ClaimedRequest)
holdIfUnreadable :: DecodeIssue -> Tx (Maybe Inspection)
resumeRequest :: Administrator -> RequestId -> Tx ResumeOutcome
appendMessage :: Claim -> Text -> Tx ()
recordProgress :: Claim -> ObservedProgress -> Tx ()
recoverAttempt :: InterruptedAttempt -> RecoveryDecision -> Tx ()
finishRequest :: Claim -> RequestResult -> Tx Completion
completeDelivery :: DeliveryClaim -> DeliveryResult -> Tx DeliveryCompletion
retryAttempt :: DeliveryClaim -> Failure -> RetryTime -> Tx ()
pauseForApproval :: WorkOwner -> PendingApproval -> Tx ()
cancelMove :: MoveId -> ExpectedPhase -> Cancellation -> Tx CancellationOutcome
followRequest :: Administrator -> RequestId -> EventCursor -> ReadTx RequestPage

runWrite :: Database -> Tx a -> IO (Either WriteError a)
```

The public `claimNext` returns `IO (Either WriteError ClaimOutcome)`.
It runs `claimRequest` and, only after a rollback for inconsistent saved
inputs, runs [a separate inspection](#when-a-request-cannot-be-read).
`ClaimedRequest` contains the private claim, the decoded work and its
resumption details. The worker never looks up a running attempt by
request name to decide which attempt to finish.

Only the operation that records a hold, move, decision or recovery can
append the corresponding message between attempts. `WorkOwner` identifies
a client claim, a delivery claim or a scheduled check still waiting
to start a deployment. The [caller review](provider-service-database-implementation.md#operations-and-their-callers)
specifies the inputs and effects for each case.

`SubmissionInputs` carries the configured repository, submitted revision
and protocol `Task`, together with the result of looking up the Nix
selection when the task names a generation. An `Administrator` identifies
the authenticated caller. The transaction checks their current membership.

A `Claim` identifies the provider, installation, operation and attempt.
Only the database module can construct it. A worker resuming a request
gets a new claim. A late message or result from the old worker must
never be attributed to the new attempt. A `DeliveryClaim` also carries
the project queue entry or provider branch and the delivery generation
the worker claimed. The worker cannot supply a different queue entry
when finishing that deployment.

Use separate types for the public request key, database UUIDs, login
and registration numbers, GitLab IDs, delivery generations and Nix
profile numbers. Wrap `UUID` from `uuid-types` in the appropriate
identifier type through to the query parameters and decoded rows.
Declare it in the [Cabal package](../../packages/provider/service/hostenv-provider-service.cabal)
and the [Nix dependency list](../../packages/provider/service/package.nix).
Keep the constructors of checked values private. Use named records with
`ToRow` and `FromRow` for queries where two values could be interchanged.
Keep the field order next to the SQL and list columns explicitly.
Check the expected row count and report unexpected results through
`WriteError` instead of relying on a pattern such as `[Only value]`.

Decode database rows at the point of use. For example, a deployment
of a named preparation needs its exact store path. A deployment at a
reviewed revision can acquire its pin when the plan is recorded.
Only an automatic delivery can request a compatible generation. The
service can express that restriction in the input to a new deployment.

```haskell
data GenerationChoice = Exact StorePath | AtRevision Revision
data DeploymentOrigin
  = Requested GenerationChoice Scope
  | Automatic (NonEmpty DeliveryCheck)
  | ServiceInitiated InitiatingCheck Revision Scope
```

The client path constructs only `Requested`. For `Automatic`, derive
the compatible generation policy and project or fleet scope from the
subscriptions. Use `ServiceInitiated` when a check started by the
service without a webhook leads to a deployment. For example, an
initial check after registration needs its own recorded revision,
consumer and scope. Preserve the initiating consumer with a nullable
`initiating_consumer_id` on `deployment.deployments`. Reference
`repository.consumers(provider_id, id)` and set this field only for
service-initiated work. Never infer permission to deploy the fleet
from missing deliveries or an empty server list.
On replay, reject a missing exact pin, unknown policy or inconsistent
scope with the affected operation ID.

### Request lifecycle

An operation records the work authorised by the caller. An attempt
records one worker's part in it. Today [Publication.executeRequest](../../packages/provider/service/Hostenv/Provider/Publication.hs)
can commit the end of an attempt before [Queue.processQueue](../../packages/provider/service/Hostenv/Provider/Queue.hs)
saves the terminal result. A restart between those commits leaves the
request eligible for another attempt.

Return the execution outcome to the queue and keep the claim open
until the worker has finished with the checkout. The queue decides
whether to finish, retry or wait. For example, a failed DNS update
can schedule another attempt at an automatic deployment. Once a
client receives a terminal failure, resubmitting the same request
returns that failure.

Commit each decision below in one transaction. Whenever an attempt
ends, stop the local worker record and append the outcome exactly once
in that transaction.

| Decision | Commit together | When can another attempt start? |
| --- | --- | --- |
| Accept a request | Save the owner, inputs, scope, any pin and preparation acceptance, the acceptance number and event, and wake the worker. | Once the operation is eligible. A replay returns the original operation. |
| Claim work | Lock authority and the operation, recheck eligibility and create the attempt, its inputs, the worker record and claim event. | While this attempt is open, no other worker can claim the operation. |
| Isolate an unreadable request | Roll back the claim. If the same saved data still fails a locked recheck, commit an inspection hold, explanation and message together. | Other eligible requests can proceed. The held request needs a successful [recheck after repair](#when-a-request-cannot-be-read). |
| Report progress | Save the event, its typed details, evidence and any corresponding client message together. Record an intended external action before starting it and its observed result afterwards. | The current attempt continues. |
| Finish a client request | Close the attempt, record any failure, set the operation's outcome and completion time, save the client result and append its event. | Never. A deliberate redeployment needs a new request. |
| Finish an automatic deployment | Close the attempt and operation, record the outcome and [finish the claimed delivery](#completing-an-automatic-deployment) in the same transaction. | Only outstanding deliveries can start work. A newer push keeps its own generation. |
| Retry a failure | Close the failed attempt, save the reason and set the next eligible time on the operation and any associated queue entry. Keep the operation open. | After the retry time, subject to all other eligibility checks. |
| Wait for SSH approval | Record the hold, ordered connection arguments and message, then close the attempt as paused. | Once a valid decision releases that hold and all other holds have cleared. |
| Fail during cleanup | Close the attempt, save the failed client result and record the hold that blocks the queue. | Releasing the hold after cleanup permits other work. The failed client request stays terminal. |
| Begin a service move | Close the initiating attempt as paused and commit the move, hold and buffering state together. | After the new owner verifies the move, retires the source and releases the hold. |
| Cancel a move | Lock the move and its operation. Verify the source still owns it, release the move hold, record the cancellation and terminal result, replay buffered deliveries and reopen intake. | The original request is terminal. Cancellation needs the move identity, since the initiating attempt has already closed. |
| Recover interrupted work | Under the checkout lock and active authority, check the saved progress. Close the abandoned attempt as interrupted and record a retry time, a proven final result or a hold for uncertain effects. | Retry only work known to be outstanding. A recovery hold blocks another attempt until reconciliation. |

For a worker write, lock the operation and check the exact claim.
Reject progress from a closed or superseded attempt. `finishRequest`
checks the returned rows from the conditional updates. Only the same
claim and identical committed result can return `AlreadyFinished`.
Add a mandatory `result_sequence` to `deployment.request_results`.
Link each client result to its `result` event using a foreign key
from `(provider_id, operation_id, result_sequence)` to
`deployment.events(provider_id, operation_id, sequence_number)`.
Record the attempt number on that event
when the worker finishes the request. A cancellation or reconciliation
between attempts records the move or recovery decision instead. A
matching message alone cannot identify the writer. Releasing a hold
records its resolution and leaves unrelated holds intact.

After interruption compare the saved intent with the remote branch,
selected Nix generation, installed profiles and completed checks as
applicable. Keep the hold when an observation fails or the effect is
uncertain. Record the reason and what the operator must check. A lost
commit reply calls for reading the saved outcome before trying again.
Report success to the client only after commit.

### Transactions and failures

`Tx` can wrap `ExceptT WriteError (ReaderT Connection IO)` privately.
Use distinct errors for a conflicting request key, an expired review,
a superseded claim, inconsistent stored data and a database failure.
Map expected constraint conflicts by SQLSTATE and constraint name.
For example, a duplicate request key calls for comparing the original
submission. An unrelated unique violation remains a database error.
Only the outer caller starts or finishes the transaction. An
operation such as `appendMessage` can therefore run on its own or inside
the transaction that pauses a request. Nested operations cannot open
another connection or commit their caller's work.

`runWrite` commits a successful result and rolls back a typed failure.
It also handles exceptions and cancellation without leaving an open
transaction. [`withTransaction`](https://github.com/haskellari/postgresql-simple/blob/master/src/Database/PostgreSQL/Simple/Transaction.hs)
treats a returned `Left` as a normal return. Simply wrapping
`runExceptT` in it can commit half a change. Test a failure between
creating an event and inserting its message. Exercise a failure at
commit with a deferred foreign key in a test fixture.

The [transaction example](provider-service-database-implementation.md#transactions-and-locks)
shows how to keep rollback private and let cancellation propagate.
Use `READ COMMITTED` for ordinary writes. A decision made after waiting
for a lock needs a fresh statement to read the records it protects.

Some unsuccessful actions need a durable record. For example, when
GitLab rejects a refresh token, the service clears the rejected token
and asks the operator to reconnect. Model that as a committed outcome
such as `ReconnectionRequired`. A failed database write is a separate
error. Report the operation, safe identifiers and relevant PostgreSQL
diagnostic, including the SQLSTATE where available. Keep credentials,
bound parameters and connection strings out of errors.

Keep Git pushes, Nix selection and server changes outside transactions
that could be repeated. Preserve the lock on the individual GitLab
connection during token rotation. Never repeat that network call as
part of a database retry. After a lost commit reply, look up the durable
request, delivery or move and reconcile any external result before
continuing.

## Replacing the write paths

The names below identify the Stage 4a functions each operation replaces.
Develop these operations against the same fresh baseline as the
[first implementation task](#first-implementation-task). The
[implementation sequence](provider-service-database-implementation.md#order-of-work)
keeps the two schemas and their fixtures separate until the switch.

### Shared queries and transactions

These six helpers become typed Haskell functions. The queries still run
in PostgreSQL, on the connection that owns the enclosing transaction.

| Replace | How the service preserves the behaviour |
| --- | --- |
| `repository.provider` | Read the provider ID from `repository.configuration` and pass it explicitly to scoped queries. Remove the column defaults that call this function. A destination awaiting restore has no provider binding yet. |
| `deployment.changed` | Advance the [provider counter](#ordering-and-reconnection) explicitly in the statements that record changes. Hold its row lock until commit. |
| `deployment.record_event` | Lock the operation before reading its next event number. Append the event with its actor and attempt where applicable and advance the counter in the same transaction. |
| `deployment.claim` | Lock active local authority first, then the eligible operation, using `SKIP LOCKED`. Recheck eligibility in a subsequent statement. Insert the numbered attempt, local worker record and claim event together. A missed lock or failed recheck returns no claim. |
| `deployment.stop_attempt` | Close the named open attempt with a conditional update. Only if it changed, stop its worker record and append the outcome. |
| `deployment.transferred_pin` | Query the completed move, retained profile links, publication and selection for the original operation. Return a store path only for a previously accepted, published exact generation with server or profile restrictions. |

### Writes currently hidden in triggers

Each action below owns its checks, audit records and changes to related
rows. A failed step rolls back the action. Test the rules in the final
column through the Haskell operations.

| Replace | Explicit Haskell operation | Service guarantee |
| --- | --- | --- |
| `repository.reserve_path` | Lock the issuer, close the old path, withdraw its active grants with their audit records and register the new assignment. | Assignment periods cannot overlap for a repository or for a path at one issuer. No active grant can refer to a closed assignment. |
| `deployment.order_operation` | Allocate the acceptance number when inserting an operation. Advance the counter on later changes. | Preserve the original identity, kind, time and acceptance number. A completed operation cannot be rewritten. |
| `deployment.confirm_target` | Lock the target, [check the evidence in Haskell](#confirming-a-target), allocate the change number and insert the confirmation linked to its event. | The event identifies this confirmation and target. Every requirement has valid prior evidence or fulfilment. A changed set of requirements needs a new plan. |
| `deployment.record_access` | Record a membership or grant change, the administrative operation, event and access history together. A sign-in that leaves the role unchanged adds no role change. | Each change needs its own matching audit event. A previous decision granting the same role cannot stand in for a new one. |
| `deployment.consume_review` | [Accept the preparation](#accept-a-preparation-once) in one conditional update. | The accepting deployment and time must agree with the original generation and remain fixed. |

### 1. Requests and worker claims

The request operations replace writes to
`public.provider_request_output` and `public.provider_request` in
[Queue](../../packages/provider/service/Hostenv/Provider/Queue.hs),
[Publication](../../packages/provider/service/Hostenv/Provider/Publication.hs),
[Administration](../../packages/provider/service/Hostenv/Provider/Administration.hs),
[HostKeys](../../packages/provider/service/Hostenv/Provider/HostKeys.hs)
and [Handoff](../../packages/provider/service/Hostenv/Provider/Handoff.hs).

| Replace in `deployment` | What the service does |
| --- | --- |
| `send_message`, `change_request`, `hold`, `stop_client` | Write messages, proposals, holds, resolutions and results explicitly. Link a worker message to its attempt. Preserve messages recorded between attempts. |
| `submit`, `task` | Match on `Task` to save or load a preparation, preview, scoped deployment or ordered list of update inputs. Keep `PrepareReview` distinct from `Prepare`. |
| `claim_client`, `begin_run`, `finish_run`, `recover_claims` | Claim a client or automatic operation, record its input revision and return a typed claim. Close each attempt in the same transaction as its [result, retry time or hold](#request-lifecycle). Recover abandoned work only while holding the checkout lock and active authority. |
| `record_updates` | Compare the old and proposed pins for each requested project. Record rejected updates separately and retain the previous revision. |

Observe the selected Nix link before entering the transaction when
needed. Submission holds the queue intake lock and serialises requests
on the provider row. Resolve the caller and look up the public request key
before consuming a preparation. The same user and inputs recover the
same operation even when the preparation has since been consumed.
Another user or a different payload gets a conflict. A stale review
gets a distinct error. Neither case can create an operation. The worker
checks the pin again under the checkout lock before using it.

Compute a stable request digest in Haskell from the configured URL,
branch, submitted revision and parsed task. Use the
[request encoding](provider-service-database-implementation.md#request-identity)
for both submission and a subsequent check. Compare the original inputs
independently of the current Nix selection or the spelling of the JSON
on the wire. The transaction writes the scope, pin and input rows before
the acceptance event and wakes the worker on success.

#### Keep the source and account on the request

Move `source_id` and `account_id` from `deployment.request_sources`
onto `deployment.client_requests`. Make both mandatory, along with the
submitted revision required by the hosted protocol. Reference
`repository.sources(provider_id, id)` and add a unique key on
`identity.accounts(user_id, id)` for the foreign key from
`(user_id, account_id)`. Keep the original source even after a change
of branch or repository.

Keep the submitted generation name, if any, in
`client_requests.requested_generation_name`. A review name and the
basename of a store path can refer to the same generation. The caller
can use either name after publication. Reconstruct the original task
with the submitted spelling and execute against its checked pin.

Resolve the source through the provider's configuration consumer and
look up the revision in that source's repository. Use one typed value
for the resolved source and revision. Check the same relationship when
decoding a saved request, using its historical source. A project source
can belong to the same provider, and the same commit hash can occur in
two repositories. Neither establishes that the request used the
configured provider repository.

Remove `deployment.request_sources`. Today the worker can claim a
request that the [request view](../../packages/provider/service/Hostenv/Provider/Database/001-10-requests.sql)
omits when this row is missing. Load and decode the claimed request
inside the claim transaction. Roll it back on a missing or inconsistent
result so a failed read cannot leave an open worker record.

#### When a request cannot be read

Rolling back a claim leaves the request at the front of the queue.
If its saved inputs are inconsistent, repeatedly claiming it can
prevent every later request from running.

1. Identify the candidate by provider and operation before loading
   its details. A required child row can be missing. The decoder
   returns a `DecodeIssue` with these IDs, the affected field or
   relationship and the expected value or shape. Roll back the whole
   claim, including any worker record, event and counter change.
2. In a new transaction lock active authority and the same operation.
   Recheck eligibility and decode the current records again. A repair,
   another claim, a new hold or a change of owner can make the original
   decision obsolete. Leave the operation alone in that case.
3. If the same defect persists, add one `inspection` hold to that
   operation. Record the explanation, a `paused` event between attempts
   and its message together. Report the public request key, affected
   record and a safe next step. Select the next eligible request.
   Other work still respects dependencies and any provider-wide pause.
4. Show the hold on Deployments even when the task cannot be decoded.
   Read it from the request, hold and explanation. After
   [repairing the records](#preserving-history-and-repairing-records),
   the administrator can use the existing `ResumeRequest` action.
   Recheck access, the original request digest, scope, source and pin
   under lock. Only a successful decode can release this inspection
   hold. Record its resolution and wake the worker together. Leave
   unrelated holds in place.

For example, if a profile request has lost its target, show the
request key and the missing `deployment.requested_profiles` row.
Ask the operator to compare the authorised profile and expected server
with the saved review or backup before resuming. A missing profile
must never become a fleet deployment.

Only a repeatable error in the saved inputs justifies this hold.
Connection failures, lock contention and failures of the query or its
row decoder follow the [database error policy](provider-service-database-implementation.md#failure-and-recovery).
If the inspection itself fails, report that the request remains
unresolved and back off before trying again.

#### Accept a preparation once

Keep `operation_id` for the request that **created** the preparation.
Put the deployment that **accepted** it alongside `consumed_at` on
`deployment.preparations`. Remove `deployment.accepted_preparations`
and the `accept_review` trigger. Add a unique key on
`deployment.pinned_generations(provider_id, deployment_id, generation_id)`
and include these clauses in the preparation table.

```sql
accepting_operation_id uuid,
CHECK ((accepting_operation_id IS NULL) = (consumed_at IS NULL)),
UNIQUE (provider_id, accepting_operation_id),
FOREIGN KEY (provider_id, accepting_operation_id, generation_id)
  REFERENCES deployment.pinned_generations (provider_id, deployment_id, generation_id)
```

Look up the request key first. A replay returns the original request
even if the preparation link has since been removed. For a new acceptance,
resolve the public review name to its preparation ID, exact store path
and reviewed inputs. Lock the preparation. In a subsequent statement
read its files and compare them with those inputs.

Insert the exact pin and set the accepting operation and consumption
time together. The update must match the provider, preparation ID,
starting revision and generation. Only an unconsumed, unwithdrawn
review that has yet to expire can match. Require one row from
`RETURNING` or roll back the submission.

Only the operation that creates a preparation may insert its files.
Save the complete ordered set in that transaction. Expose no operation
to add or edit files later. Withdrawal and shortening the expiry take
the same lock and match only open reviews. Once accepted, the service
cannot clear or reassign the acceptance, change its time, alter the
inputs or pin, withdraw the review or delete it. These are guarantees
of the [Haskell interface](#preserving-history-and-repairing-records).

Update the open and published review queries, request checks and
[publication checks](../../packages/provider/service/Hostenv/Provider/Publication.hs)
to use the accepting operation. Two reviews can produce the same store
path from different inputs. Under the checkout lock compare the accepted
inputs with [`storedPreparation`](../../packages/provider/operations/Hostenv/Provider/Generation.hs)
using the generation name from that path. A published review still
requires publication and selection of that generation by the accepting
operation.

### 2. Publication and deployment history

[Publication.saveProgress](../../packages/provider/service/Hostenv/Provider/Publication.hs)
already receives a [`ProgressEvent`](../../packages/provider/core/Hostenv/Provider/Progress.hs).
Today it encodes that value, `deployment.progress_event` branches on
the JSON tag, and `public.provider_progress` builds JSON for Haskell to
parse again. Use an exhaustive Haskell pattern match for the write and
a checked row decoder for replay.

`ProgressEvent` alone lacks the evaluated output paths and the
observed Nix profile number. Before entering a write transaction,
the operations library combines the event with the observations it
requires. A private constructor produces [`ObservedProgress`](provider-service-database-implementation.md#recording-progress).
The database library checks the claim and saves the event, its
evidence and the corresponding client message together. Remove the
second call to `send` for that event. Ordinary command output can
still append a message on its own.

| Replace in `deployment` | What the service does |
| --- | --- |
| `generation`, `prepare` | Find or insert the generation and save [`Preparation`](../../packages/provider/operations/Hostenv/Provider/Generation.hs) with the original file hashes, absent files and publication order. Recover the same review name only for identical inputs. |
| `propose` and all writes through `public.provider_publication` | Save [`Targets`](../../packages/provider/core/Hostenv/Provider/Decision.hs) directly to `deployment.provider_publication` and `publication_servers` before pushing. Confirm or discard the proposal by its delivery and generation. Preserve the distinction between publication alone, the fleet, a non-empty server list and one profile on its expected server. |
| `new_plan`, `start_plan` | Bind each ordered target to its evaluated store path. Pin the first plan at the reviewed revision. Derive activation, verification and DNS requirements from the plan and record which plan the attempt used. |
| `progress_event`, `observe_profile` | Save each event and its observations, checks, migration snapshots, failures or evidence together. Record selection only when observed. Resolve reassessments when the relevant target is confirmed. |
| `share` | After checking installed profiles, link the compatible requirements of an overlapping request to their original confirmations. If any proposed target no longer qualifies, roll back the whole set and reconsider the original scope. |

Store the optional `base_revision_id` on `deployment.plans` with its
foreign key to `repository.revisions`. Keep it distinct from the
mandatory provider revision used to evaluate the plan. Insert both in
the immutable plan row and read them together on replay. Remove
`deployment.plan_inputs`.

For example, `VerificationFinished shop (ChecksFailed detail)` records a
failed check and its explanation. It supplies no successful evidence.
Even a passed check cannot confirm the shop while a required DNS update
is outstanding. On `TargetConfirmed` the service records the confirmation
and its change number together, subject to the evidence checks.

Keep [`Progress.advance`](../../packages/provider/core/Hostenv/Provider/Progress.hs)
as the shared history calculation. Stream ordered rows to it. Preserve
target and snapshot order, distinguish a missing profile from an
unreachable server and reject an event with missing required fields.
Account explicitly for events handled elsewhere, such as
`GenerationPrepared`, which reports a review to the caller.

### 3. Accounts and repository access

[Gitlab](../../packages/provider/service/Hostenv/Provider/Gitlab.hs),
[Project](../../packages/provider/service/Hostenv/Provider/Project.hs)
and [RepositoryAccess](../../packages/provider/service/Hostenv/Provider/RepositoryAccess.hs)
share these operations with session and workstation administration.

| Current write path | Haskell operations |
| --- | --- |
| `public.users`, `public.sessions`, `public.provider_workstation` via `identity.save_login`, `session_change`, `device_change` | Sign in by issuer and external account ID, claim the initial administrator once, change membership, create or revoke a session and authorise or revoke a workstation. Remove pending approvals for a revoked session in the same transaction. |
| `public.gitlab_tokens` via `repository.assign_connection` and `identity.gitlab_connections` via `identity.save_credential` | Separate connecting an account, renewing credentials, withdrawing a connection and assigning a webhook owner. Only a new authorisation opens a connection period. Keep encryption in PostgreSQL and increment the renewal version under the connection lock. |
| `public.projects` via `repository.register_project` | Register, replace or retire a project. Save the project, consumer, source and hook owner together. Retire obsolete subscriptions and queue entries without deleting deployment history. |
| `public.repository_permissions` via `repository.change_permission` | Grant access for one consumer, repository, approved path, capability and connection. Record check results and retry times separately from granting or withdrawing access. |

Replace `repository.issuer`, `identify`, `revision`, `provider_revision`,
`change_source`, `project_consumer` and `review_consumer` with shared
queries in these modules. Preserve the issuer and consumer locks.
The provider's own configuration and a project are distinct consumers.
A project taking another project's name cannot inherit its grants.

For example, `Project.saveWebhookOwner` currently writes a token with
empty contents. Its replacement takes a project and an account and
updates `repository.hook_owners` directly. Readers no longer need the
negative token IDs invented by `public.gitlab_tokens`. If the subsequent
GitLab call fails, the saved registration remains available for retry.

#### Store the project on its repository consumer

A consumer identifies who needs a repository. Stage 4a creates a
project consumer in two steps. It inserts the consumer, then links it
to a project in `repository.project_consumers`. Two deferred triggers
check that the rows agree at commit.

In the fresh baseline, store `project_id` directly on
`repository.consumers` and remove `repository.project_consumers`.
Keep the consumer's primary key so sources, grants and subscriptions
continue to refer to it.

```sql
CREATE TABLE repository.consumers (
  provider_id uuid REFERENCES repository.providers,
  id uuid DEFAULT gen_random_uuid(),
  kind text NOT NULL CHECK (kind IN ('provider', 'project')),
  project_id uuid,
  PRIMARY KEY (provider_id, id),
  CHECK ((kind = 'project') = (project_id IS NOT NULL)),
  FOREIGN KEY (provider_id, project_id) REFERENCES repository.projects (provider_id, id),
  UNIQUE (provider_id, project_id)
);
CREATE UNIQUE INDEX configuration_consumer ON repository.consumers (provider_id)
  WHERE kind = 'provider';
```

Use `data Consumer = ProviderConsumer | ProjectConsumer ProjectId` in
Haskell. Installation creates the configuration consumer with a null
`project_id`. Project registration and access review create or reuse
the consumer by `(provider_id, project_id)` in the transaction that
resolves the project. A change of source leaves its consumer ID intact.
Keep separate grants for a replacement project under review.

Update project and permission reads, webhook subscriptions and delivery,
deployment scope checks and project update history. Match the source,
grant or subscription's `(provider_id, consumer_id)` to the consumer's
`(provider_id, id)`. Use its `(provider_id, project_id)` to find the
project. Use a left join to projects when the query must also return
the provider's configuration consumer. Update the
[webhook queue tests](../../packages/provider/service/test/test-webhook-queue.sh)
to use the same keys.

Remove `repository.check_consumer` and the `project_kind` and
`project_link` triggers. Remove `repository.project_consumers` from
the transfer list. Give the service no operation for reassigning a
consumer. Include its project reference in the transfer inventory.
Criterion 4b.11 covers this change.

### 4. Webhooks, publisher checks and SSH reviews

| Replace | What the service does |
| --- | --- |
| `repository.configure_hook`, `repository.disable_hook` | Save the registration, hook identity and subscriptions explicitly. Close the old subscriptions when replacing or disabling a hook. |
| `repository.receive`, `deployment.schedule`, `checked`, `automatic` | [Receive a delivery](../../packages/provider/service/Hostenv/Provider/DB.hs) under the intake lock. Deduplicate by hook and external ID. While buffering, save the delivery locally. Otherwise record a decision or schedule a check for each matching subscription. Link each check to the resulting deployment or record why it was skipped. |
| `local.observe_publisher` | Save the branch observation, worker status, counter increment and any reassessments together. A heartbeat alone cannot change the publisher. |
| `deployment.wait_for_keys`, `clear_wait`, `pending_connections`, `ssh_scope`, `compare_keys` | Store typed connections, ordered arguments and offered keys. Lock and recheck the outstanding holds, session, administrator and comparison before saving a decision. Supersede changed comparisons. Release only the matching wait when a queue entry changes or goes away. |

#### Completing an automatic deployment

Today [Publication.executeRequest](../../packages/provider/service/Hostenv/Provider/Publication.hs)
can commit a successful deployment before the
[webhook worker](../../packages/provider/service/Hostenv/Provider/Webhook.hs)
finishes its [queue entry](../../packages/provider/service/Hostenv/Provider/DB.hs).
After a restart the same entry can start a second operation. If the
first operation already consumed the project checks, the new record
can even describe a fleet deployment.

Use `completeDelivery` for both project and provider branch deployments.
The shared Haskell rules decide which deliveries the observed result
covers. In one transaction the database library locks the claimed work,
checks the claim and generation, closes the attempt and operation,
records the delivery decisions and retires the matching publication.
For the provider branch, advance the observed and deployed revisions
and finish any project delivery covered by the fleet result in that
transaction too. Release temporary Git references after commit.

For example, if generation 8 arrives while the worker publishes
generation 7, remove only the pushes covered through 7 and leave 8
queued. Use conditional writes and check the returned rows. A retry or
hold keeps the original operation, scope and delivery links. If a
commit reply is lost, recover the recorded outcome before claiming
work. Reconcile uncertain external effects as for a client request.

### 5. Installation and service moves

Replace `local.initialise` with separate operations for first installation
and destination reservation. An existing history without local authority
must stay closed. Restoring a copy cannot authorise a second publisher.

| Replace | What the service does |
| --- | --- |
| `public.provider_move`, `handoff.prepare`, `manifest` | [HandoffRecords](../../packages/provider/service/Hostenv/Provider/HandoffRecords.hs) saves the reviewed [generation manifest](../../packages/provider/operations/Hostenv/Provider/GenerationTransfer.hs), verifies the pin, pauses the initiating attempt, records the move hold and switches intake to buffering in one transaction. |
| `local.advance_source`, `local.advance_destination`, `handoff.step`, `handoff.record_selection` | Make preparation, renewal, publication, cancellation, transfer, receipt, selection and retirement explicit operations. Record each step and its outcome with the corresponding change of state. |
| `handoff.seal` | Check the move, reviewed revision, deadline and buffering state under lock. Delete the provider's previous comparison rows and save the new inventory with one `INSERT … SELECT` in the same transaction. |
| `handoff.begin_renewal`, `handoff.finish_renewal` | Lock the restored destination and the connection periods, credentials and sessions. Compare the copy before renewal. Update the expected fingerprints for these tables with the renewed credentials and session before releasing the locks. |
| `handoff.renew_credentials` | Decode the transferred records in Haskell, keeping the tokens encrypted. Lock each connection's credential row and accept only a newer version for the same connection. Check the previous fingerprint before updating the row and its expected fingerprint together. Compute both fingerprints in SQL using the inventory's representation of the row. |
| Deletes from `public.provider_delivery_buffer` via `local.acknowledge_delivery` | Mark the specific local forwarding record acknowledged after the destination accepts it, or as part of replay on cancellation. Retain its original delivery ID. |

Keep the manifest abstract. The operations library can expose an ordered
description of its contents and a checked way to reconstruct it. Compare
the saved manifest with the review before committing. Verify the actual
store paths and profile links again at the destination.

Each installation commits its part separately. At the source, consume
the current unexpired transfer credential, retire the owner and issue
the receipt together. At the destination, persist receipt of the next
ownership number before changing the Nix selection. Check the selected
link after an interruption. Only the receiving owner can finish
retirement and open the queue. A manual move can then finish. A queued
request resumes within its original scope.

## Enforcing relationships and preserving history

### Replace the nine result checks

Remove [`deployment.check_result`](../../packages/provider/service/Hostenv/Provider/Database/001-05-integrity.sql)
and all nine triggers that call it. The first five branches compare
the owners of related rows. Carry the shared identifier through the
foreign keys. The last four decide when a service action is valid.
Keep their existing references and make those decisions in Haskell.

For example, the same operation must have requested the project update
and started the attempt that reports its result. Replace `attempt_id`
in `project_update_results` with the operation ID and attempt number.
Both referenced keys already exist.

```sql
PRIMARY KEY (provider_id, operation_id, attempt_number, project_id),
FOREIGN KEY (provider_id, operation_id, attempt_number)
  REFERENCES deployment.attempts (provider_id, operation_id, attempt_number),
FOREIGN KEY (provider_id, operation_id, project_id)
  REFERENCES deployment.project_updates (provider_id, operation_id, project_id)
```

The table omits the leading `provider_id` from both sides of every key.
Make each referenced tuple unique. Require all parts of each child key
except where an absent link is meaningful. Keep the UUIDs of attempts,
plans and events for their other callers.

| Table checked today | Replacement |
| --- | --- |
| `attempt_plans` | Use `(operation_id, attempt_number)` as the primary key and reference to `attempts`. Reference `plans(deployment_id, id)` with `(operation_id, plan_id)`. One attempt uses at most one plan. |
| `target_events` | Match `(event_id, operation_id, attempt_number)` to `events(id, operation_id, attempt_number)`. Match `(operation_id, attempt_number, plan_id)` to `attempt_plans` and `(plan_id, target_id)` to `targets(plan_id, id)`. The attempt is mandatory here. Keep the optional requirement number scoped to the target. |
| `project_update_results` | Use the two references above. Read failed updates by operation and attempt when resuming publication. |
| `hold_targets` | Match `(hold_id, operation_id)` to `holds(id, operation_id)`, `(operation_id, plan_id)` to `plans(deployment_id, id)` and `(plan_id, target_id)` to `targets(plan_id, id)`. |
| `holds` | Replace `resolution_event_id` with `resolution_sequence`. Reference `events(operation_id, sequence_number)` using the hold's operation. Require the sequence and release time together. The release operation matches only open holds. |
| `ssh_approvals` | Keep the references to the SSH review and its decision. Only the approval branch of the Haskell review operation can insert an approval, after rechecking the current comparison under lock. |
| `selections` | Keep the publication reference. Record the observed Nix selection only for a confirmed publication of the matching generation. |
| `requirements` | Save the complete, non-empty set with the target. Keep unique positions within the target. A changed set requires a new plan. |
| `requirement_evidence` | Keep the requirement and event references. Derive the evidence from the typed progress event for that target and requirement in the same transaction. |

### Confirming a target

The planning operation writes the target and its ordered requirements
together. It exposes no operation for adding a requirement to an
existing target. A retry can supply outstanding evidence. An assessment
that changes the required work records a new plan.

When recording progress, lock the operation and check the claim. Match
the event to its plan, target and requirement. One Haskell pattern
match determines the action, check result and evidence to insert.
For verification, `ChecksPassed` and `NoChecksRequired` supply evidence.
A failed, skipped or missing check cannot do so. The service cannot
attach a different check result to an earlier event.

For `TargetConfirmed`, read the saved requirements, evidence and
fulfilments under the same lock used by progress writers. Apply the
shared Haskell rules to the ordered facts. Every requirement needs
valid earlier evidence or a matching fulfilment. A later intention,
failure or skipped step invalidates earlier evidence for that
requirement. A passed health check, for example, leaves a required DNS
update outstanding. Only when all requirements are met can the operation
append the event and record its confirmation and change number.

Use the same rules when recovering an interrupted attempt. The stored
requirements and evidence provide the facts for this decision.

### Integrity checks

Remove the remaining 12 integrity functions and their triggers. Keep
SQL for selecting and locking the relevant records. Haskell constructs
valid inputs, applies the shared rules and decides how to respond to a
conflict. Where a decision depends on mutable records, lock the common
parent and read the current facts in a subsequent statement before
writing. All competing service operations must follow the same rule.

| Stage 4a functions | Where the service enforces the rule |
| --- | --- |
| `repository.check_grant`, `check_push` | Grant access against the current path, issuer, connection and administrator under the same locks as a rename or withdrawal. Resolve pushed revisions in the hook's repository. |
| `deployment.retain_history`, `close_once`, `close_preparation` | Expose append and read operations for history. Close a record with a conditional update of its permitted fields. [Accept a preparation once](#accept-a-preparation-once). |
| `deployment.lock_request`, `check_request` | Construct the complete request from its typed origin, inputs, generation policy and scope. Lock it before claiming or resolving its pin. Keep its accepted scope fixed. |
| `deployment.check_dependency`, `check_delivery` | Serialise dependency changes on the provider row and check reachability before adding an edge. Match each accepted delivery to its hook and subscription before scheduling work. |
| `deployment.check_plan`, `check_target` | Resolve the reviewed revision, pin and previous plan for this operation. Use the authorised targets from the shared deployment rules. |
| `deployment.check_fulfilment` | Recheck the installed profiles. Compare the work, policies, target and generation with the original confirmation and check the [order of acceptance](#ordering-and-reconnection) before sharing it. |

### Preserving history and repairing records

History is append-only through `Hostenv.Provider.DB`. Record a
correction as a new decision. Provide no general update or delete
operation for events, evidence, plans or confirmations. Where the
service discards an optional diagnostic, the statement can clear only
that field. A closed attempt, accepted preparation or terminal result
has no transition back to an open state.

Keep the current database account arrangement. The
[provider module](../../modules/features/hostenv-provider-service.nix)
uses the service account by default. [Startup](../../packages/provider/service/Hostenv/Provider/Schema.hs)
installs the schema and [service moves](../../packages/provider/service/Hostenv/Provider/HandoffSnapshot.hs)
use the configured connection for the PostgreSQL tools.

A writer role with only `SELECT` and `INSERT` on history could prevent
accidental edits even inside the library. Those grants alone would also
prevent the service from locking a target with `SELECT … FOR UPDATE`
or clearing an optional diagnostic. Providers choosing separate roles
would need a schema owner, grants for those operations and a way to
[restore a backup](../provider-service-reference.md#restore-the-service-database)
under the appropriate owner. Stage 4b requires no additional role or
connection setting.

Operators with write access can correct records directly in PostgreSQL,
including history. Ordinary constraints still apply. Direct edits
bypass service decisions and do not create related events, advance
counters or reconcile a Git push or a server change. For a repair,
pause affected work, preserve a backup and compare the corrected
records with the checkout and deployed state before resuming. If the
service encounters inconsistent inputs, report the affected record
and stop that operation so the operator can review it.

## What stays in PostgreSQL

### Transfer and recovery

Keep these six functions. The first four inspect and restore a database
using its own catalogue. The last two run during [backup recovery](../provider-service-reference.md#restore-the-service-database)
while the service is stopped.

| Function | Reason to keep it |
| --- | --- |
| `handoff.require_catalogue` | Check the schema version, primary keys and transfer classification of every table against the installed catalogue. |
| `handoff.inventory` | Calculate consistent fingerprints from the actual primary keys and complete shared rows, including nulls. Keep private contents inside PostgreSQL. |
| `handoff.discrepancy` | Compare the saved inventory with the current rows in one query and identify a missing, extra or changed row without disclosing its contents. |
| `local.restore_tables` | Guard the data import in the same `psql` transaction. Check that the reserved destination is empty, verify the copied inventory and leave authority paused. Keep foreign keys and constraints active throughout. |
| `local.pause_restore` | Close intake and pause the restored owner in the same transaction that restores the backup. |
| `local.resume_restore` | Check the checkout binding, ownership number, outstanding moves and later receipts before reopening the queue from `psql`. |

Remove the loop that disables and re-enables user triggers during a
copy. Remove dependencies on the old helpers too. The comparison and
recovery queries read the provider ID directly from
`repository.configuration`. Offline resumption advances the provider
counter directly in the transaction that reopens intake. Test that
the next service change follows it.

### Ordering and reconnection

Keep `deployment.change_counters`. A confirmation can cover an
overlapping request only if its `change_number` follows the operation's
`accepted_number`. The Haskell database library owns allocation for
the service. Initialise the provider's counter on the first change.
For example, this statement accepts an operation and returns its order.

```sql
WITH allocated AS (
  INSERT INTO deployment.change_counters AS c (provider_id, last_number)
  VALUES (?, 1)
  ON CONFLICT (provider_id) DO UPDATE SET last_number = c.last_number + 1
  RETURNING provider_id, last_number
)
INSERT INTO deployment.operations (provider_id, kind, accepted_number)
SELECT provider_id, ?, last_number FROM allocated
RETURNING id, accepted_number
```

Use the same pattern to insert a confirmation. Both statements take
their number directly from the locked row. Neither operation accepts
a number from its caller. Hold the lock until commit. A rollback
leaves both the counter and the records unchanged. Preserve the
numbers on the original records across a move.

Remove `deployment.changes`, the `hostenv_operations` notification and
the corresponding writes during offline recovery. This revises the
[stage 4a subscription requirement](provider-service-database.md#ordering-and-reconnection).
Keep [the worker's wake time](../../packages/provider/service/Hostenv/Provider/DB.hs)
and retry schedule. On startup and at the next poll the worker looks
for eligible work in PostgreSQL.

The [version 1 protocol](../../packages/provider/core/Hostenv/Provider/Protocol/V1.hs)
has three ways to follow work. Preserve their distinct positions.

| Command | How to resume |
| --- | --- |
| `Follow` | Check access to the request and read its durable messages after the supplied event sequence, in order. Return the saved terminal result if present. |
| `Subscribe` | [Read the provider view](../../packages/provider/service/Hostenv/Provider/API.hs) and compare its counter and snapshot digest with the supplied position. Send the current view when either changes. |
| `Watch` | [Compare snapshots](../../packages/provider/service/Hostenv/Provider/Subscription.hs) for the same administrator. Replay consecutive batches from the bounded in-memory history. A gap, an expired cursor, a restart or a move requires a fresh authorised snapshot. |

Read the database portion of a view and its counter in one consistent
snapshot. Keep polling for changes to Git, Nix and server observations
even when the counter stays the same. Recheck access before replay.
On a change of account or permissions discard the previous feed and
rebuild only what the caller may see. Stop the subscription if access
has been withdrawn. A replacement snapshot removes stale items from
the [browser's saved copy](provider-ui.md#resuming-after-an-interruption).

### Reading records

Keep the [reporting and eligibility views](provider-service-database.md#reporting-and-indexes),
including `deployment.server_status`, `blocked_operations` and
`eligible_operations`. Use them to join and filter stored facts.
The Haskell worker chooses the work, rechecks eligibility under lock
and decides what to do after an attempt.

Remove the [generated public aliases](../../packages/provider/service/Hostenv/Provider/Database/001-09-service.sql)
and `public.webhooks` once their callers use the underlying relations.
Replace the JSON projections for requests, preparations, publications,
progress, SSH connections and moves with typed readers. Keep useful
joins such as `public.projects` for reads. No service write targets a
view. Use schema-qualified tables and include the provider in joins,
updates, deletes and conflict keys wherever the table is provider-scoped.
This replaces the filtering and `WITH LOCAL CHECK OPTION` supplied by the
old views. Test with overlapping identifiers in two providers.

## Installing the new baseline

Replace the stage 4a SQL directly. Existing development providers can
[start with an empty database](../provider-service-reference.md#start-with-an-empty-database).
Stage 4b needs no upgrade scripts, compatibility views or readers for
previously stored requests.

Give the replacement baseline its own schema version so neither release
mistakes the other's database for its own. [Schema.install](../../packages/provider/service/Hostenv/Provider/Schema.hs)
installs it in one transaction under the existing lock shared with
snapshots. Startup on the same version preserves the records. If an
existing database has a different or missing version, stop before
changing it and direct the operator to the fresh installation guide.

Check the same version in the transfer catalogue and require matching
schema fingerprints before importing a move. A backup of the current
baseline must restore pending work, approvals and deployment history.
Only the verified owner can resume the queue.

The proposed baseline has 132 tables, down from 137. Remove
`repository.project_consumers`, `deployment.request_sources`,
`deployment.plan_inputs`, `deployment.accepted_preparations` and
`deployment.changes` from the transfer catalogue and fixtures wherever
they occur. Compare the new keys and every shared column after a copy.
Update the reporting queries, dump and restore tests and schema
fingerprint together.

## Stage 4b acceptance criteria

Follow the [stage assessment](README.md#assessing-a-stage) and repeat
the [stage 4a criteria](provider-service-database.md#stage-4a-acceptance-criteria)
against the new baseline. For 4a.13, test installation, restart and
restore of the current schema. There is no migration to test.

Exercise relational constraints directly in PostgreSQL. Test application
rules through the public Haskell operations or service protocol, including
competing workers on separate connections. For 4a.01, 4a.17, 4a.18 and
4a.19 this includes request shape, pinning, history and dependency
cycles. Use the revised reconnection and worker checks in 4a.10 and
4a.19. Replace calls to retired functions and writes through views.
Update the [service fixtures](../../packages/provider/service/test),
[reporting fixture](../../tests/integration/provider-reports.sql) and
[handoff VM](../../tests/integration/provider-service-handoff-vm.nix)
alongside their callers.

| Criterion | Core and operations | provider-cli | provider-service | hostenv-ui |
| --- | --- | --- | --- | --- |
| 4b.01 | Reuse request and event types. | — | Check the typed interface and installed schema. | — |
| 4b.02 | — | Follow a request. | Verify commit, rollback and replay. | Reconnect to the request. |
| 4b.03 | Resolve scope and generation. | Repeat a submission. | Preserve the original authorisation. | Submit a conflicting request. |
| 4b.04 | Replay progress. | Show partial results. | Record evidence and confirmations. | Show the same results. |
| 4b.05 | — | Use a registered workstation. | Preserve identities and grants. | Renew access. |
| 4b.06 | Check targets. | — | Claim and finish automatic deliveries across restarts. | Approve a key. |
| 4b.07 | — | — | Protect history through the library and preserve direct operator repairs. | — |
| 4b.08 | Check retained generations. | Follow a move. | Transfer ownership and resume work. | Reconnect after the move. |
| 4b.09 | Deploy locally. | Repair the provider. | Install and recover the new baseline. | — |
| 4b.10 | — | Read status. | Check query plans and replay cost. | Rebuild deployment history. |
| 4b.11 | — | — | [Store the project on its repository consumer](#store-the-project-on-its-repository-consumer) and verify both kinds of consumer. | — |
| 4b.12 | Reconcile external effects. | Follow a retry. | Exercise every [request transition](#request-lifecycle) across interruptions. | Check holds and final results. |
| 4b.13 | Compare the reviewed inputs. | Repeat an accepted deployment. | Check request and plan inputs and immutable preparation acceptance. | — |
| 4b.14 | Check evidence and fulfilment. | — | Exercise the [five relationships and four decisions](#replace-the-nine-result-checks). | — |
| 4b.15 | — | Follow a request and subscribe. | Retain commit order and resume authorised snapshots. | Replay or replace a saved copy. |

- **4b.01** Trace a message, completion, sign-in, grant, delivery and
  transfer from the caller to the statements. Check that the service
  builds with the pinned Cabal and Nix dependencies. Verify that GHC
  rejects swapped identifiers, driver imports from a handler and
  access to private transaction constructors. Verify that the build
  rejects SQL or a call to `psql` outside `Hostenv.Provider.DB` and its
  submodules. Check driver dependencies and public types, including
  reads and installation. Exercise a recognised conflict and an
  unrelated database error. Reproduce the first complete request
  against the new library and record the driver decision. Check
  installation and sign-in as well as submission to catch a missed
  writer of `deployment.operations`. Check the installed catalogue for exactly
  the [six named Hostenv functions](#transfer-and-recovery) and zero
  Hostenv triggers, including constraint triggers. Exclude extension
  objects and PostgreSQL's internal triggers. Verify that no default
  calls a retired function and no service or fixture writes to a view.
- **4b.02** Fail after inserting an event and before its message.
  Repeat with cancellation and a deferred failure at commit. Each
  failure leaves neither record. Drop a successful commit reply and
  reconnect. Both clients see the same messages and one terminal result.
  A late completion cannot close a retry.
- **4b.03** Submit each task, including a profile with and without an
  expected server. Race identical submissions and two uses of one
  preparation. Repeat the accepted request after restarting the worker
  and changing the selected generation. Verify one acceptance, the
  original owner, digest, pin and scope. Changed inputs, a changed
  caller and an expired review must not authorise new work. Rebuild
  the digest for every task from its saved inputs. Distinguish a
  published review name from the store basename for the same output.
- **4b.04** Round-trip every persisted progress variant. Fail DNS
  after a successful health check, restart and complete the retry.
  Compare history, confirmations and both clients. Exercise a shared
  result, a partially matching set and a deliberate later redeployment.
  Only the confirming attempt receives credit. Reject missing,
  duplicate and mismatched target outputs. Distinguish a missing
  selection from a failed lookup. Verify that each interactive event
  creates one message and that a failed write saves neither.
- **4b.05** Race first sign-in, revoke a session and a workstation,
  renew one connection used by two consumers, then withdraw one grant.
  Check the committed outcome of a rejected refresh. Rename a repository,
  reuse its former path and retire a project. Preserve access history
  and prevent access passing to the replacement. Check that each
  change has one audit record and a repeated sign-in with the same
  role creates no new role decision.
- **4b.06** For both project and fleet deployments, interrupt
  [completion](#completing-an-automatic-deployment) after closing the
  attempt and before retiring the queue entry. Rollback must leave
  both recoverable. Repeat after commit with a lost reply. Require
  one completed operation, the original scope and no repeat activation.
  A completed project delivery must never return as a fleet request.
  Include a check started by the service without a webhook. Remove
  its completed queue entry and reconstruct the initiating consumer,
  revision and scope. Missing delivery rows alone cannot justify it.
  Include duplicate deliveries, a newer push during publication and a
  project update covered by the fleet. Only the newer push stays queued.
  Run competing workers and change publisher. Change an SSH comparison
  before approval. Verify that stale decisions fail and unrelated holds
  remain in force.
- **4b.07** Exercise each [former integrity check](#integrity-checks)
  through its Haskell operation. Race conflicting grants, dependency
  changes and closures. Reject a widened scope, a closed path with a
  live grant and takeover without the matching receipt. Roll back the
  whole change on a failed audit write. Verify the public interface
  cannot edit history. Check that later decisions and removal of an
  optional diagnostic preserve earlier results. In a disposable
  database, use an operator account to correct a historical message
  with ordinary SQL and read it back through the service. Check that
  foreign keys still reject a missing parent.
- **4b.08** Repeat the [stage 4 moves](provider-service-handoff.md#stage-4-acceptance-criteria)
  including cancellation, credential renewal, lost replies and replay
  of buffered deliveries. Verify that an older credential cannot
  replace a newer one. Alter a copied hold, approval or credential and
  check that renewal cannot conceal the difference and takeover stops.
  Resume a published, restricted request on the new owner without
  repeating confirmed work. Copy successive plans linked by
  `supersedes_plan_id` with all constraints active and no step that
  disables or re-enables user triggers. Change a message during import
  and verify that the entire copy rolls back. The destination must
  still be ready to receive the original copy.
- **4b.09** Test fresh installation, concurrent startup, restart with
  data present and rollback of a failed installation. Refuse an
  incompatible database without changing it. Check every shared and
  local table and reject a move with a different schema fingerprint.
  Repair the provider locally with PostgreSQL unavailable. Restore a
  current backup with deployments paused, compare the history and
  outstanding work, then verify ownership and reconcile before resuming.
- **4b.10** Populate separate stage 4a and 4b databases with equivalent
  work. Compare query plans, statement counts and timings for submission,
  claiming, recording a plan, following progress and rebuilding history.
  Batch related rows and rule out a query per historical event.
  Compare index sizes and the cost of recording target events and
  confirmations with the new composite keys.
- **4b.11** Verify that the installed schema contains no
  `repository.project_consumers`, `repository.check_consumer`,
  `project_kind` or `project_link`. Insert both kinds of consumer.
  Direct SQL must reject a project consumer without a project, a
  configuration consumer with one, a project from another provider
  and duplicate consumers for a project or provider configuration.
  Race two registrations of the same project and verify one consumer.
  Verify that registration cannot reassign it to another project.
  Change the original project's source, deliver a webhook and move
  the service.
  Check that the consumer ID, grants, delivery scope and history still
  belong to the original project.
- **4b.12** Interrupt each transition before and after commit. Stop
  the worker between closing an attempt and saving a terminal result.
  From another session verify that the request cannot be reclaimed
  in that interval. On rollback the original claim must still be open.
  Recover it and check uncertain effects before permitting another
  attempt. Repeat with a commit and replay the identical result.
  Reject a conflicting result and a superseded claim, even when
  the old worker supplies the same result text. Exercise a
  scheduled retry, SSH approval, failed cleanup and move cancellation
  with no open attempt.
  Interrupt a push and a profile switch before saving the outcome.
  An unavailable observation must keep the hold. Confirmed work must
  survive recovery without repetition.
- **4b.13** Check the foreign keys for another provider's source and
  an account belonging to a different user. Reject a missing source.
  Test the Haskell reader with a project source and a revision from
  a different repository with the same hash. Force a decode failure
  during a claim and verify that no worker record remains open.
  Put a valid request behind it. Race two inspections and verify
  one hold, one explanation and progress on the valid request.
  Try a repair before the recheck and an unsuccessful repair before
  resumption. Try restoring a different, valid profile. Resume only
  after restoring the original inputs. Repeat with a transient
  database error and verify that it creates no hold.
  Round-trip plans with and without a base revision. Race two
  deployments accepting one preparation. Require a single winner,
  no partial losing request and the original result on replay.
  Check the constraints on a different pin, a second preparation for
  the same deployment and either acceptance field alone. Race withdrawal
  and expiry against acceptance. Verify that the service can only accept
  a complete, open review. After acceptance, exercise the service
  operations again and compare the operation, time, inputs, files and
  pin. Verify that the library exposes no way to clear the decision,
  add a file or delete the preparation. Repeat after a service move.
- **4b.14** Verify that `deployment.check_result` and its nine triggers
  are absent. Exercise the five composite relationships directly in
  PostgreSQL with valid and mismatched references, including across
  providers. Try an event without an attempt, a different plan and an
  unrelated project or hold. Through Haskell, reject approval after
  rejection or cancellation and selection of an unconfirmed publication.
  Check that the full requirement set commits with the target and stays
  fixed. Test passed, unnecessary, failed, skipped and missing checks,
  stale evidence and fulfilments from overlapping work. Race a failure
  and confirmation. Only a complete target can be confirmed. Check
  the same records after a full restore and a data-only transfer.
- **4b.15** Verify the absence of `deployment.changes` and sends to
  `hostenv_operations`, including during offline recovery. Verify that
  acceptance and confirmation take no ordering number from the caller.
  Race the two operations at identical timestamps in both orders.
  Roll one back and compare the counter and saved numbers. Only a
  request accepted before confirmation can share the result.
  Repeat after recovery and a move. Exercise
  `Follow`, `Subscribe` and `Watch` with a change during the initial
  read, an unchanged counter but a changed external observation, an
  expired cursor, a gap, a restart and withdrawn access. Check ordering,
  removal of stale items and resumption from the last request event.
  Verify that a restarted worker finds pending work by polling.
