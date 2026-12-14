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

Use `[ ]` for work that has not started and `[~]` once work begins.
Mark a stage `[x]` when its changes have merged and every acceptance
criterion has been verified. Follow the links below for the scope,
dependencies and acceptance criteria of each stage.

| Stage | Deliverable | Suggested branch |
| --- | --- | --- |
| `[~]` 1a | [Extract the shared provider library](#1a-extract-the-shared-provider-library) | `refactor/provider-operations` |
| `[~]` 1b | [Improve deployment access](#1b-improve-deployment-access) | `feature/provider-service-deployment-access` |
| `[ ]` 1c | [Show provider repository status](#1c-show-provider-repository-status) | `feature/provider-service-repository-status` |
| `[ ]` 2 | [Save deployment plans as generations](#2-save-deployment-plans-as-generations) | `feature/provider-plan-generations` |
| `[ ]` 3 | [Deploy locally or through the hosted service](#3-deploy-locally-or-through-the-hosted-service) | `feature/provider-local-and-hosted-cli` |
| `[ ]` 4 | [Transfer responsibility for deployments](#4-transfer-responsibility-for-deployments) | `feature/provider-service-handoff` |
| `[ ]` 5 | [Complete automatic setup](#5-complete-automatic-setup) | `feature/provider-service-setup` |
| `[ ]` 6 | [Deploy Tack providers from the root flake](#6-deploy-tack-providers-from-the-root-flake) | `refactor/tack-deployment-entrypoint` |

## Assessing a stage

Each criterion has a stable identifier. For example, `1a.01` belongs to
stage 1a. Keep the identifiers when revising a proposal so that earlier
reviews still refer to the same requirements.

Before reporting a stage as implemented, account for every identifier
in the implementation report or merge request. Give the revision under
review, the result for each criterion and the evidence for that result.
One test may cover several criteria. Record which cases it exercised.
Where a criterion covers several cases, all of them must pass. For
example, a successful retry for an unchanged project covers only half
of `1a.07`. The report must also show what happened when another project
on the same server had an outstanding change.

| Result | Evidence to include |
| --- | --- |
| Implemented and verified | The code path, test or review and the observed outcome, including any state that had to stay unchanged. |
| Implemented, awaiting verification | Where the behaviour is implemented and which check remains. |
| Partially implemented | What works and which behaviour is missing or failed a check. |
| Outstanding | What remains to be built. |
| Blocked | What prevented implementation or verification and what would resolve it. |

Keep the stage in progress if any criterion is missing from the report
or has a result other than **Implemented and verified**. If all criteria
pass before merge, report the stage as verified and awaiting merge.
Keep test results with the change. Distinguish simulated services,
browser checks, virtual machines and live integrations. For a structural
requirement, trace the code as well as testing its behaviour.

## Dependencies and merge order

Each arrow marks a prerequisite. Work on a later stage can expose gaps
in an earlier one. Verify the prerequisite before signing off the
dependent stage, even when both are delivered together.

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

### 1a. Extract the shared provider library

Move the deployment operations into [`hostenv-provider-core`](provider-operation.md#stage-1a-extract-the-shared-provider-library).
Build the CLI and provider service with Cabal. Both executables call
the library directly. Keep the existing commands and provider files
working throughout the extraction.

The [stage 1a checks](provider-operation.md#stage-1a-acceptance-criteria)
trace each deployment decision into the library, compare local and
hosted requests and exercise the packaged service and worker without
the provider CLI or a Haskell compiler at runtime.
The [implementation report](provider-operation-assessment.md) records
the evidence for each check.

### 1b. Improve deployment access

Use the [deployment access page](provider-service-setup.md#stage-1b-deployment-access)
to guide an administrator through a failed preview and server identity
checks. Show when a manual repair has restored access. The
[stage 1b checks](provider-service-setup.md#stage-1b-acceptance-criteria)
cover the browser, SSH and the existing retry controls. The
[stage 1b assessment](provider-service-deployment-access-assessment.md)
records the results and the administrator’s walkthrough.

### 1c. Show provider repository status

Add a [read-only repository check](provider-service-setup.md#stage-1c-repository-status)
to the access page and **Projects**. With automatic deployments off,
push a corrected key to a test repository on GitLab. Verify that Hostenv
recognises it without changing its working copy, registering a webhook
or starting a deployment. Repeat the [stage 1c checks](provider-service-setup.md#stage-1c-acceptance-criteria)
from both pages, including when a check fails or finishes late.

### 2. Save deployment plans as generations

Extend the library to save each validated plan and its inputs together
in a read-only [Nix generation](provider-plan-generations.md). Import
existing account and hostname reservations and locked revisions.
Record deployment results for each target separately from the selected
generation. Keep the existing deployment entry points for native Nix
and Tack providers.

Run the [stage 2 checks](provider-plan-generations.md#acceptance-criteria)
through the shared operations. They cover generation storage, use and
recovery with the existing interfaces. Stage 3 introduces the new command
workflow and stage 4 moves those records between installations.

### 3. Deploy locally or through the hosted service

Introduce the [proposed commands](provider-operation.md#deploy-from-the-command-line).
Make planning part of `deploy`. Migrate existing callers before removing
the separate `plan` command. Update both provider templates, command
help and setup instructions together. The `hostenv-provider serve`
command starts the provider service in [local mode](provider-operation.md#local-operation).
When a hosted installation controls the provider, both workstation
interfaces send it requests.

Test [local and hosted operation](provider-operation.md#stage-3-acceptance-criteria)
separately. Verify that both interfaces show the same history and that
deploying a reviewed generation preserves its scope. Disconnect the
CLI during a hosted deployment and confirm it can find the original
request on reconnection. Stage 4 covers transfers between installations.

### 4. Transfer responsibility for deployments

Support [transfers between local and hosted installations](provider-operation.md#transfer-responsibility).
Preserve the full retained history when moving to a hosted service.
For a [move to a workstation](provider-service-handoff.md#returning-to-local-operation),
show the operator which history would be lost and verify that the CLI
can finish outstanding work and deploy the next change.

Run the [stage 4 checks](provider-service-handoff.md#stage-4-acceptance-criteria)
in both directions and between [two virtual machines](../../tests/README.md#vm-tests).
Interrupt a move and confirm that only one installation can resume
deployments and that every acknowledged request is accounted for.

### 5. Complete automatic setup

Connect the [GitLab registration and deployment controls](provider-service-setup.md#connect-the-provider-repository)
to the shared history. Let an operator review a revision, update the
working copy or deploy the reviewed changes. Preserve existing providers'
choices about automatic deployments.

Run the [stage 5 checks](provider-service-setup.md#stage-5-acceptance-criteria).
After verifying the servers' identities, close the browser and finish
setup from the CLI. Confirm that waiting work resumes only when the
service has control and access, and that a late GitLab notification
cannot repeat a completed deployment.

### 6. Deploy Tack providers from the root flake

Switch Tack providers to the [root deployment entry point](tack-deployment-entrypoint.md)
when they publish a new generation. Retain the entry point recorded in
earlier generations and keep native Nix providers on their existing path.

Compare [activation packages and locked revisions](tack-deployment-entrypoint.md#acceptance-criteria)
before and after the switch. Run the [local and remote deployment tests](../../tests/README.md#vm-tests)
and deploy a retained generation that uses the previous entry point.
