# Shared provider library assessment

Stage 1a on `refactor/provider-operations` is **verified and awaiting merge**.
The [acceptance criteria](provider-operation.md#stage-1a-acceptance-criteria)
were checked against the changes based on
`b5fcd435dccb27196d69e9fb80be2121126fed7e`. The Git tree ID for the
reviewed files, excluding this report, is
`68ed76df6ce6950bd5dd9704b78ef45f99ea8e67`.

## 1a.01. Where each decision is made

The [CLI](../../packages/hostenv-provider/cli.hs) parses options, calls
`Operation.runLocal` and translates the result to output and an exit
status. The [service](../../packages/hostenv-provider-service/Hostenv/Provider)
authenticates requests, maintains the queue, carries out Git operations
and reports progress. The following paths lead from those entry points
to [the library](../../packages/hostenv-provider-core/Hostenv/Provider).

| Route | Call path and decision |
| --- | --- |
| Local deployment | `runLocal` calls `runRequest`. `Generation.begin` checks the local installation. `Operation.select` prepares or selects the plan. `Generation.validate` calls `PlanTransition.validatePlanTransition`, `Decision.checkScope` and `Generation.checkApplied` before publication. `runDeployProfile` and `runDeploy` activate and verify the permitted targets. |
| Registration | `Project.addProjectFlow` calls `Operation.proposal` with `Registration`. `Registration.ensureProjectPin` and `ProjectUpdates.planProvider` prepare the pin and plan. `Project.completeRegistration` passes the returned `PublishOnly` scope to `Publication.queueRegistration` after webhook setup. |
| Provider push | `Webhook.runFleetIteration` calls `Publication.checkProviderBranch`. `Decision.providerChange` checks ancestry and identifies the installation's own commits. It returns no work for those commits and fleet scope for an external change. `Publication.runFleetDeployment` passes that scope to `Operation.apply`. |
| Project push | `Publication.runPublication` calls `Operation.proposal` with `ProjectPush`. `ProjectUpdates.updateProjects` checks revisions and unrelated inputs. `Decision.projectTargets` compares the plans and chooses one profile, specific servers or the fleet. The queue stores this selection. |
| Service update | `Operation.reviewPlacement` calls `Decision.placement`. `requireStationary` blocks a move outside handoff. `Decision.handoffNodes` and `checkMoveRepository` check the reviewed move. The service arranges the transfer and calls `Operation.handoff` for preparation, cutover and retirement. |
| Publication | `Decision.publication`, `reviewedPublication` and `confirmPush` check the proposed and observed Git revisions. `Migration.Checkout` uses the same review and confirmation rules for SSH keys and migration. `Operation.apply` checks the installation and source checkout. `Generation.finish` validates the evaluated plan and locks before `publish` selects the generation. `Operation.activate` returns immediately for `PublishOnly`. |
| Retry | `Decision.decodeRequest` reads the saved scope. `deploymentRevision` and `Operation.reassess` compare the proposed and current revisions. `Decision.retryAgainst` checks scope, placement, project and application pins and neighbouring profiles' confirmations. `fleetCoverage` checks whether a fleet deployment can settle an earlier request. `Generation.record` retains the previous confirmation until verification succeeds. |

The worker schedules retries and retains newer deliveries. It has no
fallback from a failed profile or server deployment to a fleet deployment.
The CLI retains the old webhook output for callers that use it. The worker
does not consume it.

## Evidence

The [library suite](../../packages/hostenv-provider-core/test/Spec.hs)
uses two projects on one server with a second server available. The
[local generation tests](../../packages/hostenv-provider/test-generations.sh)
start local and hosted library calls from clones of the same Git commit.
They use real Nix stores and simulate remote checks and activation. The
[queue test](../../packages/hostenv-provider-service/test-webhook-queue.sh)
uses real Git, PostgreSQL, HTTP handlers and worker processes. It simulates
GitLab, Nix, Tack, SSH, DNS, activation and the health endpoint. The
[VM tests](../../tests/README.md#vm-tests) use NixOS guests. No production
server, live GitLab account or browser was used.

| Criterion | Result | Observed behaviour |
| --- | --- | --- |
| 1a.01 | Implemented and verified | The call paths above and the worker traces agree. A failed external deployment with exit status 3 retained the original request. |
| 1a.02 | Implemented and verified | Both the CLI and direct library calls planned, updated and published local Git projects, deployed an existing profile and recorded verification without a service or database. The [project update test](../../packages/hostenv-provider/test-project-updates.sh) preserved unrelated native locks. The migration VM compared the generated native and Tack plans, updated both site pins and confirmed just that profile on `node-a`. |
| 1a.03 | Implemented and verified | A disposable checkout produced a preview containing UID 2055. The owner retained its reservations and selection. Missing authority, a second installation ID and an independent checkout all failed before activation. |
| 1a.04 | Implemented and verified | Application changes selected only the named profile on its expected server. A wrong server, changed system settings and a new required secret stopped profile deployment. The library selected the affected server when authorised. |
| 1a.05 | Implemented and verified | The CLI refused a server limit for both a move and removal. The selection, SSH log and activation log stayed unchanged. Fleet deployment included both system profiles and placed the moved application on the destination. The move ordering and retirement checks exercised source cleanup. |
| 1a.06 | Implemented and verified | A rejected registration push left the accepted plan and upstream branch unchanged with the proposal queued. After confirmation, the selected plan contained `fixture__new` with no activation. The following `acme__site` commit retained that registration. |
| 1a.07 | Implemented and verified | Following a failed `manual__site` server deployment, only the `env-main` pin changed. The retry named `acme__site`, stayed queued and activated neither project. Restoring the pin allowed the server deployment. The library also held a neighbour already outstanding at the original attempt. |
| 1a.08 | Implemented and verified | A changed server setting and a changed secret list each held the saved profile request without activation. Restoring both allowed only `node1.main`. Fleet retries kept fleet scope. A missing requested pin prevented an unrelated revision from satisfying the request. |
| 1a.09 | Implemented and verified | The running worker refused to disable itself and required handoff for a move. The library also refused removal of the running environment and linked the external procedure. An authorised external CLI deployment retained the disabled environment. Removal remained subject to fleet and retirement checks. Both handoff VM variants completed source retirement. |
| 1a.10 | Implemented and verified | An invalid deployment failed validation without changing the selected plan, activating or changing DNS. A failed HTTP check recorded successful activation, failed verification and the prior confirmation. The library returned the step and cause, the CLI exited unsuccessfully and the same worker processed a successful retry. |
| 1a.11 | Implemented and verified | Changing diagnostic text left publication, scoped deployment, fleet deployment and review outcomes intact. A truncated plan and an unknown queued type stopped the worker before publication or activation. Ambiguous legacy fleet requests are held for review because older workers also stored a null scope after failures. |
| 1a.12 | Implemented and verified | Cabal built all three packages. Both executable components declare the library directly. The operations suite passed independently and both Cabal suites passed together. |
| 1a.13 | Implemented and verified | The web process, worker and configured handoff wrapper executed the compiled service. Its 29-path Nix closure included no GHC, provider CLI or Hostenv source. The module check matched both unit commands and the wrapper. The flake API check ran the override fixture. |
| 1a.14 | Implemented and verified | The queue and migration tests traced executable launches, including Nix arguments, with the provider CLI off the service path. Neither trace contained a compiler or provider CLI invocation. Preview left the checkout untouched. A stale key preview and a rejected push left the branch unchanged. Retrying published the reviewed key with no deployment. Migration preserved the plan and activated no server. Registration, external pushes, project updates, failures and retries produced the changes above. |

## Checks run on x86-64 Linux

- GHC 9.12.3 built the Cabal project offline with tests enabled.
  `cabal test hostenv-provider-core:operations` checked the library in
  isolation. `cabal test all` covered both test suites.
- The [Nix CLI checks](../../packages/hostenv-provider/tests.nix)
  include 17 builds and tests. The
  [library and service checks](../../tests/unit/hostenv-provider-service.nix)
  include the packaged queue test. The
  [service module check](../../tests/integration/provider-service-module.nix)
  traces the configured handoff command and the
  [flake API check](../../tests/integration/flake-api.nix) exercises the
  package override. All 23 checks passed, as did 53 further checks
  covering plans, templates and tooling.
- `provider-tack-migration-vm-test` used real Nix and Tack with local
  repositories. Only the connection to the application server and the
  activation command were simulated for the final profile deployment.
- `provider-service-handoff-vm-test` and
  `provider-service-handoff-renewal-vm-test` used SSH and deploy-rs
  between guests with fixture GitLab and DNS services. In the initial
  run the destination web unit started before its OAuth file arrived.
  The unit restarted after the credentials were copied. Both tests
  checked that the source account was removed and the later delivery
  was still available on the destination.
