# Stage 3a. Move provider administration into a separate web application

**Stage 3a is complete.** The [assessment](provider-stage-3a-assessment.md)
records the results and the checks that will run in stage 5.

Hostenv helps a hosting provider run applications on a group of servers.
The provider describes the servers and the projects they host in a Git
repository. Each project can have several environments, such as a test
site and a public website.

An operator can deploy changes from a workstation or ask the hosted
provider service to do the work. The service also has a web interface
where operators can manage access to projects and servers and follow
deployments.

Suppose an operator uses the command line to ask the service to deploy
to two servers, `node-a` and `node-b`. They open **Deployments** in a
browser and see that `node-a` has passed its checks. Their connection
drops while Hostenv is checking `node-b`. They should still be able to
read the results for `node-a`. When the connection returns, the page
should pick up where it left off and show the result for `node-b`.

## What will change

Stage 3 introduced a separate page for preparing and deploying a
generation. The older administration pages still fetched a complete
copy of the server list every few seconds to keep its results current.

Stage 3a brings these tasks together in [hostenv-ui](../../packages/provider/ui/),
a web application in this repository. Providers can build and distribute
it independently of the service. It keeps a local copy of projects,
servers, deployments and their latest reported status. When the service
sends a change, the application can update every view that uses it
while leaving the operator's work in place.

The application will use Miso, a Haskell framework for interactive web
pages. Compiling Haskell to WebAssembly lets the browser run the same
code as the command-line interface (CLI) to interpret Hostenv's replies.

The hosted interface will be a progressive web application (PWA).
Operators can use it in a browser tab or install it on a computer or
phone. Either way, once the browser has saved the application, it can
open Hostenv again without downloading the same files on every visit.

## Sharing the work with the command line

