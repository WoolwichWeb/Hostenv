# Set up automatic deployments with the Hostenv provider service

A hosting provider keeps its server and project configurations in a Git
repository. Hostenv uses them to prepare a deployment plan that says
what runs on each server. An operator can [run Hostenv locally](provider-operation.md)
or install the provider service on a server. The hosted service can
deploy changes automatically when someone updates a branch on GitLab.

This proposal covers the first sign-in to the hosted service and the
controls administrators need afterwards. The operator has already
deployed the service using their existing access to the servers. They
now need to give the service access of its own.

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
was closed. Keep the existing actions for retrying waiting deployments
and explain when approving a key will retry them. A background check
alone must leave the queue untouched at this stage.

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
can use it even if the access page still has its original layout.

### Completing setup in stage 5

The screens below show the full workflow. Once Hostenv can track
[who controls deployments](provider-operation.md#transfer-responsibility)
and what each server has received, it can safely resume outstanding
work. Stage 5 also lets administrators review and apply repository
changes and sets up automatic deployments when they connect GitLab.
Until then, keep the existing option to enable automatic deployments
on **Projects**.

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
changes made during setup.
Show any waiting work on the access page. Connecting an unchanged branch
should leave the servers alone. Existing installations should keep their
current deployment settings when the service is upgraded.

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
transfer control as part of setup, show progress instead. The service
should retain the results of both the local deployment and its own
connection checks.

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
and show which requests are waiting for the transfer.

Before starting a deployment, the worker should check every connection
it needs, including any servers it must contact to discover the current
configuration. If access is blocked, save those targets with the waiting
deployment. For example, a project that needs access only to `node-a`
can proceed while `node-b` awaits approval. A deployment to both must
wait.

Before an [automatic retry](provider-plan-generations.md#retrying-automatic-deployments),
check the request against the current accepted plan. Recalculate the
connections if an environment has moved. A request for an exact reviewed
generation must still match that review. Preserve the requested scope
and respect any pause for a service move or recovery. If there is nothing
waiting, a successful check simply updates the page.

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

Compare incoming work with the deployment history, even if a manual
refresh has already advanced the working copy. Recognise Hostenv's own
commits and changes already verified by the local installation before
transfer. Keep any other pushes and outstanding targets. For example, a
successful key deployment to one server cannot clear pending work for the
second server.

## Implementation and acceptance tests

Update the [quickstart](../provider-service-quickstart.md) and
[service reference](../provider-service-reference.md) as the screens
change. Use the [service tests](../../packages/hostenv-provider-service/Test.hs)
for comparison and status rules and the
[webhook queue tests](../../packages/hostenv-provider-service/test-webhook-queue.sh)
for GitLab, SSH and restart scenarios.

### Tests for the initial improvements

- **Stage 1b.** Test copying, pasting, manual comparison, a mismatch in
  the middle of a fingerprint, replacement after rotation and a key
  changing during review. Confirm that an expired form, a non-administrator
  or a stale comparison cannot change trust. Define the provider's keys
  outside `flake.nix`, close the browser and fix a failed preview by
  deploying the key manually. Check that Hostenv detects restored access
  and clears the error without requeuing work in the background. Repeat
  with an existing SSH identity and check that Hostenv preserves it.
- **Stage 1c.** Push a manual key fix while the webhook is absent. Select
  **Check for updates** and confirm that the advice to add the key
  disappears before review or deployment. Repeat with a key configured
  for only one server, a configuration Hostenv cannot evaluate, a missing
  branch and a failed lookup. Check that the page distinguishes each
  outcome. Repeat with automatic deployments enabled and a missed
  notification. In every case check that the working copy, deployment
  records, queue and webhook settings remain unchanged.

### Tests for automatic setup in stage 5

Before enabling automatic deployments on connection, verify that the
service can hold incoming work and recognise what the operator has
already deployed.

1. Test approval both before and after a manual deployment. Confirm that
   a successful sign-in while the workstation controls deployments leaves
   waiting work on hold. Close the browser, restart the service and check
   that eligible work resumes once after transfer. Move an environment
   while it waits and check that the retry uses its new server. Verify
   that granting access alone starts no deployment.
2. Review a manual fix and update the working copy without changing the
   selected generation or deploying. Repeat with a conflicting local edit
   and a push during review. Verify that the service neither loses work
   nor performs it twice when notifications resume.
3. Test a new connection, migration, insufficient permissions, a lost
   GitLab reply and a push during setup. Check that retries leave one
   registration. Connect another provider with automatic deployments off
   and confirm that its project notifications still work. Verify that the
   service checks each notification's credentials, project and branch.
   If someone pushes during setup, their change should still deploy when
   Hostenv publishes its own key change.

Use a test GitLab project and two disposable servers to check that an
actual push waits for access and deploys the expected revision once the
service controls deployments and both servers are ready.

### Usability acceptance tests

Use the [three setup questions](#usability-criteria) to assess each
scenario. Ask the administrator to explain what they see before giving
them any help.

- **First connection.** Ask an administrator unfamiliar with Hostenv to
  connect a test repository, recover from a failed preview and check
  two servers. Give them a mismatched fingerprint for one server. They
  should be able to identify which servers a push affects, explain why
  the fingerprints matter and leave the mismatched key unapproved.
- **Several problems at once.** Show a failed key preview and several
  unverified servers in a list of twenty. The administrator should spot
  the failure and the next action without opening a log. In the first
  expanded row, they should find the comparison instructions before
  encountering any action to trust the server. After a match, check
  that the fingerprints remain more prominent than the approval button.
- **Returning after several months.** Change one previously trusted
  server's key. The administrator should reach that server directly from
  **Projects**, see the old and new fingerprints together and recognise
  why the change needs investigation. Completed setup tasks stay
  collapsed.
- **Finishing from the command line.** With server identities already
  verified, copy the public key and close the browser. Add the key,
  deploy from the workstation, authorise the transfer and publish the
  correction. Check that the CLI reports the transfer and deployment
  results. Hostenv should clear the obsolete error and resume only
  outstanding work without asking the operator to reopen the page,
  dismiss a warning or retry a deployment.

In a browser, check both screens with a keyboard and at a width of 320 CSS
pixels. Status must be clear without colour. Long addresses, keys and
recovery instructions should wrap without changing copied text. Keep the
proposed changes visible for review and logs under **Show technical
details**. Where line breaks carry meaning, confine horizontal scrolling
to the diff or log itself.
