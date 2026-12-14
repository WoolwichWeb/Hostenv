# Set up automatic deployments with the Hostenv provider service

A hosting provider keeps its server and project configurations in a Git
repository. Hostenv uses them to prepare a deployment plan that says
what runs on each server. An operator can [run Hostenv locally](provider-operation.md)
or install the provider service on a server. The hosted service can
deploy changes automatically when someone updates a branch on GitLab.

This proposal covers the first sign-in to the hosted service and the
controls administrators need afterwards. The operator has already
deployed the service using their existing access to the servers. They
now need to give the service access of its own. A [temporary local
session](provider-operation.md#local-operation) opens the operator's
provider directly and skips this GitLab setup.

Today, an administrator who signs in for the first time has to piece
together instructions from three screens. The connection page tells them
to set up GitLab notifications later on **Projects**. The next page,
**SSH host keys**, asks them both to give Hostenv access to the servers
and to verify each server's identity. If Hostenv cannot edit the provider
configuration, the instructions for granting access can run off the edge
of the page. Even after the administrator fixes the problem from the
command line, the page can still show the old error and a deployment can
remain on hold.

The proposed setup has two screens. On the first, the administrator
connects the repository and Hostenv arranges for GitLab to send push
notifications unless the administrator opts out. The second shows which
servers need attention and when waiting deployments can resume.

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

The existing provider service can deliver two improvements while work on
the shared deployment code continues. The [implementation roadmap](README.md#progress)
tracks them separately so that either can ship first.

### Stage 1b. Deployment access

Replace **SSH host keys** with [Set up deployment access](#set-up-deployment-access).
Show progress, separate failures from technical output and give the
administrator a copyable public key and practical recovery instructions.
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

Add [Check for updates](#check-for-provider-updates) to **Projects** and
the access page. Show the branch, the last successful check, how the
service's copy compares with GitLab and whether automatic deployments
are enabled. When an administrator pushes a corrected deployment key,
show which server configurations include it. Report separately whether
Hostenv can sign in to each server.

The check works with or without a webhook. It leaves the working copy,
deployment records, queue and GitLab settings alone. The administrator
can use it even if the access page still has its original layout. The
[stage 1c criteria](#stage-1c-acceptance-criteria) cover both pages.
Reviewing a deployment and updating the working copy follow in stage 5.

### Completing setup in stage 5

The screens below show the full workflow. Stage 5 combines the access
page and repository check with [deployment records](provider-operation.md#keep-the-repository-and-deployment-records-distinct)
and [transfers of responsibility](provider-operation.md#transfer-responsibility).
It adds review and application of repository changes, automatic GitLab
registration and automatic resumption of eligible work. Until then,
keep the existing option to enable automatic deployments on **Projects**.

## Connect the provider repository

The first screen should make the scope of automatic deployment clear
before the administrator connects the repository. For example, a provider
deploying from `main` would see the following after signing in to GitLab.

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
> **Connect repository** · **Switch account**

When a Hostenv administrator selects **Connect repository**, Hostenv
should check the GitLab account and project against the configured GitLab
host and repository, then clone the chosen branch. Using the same GitLab
authorisation, Hostenv should register a
[webhook in the GitLab project](https://docs.gitlab.com/user/project/integrations/webhooks/).
This tells GitLab where to send push notifications. The setup guide
should cover the permissions needed to push to the branch and manage
webhooks, and explain how to restrict who can push or merge.

Give providers who want to control the timing of each deployment a
**Connect without automatic deployments** option. In that case, skip
registration and show how to [check for updates](#check-for-provider-updates).
This choice applies to the provider branch. Each project's own GitLab
notifications still control deployments for that project.

The administrator should go straight to **Set up deployment access**.
Older repositories may first need to switch to Tack, the tool Hostenv
uses to record project revisions. In that case, Hostenv should continue
setup automatically after the administrator reviews and publishes the
migration.

For automatic deployments, register the webhook as soon as the service
can save notifications. Check the branch again afterwards to catch
changes made during setup. Show waiting work on the access page.
Connecting an unchanged branch should leave the servers alone. Existing
installations should keep their deployment settings when the service is
upgraded.

While the operator's workstation still controls deployments, the hosted
service can inspect the repository, propose changes and check access.
It holds incoming deployments until the operator has
[transferred responsibility](provider-operation.md#transfer-responsibility).
Show which installation is in charge and where to finish the transfer.
Keep this decision separate from GitLab registration so that a provider
can use the hosted service for manual deployments even if automatic
deployments are disabled.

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

For a temporary service failure, Hostenv should retry automatically and
show when it will try again. If GitLab might have accepted a request
before the connection failed, check for the existing registration before
creating another. If several match, link to the project's **Settings →
Webhooks** and explain which address to check. Keep the outstanding task
visible on the access page and on **Projects** across restarts. A
successful retry should clear it without repeating the clone or replacing
any SSH keys. Keep the option to repair the registration on **Projects**
for administrators who later change the service address or lose a webhook.

## Set up deployment access

Hostenv connects to servers over SSH. Each server uses Hostenv's public
deployment key to decide whether to let the service sign in. Hostenv uses
the server's host key to check that it has reached the right machine.
Explain each key's purpose beside the relevant controls. The administrator
can complete the two tasks in either order.

Start with a summary of the work still to do. In this example the
operator's workstation still controls deployments and Hostenv could
not edit the configuration.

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
> Your workstation still controls deployments. When you deploy the key,
> choose **Move deployments to the hosted service** to let Hostenv take
> over.

Adapt the summary as the work progresses. If the operator has already
authorised the transfer, show its progress. Once the service has taken
over and only server access is outstanding, the message might read
**One deployment is waiting for access to node-b. It will resume
automatically when Hostenv can sign in.** If another task still blocks
deployment, name it and link to it.

Each heading should lead to the corresponding controls. Expand the first
outstanding task and give its next action visual priority. Collapse
completed tasks so that an administrator returning to verify a new server
can go straight to it. Keep **Back to projects** available throughout.

### Authorise Hostenv's deployment key

If the service account already has an SSH identity, Hostenv should try
it first. Otherwise it should generate a key pair once, keep the private
key with the service account and display the public key. **Copy public
key** should copy the complete line and confirm that it was copied. If
the browser blocks copying, leave the key selectable.

**Preview deployment key change** should fetch the latest provider
branch and check for the key in a separate copy of the configuration.
If the effective plan already includes the key, show which servers
still need access and skip the edit. Otherwise prepare the change.
Hostenv should preserve existing keys and restrictions and check that
the plan includes the new key for each intended server. Show progress
while the preview runs, then display the target branch and the changes
to both the configuration and the plan.

**Commit and push deployment key** should send the reviewed change to
GitLab. Keep the current generation selected until the operator deploys
the change. If the branch has moved, offer **Prepare again** for a fresh
review. Keep **View manual setup instructions**
available for administrators who prefer to make the change themselves.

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

**View manual setup instructions** should use the configured repository,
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
   preview the change with `nix run .#hostenv-provider -- deploy --dry-run`.
   Check that each intended server includes the public key. Resolve any
   unexpected changes, such as a project moving to a different server
   or an account being removed.
3. Use your existing deployment access to apply the configuration.
   This command prepares the plan and deploys to **all servers**.

   ```sh
   nix run .#hostenv-provider -- deploy
   ```

   To apply the key to one server first, use
   `nix run .#hostenv-provider -- deploy --node=node-a`. Replace `node-a`
   with the server name shown on the access page. The other server will
   still need the change. If deployment fails, check
   [which stages completed](../provider-reference.md#a-plan-or-deployment-failed)
   before retrying.
4. If you changed the configuration, commit it with any updated
   reservations and dependency locks. Publish the reviewed changes
   through your usual Git workflow so future deployments retain the key.
   When automatic deployments are enabled, a push to `main` can affect
   **all servers** even if you used `--node` locally.

When the deployment succeeds, show the offer to **Move deployments to
the hosted service** on the workstation. If the operator already chose to
transfer control as part of setup, show progress instead. After the
transfer, the service should show the results of both the local
deployment and its own connection checks.

If the hosted service already controls deployments, an ordinary CLI
request runs there too. If it has lost access to a server, show which
account was refused and how to restore its access using an existing
administrator account on that server. If the service itself is unavailable,
link to [recovery of deployment control](provider-operation.md#transfer-responsibility).
Never suggest retrying the same deployment through an account that still
cannot sign in.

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
row should guide the administrator through these steps.

1. Open the trusted console for `node-b`, for example through the hosting
   provider's control panel. Run the command shown beside **Copy command**.

   ```sh
   sudo ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
   ```

2. Paste the `SHA256:` fingerprint or the full line of output into
   **Fingerprint from the server console**. Hostenv should display the
   full **Fingerprint received by Hostenv** alongside it. **Verify
   fingerprint** should compare the complete values.
3. If the fingerprints match, show **Fingerprints match** and offer
   **Trust node-b**. Explain that approval saves the key and checks
   access immediately.

The command should match the selected key type. If the console does not
support copying, **Compare manually** should let the administrator inspect
the entire fingerprint and explicitly confirm the match before approving.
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

For every change to setup, the service should check the administrator's
session and the form's security token. Approval also requires a full
fingerprint match or explicit manual confirmation for the selected key.
Before saving it, check that the deployment still targets the same server
and address, the saved keys are unchanged and the server still presents
the reviewed fingerprint. If anything has changed, discard the comparison
and ask for a fresh review. Background checks must always leave new and
changed keys for an administrator to approve.

### Check deployment access

After approval, confirm that Hostenv saved the key even if the next
sign-in attempt fails. **Identity verified. Sign-in refused** should lead
to the deployment key instructions. **Server unreachable** should identify
the address and offer a connection check. When Hostenv cannot reach a
server, show when access was last checked successfully, if known.

Hostenv should try to sign in with the same SSH settings and account it
uses for deployment. Run this check after approval, when the page opens
and whenever the administrator selects **Check deployment access**.
While setup or a deployment is waiting for access, the service's
background worker should repeat the check periodically, allowing time
between attempts and limiting how long each connection can take. These
checks should survive a restart and stop once access is confirmed.

For example, suppose the administrator approves both servers, adds
the key by hand and runs `deploy`. As each sign-in succeeds, mark that
server **Access verified**. Once both work, collapse the key instructions
and clear the failed preview. The administrator can finish this task
without returning to the browser to confirm that they ran the command.

A successful sign-in can precede the Git push that preserves the key for
future deployments. Check the latest provider configuration when access
changes. If the proposed plan omits the generated key, explain which
servers could lose access on the next deployment. If GitLab is unavailable,
say when the branch was last checked and offer **Check for updates**.
Keep any unresolved registration or publication error visible.

### Resume each deployment when its servers are ready

Only the installation responsible for deployments can resume waiting
work. While a transfer is pending, the hosted service can confirm access
and show which requests are waiting for the transfer. Once it takes over,
the worker schedules a retry. The [shared provider library](provider-operation.md#stage-1a-extract-the-shared-provider-library)
checks the original request against the accepted plan and the results
already confirmed for each target. It decides which changes are still
needed and which connections they require.

The service checks access to those servers, including any it must
contact to discover the current configuration. If access is blocked,
save those targets with the waiting deployment. For example, a project
that needs access only to `node-a` can proceed while `node-b` awaits
approval. A deployment that requires both must wait.

If placement changes while a request waits, the library reassesses its
scope and connections before an [automatic retry](provider-plan-generations.md#retrying-automatic-deployments).
A request for an exact reviewed generation must still match that review.
Keep deployments paused during a transfer or recovery. If there is
nothing waiting, a successful check simply updates the page.

As results arrive, update the page without losing keyboard focus,
collapsing a row under review or clearing a pasted fingerprint. Once all
required connections work, show **Deployment access verified** and a
link to **Projects**. There, **Deployment status** should distinguish
waiting, queued, running, failed and successful deployments and identify
the affected revision. For each server blocking a deployment, link
directly to the relevant check or key review from **Projects**.

## Check for provider updates

After setup, an operator may change the configuration on a workstation
and push it to GitLab while notifications are unavailable. The service's
copy can then be several commits behind. Give the operator the same
**Provider repository** controls on **Projects** and on the deployment
access page. They should be able to check their fix without signing in
to the server or editing the service's working copy by hand.

For example, a provider that manages deployments manually might see this
after a check.

> **Provider repository**
>
> **example/hosting** · Branch **main** · Checked a minute ago
>
> GitLab has two newer commits. Automatic deployments are off.
>
> **Review changes** · **Check for updates** · **Enable automatic deployments**

Show a short description of the most recent change. Expandable details
should identify the revision on GitLab, the revision in Hostenv's working
copy, the selected [generation](provider-plan-generations.md) and the
last confirmed deployment for each affected server. A generation is a
saved copy of the plan, configuration and locked software revisions.
For example, after updating the working copy, the page might say
**Repository up to date. Changes to two servers await deployment.**

### Check, review and apply changes

1. **Check for updates** fetches the configured branch and compares it
   with Hostenv's copy. Report the last successful check, whether the
   copy is current and any work already queued. Reading the branch
   leaves the working copy, selected generation, webhook and deployment
   queue unchanged.

   During setup, evaluate the fetched configuration in a separate
   directory to check which servers include Hostenv's deployment key.
   As soon as Hostenv confirms the key is present for a server, clear
   the failed preview and the instructions to add it for that server.
   Apply the same rule when Hostenv checks the branch automatically.
   Show any remaining task, for example **Key configured for node-b.
   Verify its identity to check access.** Check sign-in separately once
   the server's identity is verified. If evaluation fails, identify the
   revision Hostenv could not check and offer a retry.

   Keep the most recent successful comparison with its time, repository,
   branch, revisions and the key it checked. If a later check fails, show
   the failure and label the earlier result as historical. Discard a
   late result if a newer check has finished or the inputs have changed.
   Never clear a current warning on the strength of a stale comparison.

2. **Review changes** prepares a plan from the fetched revision in a
   separate directory. Compare it with the accepted plan and confirmed
   deployments, even when the working copy is up to date. Show the
   affected servers, moves, removals and revision changes. Include the
   result of the deployment key check for each intended server.
3. **Update working copy** brings the service's copy to the reviewed
   revision without publishing a generation or starting a deployment.
   Show this option when the operator wants Hostenv to use the new
   configuration for future work. Preserve the last accepted plan and
   deployment records. Continue to show any changes still awaiting
   deployment.
4. **Deploy changes** applies the reviewed generation once the hosted
   service controls deployments. Show the branch, revision and full set
   of affected servers before submission. This action includes updating
   the working copy, so the operator can go straight from review to
   deployment. If deployment fails after the copy advances, show both
   outcomes and offer to retry the outstanding work.

Only a Hostenv administrator can request these operations. Before changing
the working copy, take the same lock used by the worker and check the
branch and reviewed revision again. Advance a clean checkout only when
its history leads directly to the reviewed revision. Preserve newer
reservations, pending proposals and recovery records. If local edits,
conflicting history or a newer push prevent the update, keep the existing
copy, identify the difference and offer a fresh comparison. Report a
missing branch separately from a failed lookup.

### Account for automatic deployments

The service should use one comparison of the provider branch for
on-demand checks and automatic updates. The webhook setting determines
what happens when a notification arrives.

| Situation | What the operator sees |
| --- | --- |
| Automatic deployments enabled | Show the latest notification and deployment status. Keep **Check for updates** available if a push appears to have been missed. |
| Automatic deployments off | Give **Check for updates** priority. Offer **Enable automatic deployments** separately, with the same explanation of scope as on first connection. |
| Registration failed or GitLab could not confirm it | Keep manual checks available whenever repository access works. Show **Retry GitLab setup** and explain what failed. |
| A deployment is queued or running | Show its progress and link to the affected revision. A second request for the same work follows the existing deployment. |
| Access is missing or the service is moving | Explain the hold and link to the outstanding task. Allow inspection while keeping any conflicting changes paused. |

Keep **Check for updates** available even when the last check found
no changes. A saved webhook address alone cannot confirm delivery. If
the check finds an outstanding change, let the operator review and deploy
it without recreating the webhook. Before enabling or repairing automatic
deployments, explain that Hostenv will check the branch and deploy any
outstanding changes to all servers. If a notification arrives during
review and the worker applies the change, show the result in place of
the deployment button.

Use the library's deployment records to compare incoming work with the
confirmed result for each target, even if a manual refresh has already
advanced the working copy. Recognise Hostenv's own commits and changes
verified on the workstation before transfer. Keep any other pushes and
outstanding targets. For example, a successful key deployment to one
server cannot clear pending work for the second server.

## Implementation and acceptance tests

Update the [quickstart](../provider-service-quickstart.md) and
[service reference](../provider-service-reference.md) as the screens
change. Use the [service tests](../../packages/hostenv-provider-service/Test.hs)
for comparisons and the [webhook queue tests](../../packages/hostenv-provider-service/test-webhook-queue.sh)
for requests, Git operations and restarts. Include both the visible
outcome and the resulting trust, repository or queue records in the
[assessment for each stage](README.md#assessing-a-stage).

### Stage 1b acceptance criteria

Use an existing provider connection. Start with two servers whose
identities need verification and define the deployment key list outside
`flake.nix` so that Hostenv can read it but cannot edit it automatically.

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
  clear the obsolete error. A background or manual access check neither
  approves a key nor requeues work. With only one server ready, retry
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

- **1c.01** Compare an unchanged branch, a newer remote commit, a local
  commit missing from GitLab and divergent histories. Both pages show
  the correct relationship, branch, compared revisions, last successful
  check and automatic deployment setting. With automatic deployments
  off, checking for updates is the primary repository action.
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

Start after stages 1b, 1c and 4. Use a test GitLab project and two
disposable servers for the complete connection and deployment. Simulate
failures separately and record which checks used a substitute for GitLab.

- **5.01** Before connection the administrator sees the GitLab account,
  repository, branch and effect of a push on all servers. Connecting
  registers one provider webhook and opens access setup. An unchanged
  branch causes no activation. If migration is required, setup continues
  after the reviewed migration is published.
- **5.02** Connect without automatic deployments. No provider webhook
  is created, manual checks work and project notifications still work
  independently. Upgrading an existing provider preserves its settings.
- **5.03** Fail cloning, then separately deny permission to register
  the webhook. The first failure keeps the administrator on the connection
  page. The second preserves the clone and lets access setup continue.
  Correct the permission and retry without replacing the checkout or keys.
  Lose the registration reply and restart. Reconciliation leaves one
  registration, or requests review if several already match.
- **5.04** Push during connection, then publish Hostenv's key change.
  The branch check recovers the intervening update. Reject notifications
  with incorrect credentials, project or branch. A valid delivery
  survives restart while the workstation still controls deployments.
- **5.05** Approve identities before and after a manual key deployment.
  With access established but transfer pending, show where to finish the
  transfer and keep hosted work on hold. With control transferred but
  access missing, identify the affected servers and link to their checks.
  When both conditions hold, eligible work resumes once. With no waiting
  request, access checks start no deployment.
- **5.06** Queue a request that needs only `node-a` and another that
  needs both servers. With only `node-a` ready, the first proceeds and
  the second stays pending. Move an environment while the second waits.
  Trace the revised targets and required connections to the library.
  The worker uses that decision unchanged. A stale exact review stops
  for a new review.
- **5.07** With automatic deployments off, review a pushed change and
  select **Update working copy**. Only the clean working copy advances.
  The accepted generation, latest reservations and confirmed deployments
  remain intact. The page still shows which reviewed changes await
  deployment. Repeat with local edits, conflicting history, a concurrent
  push and a handoff pause. Each prevents the conflicting write.
- **5.08** Select **Deploy changes** directly from review. Confirm that
  the reviewed source and targets are used. Fail activation on one
  server after updating the checkout. Show the successful update and
  separate server results. Retry only outstanding work.
- **5.09** Deliver a notification during review, again after a partial
  local deployment and again after transfer. A request already running
  keeps its identifier. The hosted worker skips the target verified
  locally and completes only the remaining work. Repeat after success.
  No activation repeats and a later push remains queued. Repairing
  registration explains and processes the backlog without redeploying
  completed work.
- **5.10** Complete the [first connection and command-line scenarios](#usability-acceptance-tests).
  The operator can identify outstanding work on either interface and
  finish setup after leaving the browser.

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
  deploy from the workstation, authorise the transfer and publish the
  correction. The CLI reports the transfer and deployment results.
  Hostenv clears the obsolete error and resumes only outstanding work
  without asking the operator to reopen the page, dismiss a warning or
  retry a deployment.
