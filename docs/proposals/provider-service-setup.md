# Set up automatic deployments with the Hostenv provider service

An operator can [deploy the provider service from a workstation](provider-operation.md#setting-up-the-service)
using their own access to the servers. Before the service can deploy
changes on their behalf, it needs access to the provider's GitLab
repository and to the servers it manages.

Suppose the administrator adds the service's public SSH key to the
provider configuration and pushes the change to GitLab. The key is
now in the repository. Each server still needs the new configuration
before the service can sign in. The administrator needs to see which
servers have received it and which deployments are waiting.

The proposed setup has two screens. On the first, the administrator
connects the provider repository, chooses whether pushes to its branch
trigger deployments and reviews which other repositories Hostenv needs
to read. On the second, they grant SSH access and verify the servers'
identities. Once the service is ready, the operator
can [choose it to run deployments](provider-operation.md#where-the-work-runs).

An operator using a [temporary local session](provider-operation.md#local-operation)
works from their own checkout and skips the GitLab connection screen.

From stage 1d, the [administrator interface](provider-service-usability.md#where-to-find-things)
updates the layout of the examples below. **Servers** opens with an
overview. Each task opens when the administrator chooses it. **Deployments**
shows the queue and automatic deployment settings. The setup checks and
[usability tests](#usability-acceptance-tests) still apply.

## Usability criteria

At any point during setup, an administrator should be able to answer
three questions at a glance.

- **What's preventing deployment?** Identify the outstanding task, the
  servers it affects and any deployments waiting for it.
- **What do I need to do next?** Give each outstanding task one clear
  primary action. When Hostenv is doing the work, show its progress
  and say what will happen next.
- **How will I know when it's working?** Show the result as soon as
  Hostenv can confirm it, even if the administrator completed the work
  from the command line. Distinguish successful access to a server from
  a successful deployment.

Keep the existing legible type and restrained use of colour. Put failures
and recovery actions together in a prominent warning panel with a clear
heading that screen reader users can find. Keep technical details
collapsed until the administrator asks to see them.

## Initial usability improvements

The [roadmap](README.md#progress) separates the check that the service
can sign in now from the check that the configuration on GitLab will
preserve access on the next deployment.

### Stage 1b. Deployment access

Replace **SSH host keys** with [Set up deployment access](#set-up-deployment-access).
Show progress and explain failures separately from the technical
output. Let the administrator copy the public key and show how to
deploy it.
Use a compact server list with both pasted and manual fingerprint
comparison. Give changed keys their own warning and review.

Check access in the background for servers whose identities the
administrator has verified. Once a manual repair restores access, show
the result and clear the obsolete preview error, even if the browser
was closed. Offer a retry only when it can resume a waiting deployment.
Explain when approving a key will trigger that retry. A check on its
own must leave the queue untouched at this stage.

Apply the [stage 1b criteria](#stage-1b-acceptance-criteria) with the
existing repository connection. The access page can show which servers
allow sign-in before it can compare the provider branch in stage 1c.

Until the [new command-line interface](README.md#3-deploy-locally-or-through-the-hosted-service)
ships, use the [current planning and deployment instructions](../provider-reference.md#planning-and-deployment)
for manual repairs. Show only actions available in the installed version.

### Stage 1c. Repository status

Add [Check configuration](#check-for-provider-updates) to **Projects** and
**Servers**. Show the branch. Under **Check details**, show the last
successful check, how the service's copy compares with GitLab and
whether automatic deployments are enabled. When an administrator pushes
a change to the provider configuration, show which servers list Hostenv's
public SSH key in that revision. Report separately whether Hostenv can
sign in to each server.

The check works with or without a webhook. It leaves the working copy,
deployment records, queue and GitLab settings unchanged. The
[stage 1c criteria](#stage-1c-acceptance-criteria) cover both pages
independently of the layout changes in stage 1b.

### Stage 1d. Repository access

Hostenv can fetch the provider branch even when it cannot read a private
project listed there. [Repository access](provider-service-repository-access.md)
lets the administrator approve the repositories Hostenv can read with
their GitLab account. On **Projects**, show access separately from each
project's automatic update setting.

The [stage 1d criteria](provider-service-repository-access.md#stage-1d-acceptance-criteria)
extend the checks on both pages to cover missing access and recovery.

### Completing setup in stage 5

Stage 5 builds on the [web application from stage 3a](provider-ui.md).
The [stage 5 layout](provider-service-information-architecture.md#what-each-page-shows)
keeps the project list on **Projects**. **Servers** shows the inventory
and the configuration check. **Deployments** lists current work and past
results. An administrator can review a change from GitLab, see which
servers it affects and follow the resulting deployment.

If the administrator chooses automatic deployments, Hostenv registers
the webhook during connection. Eligible work resumes once the service
has access and the provider has chosen it to run deployments.
Until then, the option to enable automatic deployments remains on **Deployments**.

## Connect the provider repository

Before connecting the repository, the administrator needs to know
what a push could deploy. For example, a provider deploying from
`main` would see the following after signing in to GitLab.

> **Connect your provider repository**
>
> Signed in as **hosting-admin** on **gitlab.com**
>
> **example/hosting** · Branch **main**
>
> Hostenv will use your GitLab account to save changes to this repository
> and set up automatic deployments. Once the service takes over, it will
> deploy changes pushed or merged into **main** to all your servers.
>
> **Connect repository** · **Connect without automatic deployments** · **Switch account**

When a Hostenv administrator selects **Connect repository**, Hostenv
checks the GitLab account and project against the configured GitLab
host and repository, then clones the chosen branch. As soon as it can
save notifications, it uses the same GitLab authorisation to register
a [webhook in the GitLab project](https://docs.gitlab.com/user/project/integrations/webhooks/).
The webhook tells GitLab where to send push notifications. The setup
guide explains which permissions are needed to push and manage
webhooks, and how to restrict who can push or merge.

Hostenv checks the branch again after registration to catch any
changes made during setup. An unchanged branch leaves the servers
alone. Administrators who want to choose when to deploy can select
**Connect without automatic deployments**. This skips registration
and offers [Check configuration](#check-for-provider-updates). Each
project's own notifications still control updates for that project.
Upgrading an existing service preserves these choices.

After cloning, the connection screen offers a
[review of repository access](provider-service-repository-access.md#connect-a-provider)
before Nix evaluates the provider configuration. Older repositories
may first need to switch to Tack, the tool Hostenv uses to record
project revisions. Setup continues automatically once the administrator
reviews and publishes the migration. The next screen, **Set up deployment
access**, shows any waiting work.

The page shows which [publisher](provider-operation.md#where-the-work-runs)
the provider has chosen and which branch revision the worker checked.
While the branch selects `"local"`, the service can save notifications,
inspect the repository, propose changes and check access. Deployments
wait until the [worker checks the branch](provider-operation.md#checking-the-publisher-before-hosted-work)
and finds `"service"`. The administrator can then request a deployment
through the service even with automatic deployments disabled.

### If GitLab setup stops part-way through

If cloning fails, keep the administrator on the connection page and
explain which repository or branch Hostenv could not read. If cloning
succeeds but GitLab refuses to create the webhook, keep the checkout and
let the administrator continue setting up server access. For example,
when GitLab reports a permissions problem, show this message.

> **Repository connected. Automatic deployments need attention.**
>
> Your account needs permission to manage webhooks for **example/hosting**
> in GitLab. Ask a project owner for access or sign in with another
> Hostenv administrator account that has permission.
>
> **Retry GitLab setup** · **Switch account** · **Show technical details**

For a temporary service failure, Hostenv retries automatically and
shows when it will try again. If GitLab might have accepted a request
before the connection failed, check for the existing registration before
creating another. If several match, link to the project's **Settings →
Webhooks** and explain which address to check. Keep the outstanding task
visible across restarts. Link the warning to the registration under
**Deployments**, where administrators can also repair a lost webhook
or update its address. A successful retry clears the task and preserves
the clone and SSH keys.

## Set up deployment access

Hostenv connects to servers over SSH. Each server uses Hostenv's public
deployment key to decide whether to let the service sign in. Hostenv uses
the server's host key to check that it has reached the right machine.
Explain each key's purpose beside the relevant controls. The administrator
can complete the two tasks in either order.

Start with a summary of the work still to do. In this example the
provider still uses local deployment and Hostenv could not edit the
configuration.

> **Set up deployment access**
>
> Hostenv couldn't add its public key to the provider configuration.
> Two server identities still need verification.
>
> **1. Authorise Hostenv's deployment key** · Manual setup needed
>
> **2. Verify server identities** · 0 of 2 verified
>
> **3. Check deployment access** · Waiting for both servers
>
> Deployments still run locally. After deploying the key, run
> `hostenv status` in the provider directory to check whether
> the service is ready.

As setup progresses, the summary changes. Once the provider branch
selects the service and only server access is outstanding, it might
say **One deployment is waiting for access to node-b. It will resume
automatically when Hostenv can sign in.** If another task still blocks
deployment, name it and link to it.

Each heading leads to the relevant controls. Expand the first
outstanding task and give its next action visual priority. Collapse
completed tasks so that an administrator returning to verify a new server
can go straight to it. Keep **Back to projects** available throughout.

### Authorise Hostenv's deployment key

Hostenv tries the service account's existing SSH identity first.
If the account has none, Hostenv generates a key pair once, keeps the
private key with the account and displays the public key. **Copy
public key** copies the complete line and confirms success. If the
browser blocks copying, the key remains selectable.

**Preview deployment key change** fetches the latest provider branch
and checks for the key in a separate copy of the configuration. If
the plan already includes the key, show which servers still need
access and skip the edit. Otherwise Hostenv prepares the change,
preserves existing keys and restrictions and checks that the plan
includes the new key for each intended server. Show progress during
the preview, then display the target branch and the changes to both
the configuration and the plan.

**Commit and push deployment key** sends the reviewed change to
GitLab. The current generation stays selected until the operator
deploys the change. If the branch has moved, offer **Prepare again**
for a fresh review. Keep **View manual setup instructions** available
for administrators who prefer to make the change themselves.

After the push, show how to apply the change using the administrator's
existing access. Hostenv needs that first deployment before it can use
its new key. If Git cannot confirm a push, show the commit and branch to
check before retrying. Keep the publication log available until the
administrator can establish what reached GitLab.

#### When Hostenv cannot edit the configuration

Some providers build their list of deployment keys from several files.
When Hostenv cannot identify a single list to edit safely, make the
manual option the primary action.

> **Hostenv couldn't add the deployment key automatically**
>
> Add this public key to `provider.deployPublicKeys` in your provider
> configuration.
>
> **Copy public key** · **View manual setup instructions**
>
> ▸ Show technical details

Other failures need different advice. If GitLab is temporarily
unavailable, offer to retry the preview. If another setting overrides the
list, name the affected servers. If the key already has an entry with SSH
options, ask the administrator to check those restrictions. Adding a
second, unrestricted copy could defeat them. Keep the original command
output under **Show technical details**, with credentials removed.

#### Apply the key from the operator's workstation

**View manual setup instructions** uses the configured repository,
branch and directory containing the provider's `flake.nix`. Show who
currently controls deployments. The following example assumes the
operator is setting up a hosted service from a local provider with two
servers and a deployment branch called `main`.

1. Bring your working copy up to date with `main`. If Hostenv pushed the
   key, check that the reviewed commit is present. Otherwise, add the
   copied public key as a quoted string alongside the existing entries
   in the list that supplies `provider.deployPublicKeys`. Stage any new
   configuration files with Git so Nix can read them.
2. From the directory containing the provider's `flake.nix`, you can
   preview the change with `nix run .#provider-cli -- deploy --dry-run`.
   Check that each intended server includes the public key. Resolve any
   unexpected changes, such as a project moving to a different server
   or an account being removed.
3. Use your existing deployment access to apply the configuration.
   This command prepares the plan and deploys to **all servers**.

   ```sh
   nix run .#provider-cli -- deploy
   ```

   To apply the key to one server first, use
   `nix run .#provider-cli -- deploy --node=node-a`. Replace `node-a`
   with the server name shown on the access page. The other server will
   still need the change. If deployment fails, check
   [which stages completed](../provider-reference.md#a-plan-or-deployment-failed)
   before retrying.
4. If you changed the configuration, commit it with any changes to
   the root `state.json` and dependency locks. Publish the reviewed changes
   through your usual Git workflow so future deployments retain the key.
   If automatic deployments are enabled, a push to `main` can affect
   **all servers** once the service takes over, even if you used
   `--node` locally.

After successful setup the CLI checks that the service recognises the
configured repository and branch and can process deployment requests.
When it is ready, show the operator where to set
`provider.deployment.publisher = "service";` and which branch to
update. Explain the effect on waiting deployments before the operator
pushes the change. A later `status` check can make the same suggestion
if setup was still in progress.

If the provider already uses `"service"`, the CLI sends deployment
requests there. When the service loses access to a server, identify
the account that was refused and explain how to restore access with
an administrator account before retrying. If the service itself is
unavailable, explain how to [return to local deployment](provider-operation.md#returning-to-local-deployment).

### Verify server identities

List the servers in a compact table. Include servers needed by waiting
deployments, even when they first appear in a proposed plan. Show changed
keys first, followed by other servers that need attention. For example,
a later visit to the page might show the following.

| Server | Status | Action |
| --- | --- | --- |
| node-a · node-a.example.com | Host key changed | Review changed key |
| node-b · node-b.example.com | Awaiting verification | Verify identity |
| node-c · node-c.example.com | Access verified | View details |

Expand the first outstanding row. Show the address and any non-standard
port alongside the name so that the administrator can identify the exact
connection. If a deployment is waiting, say which one and what else it
needs before it can resume.

Each host key has a fingerprint, a short value calculated from the key.
Explain why the administrator needs an independent copy before asking
them to compare it.

> Check the fingerprint against the one on the server's console to
> confirm that Hostenv has reached the right server. Trusting the wrong
> key could let another machine impersonate this server.

Show the key type preferred by the service's SSH configuration first,
labelled **Preferred key type**. Keep other compatible keys under
**Other host keys**. Give the comparison instructions and fingerprints
the most space in the expanded row. Size the approval button to fit its
label and include the server name. For an Ed25519 key on `node-b`, the
row guides the administrator through these steps.

1. Open the trusted console for `node-b`, for example through the hosting
   provider's control panel. Run the command shown beside **Copy command**.

   ```sh
   sudo ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
   ```

2. Paste the `SHA256:` fingerprint or the full line of output into
   **Fingerprint from the server console**. Hostenv displays the full
   **Fingerprint received by Hostenv** alongside it. Select **Verify
   fingerprint** to compare the complete values.
3. If the fingerprints match, show **Fingerprints match** and offer
   **Trust node-b**. Explain that approval saves the key and checks
   access immediately.

Show the command for the selected key type. If the console cannot copy
text, **Compare manually** lets the administrator inspect the entire
fingerprint and explicitly confirm the match before approving.
If a paste is incomplete or contains several fingerprints, ask for one
complete value. If the values differ, show **Fingerprints do not match**,
withhold approval and ask the administrator to check the server, address
and key type before starting a fresh comparison.

If a trusted server presents a different key, show a prominent warning
with the saved and new fingerprints together. Ask the administrator to
establish why the key changed. For example, they might confirm that a
planned rebuild of `node-a` generated new host keys. If the change is
expected, they can verify the replacement through the trusted console
and select **Replace trusted key for node-a**. Otherwise, leave the
deployment on hold while they investigate.

For every change to setup, the service checks the administrator's
session and the form's security token. Approval also requires a full
fingerprint match or explicit manual confirmation for the selected key.
Before saving it, check that the deployment still targets the same server
and address, the saved keys are unchanged and the server still presents
the reviewed fingerprint. If anything has changed, discard the comparison
and ask for a fresh review. Background checks must always leave new and
changed keys for an administrator to approve.

### Check deployment access

After approval, confirm that Hostenv saved the key even if the next
sign-in attempt fails. Link **Identity verified. Sign-in refused** to
the deployment key instructions. For **Server unreachable**, show the
address, the time of the last successful check if known and an option
to check the connection again.

Hostenv tries to sign in with the same SSH settings and account it
uses for deployment. It checks after approval, when the page opens
and whenever the administrator selects **Check deployment access**.
While setup or a deployment is waiting for access, the worker checks
periodically. Allow time between attempts and limit how long each
connection can take. Resume the checks after a restart and stop once
access is confirmed.

For example, suppose the administrator approves both servers, adds
the key by hand and runs `deploy`. As each sign-in succeeds, mark that
server **Access verified**. Once both work, collapse the key instructions
and clear the failed preview. The administrator can finish this task
without returning to the browser to confirm that they ran the command.

A successful sign-in can precede the Git push that preserves the key for
future deployments. Check the latest provider configuration when access
changes. If the proposed plan omits the generated key, explain which
servers could lose access on the next deployment. If GitLab is unavailable,
say when the branch was last checked and offer **Check configuration**.
Keep any unresolved registration or publication error visible.

### Resume each deployment when its servers are ready

The worker reads the publisher from the current provider branch. With
`"local"` selected it can check access and show waiting requests.
When the branch selects `"service"`, it asks the
[shared library](provider-core-api.md#requesting-an-operation) to check
the original request against the current plan, observed profiles and
the service's confirmed results. The library identifies the work still
needed and the connections it requires.

The service checks access to those servers, including any it must
contact to discover the current configuration. If access is blocked,
save those targets with the waiting deployment. For example, a project
that needs access only to `node-a` can proceed while `node-b` awaits
approval. A deployment that requires both must wait.

If placement changes while a request waits, the library reassesses its
scope and connections before an [automatic retry](provider-plan-generations.md#retrying-automatic-deployments).
If the operator requested a specific generation, the service passes
that generation and the scope authorised for the request to the library.
The library checks whether the deployment can still proceed within
those limits.

Keep deployments paused during a hosted move or recovery. If there is
nothing waiting, a successful check simply updates the page.

As results arrive, update the page without losing keyboard focus,
collapsing a row under review or clearing a pasted fingerprint. Once all
required connections work, show **Deployment access verified** and a
link to **Deployments**. There, **Deployment status** should distinguish
waiting, queued, running, failed and successful deployments and identify
the affected revision. For each server blocking a deployment, link
directly to the relevant check or key review from **Projects**.

## Check for provider updates

After setup, an operator may change the configuration on a workstation
and push it to GitLab while notifications are unavailable. The service's
copy can then be several commits behind. **Check configuration** lets
the operator check a fix without signing in to the server or editing the
service's working copy by hand.

In stages 1c and 1d, both **Projects** and **Servers** offer the check.
For example, a provider that manages deployments manually might see
this on Projects after a check.

> **Server configuration**
>
> **example/hosting** · Branch **main**
>
> **Server configuration checked.**
>
> The latest settings on GitLab authorise Hostenv’s SSH deployment key for both servers.
>
> No further action is needed for this check.
>
> **Check configuration** · **View server details**
>
> ▸ Check details

Under **Check details**, describe the latest change and show how many
commits separate GitLab and Hostenv's working copy. On **Deployments**,
show whether the last successful server deployment from this branch
used the revision Hostenv checked. Say if there is no record of one.

In stage 5, [follow the change on Servers](provider-service-information-architecture.md#follow-a-change-from-gitlab).
Show the branch, latest change and time beside the inventory. Compare
the revision on GitLab with Hostenv's working copy, the selected
[generation](provider-plan-generations.md) and each server's last
confirmed configuration. Show any later failure beside that result.
Keep each environment's configured version and last confirmed release
on its project.

### Check, review and apply changes

1. **Check configuration** fetches the configured branch and compares it
   with Hostenv's copy. Identify the change and any existing deployment
   of that revision. If automatic deployments are off and Hostenv finds
   a new change, offer **Review changes**. Show the number of affected
   servers only once a plan or request identifies them. Reading the
   branch leaves the working copy, selected generation, webhook and
   queue unchanged.

   Report a successful branch read even if the key check fails. Keep
   the working copy comparison, full revisions and diagnostics under
   **Check details**. During setup, evaluate the fetched configuration
   in a separate directory to see
   which servers list Hostenv's public SSH key as authorised. If a required
   repository is unavailable, keep the comparison visible and offer
   [Review repository access](provider-service-repository-access.md#check-configuration).
   As soon as Hostenv confirms the key is present for a server, clear
   the failed preview and the instructions to add it for that server.
   Apply the same rule when Hostenv checks the branch automatically.
   Show any remaining task, for example **Key configured for node-b.
   Verify its identity to check access.** Check sign-in separately once
   the server's identity is verified. If evaluation fails, identify the
   revision Hostenv could not check and offer a retry.

   Keep the most recent successful comparison with its time, repository,
   branch, revisions and the key it checked. If a later check fails, show
   the failure and label the earlier result as historical. A new branch
   comparison alone cannot confirm an earlier key result. Discard a late
   result if a newer check has finished or the inputs have changed. Keep
   current warnings visible until a fresh check resolves them.

2. **Review changes** [prepares a generation](provider-operation.md#review-an-exact-generation)
   from the fetched revision in a separate directory. Compare it with
   the selected generation and confirmed deployments, even when the
   working copy is up to date. Show the affected servers, moves,
   removals and changes to source files, reservations and revisions.
   Include the deployment key check for each intended server. If
   confirmed results already cover the plan, say that no deployment
   is needed. If evidence is missing, identify what remains unknown
   and how to check it.
3. **Update working copy** brings the service's copy to the reviewed
   revision without publishing a generation or starting a deployment.
   Show this option when the operator wants Hostenv to use the new
   configuration for future work. Preserve the last accepted plan and
   deployment records. Continue to show any changes still awaiting
   deployment.
4. **Deploy changes** applies the reviewed generation once the hosted
   service is the configured publisher. Show the branch, revision and set
   of affected servers before submission. The service records the
   generation and authorised targets together on the deployment request.
   It updates the working copy as part of deployment. If deployment
   fails after the copy advances, show both outcomes and offer to retry
   the outstanding work. Applying one reviewed change leaves the
   automatic deployment setting alone.

Only a Hostenv administrator can request these operations. Before changing
the working copy, take the same lock used by the worker and check the
branch and reviewed revision again. Advance a clean checkout only when
its history leads directly to the reviewed revision. Check that the
incoming `state.json` preserves all existing reservations, including
those of retired accounts. Keep prepared generations and deployment
history available. If a reservation would be lost, local edits would
be overwritten, the history conflicts or a newer push has arrived,
keep the existing copy and offer a fresh comparison. Report a missing
branch separately from a failed lookup.

### Account for automatic deployments

Manual checks and automatic updates use the same comparison of the
provider branch. Show both the webhook setting and the current publisher.
For example, a notification can tell the worker about a change to local
deployment and cause it to pause.

| Situation | What the operator sees |
| --- | --- |
| The branch selects local deployment | Show the revision that paused deployments, any active operation and requests waiting for hosted deployment. |
| Automatic deployments enabled with the service selected | Show the latest notification and deployment status. Keep **Check configuration** available if a push appears to have been missed. |
| Automatic deployments off | Give **Check configuration** priority. Offer **Enable automatic deployments** separately, with the same explanation of scope as on first connection. |
| Registration failed or GitLab could not confirm it | Keep manual checks available whenever repository access works. Show **Retry GitLab setup** and explain what failed. |
| A deployment is queued or running | Show its progress and link to the affected revision. A second request for the same work follows the existing deployment. |
| Access is missing or the service is moving | Explain the hold and link to the outstanding task. Allow inspection while keeping any conflicting changes paused. |

Keep **Check configuration** available even when the last check found
no changes. A saved webhook address alone cannot confirm delivery. If
the check finds an outstanding change, let the operator review and deploy
it without recreating the webhook. Before enabling or repairing automatic
deployments, explain which outstanding changes could reach all servers
once the branch selects the service. If a notification arrives during
review and the worker applies the change, show the result in place of
the deployment button.

Supply the service's confirmed results and fresh observations to the
library when comparing incoming work, even if a manual refresh already
advanced the working copy. Recognise Hostenv's own commits. Verify the
effects of local work against the installed profiles, required health
checks, DNS and migration records. Preserve other pushes and unfinished
targets. If a key has reached only one of two servers, keep the
deployment pending for the second server.

## Implementation and acceptance tests

Update the [quickstart](../provider-service-quickstart.md) and
[service reference](../provider-service-reference.md) as the screens
change. Use the [service tests](../../packages/provider/service/test/Spec.hs)
for comparisons and the [service integration tests](../../tests/README.md#deployment-access)
for requests, Git operations and restarts. Include both the visible
outcome and the resulting trust, repository or queue records in the
[assessment for each stage](README.md#assessing-a-stage).

### Stage 1b acceptance criteria

Use an existing provider connection. Start with two servers whose
identities need verification and define the deployment key list outside
`flake.nix` so that Hostenv can read it but cannot edit it automatically.

| Criterion | provider-core | provider-cli | provider-service |
| --- | --- | --- | --- |
| 1b.01 | Return the preview error. | — | Identify unfinished tasks and allow either order. |
| 1b.02 | — | — | Show the key and manual repair instructions. |
| 1b.03 | Check the proposed key change. | — | Manage the identity and confirm the revision before pushing. |
| 1b.04 | — | — | Compare complete fingerprints and require approval. |
| 1b.05 | — | — | Reject ambiguous input and stale comparisons. |
| 1b.06 | — | — | Recheck changed keys, permissions and form data. |
| 1b.07 | — | — | Distinguish verified identity from working access. |
| 1b.08 | Check the scope of a requested retry. | — | Monitor access and offer eligible retries. |
| 1b.09 | — | — | Preserve the operator's place as results change. |

- **1b.01** After a failed preview the summary names the failure and
  counts the outstanding servers. The first unfinished task opens. The
  administrator can start with either key authorisation or identity
  verification and completed tasks collapse.
- **1b.02** The warning shows the setting to edit, **Copy public key**
  and **View manual setup instructions**. The instructions identify the
  repository, branch, working directory, commands and affected servers.
  Copying preserves the whole key and confirms success. With clipboard
  access blocked the administrator can still select it. Technical details
  retain the original error and omit credentials.
- **1b.03** Repeat with an existing service identity, then with none.
  Preserve the existing identity and create a missing key only once.
  Preview a supported edit, a key already present and a restricted key.
  Only the first offers a new entry. Display the reviewed diff and reject
  an attempt to push it after the branch advances.
- **1b.04** For an unknown server, check the displayed address, port and
  preferred key type. Copy the matching console command. Pasting a full
  fingerprint or one complete output line permits comparison. A match
  reveals a server-specific approval action. Only explicit approval
  saves the key.
- **1b.05** Paste a truncated value, two values and a value differing in
  the middle. None permits approval. Edit a previously matching value
  and check that approval becomes unavailable. Repeat without clipboard
  access. Manual verification requires a deliberate confirmation against
  the complete fingerprint.
- **1b.06** Change a trusted key. The affected server appears first with
  both fingerprints and a distinct replacement action. Change the key,
  saved trust record or destination again during review. The server
  rejects each stale submission. Repeat with an expired form, a missing
  security token and a non-administrator. Trust and waiting work stay
  unchanged in every rejected case.
- **1b.07** Approve the correct host key while sign-in is refused. The
  approval persists and the page directs the operator to authorise the
  deployment key. Make the server unreachable. Show the address, last
  successful check if available and an option to check again.
- **1b.08** With identities verified, close the browser, restart the
  service and repair access on one server at a time from the workstation.
  Background checks discover both repairs, stop once access works and
  clear the obsolete error. Background and manual access checks leave
  trust and the queue unchanged. With only one server ready, retry
  a deployment to that server. The page explains what will run and a
  request needing both servers stays on hold. Repeat with an empty
  queue. The page offers an access check and no deployment retry.
- **1b.09** Use the [browser scenarios](#usability-acceptance-tests) with
  twenty servers. A status change during comparison preserves keyboard
  focus, the expanded row and the pasted value. A changed destination
  still requires a fresh comparison.

### Stage 1c acceptance criteria

Run each check from **Projects** and from the access page. Use the same
branch with the webhook absent, then enabled with a missed notification.
Keep a deployment waiting so that a change to the queue is observable.

| Criterion | provider-core | provider-cli | provider-service |
| --- | --- | --- | --- |
| 1c.01 | — | — | Compare the branch with the managed checkout on both pages. |
| 1c.02 | Evaluate provider key settings. | — | Update the advice for each affected server. |
| 1c.03 | Identify the effective key settings. | — | Show working access at risk from the next change. |
| 1c.04 | Report configuration errors. | — | Distinguish missing branches and lookup failures. |
| 1c.05 | — | — | Discard stale observations. |
| 1c.06 | Keep inspection read-only. | — | Isolate the check from publication and queue changes. |

- **1c.01** Compare an unchanged branch, a newer remote commit, a local
  commit missing from GitLab and divergent histories. Both pages name
  the branch. **Check details** shows the correct relationship, compared
  revisions, last successful check and automatic deployment setting.
  With automatic deployments off, **Check configuration** is the primary
  repository action.
- **1c.02** Push a correction for one of two servers while SSH still
  refuses sign-in. Checking either page removes the obsolete advice for
  that server on both pages without requiring a review. The second server
  still needs the key. Repeat with a restricted key, then with both
  servers configured. Existing restrictions remain visible and neither
  configuration result implies successful access.
- **1c.03** Restore SSH access before pushing the correction. Show
  successful sign-in and identify the server at risk of losing access
  on its next deployment. Neither fact confirms a deployment.
- **1c.04** After a successful comparison, remove the remote branch,
  interrupt a lookup and make the fetched configuration fail evaluation
  in separate runs. Distinguish all three outcomes, retain the last
  success as historical and identify the failing revision when known.
  A successful retry clears only the resolved problem.
- **1c.05** Finish two checks in reverse order. Repeat while changing
  the configured branch, service key or working revision. Older results
  cannot replace a newer result or dismiss a current warning. A failed
  lookup cannot be reported as an up-to-date branch.
- **1c.06** Compare the managed checkout, index, Git references,
  reservations, accepted plan, deployment records, queue and webhook
  settings before and after success and failure. The check changes only
  observations and obsolete setup advice. Repeat while a deployment
  advances the checkout and account separately for the worker's writes.

### Stage 5 acceptance criteria

Start after stages 1b, 1c, 1d, 3a and 4. Use a test GitLab project and two
disposable servers for the complete connection and deployment. Simulate
failures separately and record which checks used a substitute for GitLab.

| Criterion | Core and operations | provider-cli | provider-service and hostenv-ui |
| --- | --- | --- | --- |
| 5.01 | Check any required migration. | — | Connect the repository and register the webhook. |
| 5.02 | — | — | Preserve the operator's automatic deployment preferences. |
| 5.03 | — | — | Recover partial setup and reconcile registrations. |
| 5.04 | — | — | Authenticate and retain notifications during setup. |
| 5.05 | Check the publisher setting. | Suggest a switch when the service is ready. | Check server access and resume eligible requests. |
| 5.06 | Reassess placement, scope and required connections. | — | Hold work requiring unavailable servers. |
| 5.07 | Check reservations and the reviewed source. | — | Advance a clean managed checkout on request. |
| 5.08 | Apply the exact generation and report outcomes. | — | Keep the review, request and target results together. |
| 5.09 | Verify current effects and outstanding targets. | Run the local part of the deployment. | Reconcile notifications with saved requests and observations. |
| 5.10 | Check the plan and deployment outcome. | Finish setup from the terminal. | Show readiness and outstanding work. |
| 5.11 | — | — | Connect Projects, Deployments, Servers and Repository access so the operator can follow a change to each server. |
| 5.12 | — | — | Install the hosted application on a phone and open the correct provider from its icon and a saved link. |

- **5.01** Before connection the administrator sees the GitLab account,
  repository, branch and effect of a push on all servers. Connecting
  registers one provider webhook and opens access setup. An unchanged
  branch causes no activation. If migration is required, setup continues
  after the reviewed migration is published.
- **5.02** Connect without automatic deployments. No provider webhook
  is created, manual checks work and project notifications still work
  independently. Upgrading an existing provider preserves its settings.
- **5.03** Interrupt the clone. The administrator stays on the connection
  page. In a separate run, allow cloning but deny permission to register
  the webhook. The service keeps the clone and access setup continues.
  Correct the permission and retry without replacing the checkout or keys.
  Lose the registration reply and restart. Reconciliation leaves one
  registration, or requests review if several already match.
- **5.04** Push during connection, then publish Hostenv's key change.
  The branch check recovers the intervening update. Reject notifications
  with incorrect credentials, project or branch. A valid delivery
  survives restart while the branch selects local deployment.
- **5.05** Approve identities before and after a manual key deployment.
  With access established and the publisher still set to `"local"`,
  show how to switch and keep deployments waiting. With `"service"`
  selected but access missing, identify the affected servers and link
  to their checks. Once both conditions hold, eligible work resumes
  once. With no waiting request, access checks start no deployment.
- **5.06** Queue a request that needs only `node-a` and another that
  needs both servers. With only `node-a` ready, the first proceeds and
  the second stays pending. Move an environment while the second waits.
  Trace the revised targets and required connections to the library.
  The worker uses that decision unchanged. If a prepared generation's
  starting inputs have changed, the operator sees the difference and
  must prepare the deployment again.
- **5.07** With automatic deployments off and SSH working, check a
  new push before any deployment starts. Show the change and offer
  review even when both servers already accept Hostenv's key. Verify
  that review identifies the affected servers without deploying.
  Select **Update working copy**. Only the clean working copy advances.
  The accepted generation, latest reservations and confirmed deployments
  remain intact. The page still shows which reviewed changes await
  deployment. Repeat with local edits, conflicting history, a concurrent
  push and a handoff pause. Each prevents the conflicting write. Separately,
  review a documentation change and confirm that Hostenv explains why
  no deployment is needed.
- **5.08** With automatic deployments off, select **Deploy changes**
  directly from review. Confirm that the service submits the reviewed
  generation and the targets shown to the operator. After the checkout
  advances, simulate an activation failure on one server. Show the
  checkout update and each server's result. Keep the failed attempt
  beside that server's last confirmed configuration. Retry only
  outstanding work within the original request. Confirm that automatic
  deployments remain off.
- **5.09** Deliver a notification during review, again after a partial
  local deployment and again after the branch selects the service.
  A request already running keeps its identifier. Without local result
  files, the worker verifies the completed target and finishes only
  the remaining work. Repeat with inconclusive observations and check
  the worker identifies the missing evidence. After success a duplicate
  notification causes no activation and a later push remains queued.
  Repairing registration explains and processes the backlog without
  redeploying completed work.
- **5.10** Complete the [first connection and command-line scenarios](#usability-acceptance-tests).
  The operator can identify outstanding work on either interface and
  finish setup after leaving the browser.
- **5.11** Check the [layout and actions](provider-service-information-architecture.md#layout-and-actions)
  on the four administrator pages. Complete the [project, deployment, server and access tasks](provider-service-information-architecture.md#how-to-test-the-design)
  on the running service. Include the outstanding outcomes from
  [1d.10](provider-service-repository-access-assessment.md#decision-on-1d10)
  and the [unaided administrator exercise](#usability-acceptance-tests)
  transferred from [3a.08](provider-ui.md#stage-3a-acceptance-criteria).
  Confirm that returning from history or cancelling a review restores
  the operator's place with fresh results. A new project's configured
  version must never appear as a confirmed release before verification.
  Deploy a release that changes only the project environment. The
  server's last confirmed configuration stays unchanged.

  Repeat the affected stage 1c and 1d checks on Servers, including a
  missed notification, a failed check and a late result. Verify that
  granting access alone leaves automatic updates unchanged. Import a
  project with a fixed revision. No webhook is created. Add another
  project through GitLab and check that the administrator can see
  [what a push can deploy](provider-service-information-architecture.md#what-a-push-can-deploy)
  before confirming. Simulate a failed registration and retry with the
  existing sign-in. Confirm one webhook for the second project and no
  change to the first.
- **5.12** On a physical phone, use a supported mobile browser to install
  the hosted application. Close the browser and launch Hostenv from its
  home screen icon. Check that the correct provider opens. Save a link
  to **Deployments**, sign out and follow the link. After sign-in, the
  same provider's **Deployments** page should open. Repeat with a
  different `uiBasePath`. Record the device, operating system, browser
  version and results for each path. This completes the installation
  check transferred from [3a.10](provider-ui.md#stage-3a-acceptance-criteria).

### Usability acceptance tests

Ask an administrator unfamiliar with Hostenv to answer the
[three setup questions](#usability-criteria) without prompting. Record
where they need help. Test both screens as they become available with
a keyboard and at a width of 320 CSS pixels. Status must be clear without
colour. Long addresses, keys and recovery instructions wrap without
changing copied text. Only a diff or log may scroll horizontally.

- **Several problems at once (1b.09).** Show a failed key preview and
  several unverified servers in a list of twenty. The administrator
  should spot the failure and the next action without opening a log.
  They should find the comparison instructions before any action to
  trust the server. After a match, the fingerprints remain more prominent
  than the approval button.
- **Returning after several months (1b.09).** Change one previously
  trusted server's key. The administrator should reach that server
  directly from **Projects**, see the old and new fingerprints together
  and recognise why the change needs investigation. Completed setup tasks
  stay collapsed.
- **First connection (5.10).** Connect a test repository, recover from
  a failed preview and check two servers. Give the administrator a
  mismatched fingerprint for one server. They should identify which
  servers a push affects, explain why the fingerprints matter and leave
  the mismatched key unapproved.
- **Finishing from the command line (5.10).** With server identities
  verified, copy the public key and close the browser. Add the key,
  deploy from the workstation and publish the correction. Check
  readiness from the CLI, then set `provider.deployment.publisher` to
  `"service"` and push the change. The CLI shows the publisher and
  the results of the hosted requests.
  Hostenv clears the obsolete error and resumes only outstanding work
  without asking the operator to reopen the page, dismiss a warning or
  retry a deployment.
- **Following a change (5.11).** Run the [unaided walkthrough](provider-service-information-architecture.md#unaided-walkthrough)
  once review, deployment and recovery are available. Keep identifying
  a push and applying it as separate tasks. Include a large project
  list and a permission that could let a production deployment resume.
  Ask the administrator to complete the [administration tasks](provider-service-usability.md#acceptance-tests)
  without a tour or hints. Record what they expect before each decision,
  where they need help and what the service actually changes. Report
  these observations separately from automated browser results.
