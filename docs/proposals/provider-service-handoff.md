# Move the Hostenv provider service between servers

For instructions on moving a running service, see the
[provider service reference](../provider-service-reference.md#move-between-servers).

The provider service deploys projects when GitLab tells it about pushes.
It saves those notifications in PostgreSQL. A separate process reads
them, publishes updated deployment plans to the provider's Git
repository and deploys the changes.

The provider service can run on a server it manages. If a deployment
moves it to another server, removing the original service account too
soon can interrupt the move. The service should set up the new server
first, hand over deployments, then remove the old account. GitLab
should keep using the same public address. A short interruption is
acceptable provided every notification Hostenv acknowledges survives.

## Save the plan and pause deployments

When a reviewed plan moves the service, Hostenv should save the plan
as a Git commit and record the revision it was based on. Both servers
need access to the saved commit. The provider branch should stay on the
previous revision until the new server is ready. Only one move should
run at a time.

The old server should record the names of both servers, the commit for
the move and a deadline one hour from the start. It should finish any
deployment in progress and pause further deployments and changes to
registrations. A restart should leave these operations paused.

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

The new server needs the service's Git and deployment credentials
and any Git commits referred to by waiting deployments, including the
commit that moves the service. Hostenv should send the credential for
the move in a file over SSH that only the new service account can
read. The file should also include the expected commit and an SSH
address for the old server that still works after public DNS changes.
The old server should store a hash of the credential.

## Publish the plan and hand over deployments

Once the new server has restored its database and checked out the
commit, it should report that it is ready. The old server checks the
credential and makes sure the commit and server match the move it has
recorded. It pushes the commit only if the branch still points to the
revision used to prepare it. If someone has pushed another change,
the administrator must review the move against the new revision.

The new server should confirm that the commit reached the branch
before asking to take over. Before the deadline, the old server should
record the transfer and consume the credential in one database
transaction. If the confirmation is lost, a retry for that same move
should return the recorded result. Once the old server has handed
over deployments, it should stay paused even after a restart or
timeout.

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
server should receive HTTP 503 so GitLab reports a temporary failure. The old
account can then be removed by the new server or by a deployment
process running independently of the old account.

## Recover an interrupted move

If the deadline passes before publication starts, the old server can
cancel the move, revoke its credential and resume deployments with all
the notifications it saved. The new server stays paused. The notice
should show the servers, the commit, what failed and how to try the
move again. Retrying should be a deliberate action by the administrator.

The old server must record that it is about to publish before pushing
the commit, so it cannot cancel while a push might still succeed. If
the deadline passes and the result is unclear, Hostenv should check
the live branch and the record of which server is responsible. It can
cancel once it confirms that the push has ended, the branch still
points to the old revision and the old server remains responsible.

If the commit reached the branch and the transfer was recorded, the
new server can recover that result. If the commit reached the branch
and the transfer is still outstanding, both servers should stay
paused. An administrator can retry the move against that commit with
a renewed credential or publish a plan that puts the service back on
the old server. The notice should say which step finished, which
server is responsible and what to check next.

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
