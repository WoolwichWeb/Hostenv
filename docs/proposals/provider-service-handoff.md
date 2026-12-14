# Move the Hostenv provider service between servers

For instructions on moving a running service, see the
[provider service reference](../provider-service-reference.md#move-between-servers).

The hosted provider service runs deployments requested from the command
line, the web interface or GitLab. It saves requests in PostgreSQL. A
worker prepares a deployment plan, saves the plan and its inputs as a
[generation](provider-plan-generations.md) and applies it to the servers.

The provider service can run on a server it manages. If a deployment
moves it to another server, removing the original service account too
soon can interrupt the move. The service should set up the new server
first, hand over deployments, then remove the old account. GitLab and
CLI clients should keep using the same public address. Every request
Hostenv acknowledges must survive the move.

The [rules for transferring responsibility](provider-operation.md#transfer-responsibility)
also apply to a workstation taking over from the service or handing
control to it. The steps below describe a move between two hosted
installations, where incoming GitLab notifications and the public
address must follow the service.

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
responsible and the stage of the move. An operator can still check the
provider branch without changing the checkout. If a CLI or web request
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
should return the recorded result. Once the old server has handed
over deployments, it should stay paused even after a restart or
timeout.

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

## Tests

Test the move with two NixOS virtual machines, each with its own
PostgreSQL database. Use a local GitLab substitute for the repository
and send webhooks to both servers during deployment. Check that the
new server uses the reviewed commit, that waiting SSH approvals
survive, and that every acknowledged delivery arrives. Repeat a
forwarded request after a lost confirmation and check that it is
queued once. The old account should remain available until the new
server has confirmed the last forwarded notification.

Use a short deadline to test an expired move and a late request.
Also test a competing push to the provider branch, an interruption
after the move commit reaches Git and a restart on either server.
The old server should resume only while it still owns deployments and
the old plan is live. The new server should wait for a confirmed
transfer. A restart must never leave both servers running deployments.

Start a deployment from a workstation, interrupt the connection and
query the same request after the move. Check that a manual repository
refresh cannot advance the checkout during the pause. Test a missing
store path before transfer and a failed generation selection afterwards.
Verify that the recorded owner alone can complete recovery and that the
destination can still show an earlier deployment result and a saved
proposal by their original identifiers.
