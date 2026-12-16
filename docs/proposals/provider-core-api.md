# Simplify the shared provider API

The CLI and the hosted worker use the [same Haskell library](provider-operation.md#stage-1a-extract-the-shared-provider-library)
to deploy applications. Both callers need to specify where to build
the application and which checks to run. Today those choices depend
on the order of the arguments to `runDeploy`. For example, this is how
the library's [`activate` function](../../packages/hostenv-provider-core/Hostenv/Provider/Operation.hs)
requests a deployment to one server.

```haskell
runDeploy deployment node Nothing Nothing key False False [] [] copies False False Nothing Nothing
```

Changing the first `False` to `True` forces a remote build. Changing
the second skips verification. A developer who wants a remote build
could easily change the wrong argument. GHC would accept either call.

The worker has to interpret the results too. Each entry in
`Progress.results` is a tuple of four `Text` values for the server,
profile, activation and verification. To [report a deployment](../../packages/hostenv-provider-service/Hostenv/Provider/Publication.hs),
the worker looks for `"succeeded"` in the third position and excludes
`"pending"` in the fourth.

The worker receives that list when the operation ends. While deployment
is in progress, the library prints messages and writes results to files
in the checkout. An operator at a terminal can follow those messages.
The service needs each result as it happens so that it can save it
against the accepted request, even if the worker stops partway through.

[Stage 2a](README.md#2a-simplify-the-shared-provider-api) gives both
callers a typed request and a way to receive progress as each step
finishes. In [stage 3](provider-operation.md#deploy-from-the-command-line)
an operator can then choose where a deployment runs and expect the
same checks in either case.

## Responsibilities

| Operation | provider-core | provider-cli | provider-service |
| --- | --- | --- | --- |
| Receive a request | Define the operations and their input types. | Parse command-line arguments. | Authenticate users and webhooks. Check permissions. |
| Prepare a plan | Resolve revisions, allocate and preserve reservations, prepare and compare generations. | Show the proposed changes. | Supply the requested revision and collect approvals. |
| Decide what to deploy | Inspect installed profiles and determine which targets the request can safely cover. | Supply the operator's requested scope. | Supply the scope authorised for the request. |
| Deploy | Activate and verify profiles, reconcile DNS and check migration safety. | Supply local deployment access. | Supply the service's deployment access. |
| Report progress | Return structured results and failures as work proceeds. | Print progress and set the exit status. | Save the history in PostgreSQL and show progress to clients. |
| Retry | Reassess the requested change against the plan and the servers. | Run a command again at the operator's request. | Schedule retries of accepted requests and preserve later deliveries. |
| Move the service | Check placement, verify generations and carry out the deployment steps. | Show progress to the operator. | Coordinate the two workers, transfer the database and forward notifications. |

## Requesting an operation

The CLI already has [parsers for the command-line options](../../packages/hostenv-provider/cli.hs).
Moving `Command` and `DeploymentCommand` out of the library and
alongside those parsers lets the CLI change its syntax independently.
The service handles its own HTTP requests, GitLab notifications and
database records. Both callers identify missing or conflicting options
before any provider files or servers change.

Both callers can build on the library's existing request types.
`Change` describes a registration, a project push or a configuration
change.
[`ProjectUpdates.UpdateRequest`](../../packages/hostenv-provider-core/Hostenv/Provider/ProjectUpdates.hs)
distinguishes a manual update from a GitLab notification.

For deployment, a record can replace the positional arguments to
`runDeploy`. The example below uses `Gen` for
[`Hostenv.Provider.Generation`](../../packages/hostenv-provider-core/Hostenv/Provider/Generation.hs).
`Gen.Deployment` identifies the generation protected for the duration
of the operation. `Gen.Scope` expresses what the caller has requested.

```haskell
data BuildMode = ConfiguredBuild | ForceRemoteBuild
data VerificationPolicy = RunChecks | SkipChecks
data MigrationChoice = FromServer Text | SkipMigration
data MigrationFailurePolicy = StopOnFailure | ContinueOnFailure
data CancelledMove = CancelledMove { account :: Text, destination :: Text }

data DeploymentRequest = DeploymentRequest
    { requestedGeneration :: Gen.Deployment
    , scope :: Gen.Scope
    , buildMode :: BuildMode
    , verification :: VerificationPolicy
    , migrationChoices :: Map Text MigrationChoice
    , onMigrationFailure :: MigrationFailurePolicy
    , cancelledMoves :: [CancelledMove]
    }
```

The CLI translates `--migration-source shop=node-a` into
`FromServer "node-a"` for `shop`. If the same command also asks to
skip that migration, the CLI reports the conflict before constructing
the map. Each environment then has at most one override. The library
applies the usual migration rules to the rest.

Both callers can use `serverDeployment saved "node-a"` to build a
request with the usual settings. Here `:|` constructs the non-empty
list of servers that `Gen.Nodes` requires.

```haskell
serverDeployment :: Gen.Deployment -> Text -> DeploymentRequest
serverDeployment saved server = DeploymentRequest
    { requestedGeneration = saved
    , scope = Gen.Nodes (server :| [])
    , buildMode = ConfiguredBuild
    , verification = RunChecks
    , migrationChoices = Map.empty
    , onMigrationFailure = StopOnFailure
    , cancelledMoves = []
    }
```

To force a remote build, the caller uses
`request { buildMode = ForceRemoteBuild }`. GHC now rejects
`ForceRemoteBuild` in the `verification` field.

The service saves the generation identifier and the settings the user
authorised. For each attempt the library opens the generation and
protects its store path from garbage collection. The worker can then
use that `Gen.Deployment` to construct the request. It supplies the
current DNS credentials and signing key in a separate `DeploymentAccess`
value, so a retry can use a renewed key.

If a cancelled move left an account on the destination, the worker
includes it in `cancelledMoves` so the library can check whether it
is safe to retire.

Previews and publication without activation have their own operations.
The existing `Handoff` type describes preparation, cutover and retirement
during a service move. Keeping those operations separate removes the
dry-run switch and both optional handoff arguments from `runDeploy`.

### From a request to a decision

Suppose an operator asks to deploy the `shop` profile. The request
expresses that scope as `Gen.Profile "shop" Nothing`. The library
looks up `shop` in the saved plan, checks the current reservations
and inspects the installed profiles. It also considers any outstanding
hosted work. If the operator named an expected server, the library
checks that placement too.

The result uses [`Decision.Targets`](../../packages/hostenv-provider-core/Hostenv/Provider/Decision.hs)
to identify the profiles to activate. For this request it might be
`OneProfile "shop" "node-a"`. If deploying `shop` would also require
a system change, the library explains why the request needs wider
permission. The worker keeps the original scope on retry.

## Reporting progress

The library already returns a `Report`. Its `Outcome` says how the
operation ended and its `Progress` records the work completed. For
example, `Held (Failure step reason)` identifies the failed step and
the underlying error. `Review`, `Unavailable` and `Cancelled` are other
ways to describe a `Problem`.

Adding `Dns` to `Step` distinguishes a DNS failure from a failed health
check. The proposed API replaces the tuples in `Progress.results`
with typed events. As each event occurs, the library adds it to
the report and passes it to a handler supplied by the caller.

```haskell
data Target = Target { serverName :: Text, profileName :: Text }

data CheckResult
    = ChecksPassed
    | ChecksFailed Text
    | ChecksSkipped
    | NoChecksRequired

data ProgressEvent
    = StepCompleted Step
    | ActivationStarted Target
    | Activated Target
    | VerificationFinished Target CheckResult
    | TargetFailed Target Problem
    | TargetConfirmed Target

type ProgressHandler = ProgressEvent -> IO (Either Problem ())

runDeploy :: DeploymentAccess -> DeploymentRequest -> ProgressHandler -> IO Report
```

Once `shop` starts on `node-a`, the caller receives `Activated`.
Verification is still outstanding. If the health checks pass but the
DNS update fails, the next two events for this target show exactly
where the deployment stopped.

```haskell
shop = Target { serverName = "node-a", profileName = "shop" }

events =
    [ VerificationFinished shop ChecksPassed
    , TargetFailed shop (Failure Dns "The DNS update timed out.")
    ]
```

The library sends `TargetConfirmed` once all required work has succeeded,
including any migration acknowledgement.

The CLI calls `runDeploy access request printProgress` to display each
event. It uses the final report to explain the failure and set the exit
status. The service saves the request before acknowledging it, then
calls `runDeploy access request (saveProgress requestId)`. Its handler
records each event against the request and generation. In the example,
the operator can see that `shop` passed its checks on `node-a`, the DNS
update timed out and the previous generation is still the last one
confirmed for that profile.

If the handler cannot save a result, it returns `Left problem`.
The library reports the recording failure alongside any work already
done. On retry the worker still has the original request. It asks
the library to inspect the affected servers before repeating an action
whose outcome is uncertain.

## What survives a restart

| Information | Where it belongs | How it is used |
| --- | --- | --- |
| Configuration, reservations and dependency locks | Provider repository, including root `state.json` | Prepare the next plan with the latest allocations. |
| Saved inputs, plan and reservation snapshot | Immutable Nix generation | Deploy the same inputs again or compare them with another generation. |
| Retained generations and current selection | Nix profile | Read the actual selection, including after a lost reply. |
| A generation prepared for review | Protected store path and the inputs used for the preview | Check for changes before publication. Release the temporary protection when the operator publishes or discards the plan. |
| Installed profiles, accounts and service health | Servers inspected through the library | Establish what is running and which checks need repeating. |
| Migration source, destination and restored snapshot | Existing migration and application records on the servers | Establish whether the destination consumed the required backup before retiring the source. |
| Accepted requests, approvals, attempts and confirmed results | Hosted service database | Resume work and answer questions about previous deployments. |

After an interruption the operator can repeat the command. The library
reads the selected generation from the Nix profile and checks the
servers again. If an inspection fails, the command names the server,
reports the error and explains how to check it. Operators can retain
the output in their usual logs. Only the hosted service needs a queue
and a history of deployment attempts.

Stage 2a removes local request and result files from the CLI and
temporary browser sessions. The Nix profile replaces `selected.json`.
The first imported, recovered or published generation supplies the
comparison plan previously kept in `initial-plan.json`.

A lock protects concurrent writes in one checkout. Operators coordinate
work across independent checkouts themselves. Stage 2a therefore removes
the workstation's `identity.json` and the checkout's
`.hostenv-provider/installation.json`.

The root `state.json` is the only writable record of reservations.
Before allocating accounts, the library compares it with the snapshots
in retained generations. A missing claim requires [recovery](provider-plan-generations.md#records-kept-for-recovery).
A [restore](provider-plan-generations.md#restoring-a-previous-generation)
creates a new generation with the earlier configuration and the
current reservations. A [service move](provider-service-handoff.md#records-required-at-the-destination)
copies the existing profile with its original numbering and selection.

## When to switch the profile

In [stage 2](provider-plan-generations.md#saving-the-plan-and-handling-an-interruption)
Hostenv writes reservations and locks before selecting the generation.
If a lock update fails, the checkout may already contain a new UID
while the profile still selects the previous generation. Hostenv uses
a temporary journal, `.hostenv-provider/publication.json`, to record
the proposed generation and the writes it has completed. A retry needs
that evidence if someone has since reset the checkout in Git.

Stage 2a investigates whether switching the profile first would let
Hostenv recover without a journal. Hostenv would validate the candidate,
complete any required backup and confirm any required Git push. It would then
select the generation, read back the profile and copy the reviewed
reservations and locks into the checkout. Activation would wait for
the required writes and Git staging to succeed.

Suppose the profile selects generation 12 but the checkout still has
generation 11's locks. The new UID is safe in generation 12. The
difficulty is deciding whether to update the locks. Hostenv may have
stopped just after switching, or the operator may have restored the
files in Git after a successful publication. The profile, checkout and
Git index can look identical in both cases. A deliberate restore also
leaves the checkout's locks in place.

Compare both orders using the same interruption tests. Check whether
Hostenv can protect all reservations and show the exact changes still
needed using the generations, checkout and Git history alone. Where
intent is uncertain, preserve the operator's files and show the
differences for review. A retry must also preserve unrelated staged
changes. For a hosted request, check the confirmed revision separately
from the managed checkout awaiting an update.

Use the results to decide whether to change the publication order and
remove the journal. If a temporary record is necessary, identify the
specific fact it supplies, test interruption while recovering it and
remove it once the outcome is known.

## Stage 2a acceptance criteria

| Criterion | provider-core | provider-cli | provider-service |
| --- | --- | --- | --- |
| 2a.01 | Define typed requests for each operation. | Translate options into requests. | Translate authorised actions and deliveries into requests. |
| 2a.02 | Check scope and select targets. | Use the returned decision. | Use the same decision for queued work. |
| 2a.03 | Report each step and its outcome. | Present progress and set the exit status. | Save progress and show it to clients. |
| 2a.04 | Inspect remote effects before retrying. | Repeat a command using fresh observations. | Resume accepted work after a restart. |
| 2a.05 | Read generations and current reservations. | Operate from a fresh checkout. | Keep request history in PostgreSQL. |
| 2a.06 | Compare both publication orders and recover interruptions. | Show proposed repairs and protect local edits. | Check the confirmed revision and retain pending work. |
| 2a.07 | Check migration evidence and restore fresh backups. | Show what needs attention. | Record pending and completed migration steps. |
| 2a.08 | Expose library operations independently of either executable. | Build and run with local tools. | Run the compiled worker without the CLI. |

- **2a.01** Trace a preview, publication without deployment and
  deployments of one profile, one server and the fleet through both
  callers. Each reaches the library as a typed request with named
  settings. The CLI owns its command types and parser. Change the
  build mode and check that verification still runs. Passing a build
  mode as a verification policy must fail to compile. An unknown
  target type or incompatible settings, such as conflicting migration
  options, stop the operation before any provider write, activation
  or DNS change.
- **2a.02** Give both callers the same plan, observations and scope.
  Compare the selected profiles and remote actions. Introduce a move
  requiring a second server. Both callers report the same reason for
  holding a one-server request. Changing the wording of progress
  messages leaves the decision unchanged.
- **2a.03** Capture progress while a deployment runs and compare the
  events with the final report. Both callers can distinguish a check
  still to run from one that passed, failed, was skipped or was
  unnecessary. Simulate a DNS failure after verification passes. Repeat
  with a failed migration acknowledgement. In each case the CLI reports
  the completed checks and the failure and exits with an error. The
  hosted history records both outcomes. The service keeps the previous
  confirmation and the request stays pending until the failed step
  succeeds.
- **2a.04** Interrupt each caller immediately before activation and
  again after activation but before the result reaches the caller.
  Repeat with a database write failure in the worker. On retry inspect
  the installed profile before changing services. A failed inspection
  leaves them running. The service still has the accepted request.
  A new local command works without any record of the previous attempt.
- **2a.05** Deploy from a fresh checkout with current reservations and
  locks, an empty user state directory and no service database. Repeat
  from another workstation in turn. Trace file accesses through
  preparation, deployment and inspection of the fleet. Require no local
  installation identity, second reservation ledger, duplicate profile
  selection, request queue or historical result files. Repeat through
  the worker and retrieve its results after a database restart.
- **2a.06** Compare both orders for a first publication and an update.
  Repeat the [stage 2 interruption tests](provider-plan-generations.md#publication-and-interruption)
  at the corresponding steps in each order. Expect the selected
  generation to depend on when the switch occurs. Stop before and after
  selection, each file replacement and Git staging. Lose the switch
  reply and interrupt a retry. Check the actual selection, preservation
  of UIDs and hostnames, working files and Git index. No incomplete
  publication may start deployment.

  Repeat with a deliberate Git restore, an intervening edit, a failed
  backup, an uncertain push and a hosted checkout awaiting an update.
  Include a restored generation whose locks differ from the checkout.
  Record which cases recover automatically, which need review and
  what evidence each requires. Recommend an order and account for any
  temporary record retained. Successful recovery leaves no journal.
- **2a.07** Fail verification after a migration restore. Prepare a
  second backup while the source is live and retry with the same
  application output. Check that activation consumes the second
  snapshot before source clean-up. Missing or contradictory migration
  evidence stops clean-up in both callers.
- **2a.08** Test the library without either executable. Run the CLI
  without PostgreSQL or GitLab and repeat the [packaged worker checks](provider-operation.md#stage-1a-acceptance-criteria)
  with the CLI absent. Trace both paths to the shared operations.
  Check that the CLI renders the events and the service writes its
  history to PostgreSQL. Exercise the library with an in-memory handler
  and verify that it writes no terminal output or deployment history
  and makes no connection to the service database.
