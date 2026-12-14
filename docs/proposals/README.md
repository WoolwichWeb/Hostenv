# Provider implementation roadmap

Hostenv operators should be able to set up a server, deploy from a
workstation and later hand deployments over to a hosted service. The
command-line interface (CLI) and the web interface should agree on the
current plan, what each server is running and what still needs attention.

Stages 1a, 1b and 1c can start in parallel. The two improvements to the
web interface can ship independently. This lets operators check whether
Hostenv has picked up a corrected deployment key while work on the
underlying deployment code continues.

## Progress

Update the marker in this table as implementation progresses. Use
`[ ]` for work that has not started, `[~]` for work in progress and
`[x]` once the changes have merged and the stage's acceptance tests
pass. Follow a link in the table to find the scope and tests for that
stage.

| Stage | Deliverable | Suggested branch |
| --- | --- | --- |
| `[ ]` 1a | [Share provider operations](#1a-share-provider-operations) | `refactor/provider-operations` |
| `[ ]` 1b | [Improve deployment access](#1b-improve-deployment-access) | `feature/provider-service-deployment-access` |
| `[ ]` 1c | [Show provider repository status](#1c-show-provider-repository-status) | `feature/provider-service-repository-status` |
| `[ ]` 2 | [Save deployment plans as generations](#2-save-deployment-plans-as-generations) | `feature/provider-plan-generations` |
| `[ ]` 3 | [Deploy locally or through the hosted service](#3-deploy-locally-or-through-the-hosted-service) | `feature/provider-local-and-hosted-cli` |
| `[ ]` 4 | [Transfer responsibility for deployments](#4-transfer-responsibility-for-deployments) | `feature/provider-service-handoff` |
| `[ ]` 5 | [Complete automatic setup](#5-complete-automatic-setup) | `feature/provider-service-setup` |
| `[ ]` 6 | [Deploy Tack providers from the root flake](#6-deploy-tack-providers-from-the-root-flake) | `refactor/tack-deployment-entrypoint` |

## Dependencies and merge order

The arrows show which stages supply the work needed by the next stage.

```text
1a ──▶ 2 ──▶ 3 ──▶ 4 ──┐
             │         │
             └───▶ 6   │
1b ────────────────────┼──▶ 5
1c ────────────────────┘
```

Merge the three parts of stage 1 in any order. Stage 2 can start as soon
as 1a is in place. Stages 3 and 4 then establish where deployments run
and how that responsibility moves. Stage 5 brings those changes together
with the two earlier improvements to the interface.

The suggested release order leaves stage 6 until last so that the
existing deployment code provides a stable comparison throughout the
change. It can proceed independently of stages 4 and 5 once the new
CLI can deploy a saved generation.

### 1a. Share provider operations

Give the CLI and the deployment worker a
[common way to prepare, check and apply a plan](provider-operation.md#where-the-work-runs).
Identify the installation that controls publication and deployment for
each provider. Keep the current commands and file layout working through
this refactoring.

Run the [CLI tests](../../packages/hostenv-provider/tests.nix) and
[service tests](../../packages/hostenv-provider-service/Test.hs). Check
that both routes select the same targets for the same request and that
a failed plan stops deployment.

### 1b. Improve deployment access

Use the [deployment access page](provider-service-setup.md#stage-1b-deployment-access)
to guide an administrator through a failed preview and server identity
checks. Show when a manual repair has restored access. Test the page
with a keyboard, a narrow screen, a mismatched fingerprint and twenty
servers.

### 1c. Show provider repository status

Add a [read-only repository check](provider-service-setup.md#stage-1c-repository-status)
to the access page and **Projects**. With automatic deployments off,
push a corrected key to a test repository on GitLab. Verify that Hostenv
recognises it without changing its working copy, registering a webhook
or starting a deployment.

### 2. Save deployment plans as generations

Keep each validated plan and its inputs together in a read-only
[Nix generation](provider-plan-generations.md). Import existing account
and hostname reservations and locked revisions. Record deployment
results for each target separately from the selected generation. Keep
the existing deployment entry points for native Nix and Tack providers.

Exercise the [publication and recovery checks](provider-plan-generations.md#acceptance-criteria)
on new and existing providers. Interrupt publication, recover the latest
reservations and verify that a running deployment keeps using the
generation it selected.

### 3. Deploy locally or through the hosted service

Introduce the [proposed commands](provider-operation.md#deploy-from-the-command-line).
Make planning part of `deploy`. Migrate existing callers before removing
the separate `plan` command. Update both provider templates, command
help and setup instructions together. Support local use, a temporary web
session and CLI requests to a provider already managed by the hosted
service.

Test [local and hosted operation](provider-operation.md#implementation-and-acceptance-tests)
separately. Verify that both interfaces show the same history and that
deploying a reviewed generation preserves its scope. Disconnect the
CLI during a hosted deployment and confirm it can find the original
request on reconnection. Stage 4 covers transfers between installations.

### 4. Transfer responsibility for deployments

Support [transfers between local and hosted installations](provider-operation.md#transfer-responsibility)
and extend the existing [handoff between servers](provider-service-handoff.md)
to carry generations, reservations, pending work and deployment results.

Transfer control in both directions. Exercise the [handoff tests](provider-service-handoff.md#tests)
on [two virtual machines](../../tests/README.md#vm-tests). Interrupt a
move and confirm that only one installation can resume deployments and
that every acknowledged request survives.

### 5. Complete automatic setup

Connect the [GitLab registration and deployment controls](provider-service-setup.md#connect-the-provider-repository)
to the shared history. Let an operator review a revision, update the
working copy or deploy the reviewed changes. Preserve existing providers'
choices about automatic deployments.

Run the [setup and usability tests](provider-service-setup.md#implementation-and-acceptance-tests).
Complete setup from the CLI with the browser closed. Confirm that waiting
work resumes only when the service has control and access, and that a
late GitLab notification cannot repeat a completed deployment.

### 6. Deploy Tack providers from the root flake

Switch Tack providers to the [root deployment entry point](tack-deployment-entrypoint.md)
when they publish a new generation. Retain the entry point recorded in
earlier generations and keep native Nix providers on their existing path.

Compare [activation packages and locked revisions](tack-deployment-entrypoint.md#acceptance-criteria)
before and after the switch. Run the [local and remote deployment tests](../../tests/README.md#vm-tests)
and deploy a retained generation that uses the previous entry point.
