# Simplify the shared provider API

A deployment can pass its health checks and still fail to update DNS.
The operator needs to see both outcomes. If the hosted worker restarts,
it also needs to know which request it was handling and where it stopped.

In [stage 2](provider-plan-generations.md), the shared library printed
progress and saved results in the checkout. The worker received a tuple
of four `Text` values per target when the operation ended. To report
which profiles had finished, it looked for `"succeeded"` in the third
position and excluded `"pending"` in the fourth.

Argument order mattered when requesting a deployment too. In a call to
`runDeploy`, two consecutive Boolean arguments controlled remote builds
and skipping verification. Swapping them could disable verification
when the caller meant to request a remote build. GHC accepted either order.

[Stage 2a](README.md#2a-simplify-the-shared-provider-api) gives the
[CLI](../../packages/hostenv-provider/cli.hs) and
[worker](../../packages/hostenv-provider-service/Hostenv/Provider/Publication.hs)
distinct types for those settings. Both callers receive the result of
each step as it finishes. In [stage 3](provider-operation.md#deploy-from-the-command-line)
the operator can choose where to run a deployment. The library applies
the same checks in either case.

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

The CLI owns `Command`, `DeploymentCommand` and their option parsers.
It translates a command into a
[provider operation](../../packages/hostenv-provider-core/Hostenv/Provider/Request.hs).
The service authenticates each request and translates it into an
operation with the scope the user authorised. Both callers check for
missing or conflicting options before making changes.

Each deployment request names the targets, the build and verification
policies and any exceptions to the usual migration rules. For example,
`--migration-source shop=node-a` adds `FromServer "node-a"` to the
`migrationChoices` map for `shop`. If the operator also asks to skip
that migration, the CLI reports the conflict. Each environment can
have at most one override.

A cancelled move can leave an account on the destination server.
The worker lists such accounts in `cancelledMoves` so the library can
check whether it is safe to retire them.

```haskell
data BuildMode = ConfiguredBuild | ForceRemoteBuild
data VerificationPolicy = RunChecks | SkipChecks
data MigrationChoice = FromServer Text | SkipMigration
data MigrationFailurePolicy = StopOnFailure | ContinueOnFailure
data CancelledMove = CancelledMove { account :: Text, destination :: Text }

data DeploymentRequest = DeploymentRequest
    { scope :: Gen.Scope
    , buildMode :: BuildMode
    , verification :: VerificationPolicy
    , migrationChoices :: Map Text MigrationChoice
    , onMigrationFailure :: MigrationFailurePolicy
    , cancelledMoves :: [CancelledMove]
    }
```

[`Gen.Scope`](../../packages/hostenv-provider-core/Hostenv/Provider/Generation.hs)
can cover one application, a non-empty list of servers or the whole
fleet. Both callers can start with the usual settings for one server
and change just the build mode.

```haskell
remoteBuild :: Text -> DeploymentRequest
remoteBuild server = (serverDeployment server) { buildMode = ForceRemoteBuild }
```

Verification still runs. Putting `ForceRemoteBuild` in the
`verification` field fails at compile time.

The library opens the requested generation and protects its store path
from garbage collection for the duration of the deployment. The caller
supplies the current DNS credentials and signing key in a separate
`DeploymentAccess` value, so a retry can use a renewed key. The shared
deployment function takes four arguments.

```haskell
runDeploy ::
    Gen.Deployment ->
    DeploymentAccess ->
    DeploymentRequest ->
    Intent ->
    Action Outcome
```

`Gen.Deployment` identifies the saved inputs. The request specifies
what the caller wants to deploy. `Intent` distinguishes a preview from
an instruction to proceed.

The CLI uses a `PlanRequest` to preview or publish a plan. The service
uses `Change` to preview a registration, a project push or a configuration
change in a temporary checkout. Once the worker confirms the Git
revision, `PublishPlan` selects the generation and `PublishAndDeploy`
also deploys the requested targets.
Both callers use [`UpdateRequest`](../../packages/hostenv-provider-core/Hostenv/Provider/ProjectUpdates.hs)
to distinguish a manual update from a GitLab notification.

### From a request to a decision

Suppose an operator asks to deploy the `shop` profile. The request
expresses that scope as `Gen.Profile "shop" Nothing`. The library
looks up `shop` in the saved plan, checks the current reservations
and inspects the installed profiles. If the operator named an expected
server, the library checks that placement too. For a hosted deployment,
the worker supplies the progress of any outstanding requests.

The result uses [`Decision.Targets`](../../packages/hostenv-provider-core/Hostenv/Provider/Decision.hs)
to identify the profiles to activate. For this request it might be
`OneProfile "shop" "node-a"`. If deploying `shop` would also require
a system change, the library explains why the request needs wider
permission. The worker keeps the original scope on retry.

## Reporting progress

The library returns a
[`Report`](../../packages/hostenv-provider-core/Hostenv/Provider/Operation.hs).
Its `Outcome` says how the operation ended. For example,
`Held (Failure Dns reason)` identifies the failed step and the
underlying error. `Progress` includes the generation, targets and
[events](../../packages/hostenv-provider-core/Hostenv/Provider/Events.hs)
in the order they occurred. The caller receives each event through a
handler as the operation runs.

```haskell
data Target = Target { serverName :: Text, profileName :: Text }

data CheckResult
    = ChecksPassed
    | ChecksFailed Text
    | ChecksSkipped
    | NoChecksRequired

type ProgressHandler = ProgressEvent -> IO (Either Problem ())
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
including any migration acknowledgement. A later application deployment
can verify the application independently. If the service still has work
pending from a server deployment, it records `ApplicationVerified` and
keeps the earlier confirmation until the wider deployment completes.

The CLI supplies its terminal output functions to `runLocalWith`.
The service saves the request before acknowledging it. For each
attempt it supplies `saveProgress` to `apply` or `applyGeneration`.
The handler records each event against the attempt in PostgreSQL.
In the example, the operator can see that `shop` passed its checks
on `node-a` and the DNS update timed out. The previous generation
remains the last one confirmed for that profile.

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
| A generation prepared for review | Protected store path and the inputs used for the preview | Check for changes before publication. Release the temporary protection once the profile selects the generation. |
| Installed profiles, accounts and service health | Servers inspected through the library | Establish what is running and which checks need repeating. |
| Migration source, destination and restored snapshot | Existing migration and application records on the servers | Establish whether the destination consumed the required backup before retiring the source. |
| Accepted requests, approvals, attempts and confirmed results | Hosted service database | Resume work and answer questions about previous deployments. |

After an interruption the operator can repeat the command. The library
reads the selected generation from the Nix profile and checks the
servers again. If an inspection fails, the command names the server,
reports the error and explains how to check it. Operators can retain
the output in their usual logs. Only the hosted service needs a queue
and a history of deployment attempts.

The CLI no longer saves requests or results in the checkout. It reads
the selection from the Nix profile, replacing `selected.json`. The first
imported, recovered or published generation supplies the comparison
plan previously kept in `initial-plan.json`.

A lock serialises writes within each checkout. Operators coordinate
deployments across independent checkouts themselves. A fresh clone can
use the current reservations and locks without a workstation
`identity.json` or a checkout-specific `.hostenv-provider/installation.json`.

The library allocates accounts from the checkout's root `state.json`.
It checks that this file still contains the reservations from the
selected and newest generations. A missing claim requires
[recovery](provider-plan-generations.md#records-kept-for-recovery).
A [restore](provider-plan-generations.md#restoring-a-previous-generation)
creates a new generation with the earlier configuration and the
current reservations. A [service move](provider-service-handoff.md#records-required-at-the-destination)
copies the existing profile with its original numbering and selection.

## When to switch the profile

During [publication](provider-plan-generations.md#saving-the-plan-and-handling-an-interruption)
Hostenv completes the backup, selects the prepared generation and checks
the resulting profile. The CLI then copies the reservations from that
generation to the checkout, saves the locks and generated files and
stages the changes. The service selects only a revision already confirmed
in Git.

Suppose generation 12 adds UID 10042. After selection the profile protects
the UID, even if the command stops before updating the checkout. Hostenv
reports the missing reservation before allocating another account. The
operator can recover it from the selected generation. This order needs no
separate publication record. Its cost is that a failed file update can
leave generation 12 selected with deployment still to do.

The [interruption tests](provider-core-api-assessment.md#publication-order)
compared both orders. After an interruption the operator should check
local edits before retrying. Different locks alone cannot establish
whether a previous copy was interrupted or an operator restored an earlier
configuration.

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
  succeeds. Deploy just the application in between and verify that its
  health checks cannot clear the outstanding server work.
- **2a.04** Interrupt the worker before and after the profile switch.
  On restart compare the intended generation with the actual selection.
  A request still awaiting its first attempt also prevents removal of
  its servers. Interrupt each caller immediately before activation and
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
