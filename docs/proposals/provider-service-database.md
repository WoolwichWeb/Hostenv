# Stage 4a. Redesign the provider service database

Hostenv deploys web applications to servers running NixOS. A hosting
provider describes its servers in Git. Each project describes the
environments it needs, such as a production site and a test site.
Hostenv combines those descriptions into a plan that assigns each
environment to a server and specifies what to install.

An operator can run a deployment from a workstation or ask the hosted
provider service to run it. The service also accepts notifications
from GitLab when someone pushes a change. The service runs a worker
that deploys the changes and reports progress to the command line
and the web application.

Suppose a provider runs two servers. A deployment to both servers
succeeds on `node-a`. On `node-b` an online shop passes its health
checks, but the DNS update that directs visitors to the shop
fails. The operator closes the browser. By the time they return,
another push has arrived and the provider service has moved to a
different server.

The operator needs to see which version of the shop last completed
deployment, what happened to the DNS update and whether the later
push has been dealt with. The new worker needs the same information
to finish the first deployment without repeating work on `node-a`
or losing the second change.

[Stage 4a](README.md#4a-redesign-the-provider-service-database) gives
each hosted deployment a single record in PostgreSQL. It links the
request that authorised the work to each attempt and the results for
each server and environment. The worker uses these records to find
work it can start. Both clients use them to explain what is waiting
and why.

## Where Hostenv keeps each record

The *publisher* prepares a plan and makes it available for deployment.
It works from a copy of the provider repository called the publishing
checkout. Either the hosted service or an operator on a workstation
can act as publisher. Both need to know which records to consult
before making a change.

| Question | Where to look |
| --- | --- |
| What should run, and who should deploy it? | The provider and project configurations in Git. The worker reads the publisher setting from the configured provider branch. The local command reads the working copy. |
| Which names and numeric user IDs have already been allocated? | The publishing checkout's `state.json` and the reservations in the selected and newest saved plans, including retired accounts and hostnames. |
| What did the operator review? | An immutable copy of the provider source, plan, reservations and dependency locks in the Nix store. Hostenv calls this a *generation*. The locks identify the exact versions of the dependencies. |
| Which generation is selected? | The provider's Nix profile. It keeps numbered links to saved generations and a link to the current selection. |
| What did the service agree to do and what has it confirmed? | The requests, permissions, deployment results and transfer records in PostgreSQL. |
| Which account may use a repository? | PostgreSQL holds the provider's grants. The Git service determines what each connected account can do. |
| Is a webhook active? | PostgreSQL records the registration and subscriptions. The Git service reports whether the hook is installed and enabled. |
| Which worker can deploy during a move? | Each installation's local record of authority and the receipt for the transfer. |
| What is running now? | The systems, application profiles and services on the servers, together with checks of external services such as DNS. |

A workstation can still [repair the provider](provider-operation.md#returning-to-local-deployment)
when PostgreSQL is unavailable. A complete provider checkout includes
the version-controlled reservations and locks. Those files let an
operator plan a local deployment even if the hosted database is lost.
Recovering permissions, accepted work and past results requires a
database backup.

Once the branch selects hosted deployment again, the worker
compares the outstanding requests with what it can verify on
the servers.

## How the tables fit together

The database groups related tables into five PostgreSQL schemas.
`identity` covers people and accounts, `repository` covers the sources
they use and `deployment` covers the work the service accepts.
`handoff` records a move between servers. `local` holds records that
belong to one installation of the hosted service and stay there
during a move.

An *operation* is a task the service has agreed to carry out. A
deployment is one kind of operation. Each time the worker tries to
carry it out, it starts an *attempt*. The plan for that attempt
identifies the systems and applications to change. Each of these
*targets* has its own requirements for success.

### Entity relationship diagram

The diagram follows a request through to a result. The number at
each end says how many records on that side can be linked to one
record at the other end. `1` means exactly one, `0..1` means at most
one and `*` means zero or more. For example, an operation can have
several attempts and each attempt belongs to one operation.

```text
users 1 ── * client_requests 0..1 ── 1 operations
webhooks 1 ── * deliveries * ─────── * operations
providers 1 ── * projects
providers 1 ── * generations 1 ───── * plans
providers 1 ── * operations
                      │ 1
                      ├────────── * holds
                      ├────────── * attempts 0..1 ── * events
                      ├────────── * events
                      └─────── 0..1 deployments
                                        │ 1
                                        ├───────── 0..1 moves 1 ── * steps
                                        └──────────── * plans
                                                          │ 1
                                                          └── * targets

attempts 1 ── 0..1 attempt_plans * ── 1 plans
targets 1 ── * requirements 1 ── * requirement_evidence * ── 1 events
targets 1 ── * target_events 0..1 ── 1 events
targets 1 ── 0..1 confirmations 0..1 ── 1 events
requirements 1 ── 0..1 fulfilments * ── 1 confirmations
```

A GitLab delivery can lead to several operations. Equally, one
deployment can cover several deliveries. A client request and a
delivery can ask for overlapping work. The service keeps both
origins and records [which results they can share](#sharing-a-confirmed-result).

### Reading the logical schema

Use third normal form for the logical schema. Each non-key column
depends on the whole key. A fact about another entity belongs in
that entity's table. For example, a grant refers to the account
connection that the administrator approved. The expiry of the access
token belongs to that connection. Renewing it changes one credential
record however many grants use it.

The following tables describe the logical schema. The first two
columns give the name of each relation and its primary key. The
last column lists the other fields.
A trailing `?` marks a column that can be absent. All other columns
are required. A reference such as `generation_id` is a foreign key
to the corresponding record. Names such as `external_account_id`
identify records in another service.

The user and Git service directories are shared. The following
records have keys that are independent of a provider.

- All tables in `identity` except `provider_memberships`.
- `repository.providers`, `repository.repositories`,
  `repository.repository_paths` and `repository.revisions`.

For every other table, include `provider_id` as the first column
of each primary and unique key unless already shown. It references
`repository.providers`. Carry it through every foreign key between
these tables. For example, a plan refers to a generation by
`(provider_id, generation_id)`. PostgreSQL can then reject a plan
that refers to a different provider's generation.

The service parses incoming values into the shared Haskell types.
Use PostgreSQL constraints to protect the stored values when several
requests arrive together or a later release changes the service.

| Value | PostgreSQL representation |
| --- | --- |
| Permanent internal identifier | `uuid` preserved across installations |
| Event, attempt, plan and ownership numbers | Positive `bigint` within the parent record |
| Times of decisions, actions and observations | `timestamptz` |
| Git object IDs, Nix store paths, names and external identifiers | `text` with constraints appropriate to each value |
| File and request digests | `bytea` with the length required by the chosen digest algorithm |
| Kinds, policies, actions and outcomes | Domains or columns with checks restricting the permitted values |
| Optional external documents and diagnostic details | `jsonb` where retaining the original structure is useful |

Use unique constraints for natural identities and partial unique
indexes for rules such as one current grant. Use row checks for
exclusive choices within a record. Serialise changes to the same
parent before checking a rule across its children. Stage 4a uses
deferred constraint triggers for several of these checks.
[Stage 4b](provider-service-database-operations.md#integrity-checks)
moves the application rules into typed Haskell transactions and
removes the triggers.

Keep the values used to authorise, schedule, resume or confirm work
in typed columns. These include targets, generation choices, access
grants, holds, ownership and outstanding migration or retirement
steps. JSON may preserve a redacted external notification, versioned
diagnostics or extra detail from an application check. The worker
can make every decision from the relational records even when those
optional documents have been discarded.

### Keeping a history

For events, observations, decisions, plans, evidence, confirmations
and fulfilments, the service only inserts and reads records. A
correction adds a record that identifies what it supersedes. Use
restrictive foreign keys so that deleting a project, account,
generation or deployment cannot remove its history. In
[stage 4b](provider-service-database-operations.md#preserving-history-and-repairing-records)
the private Haskell library enforces this service behaviour. Operators
with write access can still repair records directly.

Mutable records describe work in progress. For example, the worker
can move a retry time, close an attempt or release a hold. Record
the corresponding event in the same transaction. Set a final outcome
and finish time in one update and prevent subsequent changes to
either. The worker can find pending work directly. An operator
investigating a failure can still follow the sequence of events.

## People and repository access

### People and accounts

A Hostenv user may connect several GitLab accounts. A project can
continue using an approved account after the user signs out. The
`identity` tables keep the user's right to administer a provider
separate from the credentials the worker uses to fetch a repository.

| Table | Primary key | Other columns |
| --- | --- | --- |
| `users` | `id` | `display_name`, `disabled_at?` |
| `issuers` | `id` | `base_url`, `service_type` |
| `accounts` | `id` | `user_id`, `issuer_id`, `external_account_id`, `username` |
| `connections` | `id` | `account_id` |
| `connection_periods` | `connection_id`, `authorised_at` | `revoked_at?` |
| `credentials` | `connection_id` | `access_token`, `refresh_token`, `expires_at`, `renewal_version` |
| `provider_memberships` | `user_id` | `role` |
| `sessions` | `id` | `user_id`, `expires_at`, `revoked_at?` |
| `workstations` | `id` | `user_id`, `name`, `authorised_at`, `expires_at?`, `revoked_at?` |

An issuer is a Git service at a unique base address. Identify an
account by the unique pair `(issuer_id, external_account_id)`.
Its username can change. An account belongs to one user and has
at most one connection. Each new authorisation of the same account
opens a period on that connection. Close the previous period first.
Keep at most one open period and one current credential per connection.

A user's membership gives them one role in a provider. Record
grants, changes of role and withdrawals in the operation history.
Ending a session leaves the worker's separate repository permissions
in force. Withdrawing the connection stops all use of its tokens.

Renew a credential once for all the uses of its connection. Serialise
renewal for that connection so that two workers cannot overwrite one
another's result. Store the tokens encrypted and restrict access
to the credential table to the service component that uses and
renews them. Keep the decryption key with the service's protected
credentials. Exclude secrets from client replies, event details
and Nix store paths.

### Providers, projects and repository access

A provider keeps its identity when it moves. Its projects also keep
their identities when the provider changes their sources. The
`repository` tables record those associations over time.

| Table | Primary key | Other columns |
| --- | --- | --- |
| `providers` | `id` | `name` |
| `projects` | `id` | `organisation`, `name`, `retired_at?` |
| `repositories` | `id` | `issuer_id`, `external_repository_id` |
| `repository_paths` | `repository_id`, `id` | `path`, `valid_from`, `valid_until?` |
| `revisions` | `id` | `repository_id`, `commit_hash` |
| `consumers` | `id` | `kind` |
| `project_consumers` | `consumer_id` | `project_id` |
| `sources` | `id` | `consumer_id`, `repository_id`, `branch`, `flake_root`, `valid_from`, `valid_until?` |
| `access_grants` | `id` | `consumer_id`, `repository_id`, `approved_path_id`, `connection_id`, `capability`, `granted_by`, `granted_at`, `revoked_at?` |

A repository's permanent identity is the unique pair
`(issuer_id, external_repository_id)`. Keep the dates for each full
path it uses. A path at one issuer can belong to only one repository
at a time. A rename closes the old period. A new repository at the
same path gets a different identity. A revision is unique by
`(repository_id, commit_hash)`.

A project's organisation and name are unique within its provider.
A *consumer* identifies the party that needs a source. Each provider
has one configuration consumer. Each project has one project consumer
linked through `project_consumers`. Enforce one such link per project
and require it only for consumers of kind `project`.

Both kinds use `sources` to record the registered repository,
configuration branch and directory containing the Nix flake. Keep
one current source per consumer. A change closes the previous
period without changing the identity of the project or provider.
Git supplies the configuration that Hostenv evaluates for deployment.

For example, the shop and a museum may both use a private library.
The administrator can approve the same account for both projects.
Each project gets its own [permission to read the library](provider-service-repository-access.md#which-account-may-read-a-repository).
Removing the shop's permission leaves the museum's builds working.
A sign-in with a different account leaves both choices intact.

Allow one active grant per `(consumer_id, repository_id, capability)`.
Reading a source, publishing commits and managing webhooks are
separate capabilities. The pair `(repository_id, approved_path_id)`
references one row in `repository_paths`. The connection must belong
to an account at the same issuer. `granted_by` identifies the
approving user.

Check the identity and approved path before using the grant. After
a rename, close the earlier grant and obtain approval for the new
path. A change of path cannot create a second active grant for the
same purpose.

## Accepting a change

The service accepts requests from operators and notifications from
GitLab. A request identifies the user who authorised it. A
notification identifies a change in a repository. Both can lead
to the same work.

### Registering webhooks

A webhook registers an address at which Hostenv receives notifications.
A subscription identifies a consumer interested in a particular
change. One repository can contain both a provider configuration
and a project. In that case a single delivery can match both
subscriptions.

| Table in `repository` | Primary key | Other columns |
| --- | --- | --- |
| `webhooks` | `id` | `repository_id`, `external_hook_id`, `endpoint`, `secret_reference`, `enabled_at`, `disabled_at?` |
| `subscriptions` | `id` | `webhook_id`, `consumer_id`, `event_type`, `ref`, `purpose`, `automatic`, `valid_from`, `valid_until?` |
| `deliveries` | `id` | `webhook_id`, `external_delivery_id`, `received_at`, `event_type`, `ignored_reason?` |
| `pushes` | `delivery_id` | `ref`, `before_revision_id?`, `after_revision_id?` |

The external hook ID is unique within a repository. A delivery's
external ID is unique within its hook. Preserve the internal delivery
ID when forwarding a notification. A push identifies a branch or
tag and the revisions on either side of the change. Both revisions
belong to the hook's repository. Only creation can omit the previous
revision and only deletion can omit the new one.

### Recording accepted work

The service creates an operation for each preview, preparation,
publication, project update, restoration or deployment it accepts.
Checks and administrative changes also have operation records.
A service move belongs to the deployment that requested it.

| Table in `deployment` | Primary key | Other columns |
| --- | --- | --- |
| `operations` | `id` | `kind`, `accepted_at`, `accepted_number`, `priority`, `eligible_at`, `completed_at?`, `outcome?` |
| `client_requests` | `operation_id` | `public_request_id`, `user_id`, `submitted_revision_id?`, `submitted_at`, `request_digest` |
| `delivery_operations` | `delivery_id`, `subscription_id`, `operation_id` | — |
| `delivery_decisions` | `delivery_id`, `subscription_id` | `reason`, `decided_at` |
| `operation_dependencies` | `operation_id`, `prerequisite_id` | — |
| `supersessions` | `operation_id` | `replacement_id`, `user_id`, `decided_at` |
| `project_updates` | `operation_id`, `project_id` | `requested_revision_id?` |
| `project_update_results` | `attempt_id`, `project_id` | `previous_revision_id?`, `proposed_revision_id?`, `outcome`, `explanation?` |

The operation kind determines which additional rows are required.
Enforce this at commit, including the rule that only a deployment
operation has a `deployments` row. An operation may have one client
request. Its public ID is unique within the provider. Compute the
digest from the parsed request, including its operation type,
reviewed revision, options and scope. Keep the typed inputs for
comparison and recovery.

A delivery can lead to several operations through
`delivery_operations`. The subscription must belong to the hook
that received it. Record a decision for a subscription that needs
no further action. For example, the worker can recognise a commit
it has just published and explain why it did not deploy again.

For a client request, the service saves the operation and the user's
inputs in one transaction. For a webhook, it saves the delivery and
schedules a check of the affected subscriptions in one transaction.
If none apply, the delivery records why it was ignored and creates
no work. Acknowledge receipt once the transaction commits. Each
check records either the work it led to or a reason for taking no
action. When a check leads to deployment, both operations remain
linked to the delivery.

A push to the provider branch can trigger a deployment of the whole
fleet. A push to a project branch can update the project and deploy
the affected environments. Version the subscriptions so that a
change of branch or deployment preference preserves the terms under
which earlier work was accepted. The worker checks the current
publisher even when automatic deployment is off.

Suppose three pushes arrive before a worker starts. If the latest
revision includes all three changes and one deployment can apply
them within their authorised scope, link that deployment to all
three deliveries. Preserve each delivery and its original revisions.
A later push that the deployment has yet to cover stays pending.

If a reply is lost, [repeating a client request](provider-operation.md#submit-a-request-and-follow-its-progress)
with the same ID, user and inputs returns the existing operation.
Check the caller's access before showing it. Reject conflicting reuse
of the ID. A deliberate redeployment has a fresh ID and requires a
new authorisation check. Repeated deliveries of the same notification
return the original acknowledgement.

A project update can succeed for some projects and fail for others.
`deployment.project_updates` identifies each requested project within
the operation. `deployment.project_update_results` records each
attempt's previous revision, proposed revision and result per project.
The attempt must belong to the operation that requested that project.
Publish the successful changes together and retain the previous
revisions for the others. An update requested on its own leaves
the servers untouched.

## Recording what to deploy

An operator can [prepare a generation for review](provider-operation.md#review-an-exact-generation)
once, deploy it to `node-a` and later deploy it to `node-b`. Both
deployments use the same saved plan. Each has its own choice of
targets. The following tables belong to `deployment`.

### Preparing and publishing a generation

| Table | Primary key | Other columns |
| --- | --- | --- |
| `generations` | `id` | `store_path`, `entry_point`, `created_at` |
| `generation_revisions` | `generation_id`, `input_name` | `revision_id` |
| `preparations` | `id` | `operation_id`, `generation_id`, `branch`, `starting_generation_id?`, `starting_revision_id?`, `prepared_at`, `consumed_at?`, `withdrawn_at?`, `expires_at?` |
| `preparation_files` | `preparation_id`, `path` | `originally_present`, `original_hash?`, `publication_required` |
| `accepted_preparations` | `operation_id` | `preparation_id` |
| `publications` | `id` | `operation_id`, `generation_id`, `base_revision_id?`, `proposed_revision_id`, `started_at`, `confirmed_revision_id?`, `confirmed_at?` |
| `selections` | `id` | `publication_id`, `generation_number`, `selected_at` |

The store path uniquely identifies a generation within its provider.
The generation and its inputs are immutable. The service can prepare
the same generation several times from different starting conditions.
Each preparation has its own identity. Its operation identifies who
requested it and when.

Record a missing starting generation or branch explicitly when
initialising a provider. A failed lookup must stop preparation.
For each file, require a digest exactly when the file was present.
Record whether publication needs to write it. A preparation can be
consumed once, withdrawn or left to expire. When an operator
accepts a saved preparation, record that choice once against the
operation in `accepted_preparations`. Its publication and any
generation pin must refer to the generation in that preparation.
Bind the identifier the operator receives to that review. Preparing
the same content again preserves the earlier identifier and inputs.

Each publication records the intended commit, which may already
be on the branch. Record the confirmed revision and time together
after checking that the observed commit matches the proposal.
Each verified selection refers to its publication, which identifies
the generation.

The same preparation checks apply to a client request and a push
to the provider branch. Evaluate the provider configuration and
compare it with the proposed plan before accepting the generation.
On publication, lock the checkout and compare the branch, selection,
reservations and dependency locks with the starting inputs. Include
the newest reservations even when an older generation is selected.
A changed input calls for a fresh review. A failed lookup leaves the
preparation waiting for a successful check.

These rows and the saved generation contain everything the service
needs to reopen a hosted preparation. On a workstation, Hostenv
saves the same non-secret starting inputs in an immutable Nix store
object alongside the generation. Both publishers register garbage
collection roots, which tell Nix to keep the objects while they
are needed.

For hosted publication, save the intended commit before pushing it.
If the reply is lost, compare the live branch with the expected and
proposed commits. Continue from a verified push, retry against an
unchanged base or stop for review if another commit has intervened.
For an already published change, verify the reviewed commit directly.
Record the intended targets before switching the profile. Read the
link back before recording the selection.

The profile number belongs to the selection. A [restore](provider-plan-generations.md#restoring-a-previous-generation)
can take the configuration from number 11, incorporate reservations
made in number 12 and select the result as number 13. The database
keeps the earlier selections and their results available for comparison.

### Choosing the targets

A deployment extends an operation by using its identifier as both
primary key and foreign key. The request, its attempts and its final
outcome can therefore be found by following the same links regardless
of how the work arrived.

| Table | Primary key | Other columns |
| --- | --- | --- |
| `deployments` | `operation_id` | `generation_policy`, `reviewed_revision_id?`, `scope`, `build_policy`, `verification_policy`, `migration_failure_policy` |
| `pinned_generations` | `deployment_id` | `generation_id` |
| `requested_servers` | `deployment_id`, `server_name` | — |
| `requested_profiles` | `deployment_id` | `profile_name`, `expected_server_name?` |
| `migration_overrides` | `deployment_id`, `environment_name` | `action`, `source_server_name?` |

The command line, browser, provider webhook and project webhook
all use these relations. A `deployment_id` references the operation
key in `deployments`. Store the generation policy explicitly and
check its accompanying records.

| Policy | What the service records | What a retry can use |
| --- | --- | --- |
| `exact` | One pin to the requested generation at acceptance. Link the operation to its preparation when first publication is required. | The original store path and authorised scope. |
| `at_revision` | The reviewed provider revision at acceptance. Pin the generation resolved from that revision before starting deployment. | The same pin once resolved. |
| `compatible` | The original change identified by its delivery and subscription. Each assessment records the generation it evaluated. | A later generation that still includes that change within its authorised scope. |

Only an automatic deployment can use `compatible`. It has no pin.
Once recorded, a pin cannot be changed. A retry of a published
generation can therefore survive a service move that advances the
provider branch. An expired, unpublished preparation still requires
a fresh review.

The scope limits what the worker may change. A client may request
the whole fleet, named servers or one application profile. A profile
identifies the package to activate for an environment. A project
subscription also limits an automatic deployment to the changes
needed by that project.

| Scope | Required records |
| --- | --- |
| `fleet` | No server or profile restrictions. A provider push may use this scope. |
| `servers` | One or more distinct rows in `requested_servers` and no requested profile. |
| `profile` | Exactly one row in `requested_profiles` and no requested servers. Honour the expected server if supplied. |
| `project` | Only for a project webhook. Require at least one delivery, a single project across its subscriptions and no requested servers or profiles. |

Check these combinations at commit and preserve the scope on every
retry. An automatic project deployment can include the server
changes required to run the affected environments. If the project
shares a server with other projects, their pending changes remain
outside its authority.

### Resolving the requested scope

Suppose an operator requests `node-a`. The saved plan for that
server includes its NixOS system, the shop's production and test
profiles and the museum's production profile. The worker records
one requested server and four targets. A later inspection can then
show which of the four have completed deployment.

| Table | Primary key | Other columns |
| --- | --- | --- |
| `plans` | `id` | `deployment_id`, `generation_id`, `provider_revision_id`, `plan_number`, `evaluated_at`, `supersedes_plan_id?`, `reason` |
| `targets` | `id` | `plan_id`, `server_name`, `profile_name`, `action`, `expected_store_path?` |
| `requirements` | `id` | `target_id`, `requirement_number`, `requirement_type`, `subject` |

Number plans within a deployment. A replacement must refer to
an earlier plan for the same deployment. Enforce uniqueness of
`(plan_id, server_name, profile_name)` and
`(target_id, requirement_type, subject)`. Installing a profile
requires a store path. Retirement identifies the account to remove.
Number the requirements within each target. Each identifies one
action and its subject, such as a particular health check, DNS name
or migration snapshot.

On an [automatic retry](provider-plan-generations.md#retrying-automatic-deployments),
the worker can assess the original change against a newer placement.
Save a new assessment and retain the earlier one. If the change has
disappeared or the deployment would introduce unrelated changes,
hold the request for review. A later push keeps its own record.

## Following a deployment

An attempt begins when the worker takes responsibility for an
operation. A retry starts another attempt on the same operation.
This lets the operator see where the first attempt stopped and what
the retry established.

| Table in `deployment` | Primary key | Other columns |
| --- | --- | --- |
| `attempts` | `id` | `operation_id`, `installation_id`, `attempt_number`, `started_at`, `finished_at?`, `outcome?` |
| `attempt_plans` | `attempt_id` | `plan_id` |
| `events` | `id` | `operation_id`, `attempt_number?`, `sequence_number`, `occurred_at`, `event_type`, `actor_id?` |
| `target_events` | `event_id` | `target_id`, `requirement_number?`, `action` |
| `verification_results` | `event_id` | `check_name`, `result`, `explanation?` |
| `migration_events` | `event_id` | `source_server`, `destination_server`, `backup_id?`, `restored_snapshot_id?` |
| `failures` | `event_id` | `failure_type`, `explanation`, `diagnostic?`, `retryable`, `next_step` |
| `requirement_evidence` | `requirement_id`, `event_id` | `verified_at` |
| `confirmations` | `id` | `target_id`, `event_id`, `confirmed_at`, `change_number` |
| `fulfilments` | `requirement_id` | `confirmation_id`, `accepted_at` |

Attempt numbers and event sequence numbers are each unique within
an operation. A client can follow the sequence across retries.
Acceptance, holds and decisions may occur between attempts. When
an event names an attempt, `(operation_id, attempt_number)` must
identify an attempt on that operation. Record the acting user's ID
for an operator action such as a cancellation.

An attempt may fail before it has a plan. Once the library resolves
the targets, link the attempt to one plan for its deployment before
activation. Each target event must refer to that plan. A reference
to `(target_id, requirement_number)` identifies a step on that
target. The event type distinguishes an intended action from its
success or failure. A check result or failure extends the event using
the same key.

Record the intended action before contacting GitLab, Nix or a server.
Commit the result and its progress event together afterwards. Keep
database transactions short. If the worker stops between the two
commits, the next worker first checks what actually happened.

For a system, compare the running NixOS system with the underlying
system build. For an application, the profile link can change before
its activation script finishes. In the absence of evidence that the
script completed, repeat the activation when safe or explain what
must be checked first. Record passed, failed, skipped and unnecessary
checks separately. A skipped required check leaves the work open.

When moving an environment, record the source, destination, backup
and restored snapshot with the migration events. Confirm retirement
of the source before clearing the destination's recovery marker.
If the source account and runtime have already gone, record that
finding and the completed retirement on recovery.

In the shop example, the service can show the following results.

| Target | Latest attempt | Last confirmed deployment |
| --- | --- | --- |
| System on `node-a` | Activation and verification succeeded. | The new generation. |
| Shop on `node-b` | Activation and health checks succeeded. The DNS update failed. | The previous generation. |

### Resuming unfinished work

The worker links a requirement to evidence from its own deployment
in `requirement_evidence`. Check at commit that the evidence refers
to a successful result on the same deployment. A successful
activation and a passed health check can both be useful on retry,
even while DNS is failing.

Recheck the evidence against the current installation, inputs and
policy before relying on it. If a new attempt needs a different
backup, activation must restore that backup before the migration
can be confirmed.

In the shop example the second attempt can finish the DNS update
once it has verified that the earlier results still apply. A separate
application check can establish that the shop is healthy. It leaves
the DNS requirement outstanding.

### Sharing a confirmed result

Suppose an operator asks to deploy `node-a` while the fleet
deployment is still running. Both requests require the same change.
When the fleet attempt confirms `node-a`, the worker can complete
the second request without repeating activation. The failure on
`node-b` still belongs to the fleet request.

For work shared between requests, `fulfilments` links each covered
requirement to the other deployment's **confirmation**. Enforce
one fulfilment per requirement. The database checks that the
confirmation belongs to a different deployment and follows the
receiving operation's acceptance in the provider's change sequence.
The shared library checks the following conditions before recording it.

- The requests overlapped. The receiving request was still
  outstanding when the other deployment confirmed the target.
- The result covers the same server and profile, applies the
  requested changes and satisfies the required checks. A different
  generation is allowed only after a successful reassessment under
  the `compatible` policy.
- The work is within the receiving request's authorised scope and
  the result still applies to the observed installation.

A health check from a partially completed target cannot establish
this relationship. If the operator asks for the same deployment
again tomorrow, the earlier confirmation predates the request.
The worker carries out the new deployment.

### Confirming a target

Record at most one confirmation for each target in a plan. Its
event must identify that target and can establish only one
confirmation. In the same transaction check that every requirement
has valid evidence from this deployment or a fulfilment from an
already confirmed target. Until then the previous confirmation
remains the last successful deployment of the profile.

Complete the deployment when all targets of the current plan are
confirmed. An operator may instead cancel or supersede unfinished
work. Record the decision and the user who made it. A supersession
also identifies the replacement operation. Preserve the outstanding
requirements and results as part of the original history.

## Deciding what can run

The service derives its queue from the operations it has accepted.
A project deployment may depend on an earlier update publishing
new revisions. Record that relationship in `operation_dependencies`.
Both operations belong to the same provider. Reject self-dependencies
and cycles, including cycles introduced by concurrent submissions.
If a prerequisite fails, show which operation needs attention.
Retrying it or explicitly replacing the affected work must preserve
the original decision.

A deployment might need permission to read a library and approval of
a server's SSH host key. Each reason for waiting has its own record
so that granting repository access leaves the key review in place.

| Table in `deployment` | Primary key | Other columns |
| --- | --- | --- |
| `holds` | `id` | `operation_id`, `reason`, `created_at`, `released_at?`, `resolution_event_id?` |
| `hold_targets` | `hold_id`, `target_id` | — |
| `repository_holds` | `hold_id` | `consumer_id`, `repository_id`, `capability` |
| `move_holds` | `hold_id` | `move_id` |
| `cleanup_holds` | `hold_id` | `requirement_id` |
| `reviews` | `id` | `hold_id`, `subject_digest`, `requested_at` |
| `review_decisions` | `review_id` | `user_id`, `decision`, `decided_at` |
| `reassessments` | `target_id`, `revision_id` | `resolved_event_id?` |
| `ssh_endpoints` | `id` | `server_name`, `hostname`, `port` |
| `ssh_host_keys` | `id` | `endpoint_id`, `algorithm`, `fingerprint`, `public_key`, `observed_at` |
| `ssh_reviews` | `review_id` | `host_key_id` |
| `ssh_approvals` | `review_id` | `withdrawn_at?` |

A hold can apply to a whole operation before it has a plan.
Each entry in `hold_targets` must identify a target of that
operation. A release needs an event in the same operation.
Keep the original subject of a review and a digest of the exact
inputs shown. A changed subject requires a new review. Each review
has at most one decision and only a decision to approve can create
an SSH approval.

Link each hold to the relevant evidence. A repository hold identifies
the consumer and source. A cancelled move retains the destination
and generation awaiting review. Required clean-up identifies the
unfinished retirement. An operator's pause remains in force until
they release it. If the address, port or key changes, require a new
SSH decision. Recheck the inputs when applying any approval.

Identify an SSH endpoint by the unique combination of server name,
host and port. Identify a key at that endpoint by its algorithm
and fingerprint. Bind the review to the observed public key and
check that it still matches before opening the connection.

### Claiming work

An operation becomes eligible when all the following conditions
are met.

- It has no final outcome, active attempt or unreleased hold.
- Its retry time has arrived and every prerequisite has succeeded.
- For work that changes the provider, the publisher allows hosted
  deployment, this installation holds current authority and no
  move or recovery has paused the work.

Order eligible work by descending priority, then by earliest retry
time, acceptance time and operation ID. Inside one transaction lock
the chosen operation, recheck eligibility, create its attempt and
record the worker's claim. Enforce one open attempt per operation
and one worker changing a provider at a time with partial unique
indexes. When work becomes available, update the worker's wake time.
On startup, during polling and at the next retry time the worker checks
the saved queue. Finding work must be independent of notifications.

The queue uses the last verified publisher and ownership records.
Before changing the checkout or a server, check the publisher on
the live branch, the worker's authority and the access needed for
this attempt. If any check fails, record the reason for waiting.
After a crash establish that the previous worker has stopped and
inspect interrupted actions before releasing its claim. A missed
heartbeat alone cannot establish that it has stopped.

When a provider switches to local deployment, record the outstanding
targets that need inspection. Resolve each reassessment as the worker
checks the repair, including when an operator starts the check with
automatic deployment turned off. A fresh, explicit redeployment can
then run its activation normally.

## Showing the same results to both clients

An operator looking at the shop needs to compare the configured
version, the last confirmed release and the latest inspection. A
check made outside a deployment can update the inspection without
changing either of the other two results.

| Table in `deployment` | Primary key | Other columns |
| --- | --- | --- |
| `repository_observations` | `id` | `source_id`, `observed_at`, `outcome`, `branch_revision_id?`, `checkout_revision_id?`, `modified?`, `publisher?`, `diagnostic?` |
| `server_observations` | `id` | `server_name`, `observed_at`, `outcome`, `running_system_path?`, `diagnostic?` |
| `profile_observations` | `observation_id`, `profile_name` | `outcome`, `installed_path?`, `running_path?`, `diagnostic?` |
| `health_observations` | `observation_id`, `profile_name`, `check_name` | `result`, `explanation?` |
| `change_counters` | `provider_id` | `last_number` |

Each profile observation belongs to a server observation. A health
result refers to the profile in that inspection. A repository
observation identifies the version of the source registration
that was checked. A successful branch check can therefore distinguish
the publisher on the provider branch from an older local setting.

If a server is unreachable, the service records the failed lookup
and shows the installed profile as unknown. A view joins the latest
observations to the last attempt and confirmation for each target.
Retiring a project removes it from the active list and preserves its
history.

### Ordering and reconnection

Keep a counter for each provider. Lock its row until commit and allocate
the next number in the same transaction as the change. Store the number
on each accepted operation (`accepted_number`) and confirmation
(`change_number`). These permanent values establish whether requests
overlapped, even when their timestamps are identical.

A client following one request resumes after its last event number.
For a [view of the whole provider](provider-ui.md#saving-a-consistent-view),
read the database records and counter in one consistent snapshot.
Include changes during the initial load in that view or a subsequent
update. Compare successive authorised snapshots and deliver changes
and removals in order.

[Stage 4b](provider-service-database-operations.md#ordering-and-reconnection)
revises 4a.10 to use the service's bounded in-memory history for
browser subscriptions. It removes the separate table of client updates
and PostgreSQL notifications. Recheck access on reconnection. Replay
consecutive updates for a recognised cursor or replace the saved copy
with a fresh authorised snapshot. The service retains the operation
history and counter across restarts and moves.

### Reporting and indexes

The hosted command line and browser use the same service queries.
Expose the common queries through the following views in `deployment`.

| View | What it shows |
| --- | --- |
| `pending_operations` | Every operation with no final outcome, including active work. |
| `eligible_operations` | Pending operations that meet the conditions for a claim. |
| `blocked_operations` | The reasons each pending operation must wait, including dependencies, retry times and publisher or ownership checks. |
| `deployment_history` | The request, generation, assessment, attempts and results for each deployment. |
| `confirmed_profiles` | The most recent complete confirmation for each provider, server and profile, with its generation. |
| `server_status` | The last confirmed configuration alongside the latest observation, including any inspection error. |
| `pending_approvals` | The current review for each unresolved decision and the work it blocks. |

A later attempt can fail without changing `confirmed_profiles`.
Order confirmations by the provider's committed change number so
that equal timestamps cannot change which result the operator sees.

Start with the indexes that enforce primary keys and uniqueness.
The following queries also need efficient lookups as the history
grows. Include the provider in each index on provider records.

| Query | Columns and conditions to index |
| --- | --- |
| Find ready work and the next retry | Priority, eligibility time, acceptance time and ID on unfinished operations. Also index eligibility time for the next wake-up. |
| Find blockers and active work | Operation on unreleased holds and open attempts, prerequisite on dependency links, and provider on open worker claims. |
| Recognise repeated requests and notifications | Unique public request ID and unique pair of hook and external delivery ID. |
| Resume progress | Operation and sequence number, plus attempt and sequence number for individual runs. |
| Find the latest confirmation | Server and profile on targets, target on confirmations and plan on targets. |
| Protect generations still needed | Generation on pins, plans, preparations and transfer records, with links back to the requesting operations. |
| Retry forwarding | Move and receipt time on unacknowledged deliveries. |

Check the query plans with a long deployment history and a small
number of pending requests. Reuse indexes that already cover these
lookups.

## Moving the service to another server

The provider keeps one history across all the servers that have run
its service. During a [move](provider-service-handoff.md), the two
installations must agree which one can deploy and account for any
notifications accepted while that history is being copied.

### Records that travel with the provider

An installation identifies a particular instance of the service.
Attempts still refer to it after it has stopped running. Keep its
identity with the history of the provider so that a later move
can preserve those references.

| Table in `handoff` | Primary key | Other columns |
| --- | --- | --- |
| `installations` | `id` | `server_name`, `created_at`, `retired_at?` |
| `moves` | `id` | `deployment_id`, `source_installation_id`, `destination_installation_id`, `generation_id`, `base_revision_id`, `reviewed_revision_id`, `created_at`, `deadline` |
| `steps` | `move_id`, `installation_id`, `step_type`, `attempt_number` | `started_at`, `completed_at?`, `outcome?` |
| `generations` | `move_id`, `generation_id`, `purpose` | — |
| `profile_links` | `move_id`, `generation_number` | `generation_id` |
| `selections` | `move_id` | `generation_number` |
| `verifications` | `move_id`, `installation_id`, `copy_number`, `subject` | `expected_digest?`, `observed_digest?`, `verified_at`, `outcome`, `diagnostic?` |
| `receipts` | `move_id` | `ownership_epoch`, `issued_at`, `acknowledged_at?` |

Each move belongs to one initiating deployment. Require distinct
source and destination installations, at most one move per deployment
and one open move per provider. A move remains open until the final
retirement or a verified cancellation is recorded. Its generation
and all `generation_id` columns here refer to `deployment.generations`.
A generation can serve more than one purpose during the copy.
The selection must reference a numbered link in that same move.

The transfer receipt names the move. The move identifies the two
installations, the reviewed commit and the proposed generation.
Use a unique, increasing ownership number (`ownership_epoch`) for
each transfer. An old receipt cannot authorise a later move.

### Records that stay on one installation

| Table in `local` | Primary key | Other columns |
| --- | --- | --- |
| `authority` | `provider_id` | `installation_id`, `ownership_epoch`, `mode`, `move_id?` |
| `worker_runs` | `id` | `installation_id`, `attempt_id`, `changes_provider`, `started_at`, `last_heartbeat`, `stopped_at?` |
| `forwarding_queue` | `delivery_id` | `move_id`, `webhook_id`, `external_delivery_id`, `event_type`, `received_at`, `acknowledged_at?` |
| `forwarded_pushes` | `delivery_id` | `ref`, `before_commit?`, `after_commit?` |
| `transfer_credentials` | `move_id`, `credential_version` | `credential_hash`, `expires_at`, `consumed_at?`, `revoked_at?` |

A new or restored installation starts paused. Its authority record
can permit work only after the service has established ownership.
The ownership number helps detect a stale record. The source must
still relinquish responsibility before the destination starts work.

A worker run claims one attempt on its own installation. Make the
attempt unique in `worker_runs`. The partial unique index on the
provider applies to runs where `changes_provider` is true and
`stopped_at` is absent. Inspections can continue during a deployment.

Keep one usable transfer credential per move. Renewal revokes the
previous version. Store only its digest on the source and deliver
the credential privately to the destination. Record the sender's
hook and delivery ID once in the forwarding queue. Save each push
with its reference and original Git object IDs so the source can
forward a change that arrived after the database copy began.

The forwarding queue allocates its own `delivery_id` for a new
arrival. `forwarded_pushes` references this local row. Preserve the
same ID when creating the corresponding `repository.deliveries` row
at the destination. For a duplicate, match the hook and external
delivery ID and return the existing acknowledgement.

All references between the shared and local tables run
from local records to shared ones. This allows the new server to
read the complete history while its own worker remains paused.

### Completing and checking the transfer

Record each attempt to prepare the destination, pause changes, copy
the database, copy and verify generations, publish the reviewed
revision, transfer responsibility, select the generation, switch
public traffic, forward notifications and retire the source.
Each has its own step type so that recovery can distinguish a
finished action from one whose outcome is unknown.

The following four phases group those steps in the order the
servers can safely complete them.

1. **Pause changes.** Record the move and stop new changes to the
   checkout, registrations and deployments. Close the initiating
   attempt with a record of the move and release its worker claim.
   The deployment stays open. Let other active work finish and
   prepare a destination with its worker and public webhooks paused.
   Route later notifications to the source's forwarding queue before
   taking a consistent snapshot. Acknowledge each one after commit.
2. **Verify the copy.** Copy all four shared schemas to an empty
   destination. Compare the schema version, tables, keys and contents
   of every row against the snapshot, including holds and approvals.
   Identify the affected table and key when a comparison differs.
   Record a failed read separately from a difference in the data.
   Keep the destination paused. Check the checkout, credentials and
   Nix profile separately. Protect every required store path and
   evaluate each retained and prepared generation down to the system
   and application packages it would deploy.
3. **Transfer responsibility.** Verify publication of the reviewed
   commit and check the destination, generation and deadline. In one
   source transaction consume the credential, relinquish authority
   and issue the receipt. A retry returns the same receipt. The
   destination records it and the new ownership number together.
   Only that installation can now complete selection. Verify the
   selected link and recheck the publisher before resuming work.
   The next attempt on the initiating deployment uses the original
   operation ID and a new claim on the destination.
4. **Finish forwarding.** Save each forwarded delivery and its work
   together at the destination using the original delivery ID. A
   repeat returns the existing acknowledgement. Keep the source
   copy until the destination acknowledges its ID. Once DNS directs
   requests to the new service, close the old endpoint to new
   deliveries. Drain the queue before retiring the old account.

During the pause the service can carry out the recorded move and
answer status requests. It suspends other writes to the shared
records before taking the snapshot. Each installation records its
own transfer steps. Use the move ID to exchange those steps, the
verification results and the receipt. At the destination, check
the published commit against the branch and save that result with
the transferred publication.

A retry after a lost reply preserves the original step numbers
and receipt. Once the source has issued the receipt it stays
paused, even if the destination has yet to receive it.

If Nix created a numbered link but stopped before selecting it, the
destination checks that the original selection is intact and that
the only addition is the expected link to the reviewed generation.
It can then finish the switch under the recorded receipt. An
unexpected link requires review.

If the one-hour deadline expires, check the live branch and the
source's transfer decision. When the reviewed commit is already on
the branch, an administrator can renew the credential for the same
pending move and repeat an incomplete copy and its checks. Cancel
only after establishing that the source still owns deployment, no
publication or transfer can still complete and the branch places the
service on the source. On cancellation, revoke the credential and
reprocess saved notifications there.

Both servers release temporary roots after failed preparation,
cancellation or completion. Keep a path protected while a retained
generation, saved preparation or pending request still needs it.
The history can retain the identifier and outcome of a deployment
after its store path has been retired.

### Checking new tables

Every migration must place each table in one of the five schemas.
Compare the PostgreSQL catalogue with the tables exercised by
the transfer tests. Require a test record for each shared table and
check every column at the destination. For each local table, check
that the destination has kept its own records or started empty.
Make an unclassified table or a missing test case fail the check.
This keeps a new approval or reason for waiting within the scope of
the transfer tests.

## Introducing the database

Start with tests for the [acceptance criteria](#stage-4a-acceptance-criteria).
Write the database tests against PostgreSQL before implementing
the schema. Exercise constraints directly, including transactions
that must fail at commit and claims made from separate connections.

Introduce one reviewed baseline schema for a new installation.
Build the service's request handling, worker and status queries
against it in that order. Keep the deployment rules in the shared
core library and the checks of Git, Nix and servers in the operations
library. The service translates between those types and the tables.
The clients continue to use the [provider protocol](provider-operation.md#how-clients-communicate-with-hostenv).

An existing provider can choose a fresh start during a maintenance
window. Stop new submissions, account for accepted deliveries and
finish or explicitly resolve outstanding work before retiring the
old service. Preserve a recoverable backup of the database, secrets,
checkout and required generations. Retain the previous history for
inspection. If a pending request, migration or move still depends
on it, defer the change.

Verify the branch, publisher, reservations, generations and running
profiles before enabling the new worker. Re-establish repository
permissions and SSH approvals. Show any deployment that lacks
confirmation as unconfirmed. Keep the old worker stopped. If setup
fails before the new worker accepts work or changes the fleet, the
operator can return to the previous installation. After that point,
reconcile the accepted work and external changes before switching back.

Apply later schema changes through numbered migrations. Test both a
new installation and an upgrade from the preceding version. Restore
backups with deployments paused and establish current ownership
before allowing a restored installation to start work.

## Stage 4a acceptance criteria

For the [stage assessment](README.md#assessing-a-stage), follow each
request from submission to its recorded outcome. Check the database
constraints against PostgreSQL. Compare the results shown to both
clients with the changes observed on the servers. For a move, repeat
the [stage 4 checks](provider-service-handoff.md#stage-4-acceptance-criteria)
with the new database.

Two requirements from the [stage 4 assessment](provider-stage-4-assessment.md#work-transferred-to-stage-4a)
must pass here before the database redesign is complete.

| Stage 4 checks | Requirement transferred to stage 4a | Stage 4a checks |
| --- | --- | --- |
| 4.06 and 4.13 | Detect missing or changed deployment holds and approvals before handing over responsibility. | 4a.11 and 4a.20 |
| 4.09 | Resume an interrupted client request for a published generation after the move advances the branch. | 4a.12 and 4a.17 |

| Criterion | Core and operations | provider-cli | provider-service | hostenv-ui |
| --- | --- | --- | --- | --- |
| 4a.01 | — | — | Enforce identities and relationships. | — |
| 4a.02 | Identify the consumers of a source. | — | Renew credentials and enforce grants. | — |
| 4a.03 | Parse the request. | Repeat a submission. | Recover the original operation. | Reconnect by request ID. |
| 4a.04 | Identify affected projects. | — | Account for deliveries and later pushes. | — |
| 4a.05 | Check the preparation and scope. | Choose successive targets. | Retain the inputs and generation. | — |
| 4a.06 | Inspect publication and selection. | — | Recover an interrupted publication. | — |
| 4a.07 | Verify outstanding requirements. | Report partial success. | Keep attempts and confirmations. | Show both results. |
| 4a.08 | Check the effects of a local repair. | Repair and redeploy. | Reassess pending work. | — |
| 4a.09 | Check the required connections. | — | Enforce independent holds and worker claims. | Show outstanding decisions. |
| 4a.10 | — | Resume progress. | Order committed work and compare authorised snapshots. | Resume or replace the provider view. |
| 4a.11 | Evaluate retained generations. | — | Check the complete copy. | — |
| 4a.12 | Inspect the profile links and original store path. | Submit a restricted generation request and follow it after the move. | Recover transfer and forwarding. Resume the same request. | Reconnect after the move. |
| 4a.13 | Verify the restored provider. | — | Initialise, upgrade and restore the database. | — |
| 4a.14 | Compare the requested changes. | — | Account for several pushes before deployment. | — |
| 4a.15 | Check the scope and timing of shared results. | Submit overlapping and fresh requests. | Link compatible work to a confirmation. | — |
| 4a.16 | Report the failed check. | Show the failure. | Preserve the previous confirmation. | Show both results. |
| 4a.17 | Check the three generation policies. | Request restricted deployments. | Enforce valid combinations of inputs. | — |
| 4a.18 | — | — | Verify keys, access grants and immutable history. | — |
| 4a.19 | — | — | Exercise dependencies, priority and restart. | — |
| 4a.20 | — | — | Check every table against the transfer rules. | — |
| 4a.21 | Check reservations and local deployment. | Deploy from a complete checkout. | Recover the hosted history from backup. | — |
| 4a.22 | Distinguish inspection failures. | Compare deployment and observation. | Verify the reporting views and indexes. | Show the same results. |

### Accepting work

- **4a.01** PostgreSQL rejects a deployment linked to another
  provider's generation and a duplicate attempt number. Reject a
  server restriction with no servers. In stage 4b exercise that rule
  through the request type and decoder. Retiring a project preserves
  its earlier results.
- **4a.02** Give two projects access to the same private library.
  Renew the shared connection, sign in with a second account and
  withdraw one grant. Only the authorised project can still fetch
  the library, using the original connection.
- **4a.03** Lose the reply after committing a request. Reconnect
  from both clients and repeat the submission. Find one operation.
  Reject changed inputs and a different user reusing its ID. Accept
  an authorised redeployment with a new ID.
- **4a.04** Deliver a push twice, then a later push while the first
  is running. Check that each change is accounted for once. Repeat
  with a push affecting two projects, one of which fails evaluation.
  Preserve its previous revision and recognise the service's own
  publication without starting a further deployment. Deliver a
  notification that matches no subscription and verify that its
  recorded reason explains why no operation was created.

### Completing a deployment

- **4a.05** Prepare one generation, restart the service and deploy
  it to two servers in separate requests. Check each scope. Repeat
  with changed reservations and an expired unpublished preparation.
  Neither stale preparation can be selected.
- **4a.06** Stop after a push succeeds and before selection. Resume
  from the verified commit. Repeat with a competing push and a
  failed branch lookup. Distinguish the two outcomes and leave
  the previous selection intact in both cases.
- **4a.07** Fail the shop's DNS update after confirming `node-a`.
  Check that both clients show the earlier confirmed shop release
  and the new failure. Verify the application separately, then
  finish DNS on retry. Keep both attempts and confirm the shop
  only after DNS succeeds. Check that the system on `node-a`
  was activated just once.
- **4a.08** Repair a system locally and interrupt an application
  after installing its profile. Resume hosted work with automatic
  deployment off. Verify the running system, finish the application
  activation and confirm that a fresh redeployment activates it again.
- **4a.09** Start two workers with a deployment awaiting repository
  access and SSH approval. Resolve one hold, change the host key
  during review and try the old approval. The deployment waits.
  Once both checks pass, have both workers claim the deployment
  at the same time. Only one claim succeeds.
- **4a.10** Commit a result during the initial browser load, then
  disconnect both clients during another attempt. Reconnect and
  check for missed or repeated results. Resume from a known cursor,
  then restart the service and replace the browser snapshot. Check
  that removed items disappear and request progress resumes from the
  saved sequence. Withdraw access and verify that replay stops.

### Moving and recovering the service

- **4a.11** Omit a pending approval, a cancelled move's review,
  an operator pause and a clean-up requirement in separate copies.
  Also change the destination and the generation awaiting review
  independently. Repeat with a retained profile that fails to
  evaluate. Identify each discrepancy and leave responsibility with
  the source. Restore a complete copy and verify that each hold
  still prevents the affected work until its own condition is met.
  In a separate run, cancel the move, run garbage collection and
  check that pending requests retain their generations while
  temporary roots have been removed.
- **4a.12** Use the hosted CLI to submit `deploy --generation ID --node NODE`
  for a published generation and one authorised server. Record the
  request identifier, store path and targets. Interrupt the worker
  after selection and before activation finishes. Start a separate
  move that advances the provider branch, with the shop's DNS update
  outstanding and a later push in transit.
  Interrupt the copy until the deadline passes, renew the credential
  for the published commit and lose the transfer reply. Stop again
  after creating the numbered link. On recovery, verify one owner,
  one selection, the original request scopes, completion of the DNS
  update and a single record for each delivery, including one sent
  twice. Check that the initiating deployment has kept its identity
  and gained a new attempt on the destination. Reconnect both
  clients using their original identifiers. Verify that the new
  worker resumes the earlier CLI request under its original identifier,
  uses the original store path, activates only the authorised targets
  and leaves the generation for the move selected.
- **4a.13** Initialise an empty database and repeat the installation
  with data present. Check that it preserves existing records.
  Restore a backup separately and compare permissions, confirmations,
  pending work and retained generations with the original. A restored
  worker stays paused while ownership is uncertain. For each later
  migration, repeat the comparison after upgrading from the preceding
  version.

### Sharing work between requests

- **4a.14** Deliver three distinct pushes to the same branch before
  starting the worker. Let one deployment cover all three. Verify
  three delivery records, their original revisions and links to the
  same deployment. Repeat with a change the worker cannot include.
  It must remain visible as separate work.
- **4a.15** During an automatic fleet deployment, request `node-a`
  from the command line. Pause after its health check. The second
  request must still be waiting. Confirm `node-a` and fail `node-b`.
  Check that the confirmation satisfies the overlapping request,
  that the system on `node-a` was activated once and that the
  fleet request remains open.
  Repeat with stricter checks on the second request. The earlier
  result cannot satisfy those checks. Finally request a deliberate
  redeployment after confirmation and observe a new activation.
  Repeat with identical timestamps for acceptance and confirmation.
  The order of committed changes must give the same decisions.
- **4a.16** Start with a confirmed release and fail a required health
  check on the next release. Both clients show the failed check
  alongside the previous confirmation. No fulfilment can refer to
  the incomplete target. Retry successfully and check that the
  original failure is still available.
- **4a.17** Exercise `exact`, `at_revision` and `compatible` after a
  change of placement. The first two retain their original pins.
  The third can use a new plan only for the original change. Keep
  both plans. Check that an expired, unpublished preparation still
  requires fresh review. Reject an exact request without a pin, a
  replacement pin, a profile combined with requested servers and an
  attempt to use project scope from a client.

### Checking the database design

- **4a.18** Review the keys and dependencies of each relation against
  the [normalisation and integrity rules](#reading-the-logical-schema).
  Verify that the service cannot change or delete a past event,
  decision, plan or confirmation. Stage 4a checks direct writes as
  the service role. Stage 4b checks the [Haskell interface and operator
  repairs](provider-service-database-operations.md#preserving-history-and-repairing-records).
  Verify that PostgreSQL rejects deletion of a referenced parent.
  Rename a repository, then reuse its old path for a different
  repository. Neither can inherit access. Reject
  concurrent attempts to open two grants for the same consumer,
  repository and capability, even with different approved paths.
  Remove optional diagnostic documents and repeat the eligibility
  and confirmation checks with the same results.
- **4a.19** Queue work at different priorities, including a high
  priority deployment with a pending prerequisite and one whose
  retry time is in the future. Check the order of eligible work.
  Reject a dependency cycle. Finish the prerequisite while the
  worker is stopped, then restart it. It must find the
  newly eligible work and respect the remaining retry time. Pause
  the publisher or withdraw authority and check that no changes
  reach the checkout or servers.
- **4a.20** Compare every application table in the PostgreSQL
  catalogue with the transfer tests. Add an unclassified table in
  a test migration and verify that the check fails. Omit one column
  of a shared record and detect the difference. Include every column
  that determines whether a hold or approval still applies. Confirm
  that copying the shared records leaves local authority, credentials, worker
  claims and unacknowledged deliveries on the original installation.
- **4a.21** Simulate the loss of the hosted database. Start from a
  complete checkout on a workstation with no service data. Select
  local deployment and deploy a change. Check that allocations
  respect existing reservations. Recover the records from backup,
  establish ownership and verify the local changes before resuming
  queued work.
- **4a.22** Compare the results of the reporting views and both
  clients after a successful release, a later failed attempt and an
  unreachable server. Repeat with a reachable server and a missing
  profile. Verify the different inspection outcomes and the same
  previous confirmation. Record the query plans for finding pending
  work, following progress and looking up confirmations with a
  representative deployment history.
