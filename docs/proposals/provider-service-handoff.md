# Transfer Hostenv deployments between installations

For instructions on moving a running service, see the
[provider service reference](../provider-service-reference.md#move-between-servers).

An operator can run deployments from a workstation or through the
hosted provider service. The service saves requests from the command
line, the web interface and GitLab in PostgreSQL. Its worker calls the
shared provider library to prepare a plan, save it with its inputs as a
[generation](provider-plan-generations.md) and apply it to the servers.

The provider service can run on a server it manages. If a deployment
moves it to another server, removing the original service account too
soon can interrupt the move. The service should set up the new server
first, hand over deployments, then remove the old account. GitLab and
CLI clients should keep using the same public address. Every request
Hostenv acknowledges must survive the move.

## Stage 4. Transfer deployment control

Once [stage 3](provider-operation.md#stage-3-acceptance-criteria) supports
both local and hosted operation, an operator can move responsibility for
deployments between installations. At most one installation may publish
or deploy. If an interruption leaves ownership uncertain, both wait until
they can establish which installation controls the provider.

The [transfer procedure](provider-operation.md#transfer-responsibility)
applies to workstations, automation runners and hosted installations.
The library, `hostenv-provider-core`, checks authority, determines which
records the destination needs and verifies them before the source hands
over control. Each installation supplies the storage and means of copying
those records. The hosted service also handles its database, credentials
and incoming GitLab notifications.

### Records required at the destination

Pause new publications and deployments and keep that pause across
restarts. Let active operations finish before copying their results.
Every destination needs enough information to continue from the last
confirmed result on each server.

| Records to keep | What the destination must be able to do |
| --- | --- |
| Provider identity, ownership and transfer records | Establish which installation may publish and deploy, including after a lost confirmation. |
| Selected generation, provider source, dependency locks and latest reservations | Evaluate the accepted plan and avoid reusing reserved account names, numeric user IDs (UIDs) or hostnames, including retired ones. |
| Last confirmed results for each server and profile, later incomplete attempts and outstanding migrations or retirements | Identify what is running, what needs verification and which changes still need applying. |
| Unfinished requests, pending reviews, outstanding approvals and evidence of completed work | Preserve the original scope and reviewed inputs, account for each accepted notification and avoid repeating completed work. |

Include any older generation, commit or saved proposal that these
records depend on. Preserve the identifiers used to find them. Check
that the destination can read the records and evaluate the required
store paths before recording the transfer. If a required record is
missing or inconsistent, identify it and stop the transfer. Recheck the
destination's authority and the inputs of any saved review when applying
it. A change of owner grants no outstanding approval.

A hosted destination also receives the full retained generation and
deployment history. Preserve any requests it has already accepted.
For a move between hosted servers, the [database transfer](#set-up-the-new-server)
and [notification forwarding](#forward-notifications-and-remove-the-old-account)
keep the service available at its existing address.

### Returning to local operation

When the destination is a workstation or a local automation runner,
Hostenv can leave behind older generations, superseded attempts, expired
reviews, logs and completed webhook deliveries once the provider no
longer needs them. For example, keep generation 11 if Hostenv needs it
to check an incomplete deployment on one server, even if generation 12
is selected. The full contents of a completed notification can stay
behind if the CLI can still recognise which targets received the change.

If the transfer would omit history, show what will be unavailable locally
and the effect on inspection and rollback. Let the operator continue or
cancel while the source still controls the provider. Cancellation leaves
the source's records intact. The operator can accept gaps in older
history only after Hostenv verifies all the required records.

When leaving a hosted service, stop automatic deployments and close
notification intake before the final copy. Account for every notification
already acknowledged, including any that arrived during preparation.
After transfer, the CLI must show outstanding work and allow the operator
to complete it with their own credentials, without PostgreSQL, a public
webhook or a running service. The former owner remains unable to deploy
after a restart.

### Moving between hosted servers

The following steps cover moving the running service, including its
database and public address. [Stage 5](provider-service-setup.md#stage-5-acceptance-criteria)
adds automatic registration and resumption during initial setup.

## Save the proposed generation and pause deployments

Start the move when a deployment requests the change of server. A
preview or a plan saved for review leaves the running service alone.
Record the generation, its source revision and the current provider
branch revision. If Hostenv needs to publish the change, prepare the
Git commit and leave the branch at its previous revision until the
destination is ready. If an operator has already pushed the change,
verify that the branch still points to the reviewed revision. Keep the
previous generation selected while preparing the move. Only one move
should run at a time.

The old server should record both server names, the request that started
the move and a deadline one hour from the start. Finish any other active
deployment and pause new deployments, changes to the managed checkout,
publication of generations and changes to registrations. Keep this pause
across restarts.

On **Projects** and in `hostenv-provider status`, show which server is
responsible and the stage of the move. Any available read-only branch
checks can continue without changing the checkout. If a CLI or web request
would change the provider during the pause, explain when to retry it.
A workstation must keep directing requests to the hosted service.

The old server should continue accepting GitLab notifications. Before
copying the database, it should wait for any requests that are already
saving to finish. It should save later notifications separately so it
can forward them to the new server. Hostenv should acknowledge a
notification only after saving it to the database.

## Set up the new server

Hostenv should create the service account on the new server and start
the service with deployments and public webhooks paused there. The
old server should stay available while Hostenv prepares and checks
the new one.

Over the deployment SSH connection, Hostenv should copy the old
server's PostgreSQL database into an empty database on the new server.
The copy should include registrations, webhook settings and waiting
deployments, including retries and SSH approvals. Notifications saved
separately during the move and the record of which server is
responsible for deployments should stay on the old server. Before
publishing the plan, Hostenv should check that the new service can use
the copied database.

Transfer the publishing checkout, latest reservations, dependency locks,
retained generations and proposals, including the generation for the
move. Preserve the identifiers used by CLI clients and the results
recorded for each target. Copy the required Nix store paths and protect
them from garbage collection on the destination. A Git clone alone can
omit inputs such as local changes saved in a generation.

The new server also needs the service's Git and deployment credentials
and the commits used by pending requests. Keep credentials outside the
Nix store. Send a one-time credential for the transfer over SSH, together
with the expected revision, generation and an SSH address for the old
server that will still work after public DNS changes. Only the new
service account should be able to read the file containing the
credential. The old server should store a hash of it.

## Publish the plan and hand over deployments

Once the new server has verified the copied records, store paths and
proposed generation, it should report that it is ready. The old server
checks the credential, destination, revision and generation. If a push
is needed, it updates the branch only from the recorded base revision.
If someone else has advanced the branch, stop for a fresh review.

The new server should confirm that the branch points to the expected
commit before asking to take over. The old server has until the deadline
to record the transfer and consume the credential in one database
transaction. If the confirmation is lost, a retry for that same move
should return the recorded result even if the branch has since advanced.
Keep the later push for the new owner. Once the old server has handed
over deployments, it should stay paused even after a restart or timeout.

After confirming ownership, the new server should select the generation
for the move and resume processing only when that selection succeeds.
If selection fails, the new owner stays paused and retries that step.
The old server cannot resume deployments. The new owner should
[recheck waiting deployments](provider-plan-generations.md#retrying-automatic-deployments)
against the new placement and request verification of any new or changed
SSH host keys. Preserve the scope of each request and keep work awaiting
an exact review separate from automatic retries.

## Forward notifications and remove the old account

The old server should send its saved notifications to the new one
with a unique ID for each delivery. The new server should save the
ID and queue the deployment in one transaction so a retry cannot
queue the same delivery twice. The old server should keep each
notification until the new one confirms it was saved. The move record
should also identify the deployment that started the move so it
cannot start it again.

Once the new server can receive webhooks, Hostenv should point public
DNS to it and check that it is serving requests. Some requests can
still reach the old server while DNS changes take effect. The old
server should forward those, stop accepting new webhooks and finish
forwarding any requests it already accepted. Later requests to the old
server should receive HTTP 503 so GitLab reports a temporary failure.
The old account can then be removed by the new server or by a deployment
process running independently of the old account.

## Recover an interrupted move

If preparation times out before a push or transfer starts, check whether
the branch still points to the original revision with the service on the
old server. If so, the old server can cancel the move, revoke the
credential and resume deployments with the notifications it saved.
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

If the commit reached the branch and the transfer was recorded, the
new server can recover that result. If the commit reached the branch
and the transfer is still outstanding, both servers should stay
paused. An administrator can retry the move against that commit with
a renewed credential. To abandon the move, first confirm the old server
still owns deployments and revoke the transfer credential. Restore the
service's placement on the provider branch and verify that it agrees
with the running service before resuming. The notice should say which
step finished, which server is responsible and what to check next.

## Stage 4 acceptance criteria

For the [stage assessment](README.md#assessing-a-stage), record the
owner and selected generation on each side before and after the move.
Trace request identifiers through the transfer, including retries and
any work still awaiting approval.

### Transfers involving a workstation

- **4.01** Deploy locally, save a review and leave one target with a
  failed verification. Authorise a transfer to a hosted service that
  has already received a notification. The destination retains both
  histories, the failure, the saved review and the latest reservations.
  Find the review by its original identifier and recheck its scope and
  inputs before acceptance. The operator's personal credentials stay
  on the workstation.
- **4.02** Restart both installations before recording the transfer,
  then repeat after recording it but before confirmation. While ownership
  is uncertain neither side deploys. A retry recovers the recorded
  outcome. Once confirmed, the CLI follows the new owner and the former
  installation cannot publish independently.
- **4.03** Return control to a workstation after a deployment succeeded
  on one server but failed on another. Have the service acknowledge a
  later push for a different project before intake closes. Omit unneeded
  history, stop the service and run the CLI without PostgreSQL. `status`
  shows the confirmed and unfinished targets and the later push. Finish
  the outstanding work once without repeating the successful activation.
  Deploy a new change and verify that retired UIDs and hostnames stay
  reserved. Repeat between two local machines with a pending change.
- **4.04** Disconnect the owner and start from a fresh clone. Neither
  the outage nor the clone permits takeover. Exercise the
  [recovery procedure](provider-operation.md#transfer-responsibility)
  with the old owner prevented from resuming. Missing reservations or
  unresolved server results require review before a replacement can act.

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
- **4.09** Fail generation selection after transfer. The new owner alone
  can retry selection. Restart both servers and confirm the old worker
  stays paused. A failed deployment of an earlier project update retries
  against the new placement without moving the service back. An exact
  review stays bound to its saved generation.
- **4.10** Send notifications during the database copy and DNS change,
  then lose a forwarding acknowledgement. Every acknowledged delivery
  reaches the destination once. The old account remains until all saved
  deliveries are confirmed. Requests arriving after intake closes receive
  HTTP 503 while the old endpoint is still serving.
- **4.11** Disconnect a CLI client during the move. After the public
  address switches, the client can find the original request, earlier
  deployment results and retained proposals by their identifiers. A
  deliberate return to the previous server requires a new reviewed
  handoff.

### Checking the transferred records

- **4.12** Offer a local transfer that omits an unused generation and
  old logs. The operator sees which rollback and inspection options
  would be lost. Cancel and verify that the source retains control,
  history and waiting work. Repeat and accept the omission. The CLI
  can deploy as in 4.03. Repeat between hosted servers and verify that
  the full retained history survives, including the older generation.
- **4.13** Withhold the latest reservations, a generation needed by a
  pending review and an unfinished migration record in separate runs.
  Try a local and a hosted destination. Each identifies the missing
  record and refuses the transfer. Supply the missing record, repeat
  the checks and confirm that the destination still requires the
  outstanding approval before applying the reviewed change.
