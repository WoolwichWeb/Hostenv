# Stage 1d assessment

**Stage 1d is in progress.** The results below distinguish the running
service from the [interactive mock-up](provider-service-usability.html).

## Decision on 1d.10

**[x] 1d.10. Walkthrough complete, 20 December 2026.** The
[earlier exercises](#1d10-usability) and the [repeat walkthrough](#repeat-walkthrough-20-december-2026)
identified where administrators needed help. We have closed the exercise
and moved verification of the outstanding outcomes to
[5.11](provider-service-setup.md#stage-5-acceptance-criteria).

The original unaided test did not pass. The same operator took part
in both rounds on 20 December. They recovered from a timeout, but
could not tell whether Hostenv had picked up a change or what to do
next. Projects and Servers repeated the same information. The operator
looked for deployment history and tried to enable automatic deployments
to bring in a single change. Reviewing and deploying that change from
the browser requires features scheduled for stage 5.

The [new proposal](provider-service-information-architecture.md)
addresses both the navigation and the missing actions. Test the
complete workflow with an unfamiliar administrator once those actions
work. The dated results below record what each version demonstrated.

## Server configuration walkthrough, 20 December 2026

The operator ran both checks without help but
could not reliably tell when to stop. This exercise covered
[UX.12 and UX.13](provider-service-usability.md#acceptance-tests) on the
running service with the server configuration changes based on
`dbbf4728`. The two sessions used separate local repositories and
databases, simulated GitLab and SSH, and two servers each. The facilitator
asked the operator to explain their choices without pointing out controls.

### UX.12. Find a colleague’s change

**Failed.** Starting on Projects, the operator went straight to Servers.
They guessed that the deployment key was an SSH key and ran
**Check configuration**. “This won’t deploy changes” made them wonder
whether the same button could sometimes deploy.

They read “GitLab is one commit ahead” as a task to fetch the change.
They compared the revisions under **Check details** and followed
**View deployment results**. They did not name the branch or report the
individual server results. Finding no deployment result, they asked
whether they could try the webhook. The facilitator said they could try
any button. The operator selected **Set up provider webhook** hoping to
bring in the change, then reported being stuck.

The exercise blocked that submission before it reached Hostenv. The
[service](../../packages/hostenv-provider-service/Hostenv/Provider/Project.hs)
queues a branch check after successfully setting up the webhook.
Outstanding changes can then deploy to all servers.

### UX.13. Recover from a timeout

**Retry succeeded. Understanding remained incomplete.** The operator
recognised the simulated timeout, understood that retrying gave Hostenv
more time and chose **Check configuration again** unaided. They found
the explanation about deployments inconsistent with the automatic
deployment settings they had just seen.

They correctly reported that both servers had the key in GitLab and
that Hostenv could connect to both. They took the missing warning as a
sign of success. They remained unsure whether they had finished or
what the outstanding commit meant for deployment.

### Saved results

In both sessions Hostenv had read the latest commit on the `main` branch
of `example/provider`. The saved check found the key for `node-1` and `node-2`.
SSH sign-in already worked on both before the exercise. Each working
copy stayed at its original revision, one commit behind GitLab.
Neither session registered a webhook, queued a deployment or recorded
a deployment attempt.

### Changes after the walkthrough

Projects and Servers now lead with what the latest settings on GitLab
allow. When every server authorises the SSH key and there are no
restrictions to review, the result says the check needs no further
action. Commit counts are under **Check details**. The timeout explains
what remains unknown and why a manual check helps.

**Deployments** compares the checked revision with the last successful
server deployment from the same branch. The review for **Enable automatic
deployments** warns that outstanding changes can deploy to all servers
immediately. It also offers a way back to the server configuration.

**Automated follow-up.** Chromium repeated the two paths against the
packaged service with simulated GitLab and SSH. Both checks found the
two servers. Opening the deployment review and returning to Servers
submitted no changes. With test deployment records, the service
distinguished a matching revision, a different revision and no successful
deployment. It ignored a record from another branch.

The service build, unit tests and webhook queue suite passed on
`x86_64-linux`. The queue suite ran directly and with command tracing
under Nix. It covered both pages with automatic deployments on and off,
including a check that finished after a deployment. Earlier traced runs
timed out while waiting for two deliveries and later during a provider
move. The tests now wait separately for each delivery and verify the
approved move on the source before checking the destination. The
service time limits are unchanged.

### Repeat walkthrough, 20 December 2026

The same operator tried the revised service in two fresh sessions.
This tested a return visit. The facilitator asked the operator to
think aloud and decide when to stop.

**UX.12. Find a colleague’s change.** The operator was asked whether
Hostenv had picked up a GitLab change and what it meant for each server.
They ran the check on Projects, read that the SSH key was authorised
and inferred that the key probably had not changed. The latest commit
was actually called “Update the deployment keys for both web servers.”
Its title was under **Check details**.

On Servers the operator repeated the check. They found the commit
count and tried to work out how to bring the change into Hostenv and
deploy it. They expected Deployments to show the history of project
deployments. The message about “this branch” left them unsure which
project and branch it meant. They followed links from Deployments to
Servers and back, then tried automatic deployments. They did not report
the individual server results or recognise that Hostenv had already
read the change. **The task failed.**

**UX.13. Recover from a timeout.** Returning to Servers, the operator
understood the retry button and the explanation about allowing more
time. They looked for the failure time and inferred that the download
had failed. The exercise simulated a timeout after fetching the branch.
Hostenv records the affected revision in this case but no failure time.

The operator retried once and recognised success. They still expected
a deployment and questioned what a project could do with automatic
updates off. They tried other controls and described seeing the same
options in different places. The facilitator restated this observation
before the operator elaborated. **Recovery succeeded, but the operator
could not explain what would happen next.**

**Saved results and exercise limits.** After the rehearsal we reset the
visible results and recorded the starting request counts. The counts
increased by two in the first session and one in the second. Both saved
results matched the latest commit on `main` in `example/provider`. Both
listed the key for `node-1` and `node-2`. SSH sign-in already worked.
Each working copy stayed one commit behind. Neither session registered
a webhook or recorded a queued or attempted deployment.

The exercise allowed navigation and configuration checks. It blocked
other submissions, including enabling automatic deployments and manually
testing SSH access. The operator’s attempts tell us where they looked
for a next step. They cannot establish whether those actions work in
the service.

## Review follow-up, 18 December 2026

**1d.10 was open at this review.** The checks below used the running
service with test data. They did not cover the
[unaided exercise](provider-service-usability.md#acceptance-tests).

The base revision was `9c6ef7d7a839c5e5590e75812adb86b28071ce09`.
The SHA-256 of `git diff --binary --diff-algorithm=histogram HEAD`,
excluding this assessment, was
`10b512c2a246541b17ba41219aa7ea233bf5b7761951d104d99fe8e955326c0b`.

- **1d.01, 1d.08 and 1d.11.** The inventory rejected a fixed `?rev=`
  that disagreed with Tack's lock. The packaged Tack followed a local
  HTTPS redirect to a versioned archive. Hostenv accepted the lock and
  Nix read the contents without a repository permission. A simulated
  Tack failure reported the affected pin on standard output and a
  summary on standard error. The worker scheduled a retry for a rate
  limit and asked for review when access was refused. In the migration
  VM, only the testing environment used a private input. The next
  review offered its permission while the checkout was still unchanged.
- **1d.02, 1d.03 and 1d.04.** Simulated GitLab replaced a public project
  at the same path. Hostenv showed automatic updates as off and offered
  a new registration. In a separate test, approving the server settings
  cleared the blocked check even though GitLab refused another project.
  Offline copies of provider revisions `d7699ac` and `2d6d662` used the
  local Hostenv implementation. Both servers went from three keys to
  four when a sample key was added to the provider settings, with
  `generated/plan.json` unchanged.
- **1d.07.** The simulated GitLab server rotated the connection tokens
  and delayed its response for eleven seconds. The worker saved the
  replacement once and completed the pending approval.
- **1d.08 and 1d.10.** Chromium checked the screens at widths of 320,
  947 and 1,347 CSS pixels. When a project revision was missing, the
  result confirmed the saved permission and gave a recovery step.
  The keyboard opened the redacted diagnostic. Reloading the page did
  not repeat the approval. Deployments showed the queued project and
  the project waiting for SSH access above the previous success.

Both Cabal suites and the ten selected Nix checks in the
[earlier review](#review-of-the-revised-criteria-18-december-2026)
passed on x86_64 Linux. Nix reused some cached results. The webhook
queue, including Chromium, the Tack migration VM and both service
handover VMs ran afresh and passed. The provider checkout and its
Hostenv pin were left alone. These checks did not repeat the live
GitLab sign-in or deploy to either server.

## Task screens, 18 December 2026

**1d.10 was open at this review.** No new administrator took part in this check.
The [previous participant](#1d10-exercise-with-the-revised-screens)
had used the Hostenv CLI. The [unaided exercise](provider-service-usability.md#acceptance-tests)
still needed an administrator unfamiliar with Hostenv.

This review covers the working changes at
`0dcdf9c36949908be9c65ed2f4ddd51a80525114`. The SHA-256 of
`git diff --binary --diff-algorithm=histogram HEAD`, excluding this
assessment, is
`b1798df5d98e0b77c45486d9bb945e5beef41394011d49de46a658ec7399a41a`.

### What the administrator sees

The four destinations now open with an overview. A changed server key,
a permission and a deployment retry have separate reviews. Return links
leave the decision open. A blocked configuration check offers a route to
the permission it needs. Viewing the deployment key before that first
check explains why Hostenv cannot yet say where the key is missing.

We compared the four overviews, changed key, permission and result with
the interactive design at 320, 947 and 1,347 CSS pixels. The running
service used two projects, simulated GitLab, PostgreSQL and twenty
simulated servers. The mock-up has a deployment waiting for a changed
key. The service sample started with an empty queue, one changed key
and two unverified servers. The service showed the key warning on
Projects and Servers. Deployments showed the empty queue. A separate
case put a deployment on hold for the settings permission.

### Browser and service checks

- **UX.01, UX.02 and UX.05.** The café had automatic updates enabled and
  needed read access. Hostenv could read the studio and its updates
  were off. Cancelling left the permissions table empty. Approval added
  one checked permission for the provider to read `example/server-settings`.
  The webhook ID, trusted keys, generated plan, reservations and empty
  queue were unchanged. The result named the repository and confirmed
  that all twenty servers listed the deployment key.
- **UX.03, UX.04 and UX.07.** The key review led back to the blocked
  check without opening a fingerprint form. The changed key remained
  a separate issue after approval. A deployment and a configuration
  check waiting for the same permission shared a review. It warned that
  deployment could start automatically. Two permissions using an expired
  account led to one sign-in prompt. A temporary failure showed a retry
  time. During a stalled move the administrator could inspect both
  problems, but could neither grant access nor save a key.
- **UX.06 and UX.09.** The [Chromium tests](../../packages/hostenv-provider-service/test/test-deployment-access.cjs)
  exercised the keyboard, Back, reload, changing a server address during
  comparison and a rejected stale approval. Reloading a completed check
  sent no second approval. In Firefox, forced colours initially marked
  every navigation link as current. After the correction, only the
  current page had a marker. Firefox repeated the route from the changed
  key to the repository review, cancelling at 947 pixels and approving
  at 320 pixels. The saved keys stayed unchanged.
- **UX.08, UX.10 and UX.11.** Inspection of the overviews, automatic
  deployment settings and permission details sent no decision. The
  individual review showed one use. Only the full review offered bulk
  selection. The deployment settings review named the branch and
  explained the effect on outstanding changes.

These checks establish which choices appeared and what Hostenv saved.
They do not establish whether an unfamiliar administrator can predict
the effect of a decision or recognise when to stop.

### Packaged service and regression tests

Both Cabal suites and the ten selected Nix checks listed in the
[earlier review](#review-of-the-revised-criteria-18-december-2026)
passed on x86_64 Linux. Nix reused some cached results. The
[webhook queue](../../tests/README.md#deployment-access)
ran afresh, including Chromium, the shared sign-in review and the
separate retry decisions. The service rejected a retry with a missing
or repeated scope. An obsolete provider retry left the failed project
waiting until its own retry was confirmed.

The Tack migration VM and both handover VMs ran afresh and passed.
These checks used test providers. We did not repeat the live GitLab
sign-in or deploy to the provider’s servers.

## Revised administrator screens, 18 December 2026

This assessment covers the working changes at
`0dcdf9c36949908be9c65ed2f4ddd51a80525114`. The SHA-256 of
`git diff --binary --diff-algorithm=histogram HEAD`, excluding this
assessment, is
`a2ba0523caaac8faa82858e4362f79e611d0a1d18f8e517f2c62780d748bcc85`.

The service now separates **Projects**, **Deployments**, **Servers**
and **Repository access**. Projects lists read access and automatic
updates separately. An individual review names the repository, the
account, who needs access and what could happen to waiting deployments.

### Automated and simulated checks

On x86_64 Linux, both Cabal suites and the ten Nix checks listed in
the [earlier review](#review-of-the-revised-criteria-18-december-2026)
passed. Some results came from the Nix cache. The packaged webhook
queue, the Tack migration VM and both handover VMs ran afresh and
passed with the revised layout.

The [Chromium exercise](../../packages/hostenv-provider-service/test/test-deployment-access.cjs)
used the running service, a local PostgreSQL database, simulated GitLab
and twenty simulated servers. It covered keyboard navigation, forced
colours and a width of 320 CSS pixels. Cancelling the settings review
sent no decision. Approving it and reloading the result sent one.
The changed server key remained unapproved.

The layout check reproduced a saved key and a blocked configuration
check on the same page. The confirmation spans the card width. The
permission warning uses the full width inside the card, with **Check
for updates** below the comparison. Chromium checked widths of 320,
725, 726, 900, 901, 947, 1,050 and 1,347 CSS pixels. A static copy of
the resulting page was also inspected in Firefox at 320 and 947 pixels.

In a separate local run, the provider alone gained read access to
`example/server-settings`. The café retained its webhook and still
needed read access. The queue stayed empty. Further checks with
simulated service state showed the following.

- Two permissions using one expired account led to one sign-in prompt.
  A scheduled retry showed the next attempt without asking for sign-in.
- A configuration check and a deployment waiting for the same permission
  shared one review. It explained that work could resume automatically.
- During a stalled move, the changed key remained visible for inspection.
  Hostenv withheld the controls to grant access and save a new key.

These checks establish what the service displayed and saved. They cannot
establish whether an unfamiliar administrator understood the decision.

Both [handover VM tests](../../tests/integration/provider-service-handoff-vm.nix)
passed after a correction to host key confirmation. The redirect after
approval had repeated a sign-in attempt, triggering the SSH server's
connection limit. The confirmation now uses the result obtained during
approval. The VMs checked the saved key, the initial refusal and the
successful connection after authorisation. The tests used local GitLab
fixtures. No live OAuth exercise or deployment was repeated.

### 1d.10. Exercise with the revised screens

**Implemented, awaiting verification.** The administrator had previously
used the Hostenv CLI. This session provides feedback from a returning
user. The [criterion](provider-service-repository-access.md#stage-1d-acceptance-criteria)
still requires an unaided exercise with an administrator unfamiliar with
Hostenv.

The exercise used Firefox with colour removed, a local service built
with Cabal, simulated GitLab and twenty simulated servers. The Hostenv
frame was 947 CSS pixels wide. The service restarted while the first
question was open. The browser retained the session and saved the answer.

The administrator identified both projects. They first read **Enabled**
and **Off** as permissions, then noticed the column headings and corrected
their answer. They correctly described both settings for both projects.
They were unsure whether **Check for updates** under **Server configuration**
referred to server updates and why the comparison appeared on Projects.

Asked to resolve the server configuration check, the administrator
opened the changed key for `node-7` twice. They described how they would
use a server console to compare fingerprints. The exercise provided
no such console. They reported copying the new fingerprint from Hostenv
itself, then used the pointer to compare it and replace the simulated
server's trusted key. They took the key confirmation to mean the task
was complete. The saved key file changed. The database still reported
that the configuration check needed repository access. The webhook,
plan and reservations were unchanged. No deployment ran.

The administrator felt confident, reported no hints or unintended
changes and questioned why server settings appeared on Projects.
The exercise failed to demonstrate recovery. The key replacement was
outside the task, even though the participant considered it necessary.

The version under test showed the replacement form immediately. The
subsequent correction gives the two project settings equal emphasis,
distinguishes server sign-in from checking settings on GitLab and
offers a direct link from the key warning to the configuration check.
The administrator can leave the key unchanged. Comparing a replacement
now requires opening a separate section after establishing why it
changed. The form explains why copying the fingerprint from Hostenv
cannot establish the server’s identity. The updated Chromium exercise
followed the link, cancelled the permission review and verified that
the saved keys did not change.
It also covered a deliberate replacement. An unfamiliar administrator
has yet to try the correction.

## Review of the revised criteria, 18 December 2026

These results cover the working changes on
`docs/provider-service-repository-access` at
`0dcdf9c36949908be9c65ed2f4ddd51a80525114`. The SHA-256 of
`git diff --binary --diff-algorithm=histogram HEAD`, excluding this
assessment, is
`73ea13fbd8239a45ba5878e5bc6df51d9bedc5d8e3ef7310c0a6ec0884205e75`.

The [revised checks](provider-service-repository-access.md#stage-1d-acceptance-criteria)
include undeclared inputs in server configuration and private inputs
declared by a project. The new exercises used local Git repositories,
a simulated GitLab API and test credentials. The [original assessment](#original-assessment)
records the separate GitLab CE sign-in and renewal tests. We did not
repeat the live sign-in or connect to the provider's servers.

On x86_64 Linux, both Cabal suites and ten selected Nix checks passed.
These covered the core, service build and tests, CLI generations,
node retirement, project updates, service module, plan paths, project
inputs and webhook queue. Some results came from the Nix cache. The
packaged queue ran afresh, including Chromium. The Tack migration VM
and both handover VMs also ran afresh and passed.

### 1d.01 and 1d.02. Review and approval

**Implemented and verified.** The [review](../../packages/hostenv-provider-service/Hostenv/Provider/RepositoryAccess.hs)
groups each repository's uses before evaluation. The
[approval tests](../../packages/hostenv-provider-service/test/test-repository-access.sh)
covered bulk selection, an omitted use, a rejected selection and
withdrawal. The shop and the museum used the same Tack pin name in
different configurations. Both retained separate library permissions
in either approval order. Removing one left the other usable.

In a migration exercise, GitLab returned HTTP 503 after review. We
restored GitLab and brought the retry time forward in PostgreSQL.
The web service confirmed the original administrator, provider revision
and repository identity, saved the permission and resumed preparation.
The project lock then revealed another private input. Approving that
use produced a preview and left **Commit and push** to the administrator.
This exercise simulated conversion and planning.

### 1d.03 and 1d.06. Independent settings and enforcement

**Implemented and verified.** The [database](../../packages/hostenv-provider-service/Hostenv/Provider/DB.hs)
keeps the consuming project's repository and GitLab ID with each
permission and pending approval. The worker checks both identities
before use. The [repository access scenarios](../../packages/hostenv-provider-service/test/test-repository-access.sh)
cover registration, failed registration, revocation and recovery.
Withdrawing read access stopped the worker while leaving the webhook
registered. A second push stayed queued behind the published revision.
After access returned the worker finished that revision and processed
the newer delivery.

### 1d.04. Server configuration and branch comparison

**Implemented and verified.** The [Tack resolver](../../modules/entrypoints/provider/tack.nix)
gives server configuration access to declared provider inputs. The
[VM exercise](../../tests/integration/provider-tack-access.sh) checked
both pages before and after the shop fetched its settings. They kept
the branch comparison and identified the same missing provider
declaration. Access through the parent inputs also failed. Inline keys
worked without the settings. Declaring the pin allowed the local key
list to load. Switching it to a private repository offered a separate
provider review. This restriction covers Tack inputs. Arbitrary Nix
fetches are outside its scope.

A disposable copy of provider revision `d7699ac` with the new Hostenv
code returned three configured keys for each server offline. Its
original Hostenv pin `63ebbf8` lacks `lib.provider.deploymentKeys`.
The check reads configuration and does not test SSH sign-in.

### 1d.05 and 1d.09. Downloads and credentials

**Implemented and verified.** The [download tests](../../tests/unit/hostenv-provider-service.nix)
cover conflicting system credentials and authenticated downloads.
The helper selected only the approved marker. The evaluator received
an empty token map. The [core tests](../../packages/hostenv-provider-core/test/Spec.hs)
accept an HTTPS clone URL with a port and reject the unsupported
`gitlab:` archive form during review. The earlier credential isolation,
redirect, cleanup and local operation checks are recorded below.

### 1d.07. Renewal and handover

**Implemented and verified.** Both [handover VMs](../../tests/integration/provider-service-handoff-vm.nix)
passed, including the renewal case. The earlier GitLab CE exercise
covers concurrent renewal and reconnection.

### 1d.08. Failure handling

**Implemented and verified.** On opening a review during an HTTP 503
and a separate HTTP 404, Chromium found only the identifiable repository
selected. Advancing the browser clock after recovery made the other
two available for review. Neither had been approved.

The [worker](../../packages/hostenv-provider-service/Hostenv/Provider/Webhook.hs)
paused after Tack produced an invalid hash. A corrected push resumed
the update. An HTTP 403 required access and an HTTP 503 scheduled a
retry. With a newer push waiting, a denied download and an incorrect
hash both stopped further attempts on the published revision until
recovery. The rejected update left the accepted lock unchanged.

### 1d.10. Usability

**Partially implemented.** On 18 December an administrator who reported
previous use of Hostenv tried the revised screens in Firefox. The
exercise used the packaged service, local PostgreSQL, simulated GitLab
and twenty simulated servers. The Hostenv frame was 1,347 CSS pixels
wide with colour removed. The administrator used a pointer. The
[automated Chromium checks](../../packages/hostenv-provider-service/test/test-deployment-access.cjs)
covered keyboard use and narrow screens separately.

**Inspect the projects.** Before changing anything, the administrator
correctly identified both projects and their settings. Hostenv could
read only `example/studio`. Only `example/cafe` had automatic updates
enabled. The administrator wondered how updates could work while
Hostenv could not read the café's repository.

**Resolve the blocked check.** The administrator reported receiving
a hint to look for an action. They were unsure whether **Provider
repository** was the right place to check server configuration.
They opened **Review repository access**, toggled the one selection
four times and chose **Allow access to this use only**. They said
they did not understand what “this use” meant and chose the button
because it appeared to be the only way forward.

The event record showed no technical details or logs opened.
PostgreSQL recorded one new permission for the provider to read
`example/server-settings`. The automatic recheck found the deployment
key on all twenty servers at `d193143970596daeddf8313f6d260f9c6e0b1a75`.
The café still needed read access and its webhook was unchanged.
The working revision, plan, reservations and trusted server identities
were unchanged. The queue stayed empty and no deployment ran.

**Explain the result.** The administrator found the success message
but could not say what still needed attention. They considered trying
**Check for updates** or **Allow access** again. They described the
screen as overwhelming. The exercise did not demonstrate unaided
recovery by an administrator unfamiliar with Hostenv.

**Feedback after the exercise.** The administrator also said they
did not feel in control or confident that they knew what they were
doing. They were unsure what much of the wording meant and found the
amount of information on screen confusing and overwhelming.

**What to change before the next test**

- Keep the project list easy to scan. Show the blocked task under
  **Server configuration**. Let the administrator open the full
  repository list, revision history and server details separately.
- On the approval screen, explain why Hostenv needs to read
  `example/server-settings`, that access continues until removed
  and that approval will repeat the check. Offer a clear way to
  return without granting access.
- Once the check succeeds, say whether it needs any further action.
  Keep unrelated permissions on their own project cards. For the
  café, explain that GitLab can notify Hostenv of changes, but Hostenv
  needs read access to apply them.

Repeat the [exercise](provider-service-setup.md#usability-acceptance-tests)
with an unfamiliar administrator. Ask them to think aloud as they
decide what to do. Record what they expect to happen before they
act, what other choices they see and how they know when the task
is finished. Record any help they need separately from their answers.

### 1d.11. Private inputs declared by the project

**Implemented and verified.** The [inventory](../../packages/hostenv-provider-core/Hostenv/Provider/Sources.hs)
reads the lock beside the project's flake at each selected revision.
The review grouped two `myProjectDep` pins under one shop permission.
No data revision was downloaded before the second approval.

The [archive test](../../tests/integration/provider-project-inputs.py)
used real Nix, Tack and the packaged download helper with a simulated
HTTPS GitLab archive. Production and test read their distinct
`client-list.json` files with cold and warm caches. With `follows`
in place before either download, both read the replacement. The
original repository received no requests.

A separate service exercise used private Git repositories over local
HTTPS. Two approvals with one account let the registration preview
and worker evaluate the same data with real Nix and Tack, first with
separate empty stores and then with those stores populated. Both
returned the expected production and test values. Both deliveries
finished. The surrounding plan, SSH and activation commands were
simulated.

The [worker tests](../../packages/hostenv-provider-service/test/test-project-inputs.sh)
reused approval for a new revision. Withdrawal, a replacement GitLab ID
at the same path and a change to a repository approved only for the
museum each blocked the shop before download. Approving the shop left
the museum's permission intact. The [preview tests](../../packages/hostenv-provider-service/test/test-repository-access.sh)
also stopped after withdrawal with the files already available.

## Findings before the corrections, 18 December 2026

The [proposal](provider-service-repository-access.md#private-dependencies-declared-by-a-project)
now covers private inputs declared by a project. These checks used the
implementation reviewed on 17 December. The earlier assessment below
predates the new criterion and the additional check in 1d.04.

### 1d.04. Undeclared server settings

**Partially implemented.** A provider read its server keys from a
private settings pin declared only for the shop. With the revision
absent from the cache, Nix received HTTP 404 from a simulated GitLab
server. After a separate download the same check returned the keys.
Hostenv still needs to identify the missing provider declaration in
both cases.

### 1d.11. A project's own private input

**Outstanding.** [The inventory](../../packages/hostenv-provider-core/Hostenv/Provider/Sources.hs)
reads the provider's Tack files and plan. It misses a private input
recorded only in the shop's `.hostenv/flake.lock`.

In a separate Nix and Tack test with a simulated GitLab server,
reading `client-list.json` failed with HTTP 404. After authenticated
downloads, production and test read their distinct locked revisions.
With `follows`, both read the replacement without contacting the
original repository. The service still needs to discover the dependency,
offer the additional review and enforce the resulting permission.

## Follow-up, 17 December 2026

The 17 December review covered the working changes on
`docs/provider-service-repository-access` at
`0dcdf9c36949908be9c65ed2f4ddd51a80525114`. The SHA-256 of
`git diff --binary --diff-algorithm=histogram HEAD`, excluding this
assessment, is
`d049cf5467fa1cf667917038471d85aeed1b3b0eb440423ce868f41bfbd3730a`.

The results for the [acceptance criteria](provider-service-repository-access.md#stage-1d-acceptance-criteria)
combine the original exercises with the additional checks below.
The follow-up used a simulated GitLab API, local HTTPS repositories
and disposable provider checkouts. The GitLab CE sign-in and private
GitLab deployment evidence comes from the [original assessment](#original-assessment).
No provider server was changed.

On x86_64 Linux both Cabal suites passed. Eight Nix checks passed
covering the core, service, CLI generations, node retirement, project
updates, service module, provider plan paths and webhook queue. Some
results came from the Nix cache. The [queue test](../../tests/README.md#deployment-access)
ran afresh, including Chromium, registration, deployment and recovery.
Its first run exposed four missing dependencies in the sample provider.
Adding the inputs used by newly registered projects allowed the full
test to pass with dependency checks enabled. The Tack migration VM
and both service handover VMs also ran successfully.

### 1d.01 and 1d.02. Inventory and approval

**Implemented and verified.** [Sources.hs](../../packages/hostenv-provider-core/Hostenv/Provider/Sources.hs)
traces provider dependencies independently of projects and follows
each environment's dependencies from its project. Provider revision
`d7699ac` yielded 37 pins across 16 repositories. The Hostenv library
had nine project uses and one provider use. The core tests cover a
dependency used only by an environment and a shared provider input.
An additional shared input used directly by the provider must be
[declared in the provider group](../provider-service-reference.md#private-gitlab-repositories).

The [Tack migration VM](../../tests/integration/provider-tack-migration-vm.nix)
opened both the active and fetched branch reviews before restart.
The completed migration remained available for inspection.
The [browser tests](../../packages/hostenv-provider-service/test/test-deployment-access.cjs)
opened the selected project alone, then switched to the full review.
The bulk option names the selected repositories and retains one-click
approval for a new provider.

### 1d.03 and 1d.06. Independent settings and permission boundaries

**Implemented and verified.** [RepositoryAccess.hs](../../packages/hostenv-provider-service/Hostenv/Provider/RepositoryAccess.hs)
checks the source and the project using it before downloading.
The [PostgreSQL fixture](../../packages/hostenv-provider-service/test/test-repository-access.sh)
changed the GitLab ID from 709 to 710 between review and first approval.
Hostenv refused the change and saved no permission. Replacing the shop
at its original path also invalidated its library permission. Switching
the same project pin from shop to museum required a new decision.
The administrator could still remove the shop's permission under
**Permissions outside this configuration**.

In a separate Chromium exercise at 320 and 1,271 CSS pixels, the
branch review offered only the server settings. Approving them
checked twenty servers. Theatre access remained pending, its webhook
stayed enabled, the queue stayed empty and trusted server keys were
unchanged.

### 1d.04. Branch comparison and deployment keys

**Implemented and verified.** The [key check](../../modules/entrypoints/provider/options.nix)
and [deployment](../../modules/entrypoints/provider/tack.nix) now
supply the same node inputs, including `inputs.parent`. The
[provider test](../../tests/integration/provider-tooling.nix) imports
a module through that argument with an unrelated project that fails
if evaluated.

Offline evaluation of a copy of provider revision `d7699ac` reproduced
the missing output with its original Hostenv pin `63ebbf8`. Replacing
only that pin with the working implementation returned three configured
keys each for `backend04` and `backend05`. This checked configuration
only. The original provider still needs a Hostenv revision containing
`lib.provider.deploymentKeys`.

Both pages reported the key result with provider permission alone
when a private settings pin also served a project. Withdrawing that
permission blocked the check. Moving the dependency to a test
environment alone let both checks succeed without it.
The [comparison tests](../../packages/hostenv-provider-service/test/test-worker-status.sh)
covered a successful deployment with a failed key evaluation. Both
pages reported the branch as up to date, explained the failure and
kept the previous key result marked as historical.

### 1d.05 and 1d.09. Private downloads and credential selection

**Implemented and verified.** [Fetch.hs](../../packages/hostenv-provider-core/Hostenv/Provider/Fetch.hs)
sets the complete Nix token map for the download. The packaged helper
selected only the approved marker despite conflicting system settings
for both the host and the exact repository. The service clears the
map for evaluation and builds. Git, Nix and Tack fetched the expected
revision from a private local HTTPS server with fresh caches, both
with and without the `.git` suffix. The Nix and Tack content hashes
matched. The Git configuration excluded a similarly named repository.

### 1d.07. Renewal and handover

**Implemented and verified.** Both [handover VMs](../../tests/integration/provider-service-handoff-vm.nix)
passed, including the renewal case. The concurrent renewal and
reconnection results below come from the earlier GitLab CE exercise.

### 1d.08. Failure handling

**Implemented and verified.** A simulated HTTP 503 on first approval
saved a retry time and no permission. After recovery the worker
confirmed the reviewed GitLab ID and saved that permission. A separate
exercise removed the administrator role before the retry. The worker
cancelled the decision without granting access. Signing out also
cancels a pending approval by deleting the session.

The [worker](../../packages/hostenv-provider-service/Hostenv/Provider/Webhook.hs)
distinguishes a temporary failure from a missing permission or a pin
that needs correction. The comparison tests simulate an anonymous
probe returning `HTTP error 503` and check the retry message on both
pages with automatic deployments on and off.

### 1d.10. Usability

**Implemented, awaiting verification.** The first participant granted
access during inspection and later attributed recovery to trusting
three simulated servers. The automated browser checks cannot establish
whether the revised result is clear to a new administrator. The
remaining exercise is to identify project access and update settings,
resolve only the blocked repository and explain the result, leaving
the other permission pending and server identities unchanged.

## Original assessment

The following observations describe the earlier implementation.
The follow-up above supersedes its conclusions.

This assessment covers the working changes to
`docs/provider-service-repository-access` based on
`0dcdf9c36949908be9c65ed2f4ddd51a80525114`.
The SHA-256 of `git diff --binary --diff-algorithm=histogram` from
that revision, excluding this assessment, is
`c2e58d40e40d5fbc2fc0121b711e4854e17198ae23cd12bbf596498f17370b82`.
The results below follow the [acceptance criteria](provider-service-repository-access.md#stage-1d-acceptance-criteria).

### Test conditions

The integration exercise used a disposable GitLab CE 18.5.3 instance
over HTTPS, PostgreSQL, OAuth sign-in through Chromium and a private
`example/hosting` repository. The provider was in the `hosting`
subdirectory. Its small test flake used Tack 2.0.0, two private projects,
separate production and test pins for the shop, a shared library and a
server settings repository. The first evaluation required the private
settings. Automatic updates were off. No provider webhook delivered
the branch changes.

The worker ran with a fresh download cache. The fixture used real Git,
Tack and Nix to read the private sources and evaluate the plan. It supplied
the plan data and simulated SSH, signing the deployment outputs and
remote activation. It queued branch checks in PostgreSQL. The
[queue tests](../../tests/README.md#deployment-access)
use a simulated GitLab API and deployment tools. The migration and
handoff VMs have their own local fixtures.

On x86_64 Linux the Cabal suites `operations` and
`hostenv-provider-service-tests` passed. The Nix checks covered the
core and service tests, CLI generations, node retirement and project
updates, the webhook queue, service module and provider plan paths.
The Tack migration VM and both service handoff VMs passed.
After the final wording change in 1d.10, we repeated the Cabal suites,
the Nix service build and tests and the packaged browser scenarios.

### Original results

#### 1d.01. Review before evaluation

[Sources.hs](../../packages/hostenv-provider-core/Hostenv/Provider/Sources.hs)
reads the TOML declarations, lock and environment ownership directly.
The connection review listed four repositories and six pins. Restarting
the service retained the review. A truncated JSON lock and a changed
declaration each stopped the read, named the file and left its contents
unchanged. The migration importer produced declarations before the
private shop download. The migration VM completed a separate migration
with local Git sources and exercised the local CLI.

#### 1d.02. Approve each use

One sign-in and one approval with the list
closed produced five permissions with connection ID 1 and no webhooks.
Removing the shop's library permission kept the museum's. The
[access tests](../../packages/hostenv-provider-service/test/test-repository-access.sh)
selected two of three repositories. A simulated 404 left only the
successful permission. Changing the shop revision kept the approval.
Adding the museum as an image source for the shop prompted for just
that use. The packaged service retained all five previous permissions
and the single new selection across a restart.

#### 1d.03. Keep webhook settings independent

A PostgreSQL upgrade fixture retained the
shop's separate connection 2, webhook 33 and pending delivery 7. The
museum had no webhook. Restarting after removal left the shop's
permission absent and preserved the pending delivery and lock. In
GitLab CE an account without webhook rights received HTTP 403 for the
museum. The service still fetched its source and showed **Available**
and **Off**. After an authorised account registered the webhook,
withdrawal changed those states to **Access required** and **Enabled**.
A cached fetch failed.

#### 1d.04. Compare the branch and check the keys

With access to `example/server-settings`
withdrawn, both pages showed the newer GitLab commit, the historical
result and a link to review access. Restoring access at provider revision
`f12a70826de3fe4f40a90b4ef834bf9a4a8a31a1` automatically reported the
key on server one and missing on two. With inline keys and shop access
withdrawn, the shop request count in GitLab stayed at 146 during the
check. The [provider evaluation test](../../tests/integration/provider-tooling.nix)
applies a server override with a project that fails if evaluated.
The [comparison tests](../../packages/hostenv-provider-service/test/test-repository-status.sh)
exercise both pages with automatic deployments on and off, compare
checkout and database snapshots and race older and newer checks.

#### 1d.05. Separate downloads from evaluation

GitLab CE served both `git+https:` and
`gitlab:` pins. Tack followed the shop branch from `ea2a8917` to
`b4ebadea` without moving the production pin. Nix resolved all six
sources after temporary credentials were removed. The service preview
evaluated a plan requiring all six. The worker completed the fixture
deployment at `3d57b02d201f74b15b929d76ba224c7a4b6dccf9`.
Assigning different connections to the same library stopped the download
and named the library, shop and museum. Local operations use
`ProjectUpdates.localPins` and the operator's own settings.

#### 1d.06. Enforce permissions

[RepositoryAccess.hs](../../packages/hostenv-provider-service/Hostenv/Provider/RepositoryAccess.hs)
reconstructs the reviewed uses, selects the signed-in administrator's
connection and rechecks the session and role before saving. The queue
fixture rejected a non-administrator, an unknown selection, a bad form
token, a stale review and a replacement project ID. The worker stopped
before activation when the museum permission was removed and resumed
the saved delivery at `2d6e7c36c2787122965903a6c821e2aa020420c5` after
approval. A form submitted after the administrator lost their role
returned HTTP 403 and left all five permissions intact. With the cache
populated, a second provider could not use the museum permission.
A website using the provider repository needed a separate permission
while the provider branch check still succeeded.

#### 1d.07. Renew the original connection

With all sessions removed, concurrent key
and full source reads increased the GitLab OAuth token request count
from three to four. Both token values changed. Revoking the token in
GitLab stopped a cached read with HTTP 401 and named the original
account. Signing in with another account left that failure in place.
The original sign-in restored all five uses with ID 1.

In a separate run, a renamed account kept ID 2. After GitLab revoked
its token, the packaged worker held delivery 9 for the museum. Signing
in as the other administrator left the delivery waiting. Reconnecting
the renamed account resumed delivery 9 and completed all four fixture
activations without a new push. Both
[handoff VMs](../../tests/integration/provider-service-handoff-vm.nix)
checked that the destination kept the permission and connection ID
alongside the refreshed token.

#### 1d.08. Explain failed reads

The simulated GitLab API returned
404, 503 and a different project ID. Only the outage set a retry time.
A missing shop revision and a wrong content hash stopped the GitLab CE
fetch and identified the pin and revision. An unrelated Nix failure
identified a missing `flake.nix` in the settings repository. The branch
comparison remained visible. An HTTPS fixture on a second host allowed
anonymous reads of the public project and refused the private one.
Hostenv named the unsupported host without sending it a credential.

#### 1d.09. Restrict credentials

[Fetch.hs](../../packages/hostenv-provider-core/Hostenv/Provider/Fetch.hs)
runs downloads in separate private directories. Concurrent downloads
with two GitLab accounts matched each Git and Nix invocation to the
approved repository, despite a conflicting host token and Git URL
rewrite. A cancelled probe stopped at its two-second deadline and
removed its temporary files. The deployment fixture checked that Nix
evaluation and build commands received no credential settings.
A similarly named repository had no permission. Git refused a redirect.
With an HTTPS fixture and a synthetic token, Nix 2.35.6 followed an
HTTP 302 to another repository on the same host and repeated the
header. The [private download command](../../packages/hostenv-provider-service/prefetch.nix)
stopped at the 302. The fixture recorded just the approved request.
The packaged worker then completed the GitLab CE deployment with a
fresh cache and all six pins.

#### 1d.10. Observe an unfamiliar administrator

An administrator unfamiliar
with Hostenv tried the [browser exercise](provider-service-setup.md#usability-acceptance-tests)
in Firefox with two websites, simulated GitLab and twenty simulated
servers. In the first run they identified the shop's automatic updates
but could not tell which projects Hostenv could read. They opened the
technical details. The revision hashes and the difference between the
number of selected repositories and the full list were confusing.

The test window rejected form submissions with HTTP 403 before they
reached the service. Repeating the requests in Firefox reproduced the
failure. Using the same origin for the exercise and retaining the
origin on form submissions allowed both actions to complete.

[Projects](../../packages/hostenv-provider-service/Hostenv/Provider/UI/Permissions.hs)
now shows read access and automatic updates for each project above
the provider details. The review explains the selection count. The
[failed check](../../packages/hostenv-provider-service/Hostenv/Provider/UI/Repository.hs)
names the repository, explains what approval will do and keeps the
revision hashes under expandable headings.

At the administrator's request we widened the Hostenv frame from 320
to 1,271 CSS pixels. The same administrator tried a different pair of
projects. They correctly reported that Hostenv could read only
`example/bakery` and that only `example/theatre` had automatic updates
enabled. They chose **Allow access** with the list closed during the
inspection task, before the exercise asked them to resolve the block.
They opened no technical log.

PostgreSQL recorded access to the theatre and the server settings.
The check completed for all twenty servers at the latest provider
commit. The theatre kept webhook 801, the bakery had no webhook
and no delivery was queued. The managed checkout and trusted server
keys were unchanged. The administrator repeated the check because
they could not tell it had succeeded.

At that point the review named the selected repositories for selections of up to
six. Approval returns to the check result, which gives the number of
servers with the deployment key and explains what to do next.

On a fresh copy of the sample provider, the same administrator used
both the pointer and keyboard. They opened the repository list and
chose **Allow access** with the keyboard. The service checked commit
`7d0cee15c69bb6574e0e867576a2ebc05895dc67` and found the deployment
key on all twenty servers. Automatic updates stayed unchanged and
the administrator opened no technical log.

The administrator accidentally refreshed the exercise after approval.
The service kept the result but the exercise lost any unsubmitted text.
They then followed **Set up deployment access** and trusted three
simulated servers, despite the request to leave server identities
unchanged. Their answer attributed the block to SSH fingerprints.
The recorded order shows that repository approval had already cleared
it. The administrator reported copying a displayed fingerprint for the
exercise. This did not establish independent verification of the server.

The revised result says that Hostenv read the settings from the repository
and that server sign-in is a separate check. The administrator did not
try this last wording. The retries show that the same person could
complete the repository task after the changes. A first attempt by a
second administrator remains untested.

The [automated browser check](../../packages/hostenv-provider-service/test/test-deployment-access.cjs)
verified that the project settings were visible with the repository
list closed, exercised both pages by keyboard at 320 CSS pixels and
checked horizontal overflow. It also checked that changing the selection
updated the names and that the result appeared after a successful check.
It confirmed the explanation of the separate sign-in check on both pages.
