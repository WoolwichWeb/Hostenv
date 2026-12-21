# Projects, deployments and servers in Hostenv

[Open the design preview](provider-service-information-architecture.html)
in a browser. A colleague has pushed “Update web server settings” to
`main`. Start on **Projects** and find out what has happened on each
server. Under **Other examples** in the footer, try a timeout, a change
that needs no deployment, a partial failure or a list of 39 projects.
The preview uses sample data and makes no requests to GitLab or any
server. **Reset preview** restarts the current example.

## Why change the navigation?

A hosting provider keeps its server settings and the versions of its
projects in a Git repository. Hostenv can read a change on GitLab
before any server has received it.

In the [walkthrough](provider-service-repository-access-assessment.md#repeat-walkthrough-20-december-2026),
an operator ran the same check on Projects and Servers. The result told
them the SSH key was present. They still wanted to know whether Hostenv
had seen a colleague's push and what happened to it. They followed links
between Servers and Deployments and tried to enable automatic deployments
to apply one change.

## Layout and actions

Use the same page width and side margins for the navigation, page
heading, notices, forms and lists. Keep paragraphs short enough to read
inside a full-width panel. Opening a review and returning to its result
should leave the heading and panel edges in the same place.

Keep the page width, gutters, panel padding and action spacing in the
[shared stylesheet](../../packages/hostenv-provider-service/Hostenv/Provider/UI/Layout.hs).
Use the same three arrangements throughout the service.

- Put a page action such as **Add project from GitLab** to the right
  of the heading. On a narrow screen it wraps below the heading.
- Keep actions for a single item beside it. **Check configuration**
  belongs with the provider repository and branch.
- Group the primary button and the link back at the end of the form.
  For example, place **Cancel** beside **Allow read access**. Align
  both to the left. Leave a gap between controls and let them wrap
  in reading order. Size buttons to their labels.

Keep the outcome, any unfinished work and the next action visible.
Explain the consequences of an action beside its control, especially
when it could start a deployment. Let the operator expand logs, full
revisions and earlier attempts as needed. Keep unresolved warnings visible.

**Back** and **Cancel** return the operator to the same list, filter,
page, expanded item and scroll position. Return keyboard focus to the
control they used. Refresh the results on return. If the item has gone,
focus the list heading and explain what changed. Going back must never
repeat an action.

## What each page shows

| Page | At a glance | On request |
| --- | --- | --- |
| **Projects** | Project name, main address, environment count and any problem to resolve. | Environments, versions, deployment settings and the project's history. |
| **Deployments** | Waiting and running work, then past deployments with their source, start time and result. | What happened on each server, earlier attempts and recovery. |
| **Servers** | Name and address, identity, last sign-in, last confirmed server configuration and any later failure. The latest change on GitLab and what to do next. | Individual deployments, SSH keys and check details. |
| **Repository access** | Which project needs help and what is blocked. A list of projects and the provider's server configuration. | Repositories used by each, the account that reads them and individual permissions. |

### Projects

Keep Projects as the landing page. The preview fits up to three cards
across on a wide screen and one on a phone. Keep the same reading and
keyboard order as the number of columns changes. The main address helps
distinguish similar names. If there is no single main address, use
the repository path. Let operators filter a long list by name or address.

> **Shop**
>
> shop.example.test
>
> **24 environments** · **38 previews**

Both **Shop** and **24 environments** open the environment list.
**38 previews** opens the separate preview list. Keep the counts
on the card however many environments a project has.

Add a line only when the operator needs to act. For example, **Café**
might show **Deployment waiting for access to example/menu. Review access**.
Keep a service-wide hold or a changed server identity visible once with
a link to the affected item. The **Servers** navigation link goes straight
to the inventory. Leave server settings off Projects.

Opening a project shows the following.

- **Environments** lists actual names such as `main` and `user-testing`.
  Show the type alongside the name, with production first. Show the
  last confirmed release and flag any difference from the configured
  version. Expand an entry for its address and deployment record.
  For a long list, search all names and addresses and page through
  the results.
- **View deployments** filters the history to this project.
- **Deployment settings** explains which pushes can deploy this project
  or how its version is chosen if it uses a fixed revision. Link to its
  repository permissions. A missing permission that blocks work stays
  visible even when settings are collapsed.

For example, a new project might show **Configured version · release-90**
and **No deployment confirmed**. After a successful deployment it can
show **Last confirmed · release-90** once. If a later update fails,
keep the previous confirmation and identify the failed update. Hostenv
may have no record of a deployment made from a workstation.

The example also illustrates a future **Previews** list for short-lived
pull or merge request environments. Keep its count separate. Find a
preview by number or title and show whether it is building, ready or
failed. Remove closed previews from the active list and keep their
deployment records. Stage 5 does not require a preview service.

### Deployments

Use one row per deployment request. Keep the affected project or
provider branch visible even when two changes have the same title.

| Change | Source | Started (UTC) | Result |
| --- | --- | --- | --- |
| ▸ **Deployment #42** · Update web server settings | Server configuration · example/hosting · main | 20 Dec 14:20 | node-b failed |
| ▸ **Deployment #41** · Publish the winter catalogue | Shop · Production · main | 20 Dec 13:10 | Succeeded |

Expand the first row to see **node-a succeeded. The health check on
node-b timed out.** Offer **Retry node-b only** when that is safe.
Keep the command output under **Technical details**. Opening the row
or inspecting the output starts no work.

While the retry runs, the same row says **Retry 1 running on node-b**.
After success it says **Succeeded after 1 retry**. Opening it shows
the attempts, newest first.

> **14:26 UTC · Retry 1** · node-b passed its health check.
>
> ▸ **14:20 UTC · First attempt** · node-b failed

Group attempts by the [hosted request identifier](provider-operation.md#hosted-operation).
Keep the original version, authorised targets and results. Retrying
cannot widen the scope. An intentional new deployment of the same
commit gets a new row. Keep older attempts separate if their request
is unknown. A configuration check creates no deployment record.

### Repository access

Lead with **Choose which GitLab repositories Hostenv can read for each
project and for server configuration.** Show a blocked task first.
For example, **Café needs access to example/menu** leads directly to
a review for Café. The operator can resolve it without exploring a
dependency tree.

Group the remaining information by who needs it. Opening **Café ·
2 repositories** shows the website and its lunch menu. Use the
repository path and explain its purpose when known. Show the account
or the reason Hostenv cannot read it. Keep input names, pinned
revisions and diagnostic output in the individual review. For long
lists allow search by repository path across groups.

Before granting access, show the account, project, repository, how
long access lasts and where to remove it. Name any waiting deployment
and its destination beside the button. For example, the review for
`example/menu` could say the following.

> Hostenv will check the waiting update again. If the checks pass,
> it will automatically publish the lunch menu on **Café’s production site**.
>
> **Allow read access** · **Cancel**

Confirm the permission separately from the deployment. Link to the
waiting request and show any remaining obstacle. Omit the message
about resuming work when nothing is waiting. Granting read access
leaves the rules for future pushes unchanged.

A shared library can appear in two groups.
[Approving one use](provider-service-repository-access.md#which-account-may-read-a-repository)
leaves the other alone. An expired account affecting several projects
needs one sign-in with the affected projects available to inspect.

## Follow a change from GitLab

On **Servers**, **Check configuration** reads the provider branch.
Show the change, repository, branch and time together. For example,
Hostenv has read a new commit and has no deployment record for it.

> **Update web server settings**
>
> example/hosting · main · Found on GitLab at 14:18 UTC on 20 December
>
> Automatic deployments are off for this branch.
>
> **Review changes** to see which servers need this update.

Checking the branch leaves the servers alone. The operator can stop
here or [review the change](provider-service-setup.md#check-review-and-apply-changes).
Only show a target count once the plan or an existing request identifies
the servers. Review compares the plan with confirmed results. Applying
the reviewed change once leaves future automatic deployments off.

| What Hostenv knows | What the operator sees |
| --- | --- |
| The branch was read but the key check timed out | Found the change on GitLab. The SSH key check timed out at 14:05 UTC. **Check configuration again** |
| Review found no work | Both servers already have these settings. |
| Review found changes for two servers | Apply once to node-a and node-b. **Deploy changes** |
| A request is running | Deploying to 2 servers. **View deployment #42** |
| One server failed | node-a succeeded. The health check on node-b timed out. **View deployment #42** |
| The retry succeeded | Deployed to both servers. **View deployment #42** |

Use the repository and revision to match the change to its records.
Two commits can share a title. Show the title as plain text and link
the deployment number. Keep commit counts, full revisions and the
working copy under **Check details** unless they explain a problem.
Record when checks fail. Mark earlier results as historical and omit
the failure time when it is unknown.

Under **Last confirmed server configuration**, keep the last successful
result for each server. After deployment #42 fails on node-b, its row
still links to #39 and flags the timeout on #42. The server may have
changed before the check failed. Deploying Café alone updates its
release and leaves both server configuration records intact.
If an update also changes server settings, use the
[confirmed results for each target](provider-operation.md#keep-the-repository-and-deployment-records-distinct).
Show **Unknown** when Hostenv lacks evidence.

Keep routine **Deployment keys** results collapsed. During setup or
when access is at risk, show the affected servers and the next action
immediately. For example, **node-b accepts connections now but the new
settings remove Hostenv's SSH key. Review the change.** A changed
server identity always needs its own visible warning. A previous sign-in
to a different address or account cannot establish current access.

## What a push can deploy

Keep the [existing Add project action](../provider-service-reference.md#add-a-project),
which sets up deployment on push. Show the repository, branches and
effect of future pushes before submission. Reuse the existing sign-in.
GitLab requires [permission to manage webhooks](https://docs.gitlab.com/user/project/integrations/webhooks/)
to register push notifications. If registration fails, show what was
saved and what still needs attention.

Importing an existing provider preserves its choices. Reading a private
repository gives Hostenv no new authority to deploy future pushes.
A project without a webhook can keep a reviewed revision until the
operator [updates it](provider-operation.md#deploy-from-the-command-line).
Restoring access may resume work already authorised.

For the provider repository, name the branch and explain that a push
can deploy to every server. A team can [control who merges to that branch](https://docs.gitlab.com/user/project/repository/branches/protected/)
and let Hostenv deploy the merge. Preserve the
[option to connect without automatic deployments](provider-service-setup.md#connect-the-provider-repository)
for initial setup, planned cutovers and providers that choose when to
apply server changes. An operator can review and deploy a single change
without changing what future pushes do.

The provider webhook controls which pushes start work. Turning it off
does not prevent a project update from changing a server. For example, an
application change may need only its own environment, a redirect can
require the web server and moving an environment can involve the whole
fleet. The [shared library](../../packages/hostenv-provider-core/Hostenv/Provider/Decision.hs)
determines the scope. If applying a project update would include
unrelated work or exceed the authorised scope, hold it and identify
what needs review. A failed attempt never grants wider permission.

A provider that wants to forbid automatic system changes would need
to check the proposed deployment before it starts. When a project
requires a server change, the whole update would wait for approval.
That policy is outside this proposal.

## How to test the design

[Stage 3](provider-operation.md#hosted-operation) supplies hosted request
records. [Stage 4](provider-service-handoff.md) preserves them during a
move. [Stage 5](provider-service-setup.md#stage-5-acceptance-criteria)
connects these screens to the running service. Use two disposable servers
and include previous deployments, a fixed project revision and a project
that deploys on push.

### Browser checks

Exercise the controls with a keyboard, without colour, at 320 CSS pixels
and on a wide screen. Keep the [stage 1d safeguards and scenarios](provider-service-usability.md#acceptance-tests).
For **UX.08**, expect the project list and relevant warnings on Projects.
For **UX.12**, start on Projects and use the single check on Servers.

- Check that cards wrap in order and **Add project from GitLab** stays
  above the list. Follow both count links in the preview. Filter Shop's
  environments, open a result on a later page and visit its deployment
  history. **Back** restores the view and focus. Repeat with **Cancel**
  from a repository review. Headings, panels and results stay aligned.
- Read a new push with automatic deployments off and SSH working.
  Verify that checking and reviewing create no deployment request.
  Repeat with a timed-out key check, a change that needs no deployment
  and two different commits with the same title.
- Open a server's last confirmed configuration. Verify that the correct
  request opens without starting work. After a partial failure, retry
  one server. The first attempt remains available, the other server ran
  once and a separate deployment of the same revision has its own row.
  Deploy just one environment and check that only its release advances.
- Grant access with an empty queue, with a waiting production deployment
  and with a second obstacle to that deployment. Check the outcome and
  remaining action in each case. Only the intended permission changes.
  An unrelated changed host key stays visible and untouched.

### Unaided walkthrough

For **5.11**, observe an administrator unfamiliar with Hostenv on the
running service. Give each task separately. Avoid naming controls and
let the operator decide when to stop. Record the evidence they use,
wrong turns, hints and repeat visits separately from browser checks.

1. Start on Projects with a new push and no deployment of that change.
   Ask “A colleague pushed ‘Update web server settings’ to main. What
   can you tell them about each server?” The operator should distinguish
   what Hostenv read from what each server last confirmed. Repeat after
   an automatic check times out.
2. Ask “Apply just this change. Leave future pushes as they are.”
   Simulate a failure on one server. Observe whether they can identify
   the affected server, recover and confirm both results.
3. Ask the operator to find Store France among several dozen projects,
   including stores in other countries. Include a blocked project below
   the first screen. Check whether they can find it, identify which
   repositories Hostenv can read and explain which pushes can deploy.
   Use these observations to assess the card layout. Then ask which
   releases Hostenv last confirmed for Shop's production site and
   `staging-ca`.
4. Ask them to resolve the waiting Café update. Before they confirm,
   ask what they expect to happen. They should recognise that production
   could change and be able to tell whether the update went live.

## Design references

The Department for Education's studies of [support tasks](https://design-histories.education.gov.uk/trs-console/task-visibility-user-research-findings)
and [administrative workflows](https://design-histories.education.gov.uk/school-account/school-account-updated-guidance)
found that people wanted to see completed actions and outstanding
problems. [GitLab's environment list](https://about.gitlab.com/blog/beautifying-our-ui-enhancing-gitlabs-deployment-experience/)
illustrates how to show deployment results without opening each row.

In [two experiments with simulated missions](https://pubmed.ncbi.nlm.nih.gov/40518769/),
operators requested extra information on fewer than half the missions.
The walkthrough tests whether Hostenv operators can make decisions
with the details closed. GOV.UK gives guidance on
[what to leave visible](https://design-system.service.gov.uk/components/details/)
and [returning to a previous view](https://design-system.service.gov.uk/components/back-link/).

[Upsun's GitLab integration](https://developer.upsun.com/docs/integrations/source/gitlab)
and [Tugboat's preview lifecycle](https://docs.tugboatqa.com/building-a-preview/automate-previews/auto-delete/index.html)
illustrate how temporary environments come and go.
