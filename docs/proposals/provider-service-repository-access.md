# Stage 1d. Repository access

A hosting provider keeps its server configuration in a Git repository.
That configuration can refer to other repositories, including private
projects. When connecting an existing provider to Hostenv, the operator
should be able to sign in to GitLab once and approve all the repositories
listed by the provider in one step. A private project may reveal further
dependencies once Hostenv can read it.

Suppose the provider repository, `example/hosting`, lists a private
project, `example/shop`. Hostenv can fetch the latest provider branch
and still fail to prepare a deployment because it cannot read the shop's
configuration. The operator needs to know which repository needs
attention and what to do next.

| What the operator needs to know | Where to look |
| --- | --- |
| Which version of the shop does the provider use? | **Provider configuration** lists the repository and the revisions used for production and testing. |
| Can Hostenv read the shop's source code? | **Repository access** shows whether Hostenv can fetch it. |
| Will GitLab tell Hostenv about a push to the shop? | **Automatic updates** shows whether the project has push notifications enabled. |

This [stage of the roadmap](README.md#1d-repository-access) covers the
hosted service. It uses the operator's existing GitLab sign-in for
private repositories on configured GitLab hosts. Public repositories
on other hosts remain usable. [Local deployments](provider-operation.md#local-operation)
continue to use the operator's own Git and Nix settings.

## Connect a provider

After cloning the [provider repository](provider-service-setup.md#connect-the-provider-repository),
Hostenv offers a review of the repositories that need approval. On an
existing installation, **Review all repositories** under **Repository
access** opens the same review.

> **Review all repositories**
>
> Hostenv will read these repositories as **alex** on **gitlab.com**
> and renew access automatically.
>
> **3 repositories selected** · **Show repositories**
>
> **Allow access**

If the operator's GitLab account can read all the private repositories
listed here, one click on **Allow access** covers the whole list.
Hostenv selects all the new uses on that GitLab host by default and
keeps existing account assignments. Public repositories need no approval.
If there is nothing to approve, setup continues without this prompt.

**Show repositories** lists each repository once, with its full path
and the projects that use it. The operator can deselect a repository
or an individual project beneath it. If the provider itself also uses
the repository, the operator can review that use separately.

**Allow access** checks each selection with the account shown. If Alex
can read two of the three repositories, Hostenv saves those permissions
and shows what to do about the third. The operator can return to the
review after closing the browser or restarting the service.

### Find the repositories before evaluating the provider

Tack records which versions of the source code the provider uses.
Each named source is called a pin. The shop might have three pins for
its project configuration, production code and test code. In the
directory containing the provider's `flake.nix`, `.tack/pins.toml`
declares the pins and `.tack/pins.lock.json` records the chosen revisions.

The shared provider library reads both files directly at the revision
being checked. It parses the project, environment and infrastructure
pins without running the provider's Nix code or updating the lock. It
groups references by host and repository path and keeps the names and
revisions of all the pins. A `gitlab:` reference and the equivalent
`git+https:` clone address belong together.

Some dependencies only become apparent during evaluation. If Hostenv
discovers another private repository, or cannot tell which project
needs it, it stops the affected check and identifies the input. The
operator can review the new use or correct the declaration. Hostenv
must never infer permission from a pin name alone.

Starting the service and listing projects currently depend on Nix
evaluating `lib.provider.tackProjects`. The review must be available
before that step, including after a restart. Once the necessary access
is in place, setup continues automatically with the configuration checks.

If a file is unreadable or a declaration and its lock disagree, identify
the file and affected pin where known. Offer to check the branch again
after the operator corrects it. Never treat an unreadable list as empty.

An older provider may need to [migrate to Tack](../provider-service-reference.md#migrate-in-the-provider-service).
The importer uses Nix to read the input declarations from `flake.nix`.
Hostenv offers the access review for those declarations before Tack
fetches the sources, then checks the resulting lock against the review.
The operator still reviews the migration before publishing it.

### Private dependencies declared by a project

A customer can declare a private GitLab input in their project's
`.hostenv/flake.nix` and commit the corresponding `.hostenv/flake.lock`.
The provider need not repeat the declaration in Tack.

Once Hostenv can read the project, it inspects the lock file beside
the project's `flake.nix` at each selected revision, including production
and test. A `follows` setting can redirect an input to another pin.
Hostenv checks the repository and revision the project will actually use.

If this reveals further private dependencies, Hostenv lists the new
uses together for approval with the same GitLab sign-in. It names each
project, input and repository. The first approval still stands and
covers only the uses shown in that review. Hostenv checks access before
fetching a private dependency or using a cached copy.

## Manage access on Projects

Each row shows a project used by the provider. For example, the
shop can be deployed at its recorded revision while automatic updates
are off.

| Project | Hostenv read access | Automatic updates |
| --- | --- | --- |
| example/shop | Available | Off · **Set up automatic updates** |
| example/library | Available | Enabled |
| example/museum | Access required · **Review access** | Off · **Set up automatic updates** |
| example/catalogue | Private Bitbucket repositories aren't supported yet | Unavailable |

If two hosts have the same path, show the host beside the path.
**Review access** opens a [single decision](provider-service-usability.md#usability-requirements)
for that project. It identifies the host, account and last check.
Keep the pins and revisions available on request.

**Repository access** groups repositories by the provider or project
that needs them. The administrator can inspect a shared dependency,
grant access or **Remove access** for one project. In the full review,
list shared dependencies under **Other repositories**. If only one of
two projects has access, show **Access granted for 1 of 2 projects**
and identify which one needs attention.

**Set up automatic updates** opens a separate review for creating a
project webhook, which tells GitLab where to send push notifications.
Changing read access leaves the webhook setting alone. A project with
updates enabled can therefore have an update waiting for access.
The [stage 5 review](provider-service-information-architecture.md#repository-access)
names the affected environment beside the approval button and shows
whether the waiting deployment can proceed after the checks run.

### When a repository cannot be read

Show the affected repository and the next action beside the failure.
Keep the original error under **Check details** for server configuration
and **Show technical details** for access reviews. Remove secrets.

| What happened | What the operator sees or can do |
| --- | --- |
| Hostenv needs permission for a new repository or project | **Access required** · **Review access** for the proposed use. |
| There is no connection to the configured GitLab host | **Sign in to GitLab** on the indicated host. |
| GitLab has revoked the authorisation or refused renewal | **Sign in again** with the named account on that host. |
| GitLab refused access or returned 404 | **Repository unavailable** · Check the path and the account's permissions in GitLab, then **Check again**. A private repository can return 404. |
| The repository is readable but the requested revision is missing | Show the pin and revision. Check the lock against the repository history. |
| GitLab is temporarily unavailable or has asked Hostenv to slow down | Show when Hostenv will retry. Keep the last successful result with its date. |
| A private repository uses an unsupported service | Name the service and explain that Hostenv cannot sign in to it yet. |

Only a successful read confirms access. Finding a project in GitLab's
directory or using a cached copy cannot confirm that the account can
still read it. If a check is inconclusive, keep the last result marked
as historical.

### Check configuration

In stage 1d, **Check configuration** shows its results under **Server
configuration** on both **Projects** and **Servers**. It first compares
the provider branch on GitLab with Hostenv's working copy.
[Stage 5](provider-service-information-architecture.md#follow-a-change-from-gitlab)
keeps the check on Servers and shows the latest change alongside the
inventory.

The provider service uses an SSH key, called its **deployment key**,
to sign in to servers. The service keeps the private key. During setup,
an administrator adds the public key to the provider configuration
and pushes the change to GitLab.

Hostenv checks which servers would list that public key among their
authorised keys if the latest provider commit were deployed. This lets
the administrator spot a missing entry before deploying. Hostenv checks
separately whether it can sign in to each server now.

For example, the provider keeps its list of authorised SSH keys in a
private repository called `example/server-settings`. A new commit in
`example/hosting` selects a newer version of that list. Hostenv can
compare the commits even if it cannot read the list.

> **Server configuration check blocked**
>
> Hostenv needs to read **example/server-settings** to see which
> servers list its public SSH key in the new configuration.
>
> **Review repository access**

The comparison remains available separately.

> **Server configuration**
>
> **example/hosting** · Branch **main**
>
> Hostenv read the latest change on GitLab.
>
> **Check configuration** · **View server details**
>
> ▸ Check details

Open **Check details** to see the latest commit on GitLab, the revision
in Hostenv’s working copy and how many commits separate them. Reading
the branch alone cannot confirm which servers authorise the key.

Hostenv evaluates each server's `provider.deployPublicKeys`
setting in a separate copy of the fetched configuration. It looks for
its public key after applying any overrides and reports any restrictions
on the key. If the list is independent of `example/shop`, Hostenv checks
it without fetching the shop's repository.

Keep the [stage 1c safeguards](provider-service-setup.md#stage-1c-acceptance-criteria).
A failed evaluation leaves the new Git comparison visible and the last
complete result marked as historical. It cannot clear a key warning.
SSH sign-in and deployment results remain separate.

Restoring access automatically repeats the check. If the branch has
moved, Hostenv compares the new revision and asks for any additional
permissions it needs. The check leaves the working copy, deployment
plan, queue and webhooks untouched. The worker applies the
[usual rules for resuming work](provider-service-setup.md#resume-each-deployment-when-its-servers-are-ready)
to any waiting deployment.

## Which account may read a repository?

GitLab uses OAuth to let Hostenv act on a user's behalf. When the user
signs in, GitLab issues an access token for requests and a refresh
token to renew access while the user is signed out.

The service already asks GitLab for the [OAuth permissions](https://docs.gitlab.com/integration/oauth_provider/)
`api` and `read_repository`. These cover more than reading one project.
Hostenv controls where it may use the token through two separate records.

| Record | What it identifies |
| --- | --- |
| Account connection | The Hostenv user, the Git service and its address, and the account's permanent ID there. Hostenv keeps the tokens with this connection. |
| Permission to read | The provider, the project or provider configuration that needs the source, the repository and the ID of the approved connection. |

Hostenv gives each connection its own permanent ID. A change of
username, a new sign-in to the same account, token renewal and a move
to another server all preserve that ID. Two accounts on the same
GitLab host have different connection IDs, even if one person owns
both. Hostenv always uses the connection named in the permission.
A more recent sign-in cannot change that choice.

One click on **Allow access** saves a separate permission for each
approved use. The shop's production and test pins can share its
permission to read `example/shop`. If the museum also uses that
repository, it has its own permission. Both permissions can refer to
Alex's connection. Hostenv renews the token once for both. Neither
permission stores a copy of the token. Removing either permission
leaves the other intact. Hostenv never displays the token, even to an
administrator.

### Who can approve access?

The provider service applies the same rule wherever someone grants or
removes access. It considers the user, action, provider, project,
repository and connection for each permission. Only this part of the
service needs to know which roles allow the action.

In stage 1d, only a Hostenv administrator can change permissions.
They can grant access only through their own account. The first review
uses the account they used to connect the provider.

The service checks the administrator's session, the form's security
token and their authority when they submit the review. If the provider,
revision, account or requested permissions have changed since the review,
it shows the changes for a fresh decision.

The worker checks the saved permission each time it needs a source,
including on a retry while the administrator is signed out. Signing in
as an administrator gives the worker no additional access. Publishing
provider changes, managing webhooks and deploying each require separate
authority.

### Keeping projects separate

Hostenv checks the GitLab host, full path and GitLab project ID when
granting and using access. A new commit in the same repository for the
same project uses the existing permission. A different repository at
the same path, a new project using the source or a change of account
needs approval. A provider commit alone cannot extend access.

For example, `example/hosting` might contain both the provider
configuration and a project for the provider's website. Connecting
the provider lets Hostenv read its configuration. Reading the same
repository for the website needs a separate permission. Removing the
website's permission leaves the provider connected.

If a permission is missing or withdrawn, the worker identifies the
project and repository that need approval. It cannot use another
project's connection or a cached copy to bypass that decision.

### Future organisations and accounts

In future, organisations will group users and projects. Alex might
administer one organisation. In another, Alex might be a developer
on the shop and a viewer on the museum's project. Keeping the decision
about who can approve access in the service lets Hostenv apply those
roles without changing how the worker fetches a repository.

The design must allow an organisation to prohibit sharing a connection
with another organisation or between its own projects. This must hold
even when Alex administers both organisations and can read the
repository through the same GitLab account. Where sharing is prohibited,
access needs a separately authorised connection. Copying the same token
would bypass that restriction. Where sharing is allowed, one approval
can still cover several projects.

The default rules for sharing remain open. Organisations, roles within
organisations and projects, multiple accounts per user and sign-in
through services such as GitHub, GitHub Enterprise, Gitea and Bitbucket
are outside stage 1d.

## Using the approved account

The Hostenv provider service selects the approved GitLab account and
[renews its OAuth tokens](https://docs.gitlab.com/api/oauth2/) when
needed. GitLab replaces both tokens on renewal. Concurrent checks and
deployments share one renewal for the account and use the new access
token.

When the [provider service moves to another server](provider-service-handoff.md#publish-the-plan-and-hand-over-deployments),
the GitLab account connections and repository permissions move with it.
Only the old server can renew GitLab tokens until it records the transfer.
It finishes any renewal in progress before that point.

Once the old server records the transfer, it stops renewing tokens and
sends the latest tokens with the transfer confirmation. Neither server
can renew tokens until the new server verifies the confirmation and
saves the tokens. From then on, only the new server can renew them.

### Fetch private sources separately from evaluation

The provider service checks each use of a private repository and selects
the connection recorded for it. The shared library fetches the sources
needed for the operation. For a locked pin it checks the revision and
content hash against the lock. A check that only needs the server
configuration can skip unrelated projects.

Only the commands fetching those sources receive the corresponding
credentials. Nix evaluates the provider and project configuration
using the fetched sources. Evaluation and builds receive neither the
OAuth tokens nor access to the files containing them. If evaluation
reveals another private input, Hostenv checks permission for that use
before fetching it and resuming the check.

Git authenticates against a clone address. Nix and Tack also use
GitLab's API, which has different addresses. For example, these
settings let the fetch commands read `example/shop` on GitLab.com.

| Tool | What it reads | What Hostenv supplies |
| --- | --- | --- |
| Git | A `git+https:` source | Credentials for the exact clone address, `https://gitlab.com/example/shop.git`. |
| Nix | The archive for a locked `gitlab:` revision | A temporary [access-tokens setting](https://nix.dev/manual/nix/2.35/command-ref/conf-file.html#conf-access-tokens) of the form `extra-access-tokens = gitlab.com/example/shop=OAuth2:TOKEN`. |
| Tack | The branch or tag and source when updating a pin | Git's `http.extraHeader` setting with `Authorization: Bearer TOKEN` under `https://gitlab.com/api/v4/projects/example%2Fshop/repository/`. |

Hostenv supplies the current access token in place of `TOKEN`. Only the
service needs the refresh token. Hostenv passes private configuration
file paths to the relevant processes using `GIT_CONFIG_GLOBAL` and
`NIX_USER_CONF_FILES`. A manual check can then run alongside a deployment
without either changing the other's credentials.

Use the same rules for setup, manual and automatic checks, previews,
project updates, planning, deployment and checks on a new server.
Keep the configuration private to the command and remove temporary
files on completion or failure. Keep tokens out of the checkout, Nix
store, command arguments, logs and responses. Leave the operator's
configuration files alone.

Only send credentials to a configured GitLab host for an approved
repository. Check destinations after URL rewriting and on redirects.
Tack can prefer a token for the whole host to a repository's header.
Isolate the command from such settings, including `GITLAB_TOKEN` and
tokens Tack would read from Nix via `TACK_NIX_CONF_TOKENS`.

These settings select a credential by address. They cannot distinguish
two projects using the same address. If the shop and museum use the
same private library, check both permissions before sharing a download.
If they use different connections, fetch each copy separately with its
approved account. If Hostenv cannot keep the two uses separate, stop
and identify the affected projects and repository.

## Stage 1d acceptance criteria

Use two private GitLab projects, `example/shop` and `example/museum`,
that share a private library. Include a private infrastructure pin
and a public input on another host. Give the shop separate production
and test pins. Start with empty download caches. For a new provider,
start with automatic updates off.
Repeat the relevant [stage 1c checks](provider-service-setup.md#stage-1c-acceptance-criteria)
on both pages with a missed webhook notification.

| Criterion | provider-core | provider-cli | provider-service |
| --- | --- | --- | --- |
| 1d.01 | Read the declarations and lock. | — | Offer the review before evaluation. |
| 1d.02 | Identify each use of a repository. | — | Approve several uses with one account. |
| 1d.03 | — | — | Keep access and automatic updates independent. |
| 1d.04 | Identify which server configurations include Hostenv's public SSH key. | — | Report the branch comparison even if the configuration check fails. |
| 1d.05 | Fetch private sources separately from evaluation. | Check local operation. | Select the approved connection for each use. |
| 1d.06 | — | — | Check who can approve access and enforce each permission. |
| 1d.07 | — | — | Keep the same connection through renewal and recovery. |
| 1d.08 | Report the failed input and revision. | — | Identify the cause and next action. |
| 1d.09 | Limit credentials to the intended commands. | — | Protect credentials throughout the operation. |
| 1d.10 | — | — | [Done](provider-service-repository-access-assessment.md#decision-on-1d10). Record the walkthrough and the tasks that need further work. |
| 1d.11 | Resolve a project's own locked inputs, including `follows`. | — | Review newly discovered uses and enforce access for each project. |

- **1d.01** Make the first Nix evaluation depend on a private source.
  On connection and restart, the review opens before evaluation. Each
  repository appears once with all its uses. Repeat with a provider in
  a subdirectory. During migration the review precedes the first private
  download. Test an unreadable lock and a conflicting declaration
  separately. Each failure identifies the file and leaves it untouched.
- **1d.02** With one GitLab sign-in and one click on **Allow access**,
  the operator can import both projects, all their environment pins,
  the shared library and the infrastructure pin. The list can stay
  closed. No project needs individual registration or a webhook.
  Each approved use has its own permission and all refer to one
  connection. Withdrawing the shop's access to the library leaves
  the museum's access intact.

  If the operator deselects one repository and GitLab refuses another,
  Hostenv saves only the successful permissions. They survive a restart.
  A new revision of an approved source needs no review. Adding a private
  dependency prompts for that use alone.
- **1d.03** After an upgrade, the shop keeps its separate GitLab account
  and still receives automatic updates. Updates for the museum remain
  **Off**. When the administrator grants read access, Hostenv can fetch
  `example/museum` using that administrator's account. **Projects** shows
  **Available** for repository access and **Off** for automatic updates.
  If the administrator then requests automatic updates and webhook
  registration fails, Hostenv can still fetch the repository and both
  settings stay the same.

  Once registration succeeds, withdrawing read access prevents Hostenv
  from fetching `example/museum`. **Projects** shows **Access required**.
  The webhook remains registered and automatic updates remain **Enabled**.
  The upgrade and both changes to read access leave the accounts and
  webhooks for the provider and the shop unchanged. They also preserve
  all pinned revisions and pending deliveries.
- **1d.04** In the [example above](#check-configuration), the latest
  commit in `example/hosting` selects a new list of authorised keys
  from `example/server-settings`. The list adds Hostenv's public SSH
  key for one of two servers. If Hostenv cannot read the list, both
  pages still show the branch comparison and the provider commit.
  They offer **Review repository access** for `example/server-settings`,
  mark the previous configuration result as historical and keep the
  instructions to add the key.
  Restoring access automatically repeats the check and clears those
  instructions only for the server whose configuration includes the key.

  Repeat with the list defined entirely in `example/hosting` and access
  to `example/shop` denied. Hostenv reports which servers include the
  key without fetching the shop. If a newer push arrives during either
  check, a late result cannot replace a newer one. Both checks leave
  the managed checkout, accepted plan, reservations, webhooks and queue
  unchanged.

  Now have the provider read the key list from a pin declared only for
  the shop. With an empty cache and again after the shop has fetched
  the pin, Hostenv identifies the same missing provider declaration
  and explains how to correct it. Once declared, the provider use
  requires its own approval.
- **1d.05** The packaged Git, Nix and Tack fetch private `git+https:`
  and `gitlab:` inputs with the approved accounts. A preview and a worker
  deployment use the locked revisions and hashes without a personal
  access token. A branch update fetches the new revision. Evaluation
  succeeds with the fetch credentials removed, including after a move
  to a server that starts with an empty cache. Local deployment still
  works with the operator's credentials alone.

  When the shop and museum use different connections for the same
  library, each fetch uses only its approved connection. If the two
  uses cannot be separated, Hostenv names both projects and the library
  and stops before using either account for the other project.
- **1d.06** Granting and removing access both use the service's decision
  for each requested change. The worker checks the resulting permissions
  independently of the signed-in user's role. A user who has lost
  approval rights, a stale form and an administrator trying to grant
  access through someone else's account all leave permissions unchanged.

  Approving the library for the shop gives neither the museum nor
  another provider access, even on a retry with a cached copy. Replacing
  the library at the same path requires fresh approval. When the
  provider and its website share a repository, withdrawing access for
  the website still lets Hostenv check the provider branch.
- **1d.07** While the operator is signed out, a background check and
  a concurrent deployment share one renewal of an expired token.
  After a restart, both use the replacement token. Revocation
  in GitLab leaves waiting work intact and identifies the account to
  reconnect. Signing in with another account on the same host cannot
  take over that work. Signing in again with the original account
  restores its approved uses, even after a username change. The
  connection ID and its permissions survive renewal, reconnection
  and a move to another server.
- **1d.08** Exercise a hidden private repository, a missing revision,
  a temporary outage and an unsupported private host. Only the temporary
  failure schedules a service retry. Public inputs remain usable.
  An unrelated Nix error still identifies the failing revision and
  shows the original diagnostic with secrets removed.
- **1d.09** During concurrent operations with two distinct test tokens
  on one host, each token reaches only its approved repository.
  A similar name, a redirect or a conflicting host-wide credential
  cannot change that choice. Neither the evaluator nor the builds
  can read the tokens or their configuration files. Tokens never
  appear in process arguments, output, logs, saved sources or build
  inputs. Temporary files are removed after success, failure and
  cancellation.
- **1d.10** Record how administrators use the running service and
  where they need help. The [assessment](provider-service-repository-access-assessment.md#decision-on-1d10)
  closes this exercise. Verification of the original outcomes below
  with an unfamiliar administrator continues in
  [5.11](provider-service-setup.md#stage-5-acceptance-criteria), once
  the operator can review and deploy a change.

  In the [browser scenarios](provider-service-setup.md#usability-acceptance-tests),
  ask the operator to identify which projects the provider uses, which
  Hostenv can read and which receive automatic updates. They can resolve
  a blocked check without enabling updates or opening a technical log.
  Apply the [administrator interface acceptance tests](provider-service-usability.md#acceptance-tests)
  to the running service. Compare each overview and the decisions it
  opens with the [interactive design](provider-service-usability.html).
  The operator can explain what changed, which problems remain separate
  and when to stop. Record the unaided exercise separately from the
  automated checks.
- **1d.11** In the shop's `.hostenv/flake.nix`, declare `myProjectDep`
  as a private `gitlab:example/shop-data` input with `flake = false`.
  Pin production and test to different revisions of the data repository,
  each with distinct sample data in `client-list.json`. Commit the
  corresponding lock files.
  Leave the data repository out of the provider's Tack pins.
  Have the shop read the file with
  `builtins.readFile (inputs.myProjectDep + "/client-list.json")`.

  After the operator approves the shop, Hostenv identifies the shop,
  `myProjectDep` and `example/shop-data` in **Review repository access**.
  It waits for approval before fetching either revision. One further
  approval using the same sign-in lets the preview and the deployment
  worker read the expected data for both environments. Repeat with
  empty and populated caches. The results are identical.

  Neither the museum nor the provider configuration inherits the
  shop's access. Once the operator withdraws it, the next preview
  requests access even if the file is cached. Hostenv can still check
  server keys defined in the provider repository without reading the
  shop or its dependency.

  Restore access and update the shop to use a new revision of
  `example/shop-data`. The worker uses the existing permission without
  prompting. Keep the name `myProjectDep` and point it at a private
  repository approved only for the museum. Repeat with a replacement
  repository at `example/shop-data` with a different GitLab project ID.
  In both cases, the administrator must approve the shop's use of the
  new repository before the worker downloads it or uses a cached copy.

  Repeat with `myProjectDep` following a Tack pin for a different
  repository already approved for the shop. The shop reads the file
  from that pin. Hostenv neither fetches `example/shop-data` nor asks
  for permission to read it.

Record the [evidence for each criterion](README.md#assessing-a-stage).
Distinguish tests with a simulated GitLab API from a real OAuth sign-in
and private repository fetch. Update the [quickstart](../provider-service-quickstart.md)
and [service reference](../provider-service-reference.md#private-gitlab-repositories)
when the feature ships.