[Stage 3](provider-operation.md#how-clients-communicate-with-hostenv)
introduces the first working version of `hostenv-ui` and the protocol
both clients use to talk to the service. By the start of stage 3a an
operator can prepare a deployment plan in the browser, deploy it from
the command line and follow the result in both places.

The plan says which revision of each environment to install and where.
Hostenv can save the plan, configuration and exact dependency versions
together as a *generation*. An operator can deploy the same generation
to one server today and another tomorrow. Each deployment has its own
request identifier, permissions and result.

### Where deployments run

The *publisher* is the workstation or service responsible for preparing
plans and carrying out deployments. The provider chooses it with
`provider.deployment.publisher`, which defaults to `"local"`. To open a
private browser session on a workstation, the operator runs
`hostenv serve` from the directory containing the provider's
`flake.nix` and follows the link printed in the terminal.

| How the operator opens the interface | How Hostenv handles a deployment |
| --- | --- |
| Run `serve` with `"local"` selected | A temporary service uses the same files, checkout lock, saved generations and deployment access as the local CLI. |
| Run `serve` with `"service"` selected | The temporary service submits the request to the hosted service on the operator's behalf. |
| Sign in to the hosted service directly | The service checks the operator's permissions and queues the request for its deployment worker. |

The worker is the part of the hosted service that runs queued
deployments. For each request it checks that the provider's Git branch
still selects `"service"` before starting work. With `"local"` selected
on that branch, the service keeps deployments on hold and continues
to show their status.

Each view identifies the provider and publisher. A local session shows
the checkout in use. A hosted session shows the service address, branch
and revision. A connection failure leaves the choice of publisher in
the operator's hands. They can reconnect or [switch to local deployment](provider-operation.md#returning-to-local-deployment)
to repair the service.

## Opening the application

The hosted service supplies a web app manifest over HTTPS. The manifest
gives the browser the application's name, icons and starting address
so an operator can install Hostenv and open it in its own window.

On the first visit the browser downloads the application. A small
script called a *service worker* saves the files needed to open it
again. These include the initial HTML page, the compiled WebAssembly
module, JavaScript, styles, fonts and icons. The HTML is the same for
everyone.

The manifest and service worker both use the provider's configured
web path (`uiBasePath`, usually `/ui`). Hostenv also handles sign-in,
sign-out and GitLab redirects under that path. The service worker
passes these requests to the service and saves only the files listed
in the release.

The next time the operator opens Hostenv, the service worker can load
those files straight from the browser's cache, even during a connection
failure. This works in a tab as well as in the installed application.
If the browser cannot save the files, the operator can still use
Hostenv online.

The temporary interface opened by `hostenv serve` uses the
same Miso build in an ordinary browser tab. Its address belongs to a
private session. The temporary service omits the manifest and the
application skips service worker registration.

## Returning to a provider

The browser stores summaries in IndexedDB, its local database. For a
hosted provider, the application keeps a separate copy for each service,
provider repository, branch and signed-in account. For a local provider,
it uses the checkout and private session identified by `serve`. When
the operator switches publisher, the application switches to the
corresponding records.

At sign-in the hosted service tells the application which account is
active and when the session expires. The temporary service identifies
the private session when the operator opens it. If the application
cannot establish the current session, it keeps the saved results
hidden and asks the operator to reconnect, sign in or reopen the
private session.

The application reads the saved results while connecting to the
service. As soon as they are available, the operator can browse them
and see when they were saved. A progress message explains that Hostenv
is checking for changes. If the service replies first, the application
discards the older results when they arrive.

On a first visit there may be nothing to display yet. The page shows
that it is loading the provider. If the connection fails, it names the
service and offers to reconnect. Only a successful reply can establish
that a provider has no projects or a queue is empty.

The time of the last connection and the time of an individual check
can differ. For example, the service may be online while GitLab is
unavailable. In that case **Projects** shows the failed branch check
alongside the time and revision of the last successful one.

### Keeping a review open

When Hostenv connects to a server over SSH, it recognises the server
by its host key. To approve a new key, the operator compares its
fingerprint with the one shown in the server's own console.

Suppose the operator filters the server list and opens the comparison
for `node-b`. A result for `node-a` updates its row and the summary on
**Projects**. The filter, keyboard focus and comparison for `node-b`
stay in place.

If the key for `node-b` changes during the comparison, the page shows
the old and new fingerprints and asks the operator to check the new
one. The service refuses an approval based on the earlier comparison.
It also checks for changes to the revision, targets or permissions
when an operator submits a deployment review.

While disconnected, the operator can inspect saved information until
the session expires. The page shows when it last heard from the service.
Actions that change the provider become available again after Hostenv
checks the current session and refreshes the relevant records. The
operator can then finish the review. Reconnecting never submits a
decision.

### Signing out and switching accounts

The application saves the summaries, the position of the last update
and the identifiers of outstanding requests. It keeps credentials,
session tokens, approval forms and command output out of IndexedDB.
The operator can request details such as command output while connected.

Signing out closes the connection and clears that account's copy
from memory and IndexedDB in every tab and window that shares the
same browser storage.
The cached application files can stay in place for the next sign-in.
If the session expires, the application hides the data and offers
sign-in. A different account starts with its own view. When access is
withdrawn, the service stops sending the affected data and the
application removes it as soon as it learns of the change. A late
reply from an earlier session cannot restore it.

## Receiving changes over a WebSocket

The browser keeps one WebSocket connection open as the operator moves
between pages. The hosted CLI uses the same address, for example
`wss://provider.example.org/api/v1`. The `v1` identifies the version of
the protocol. Requests, replies and updates travel as JSON messages.
Each reply carries the identifier of the request that prompted it.

Both clients and the service use the `Hostenv.Provider.Protocol.V1`
modules in `hostenv-provider-core` to read and write these messages.
The core library also contains pure functions the clients can share,
such as working out which checks are outstanding from a sequence of
deployment results. The CLI and service use a second library,
`hostenv-provider-operations`, to read files, run Git and Nix and
connect to servers over SSH. This keeps the browser build independent
of those tools.

### Saving a consistent view

On the first connection the application asks the service to send
updates for the current provider. This subscription begins with a
*snapshot* of the projects, servers and deployment summaries the
operator may see. The snapshot includes a *cursor* marking the last
change it contains.

The service includes a change made during the initial load either in
the snapshot or in the updates that follow it. It sends additions,
changes and removals in order. For example, removing a project takes
it off the active list while its earlier deployments remain in the
history.

Each batch of changes identifies the cursor it follows and the new
cursor it provides. The browser applies the batch to the matching
copy and saves the changed records and new cursor together in one
IndexedDB transaction. If the browser closes during the write, it
can resume from the last complete copy. It ignores a batch it has
already applied.

If the browser cannot open or write to IndexedDB, the application
continues in memory and explains that it cannot save the latest
results on this device. The next visit starts from the last complete
copy or requests a new snapshot.

The browser may also clear stored files or data to free space. If the
application files are missing, the browser fetches them on the next
online visit. If the saved results or their cursor are missing, Hostenv
requests a fresh snapshot. The operator can find deployments already
accepted by the hosted service in **Deployments**.

### Resuming after an interruption

After a disconnection the application tries to reconnect automatically,
waiting longer between attempts while the service is unavailable. When
it reconnects, it sends the cursor for the copy it has. The service
checks the session and sends the changes since that point before
continuing with live updates.

If the history has expired or the operator's access has changed, the
service sends a fresh snapshot. The browser also requests one if it
detects a gap between updates. Replacing the old copy removes entries
that have disappeared from the new snapshot.

The provider cursor covers changes such as a new project or a failed
server sign-in, which can happen between deployments. A deployment
has its own sequence of events. The hosted service [records each step](../../packages/provider/service/Hostenv/Provider/Publication.hs)
in PostgreSQL. To resume following one deployment, the client supplies
its request identifier and the sequence number of the last event it
received.

In the two-server example, suppose `node-b` activated the new
configuration but failed its health check. On reconnection the browser
and CLI show that `node-a` succeeded and which check failed on `node-b`.
The operator can see both the revision running on `node-b` and the
earlier one that last passed all its checks. Reconnecting leaves both
servers untouched.

### Recovering a lost reply

The connection can also fail between submitting a change and receiving
confirmation. The client chooses an identifier before sending the
request. It can then ask the hosted service whether it accepted that
request, even if the reply was lost. Until the service can answer, the
operator sees that the outcome is unknown.

If the service accepted the request, the client follows it to completion.
If the service confirms that it has no such request, the operator can
submit it again with the same identifier. The service recognises a
repeated submission even if the original arrives late. It rejects a
different change sent with that identifier.

When the operator retries unfinished work, Hostenv checks which steps
the original request still requires and permits. Deploying the same
generation to another server requires a separate request and permission
to deploy to that server.

Local deployments can also stop part-way through. When the operator
runs `hostenv serve` again, Hostenv checks the generation
selected in the checkout and inspects the software installed on each
server. If a server is unreachable, its current state remains unknown
and the page labels any saved result with its date.

## Replacing the existing pages

At first sign-in the administrator checks the GitLab account, the
configured provider repository and its branch. After connecting the
repository they can review which private repositories Hostenv needs
to read. Some providers also need to [move their dependency records
to Tack](../provider-service-reference.md#migrate-in-the-provider-service),
the tool Hostenv uses to keep track of project revisions. The new
interface will let the administrator inspect the proposed changes,
publish them and continue setting up server access.

After setup, **Projects** is the starting point. Each task keeps the
[existing review and recovery steps](provider-service-usability.md#usability-requirements).
Operators can open a problem directly, see the consequences of the
proposed action and return without making a change.

| Destination | What the operator can do |
| --- | --- |
| **Projects** | Add a project, see whether Hostenv can read it and whether it receives automatic updates, and check the server configuration on the provider branch. |
| **Deployments** | Follow waiting and active requests, inspect previous results, see what a retry covers and review the effect of changing automatic deployments. |
| **Servers** | See which servers list Hostenv's deployment key in their settings and which accept connections now. Set up access, verify each server's identity and review changed keys. |
| **Repository access** | See which GitLab account grants access to each repository, review a single use or all uses, withdraw permission and renew access. |

The hosted service continues to handle GitLab sign-in, access to
repositories and notifications about new commits. The temporary
interface offers the tasks available for the chosen publisher. A local
deployment can proceed without a GitLab account or a hosted queue.

### Releasing the application

The web application and the service can ship separately as long as
they agree on the messages they exchange. The changeover will proceed
in three steps.

1. **Connect the existing tasks to the shared protocol.** Separate the
   service's permission checks and operations from the code that renders
   HTML. Exercise each request through the new interface and compare
   the saved result with the current behaviour.
2. **Move the pages one task at a time.** Start with the four overviews.
   Connect them to the same saved results and live updates, then move
   the reviews, setup and recovery forms.
   Preserve links to individual tasks, browser history, sign-in
   redirects and the configured web path.
   Use the same application for hosted and temporary sessions.
3. **Switch the packaged interface.** Build the web application as a
   separate package. Let providers select a compatible build or use
   the one supplied with Hostenv. Serve its files from the provider's existing address. Update the
   [quickstart](../provider-service-quickstart.md) and
   [reference](../provider-service-reference.md). Retire the superseded
   HTML handlers and refresh scripts once the replacement passes the
   browser and service checks.

### Updating an installed application or an open tab

The release build optimises the WebAssembly module and includes a
hash of its contents in the filename. The hosted service compresses
the module for download. When the module changes, the browser downloads
the new version in full. A change to a stylesheet or the provider
service alone leaves the filename unchanged, so the browser can reuse
the module it already has.

Hostenv checks for a new release in the background when the operator
opens the application or returns to an open tab. The service worker
downloads any changed files while the operator continues working. If
the download stops part-way through, the current release remains
available.

Once the new release is ready, Hostenv offers **Restart now** and
**Later**. An operator comparing a server key can finish the review
before restarting. If a review is still open in another tab, Hostenv
identifies it and waits for the operator to finish or cancel it.
After restarting, Hostenv resumes subscriptions and follows outstanding
requests using their original identifiers.

A new release must still understand messages from earlier releases
using the same protocol version. An incompatible change gets a new
version. If an open tab uses a version the service has stopped
supporting, the page shows the identifiers of outstanding requests
and checks for a compatible release. If none is available, the page
names the versions each side supports so the provider can select a
compatible build.

To restore an earlier interface, the provider can select the previous
compatible revision of `hostenv-ui` in the Nix package and redeploy
the web files. The browser picks up that release through the same
update process. If the earlier build cannot read the saved browser
data, it requests a new snapshot. The deployment worker, pending
approvals and deployment history stay with the service.

[Stage 4](provider-service-handoff.md#stage-4-acceptance-criteria) can
proceed alongside this work. It uses the progress view from stage 3 to
follow a move between servers. [Stage 5](provider-service-setup.md#stage-5-acceptance-criteria)
then brings the new pages and the handover checks together so that an
administrator can finish setting up automatic deployments.

## Stage 3a acceptance criteria

Use a provider with two projects and two servers. Test with an
administrator and an account without administrative access. Open the
packaged application on the hosted service and through
`hostenv serve`. Compare the browser's results with the
command line, the service's records and the software installed on
each server.

| Criterion | hostenv-ui | Provider service and shared libraries |
| --- | --- | --- |
| 3a.01 | Build and release the browser application independently. | Serve a compatible build in both modes. |
| 3a.02 | Display the saved view while connecting. | Return a consistent first snapshot. |
| 3a.03 | Apply changes and save the cursor. | Include every change since the snapshot. |
| 3a.04 | Recover from a lost connection or local write. | Replay missing changes or replace the snapshot. |
| 3a.05 | Keep each account's data separate. | Check permissions throughout a subscription. |
| 3a.06 | Follow a deployment across interruptions. | Recover accepted work by identifier. |
| 3a.07 | Preserve open reviews and explain changed inputs. | Check the exact decision before acting. |
| 3a.08 | Complete existing administration tasks. | Preserve their effects and recovery procedures. |
| 3a.09 | Handle an upgrade or return to an earlier build. | Retain requests and reject incompatible messages. |
| 3a.10 | Offer installation on desktop and mobile. | Serve the manifest and application at the configured hosted address. |
| 3a.11 | Open a saved view without downloading the application again. | Serve compressed files and reuse unchanged file names. |
| 3a.12 | Limit offline access to the current session. | Supply its expiry time and check access on reconnection. |
| 3a.13 | Download updates while the operator works. | Publish complete releases that the browser can switch between. |
| 3a.14 | Recover when the browser clears files or data. | Supply the missing files, current records and deployment history. |

- **3a.01** Build the application with the core library from this repository.
  Repeat in an isolated checkout with a pinned copy of core, then
  select the resulting web files independently of the service. Trace its dependencies and the
  paths taken by a local and a hosted deployment. Repeat the
  [stage 3 browser checks](provider-operation.md#stage-3-acceptance-criteria)
  for 3.06, 3.09, 3.11 and 3.12 with the packaged interface.
- **3a.02** Visit with empty storage, then reopen with a saved copy.
  Hold the service response until the operator can inspect the saved
  projects, servers and deployments. Check the times and connection
  state. Reverse the order of the replies and confirm that older data
  cannot replace current results.
- **3a.03** Open **Projects** and **Servers** in separate tabs. Add a
  project during the initial load. Change a server's sign-in result
  without deploying, then remove the project. Compare both pages and
  the saved copy with a fresh snapshot. Repeat an update and check
  that the operator sees it once.
- **3a.04** Interrupt a write, reconnect after several changes and
  repeat with an expired cursor, a missing update and unavailable
  storage. Verify that the application recovers the current view and
  can continue in memory. Restart a temporary local service and check
  that the results reflect the installed profiles.
- **3a.05** Inspect the saved records. Sign out in another tab, switch
  accounts, change provider and withdraw access during a subscription.
  Deliver a late reply from the previous session. Only authorised data
  remains visible or available for reuse.
- **3a.06** Lose the acknowledgement for a deployment, then restart the
  web service while the worker continues. Fail verification on the
  second server. Both clients recover the original request and show
  each outcome. Count activations to confirm that reconnecting caused
  no extra deployment.
- **3a.07** Use the keyboard to compare a server's fingerprint. Update
  another server and check focus, selections and announcements. Change
  the key under review, then try to submit the earlier comparison.
  Repeat with a changed revision and a withdrawn permission. The service
  refuses each outdated approval and explains what needs review.
- **3a.08** Automate the [administration scenarios](provider-service-usability.md#acceptance-tests)
  and [deployment access tests](../../tests/README.md#deployment-access)
  in the browser.
  Include initial connection, migration, project registration, failed
  publication and recovery. Exercise saved links, Back and reload.
  Compare the actual permissions, keys, registrations and queue before
  and after each action, including cancellation. The
  [unaided administrator exercise](provider-service-setup.md#usability-acceptance-tests)
  is part of 5.11.
- **3a.09** Change the UI build while a deployment is running, then
  restore the previous compatible build. Try an unsupported protocol
  version and an older cache format. Confirm that an incompatible
  client explains how to recover, the browser can rebuild its copy
  and the original request remains available.
- **3a.10** Install the hosted application in a supported desktop
  browser and launch it in its own window. Repeat with a different
  `uiBasePath`. In mobile emulation, check the manifest, follow a saved
  link and confirm that sign-in returns to the correct provider.
  Open the same build through `hostenv serve` and confirm that the
  private session works without a manifest or service worker.
  [Criterion 5.12](provider-service-setup.md#stage-5-acceptance-criteria)
  covers installation and launch on a phone.
- **3a.11** Record how many bytes the browser downloads for the
  application and how long it takes to open Hostenv and inspect a
  project. Compare the first visit with a return visit on the same
  device and connection. Repeat after upgrading only the service.
  With a known session, delay the provider updates. Both the tab and
  the installed application must show the saved project before the
  updates arrive, without downloading the application files again.
- **3a.12** Disconnect during a deployment. Read the saved results,
  check their dates and confirm that changes are disabled. Let the
  session expire while offline. The results must disappear. Close
  and reopen Hostenv while still offline. The application must open
  and keep the results hidden until the operator signs in again.
  Check that the service worker's cache contains only release files.
- **3a.13** Follow a deployment in one tab and review a server key
  in another. Publish a change to a stylesheet and return to the
  deployment tab. Interrupt the download, then let it finish. Check
  that the browser reuses the WebAssembly module. Choose **Later**,
  then try **Restart now**. Both choices must leave the review intact.
  Finish the review, restart and check that Hostenv resumes following
  the same deployment without repeating an action.
- **3a.14** Clear the cached application files and reopen Hostenv
  online. Find an earlier deployment, compare its result with the
  service's records and confirm that live updates resume. Repeat with
  only IndexedDB cleared, then with both the files and data cleared.

The [stage assessment](provider-stage-3a-assessment.md) records the
application and service revision, the protocol version and the result
of each check. Distinguish automated browser tests and simulated
failures from live service checks.
