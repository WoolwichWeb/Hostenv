# Stage 3 assessment

Stage 3 lets an operator deploy from a provider checkout or ask a hosted
worker to deploy the provider branch. Both the command line and the
Projects page can prepare generations and follow deployments. The
[Stage 3 acceptance criteria](provider-operation.md#stage-3-acceptance-criteria)
cover both routes.

All 20 criteria passed. The table combines earlier evidence with checks
repeated after integrating the changes from `main` at `fb38902a`.
All server activations in the fixtures were simulated.

## What the checks exercised

The first deployment checks started from the
[native Nix](../../template/provider/flake.nix) and
[Tack](../../template/provider-tack/flake.nix) templates with a test
project and local mirrors of the infrastructure inputs. Both used
the Nix planner with simulated SSH, DNS and activation.

The [local generation tests](../../packages/provider/cli/test/test-generations.sh)
use Git repositories and an isolated Nix store. They substitute test
commands for SSH, DNS and activation. The [project update tests](../../packages/provider/cli/test/test-project-updates.sh)
include working and broken projects. The [browser test](../../packages/provider/ui/test/test-browser.cjs)
opens the packaged Miso application in Chromium, prepares a generation
and deploys it from the CLI.

The [hosted protocol tests](../../packages/provider/service/test/test-provider-api.cjs)
use the service, PostgreSQL and the Git repositories from the
[webhook fixture](../../packages/provider/service/test/test-webhook-queue.sh).
The fixture simulates GitLab, Nix, deployment and server access. The
[interactive request tests](../../packages/provider/service/test/test-provider-requests.cjs)
use the same fixture to check a fresh installation, concurrent requests,
branch changes, service moves and recovery after partial deployment.

The [proxy test](../../packages/provider/service/test/test-proxies.sh)
checks both generated Nginx configurations with their packaged binaries.
It opens a TLS connection to the public proxy, which passes the request
through the environment proxy to the service. The fixture uses private
sockets and a test certificate. In a separate check, the packaged CLI
and Chromium connected over an isolated loopback network through both
proxies. They shared a generation and retrieved a deployment result
with the administration pages under `/ui` and again under `/administration`.

The [test guide](../../tests/README.md#provider-plans-and-deployment-access)
lists the maintained checks. After merging `main`, all 45 selected Nix
checks passed on `x86_64-linux`, including the full webhook queue,
publication, handoff and repository access suites. All three Cabal test
suites passed. The [migration test](../../tests/integration/provider-tack-migration-vm.nix)
ran in a NixOS virtual machine with a local GitLab fixture. Separate
checks exercised shutdown, branch changes and recovery with test providers.

## Results

Each number refers to the corresponding row in the
[acceptance table](provider-operation.md#stage-3-acceptance-criteria).

| Criterion | Result | Local operation | Hosted operation |
| --- | --- | --- | --- |
| 3.01 | Implemented and verified | Both templates deployed the system and environment with the default and explicit local settings. Existing pins stayed fixed. Tack added a pin for the new environment. An invalid setting stopped both deployments before activation. | Enabling the service left the local publisher in control. |
| 3.02 | Implemented and verified | A preview and deployment both required the fleet after a profile removal in a fresh clone and after an unfinished migration. Preview preserved the selection. A subsequent deployment read the edited source. | A fresh service rejected an out-of-scope preview and a plan that differed from the committed plan. After an interrupted switch, a preview left deployment history unchanged. Deployment and project update previews reported a missing selection link without restoring it. A subsequent preparation restored the link without activating a server. When the store path was missing, neither preview fetched it from the configured archive. |
| 3.03 | Implemented and verified | Two separate server deployments used the same store path and selection. Changing the starting selection invalidated a preparation. | Requests that shared all or part of a deployment each showed the generation and the targets it confirmed. A new preparation included a third server while the selected generation retained two. Chromium changed the target list when the operator chose a different preparation. |
| 3.04 | Implemented and verified | The generation tests exercised one server and one profile, rejected an unexpected server and stopped a profile deployment that needed a system change. | Removing a profile from one server and preparing the revision left the worker unable to deploy just the other server. No activation occurred. |
| 3.05 | Implemented and verified | Project previews retained the original files. A partial update kept the rejected revision, saved accepted updates and returned an error. | The worker refused a service move before committing, including when another project failed to update. When Git accepted an update but lost the reply, the worker confirmed it by fetching the branch. The next fleet notification caused no activation. A partial update retained the rejected project’s revision and published the accepted change without activating a server. |
| 3.06 | Implemented and verified | The packaged CLI opened a private session without a database or GitLab. The CLI deployed the browser generation and the page showed the selection. Both use the same checkout lock and reservation checks. | The local entry point bypasses service setup and the worker. |
| 3.07 | Implemented and verified | The CLI showed the destination before prompting. It requested authorisation again after revocation. | The fixture renewed a grant close to expiry, refused an expired grant and stopped a revoked connection. Accepted records remained in PostgreSQL. |
| 3.08 | Implemented and verified | An unpublished change to `flake.nix` stopped submission and appeared in the diagnostic. The file stayed in place. | The hosted snapshot exposed both the branch revision and the earlier checkout. The worker accepted the branch revision and rejected a stale submission with both commits in the response. |
| 3.09 | Implemented and verified | The CLI retrieved the failed request by identifier. Projects showed the same generation, the confirmed first server and the activation failure on the second. | Status and Deployments showed node1 as confirmed and node2 as outstanding. Replaying the identifier caused no activation. When an automatic fleet deployment failed on node2, a waiting request for node1 reused its confirmations. The fleet retry activated only node2. A new request after the retry activated node1 again. |
| 3.10 | Implemented and verified | The packaged CLI rejected `plan`. Both templates, help, recovery messages and examples use the new commands. The NixOS VM migrated a provider from native Nix to Tack, then updated and deployed a project. | The service calls the operations library. The webhook tests exercised registration, deployment key previews, project updates and automatic deployments. The test command for Nix rejects calls to the provider CLI. |
| 3.11 | Implemented and verified | The listener bound to IPv4 loopback. Chromium was refused with the wrong token. A termination signal waited for the suspended check. After a forced stop, status found the installed build. Both interfaces reported unknown results when SSH inspection failed. | Browser tests rejected the wrong origin and session token. The interruption checks used the native CLI binary with simulated DNS and HTTP responses. |
| 3.12 | Implemented and verified | The CLI and temporary interface used the same hosted generation. During an outage both reported the failure, the checkout still had no local generation directory and the activation log stayed unchanged. | The worker prepared the generation submitted through the browser and deployed it for the CLI. Both browsers reconnected when the service returned. |
| 3.13 | Implemented and verified | The CLI suggested changing publisher after a successful deployment and on a later status check. Activation failure, a closed queue and an unavailable service produced no suggestion. The setting stayed local. | The probe refused a stopped worker, a different repository, a different branch and a missing remote branch. An idle worker that could read the branch but could not evaluate the publisher failed the probe before the first request and during the retry delay. A valid local setting passed. |
| 3.14 | Implemented and verified | A local deployment repaired a failed installation. With the service stopped and the credential directory inaccessible, a fresh clone with current reservations adopted a generation configured for hosted deployment. The working flake selected local deployment. Repair and removal succeeded. A move outside the requested scope stopped before activation. | The local commands needed no workstation grant or running service. |
| 3.15 | Implemented and verified | The CLI read the publisher from a pinned Git submodule. | A fresh service fetched an approved private settings pin before evaluating the publisher. The service accepted a deployment with the worker stopped. On restart the worker read the new local setting from the branch and held both the deployment and a project notification. The checkout, selection and servers stayed unchanged. Separate checks covered a missing branch, a failed evaluation and recovery after a failed fetch. |
| 3.16 | Implemented and verified | The operator changed the publisher through Git. A separate test changed the setting without a webhook. | The hosted view showed the local setting before the first request. An active request finished while a second request and an older notification waited. The worker deferred its next check while the branch selected local deployment. When its timer expired, the first queued fleet delivery resumed after an interactive request. Each server activated once. |
| 3.17 | Implemented and verified | The native and WebAssembly builds compiled [core](../../packages/provider/core/hostenv-provider-core.cabal). The [browser package](../../packages/provider/ui/hostenv-ui.cabal) depends on core. | The service and CLI use [operations](../../packages/provider/operations/hostenv-provider-operations.cabal). [Core](../../packages/provider/core/Hostenv/Provider/Decision.hs) decides whether observed moves require the fleet and which targets remain. The worker resumed the same request after interruptions before and after selection and activation. An inspection failure stopped activation. When the worker restarted after confirming node1, it activated only node2. The same decision preserved node1’s confirmations for the overlapping request in 3.09. |
| 3.18 | Implemented and verified | The native client and Chromium used the same versioned endpoint through Nginx with the administration path changed. | Both generated proxies passed configuration checks and carried authenticated WebSocket traffic. The service refused invalid requests, unauthorised users and wrong origins. Revocation ended the subscription. |
| 3.19 | Implemented and verified | The CLI retrieved a result by identifier and an intentional second deployment received another identifier. | Replaying a request returned its recorded output. Changing its target failed. A fresh request for the same revision activated its server even while a different server was deploying. The saved output included the underlying Nix error. A client reconnected during a suspended health check and received exactly the events after its cursor in PostgreSQL. |
| 3.20 | Implemented and verified | The temporary Projects page showed the generation selected by the CLI and recovered after a service restart. | The first status response identified the publisher selected by the branch. Chromium showed refused access during initial loading and then a successful connection. The rebuilt client followed a CLI request and displayed its result. Both browser sessions recovered their selection when the service returned. The activation log stayed unchanged during the outage. |

The first Projects page keeps its current view in memory. A reconnecting
client supplies a fingerprint of the last view and the sequence number
of the last request event it received. The service sends a replacement
view if it changed and replays missing request events in order.
[Stage 3a](provider-ui.md) covers persistent browser storage, incremental
updates and installation of the web application.
