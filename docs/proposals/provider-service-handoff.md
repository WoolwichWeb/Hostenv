# Move the hosted provider service between servers

The hosted provider service can run on a server it manages. Moving
the service means handing over deployments while GitLab continues to
send notifications and operators follow requests at the same public
address. Removing the old service account too soon could interrupt
the move or lose a request that Hostenv has acknowledged.

The [provider service reference](../provider-service-reference.md#move-between-servers)
describes the current procedure.

## Stage 4. Move a running service

An operator can [switch to local deployment](provider-operation.md#returning-to-local-deployment)
to repair a server from a workstation. The CLI uses current
reservations and inspects the fleet. The service keeps its queue and
history. When hosted deployments resume, the worker checks the provider
branch and verifies the effects of the repair before repeating any work.

When the service itself moves, the new server needs that queue and
history. Both servers may be able to deploy, so they must agree which
worker can start work, even after a restart. If ownership is uncertain,
both workers wait.

The service coordinates the transfer of the repository, PostgreSQL
records, credentials and notifications. The [shared libraries](provider-operation.md#share-the-provider-types-and-decisions)
check placement and inspect, copy and verify [generations](provider-plan-generations.md).
The operator can follow the move at the existing public address using
the command line or the web application introduced in stage 3.

### Records required at the destination

The new server needs enough information to continue each request
from the last confirmed result on each target.

| Records to keep | What the destination must be able to do |
| --- | --- |
| Provider repository, branch and transfer receipt | Establish which hosted worker can deploy, including after a lost confirmation. |
| Publishing checkout, including the latest `state.json` and dependency locks | Prepare the next plan with all reserved account names, numeric user IDs (UIDs) and hostnames, including those added since the selected generation. |
| Nix profile, retained generations and saved sources | Preserve the selected generation and evaluate earlier plans with their original entry points and locked inputs. |
| Hosted deployment history, including incomplete attempts and outstanding migrations or retirements | Compare confirmed work with current observations and identify what still needs checking. |
| Prepared generations and their starting inputs | Check that a generation prepared before the transfer can still be published. |
| Unfinished requests, outstanding approvals and evidence of completed work | Preserve each request's scope, account for every accepted notification and avoid repeating completed work. |

Include any older generations and commits these records depend on.
Preserve their identifiers and protect the required store paths from
garbage collection. Check that the destination can read the records
and evaluate the generations before recording the transfer. Stop the
transfer and identify any missing or inconsistent data found by the
[stage 4 checks](#stage-4-acceptance-criteria).

When asked to publish a generation prepared on the old server, the
new worker checks that it can deploy and that the [starting inputs](provider-plan-generations.md#saving-the-plan-and-handling-an-interruption)
still match. The operator chooses the targets for each new request.
A request already in progress keeps its original scope and outstanding
approvals.

## Save the proposed generation and pause deployments

A deployment that changes the service's placement starts the move.
Previewing or saving a plan for review leaves the running service in
place. The old server records both server names, the request, the
proposed generation, its source revision and the current provider
branch revision. It sets a deadline one hour from the start.

If Hostenv needs to push a commit, it prepares the commit and waits
for the new server to be ready before updating the branch. If the
operator has already pushed the change, Hostenv checks that the branch
still points to the reviewed revision. The previous generation stays
selected during preparation.

The old server lets active deployments finish and pauses new ones,
including other moves. It also pauses changes to the managed checkout,
publication of generations and changes to registrations. The pause
survives a restart.

**Projects** and `hostenv status` show which server is
responsible and how far the move has progressed. Read-only branch
checks can continue. If a CLI or web request would change the provider
during the pause, the service explains when to retry it.

The old server continues to accept GitLab notifications. Before copying
the database it waits for any writes in progress to finish. It saves
later notifications separately in the database for forwarding to the
new server. It acknowledges each notification only after saving it.

## Set up the new server

Hostenv creates the service account on the new server and starts the
service with deployments and public webhooks paused. The old server
continues to serve requests.

Over the deployment SSH connection, Hostenv copies the old server's
PostgreSQL database into an empty database on the new server. The
copy includes registrations, webhook settings, waiting deployments,
retries and SSH approvals. Notifications awaiting forwarding and the
record of which server controls deployments stay on the old server.
Hostenv checks that the new service can use the copy before publishing
the plan.

Hostenv copies the publishing checkout with its latest `state.json`
and locks. While the old worker is paused, the service reads the Nix
profile to find the selected link and the store path of each retained
generation. It also collects prepared generations, their starting inputs,
the proposal for the move and any paths referenced by waiting requests.
The old server protects these paths from garbage collection throughout
the transfer.

Hostenv supplies any missing store paths with `nix copy`, either
directly or through a trusted cache. On the new server it uses the
library's [generation repair checks](provider-plan-generations.md#records-kept-for-recovery)
to verify the paths, recreate the numbered links, register garbage
collection roots and restore the selection. Each generation keeps its
number even when an older one is selected. Hostenv checks that each
retained and prepared generation evaluates. If any path is missing or
fails verification, Hostenv identifies it and stops the transfer. A
retry can reuse the paths already verified.

The new server also needs the service's Git and deployment credentials
and the commits used by pending requests. Credentials stay outside the
Nix store. Over SSH the old server sends a one-time credential for the
transfer, the expected revision and generation, and an SSH address
that will still reach it after public DNS changes. Only the new service
account can read the credential file. The old server stores a hash of
the credential.

## Publish the plan and hand over deployments

The new server reports that it is ready once it has verified the
copied records, store paths and proposed generation. The old server
checks the credential, destination, revision and generation. If a
push is needed, it updates the branch only from the recorded base
revision. A competing push requires a fresh review.

The new server confirms the branch points to the expected commit
before asking to take over. Before the deadline the old server records
the transfer and consumes the credential in one database transaction.
If the reply is lost, a retry for the same move returns the recorded
result. Any later push belongs to the new worker. Once the transfer
is recorded the old worker stays paused, even after a restart or
timeout.

The new server can now select the generation for the move. If selection
fails, the new worker stays paused and retries that step. Before resuming
work it [checks the publisher on the branch](provider-operation.md#checking-the-publisher-before-hosted-work)
and [rechecks waiting project deployments](provider-plan-generations.md#retrying-automatic-deployments)
against the new placement. It requests verification of any new or
changed SSH host keys. Each retry stays within its authorised scope
and waits for any outstanding approvals.

## Forward notifications and remove the old account

The old server forwards each saved notification with a unique delivery
ID. The new server saves the ID and queues the deployment in one
transaction. A retry with the same ID returns the acknowledgement
without queuing the work twice. The old server keeps each notification
until it receives that acknowledgement. The move record identifies
the original deployment so that a retry can find the move in progress.

Once the new server can receive webhooks, Hostenv points public DNS to
it and checks that it is serving requests. The old server forwards
notifications that reach it while the DNS change takes effect. It
then stops accepting new webhooks and finishes forwarding any remaining
deliveries. Later requests to the old endpoint receive HTTP 503 so
GitLab reports a temporary failure.

After the new server has confirmed receipt of every saved delivery,
it can remove the old account. A deployment process running independently
of that account can also perform the removal.

## Recover an interrupted move

If preparation times out before a push or transfer starts, check whether
the branch still points to the original revision with the service on the
old server. If so, the old server can cancel the move, revoke the
credential and recheck the publisher before resuming any saved work.
The new server stays paused. The notice should show the servers, the
commit, what failed and how to try the move again. Retrying the move
requires a decision by the administrator.

Before pushing or authorising a transfer of an existing revision, the
old server must record that the operation is starting. This prevents
cancellation while a push or transfer could still succeed. If the
deadline passes and the result is unclear, Hostenv should check the
live branch and the record of which server is responsible. It can
cancel once it confirms that the operation has ended, the branch still
points to the revision that placed the service on the old server and
that server remains responsible.

If the commit reached the branch, check the transfer record. A
completed transfer lets the new server recover the result. While the
transfer is outstanding, both workers stay paused. An administrator
can retry the move against that commit with a renewed credential.

To abandon the move, first confirm that the old server still controls
deployments and revoke the transfer credential. Restore the
service's placement on the provider branch and verify that it agrees
with the running service before resuming. The notice should say which
step finished, which server is responsible and what to check next.

## Stage 4 acceptance criteria

For the [stage assessment](README.md#assessing-a-stage), record the
configured publisher and the observed state of the servers. For a
hosted move, also record which worker may deploy, the selected generation
on each side and the identifiers of waiting requests and approvals.

Stage 4 preserves client requests and the generations they refer to.
[Stage 4a](provider-service-database.md#stage-4a-acceptance-criteria)
covers resuming an interrupted client request for a specific published
generation (4a.12 and 4a.17). It also checks that the database copy
matches the source for every deployment hold and approval (4a.11 and
4a.20). Stage 4 still checks pending SSH approvals during transfer and
before deployment.

| Criterion | Core and operations | provider-cli | provider-service |
| --- | --- | --- | --- |
| 4.01 | Compare observations with the change requested. | Choose hosted deployment. | Reassess work after local deployment. |
| 4.02 | Read the setting from the supplied revision. | Follow the working configuration. | Check the configured branch after restart. |
| 4.03 | Check profiles and preserve reservations. | Complete a repair independently. | Keep later pushes and verify the repair. |
| 4.04 | Check reservations before allocation. | Handle an outage and an explicit switch. | — |
| 4.05 | Identify a service move. | Show progress as a client. | Pause conflicting operations and let active work finish. |
| 4.06 | Verify store paths, plans and inputs. | — | Restore the database and checkout. Verify deployment history and pending SSH approvals. |
| 4.07 | Check current placement. | — | Enforce the deadline and conditions for cancellation. |
| 4.08 | Check the reviewed revision. | — | Recover the transfer receipt and preserve later pushes. |
| 4.09 | Verify selection and reassess the project deployment's scope. | — | Allow only the new worker to retry selection and resume project deployments. |
| 4.10 | — | — | Save and forward each accepted delivery. Queue it once. |
| 4.11 | — | Reconnect using the original request identifier. | Resume both clients and preserve identifiers and results. |
| 4.12 | Recreate the profile, selection and roots. | — | Transfer every retained and prepared generation. |
| 4.13 | Identify missing reservations and migration evidence. | — | Stop the move if a required generation or SSH approval is missing or has changed. |

### Switching publishers

- **4.01** Deploy locally and leave one target with a failed check.
  Connect a service that has already received a notification. Select
  hosted deployment and publish the change. The service checks the
  revision, reservations and fleet, identifies the unfinished target
  and preserves the notification. The operator's personal credentials
  stay on the workstation.
- **4.02** Edit the publisher on the workstation and restart the
  service before pushing. The CLI follows the working configuration
  and reports any disagreement on a hosted request. The worker follows
  the branch. Push the change and restart after the notification was
  saved but before it was processed. Check that the worker reads the
  current revision before acting and accounts for the delivery once.
- **4.03** Start a hosted deployment that succeeds on one server and
  fails on another. Accept a later push for a different project. Switch
  to local deployment, stop the service and finish the repair using the
  CLI without PostgreSQL. Deploy a new change and verify that retired
  UIDs and hostnames remain reserved. Resume hosted deployment and check
  that the worker verifies the repair and preserves the later push.
- **4.04** Make the hosted service unreachable. With `"service"` still
  selected, a command from a fresh clone reports the outage and leaves
  servers unchanged. Set `"local"` with the current reservations and
  deploy from the same clone. Require no hosted approval or transfer.
  Repeat with a missing reservation file. Show how to recover it before
  any new allocation.

### Moves between hosted servers

Use the [two-server handoff tests](../../tests/README.md#vm-tests) with
separate PostgreSQL databases and a local GitLab substitute. Repeat the
move with a commit Hostenv must publish and one already on the branch.

- **4.05** Preview and save a move. Neither starts the transfer. Request
  deployment, then restart the source during preparation. The pause
  survives, status remains available and competing checkout writes,
  publications, registrations and deployments cannot proceed.
- **4.06** Withhold a required store path or fail the database restore.
  The destination cannot take over. Restore the missing data and verify
  the reviewed commit, generation, pending SSH approvals and deployment
  history before transferring control.
- **4.07** Shorten the deadline and send a late request. An expired
  credential cannot start a transfer. Before publication the old server
  can resume only if it still owns deployments and the original placement
  is current. A competing push requires a fresh review.
- **4.08** Interrupt the move after the commit reaches Git but before
  the transfer is recorded. Both servers remain paused. Retry the
  reviewed move with a renewed credential. Lose the confirmation and
  advance the branch. Repeating the same request returns the recorded
  transfer once and preserves the later push.
- **4.09** Simulate a failed profile switch after transfer. Only the new
  owner can retry it. Restart both servers and confirm the old worker
  stays paused. A failed deployment of an earlier project update retries
  against the new placement without moving the service back. Repeat
  with a project publication tied to a specific generation. Verify
  that it uses the original store path, changes only the authorised
  targets and leaves the generation for the move selected.
- **4.10** Send notifications during the database copy and DNS change,
  then lose a forwarding acknowledgement. Every acknowledged delivery
  reaches the destination once. The old account remains until all saved
  deliveries are confirmed. Once the old endpoint stops accepting
  webhooks, requests receive HTTP 503 while it is still running.
- **4.11** Disconnect the CLI and browser during a move. After the public
  address switches, both clients can find the original request, earlier
  deployment results and prepared generations by their identifiers.
  Resume the [subscriptions](provider-operation.md#submit-a-request-and-follow-its-progress)
  on the new server. If it cannot replay every change, it supplies a
  fresh snapshot. **Projects** and `status` agree on the responsible
  server and outstanding work. Reconnection causes no new activation.
  A deliberate return to the previous server requires a new reviewed
  handoff.

### Checking the transferred records

- **4.12** Start with an existing profile that already selects 11
  while retaining 12. Prepare another generation for review. Withhold
  generation 12 at the destination and check that the transfer stops.
  Supply the path, retry and run garbage collection on the destination
  before selecting the generation for the move. Confirm 11 is selected,
  both numbers still identify the original store paths and all retained
  generations evaluate. Repeat with a profile where restoring 11 created
  generation 13. The destination must preserve 13 and its current
  reservations under the same number without repeating the restore. After
  cutover, check the new selection, earlier deployment history and
  prepared generation by their original identifiers. Recheck the
  starting inputs before accepting any earlier preparation.
- **4.13** Withhold the latest `state.json`, a generation needed by a
  pending request and evidence of an unfinished migration in separate
  runs. In another copy, change an SSH approval. The destination
  identifies each discrepancy and the source retains responsibility.
  Supply the correct information and retry. The worker must still
  obtain any outstanding SSH approval before applying the change.
