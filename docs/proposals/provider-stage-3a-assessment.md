# Stage 3a assessment

**Stage 3a is complete.** All 14 [revised criteria](provider-ui.md#stage-3a-acceptance-criteria)
passed. Two checks remain open in [stage 5](provider-service-setup.md#stage-5-acceptance-criteria).

| Stage 5 criterion | Check transferred from stage 3a |
| --- | --- |
| 5.11 | Observe an administrator unfamiliar with Hostenv completing the [administration tasks](provider-service-usability.md#acceptance-tests) unaided. The browser tests for 3a.08 established what each action changed. The walkthrough will assess whether the operator can predict and recognise those effects. |
| 5.12 | Install Hostenv on a physical phone, launch it from the home screen and follow a saved link. Repeat with a different `uiBasePath`. The mobile checks for 3a.10 used emulation. |

## What was tested

The UI, CLI, service and shared libraries came from commit
`7cc13fabfa90fb5f6e3e10ddfd94ca2a3bf5ba87`. Both clients used version 1
of the [provider protocol](../../packages/provider/core/Hostenv/Provider/Protocol/V1.hs).
The [Miso application](../../packages/provider/ui/Main.hs) owns the
screens, navigation and reviews. The [service](../../packages/provider/service/Hostenv/Provider/API.hs)
authorises requests and sends observations and results over WebSockets.

All 230 flake checks for `x86_64-linux` passed. Nix reused matching
store outputs. The three native Cabal suites and the [VM tests](../../tests/README.md#vm-tests)
for Tack migration, service handoff and renewal also passed.

The [hosted browser tests](../../packages/provider/service/test/test-provider-ui.cjs)
used Chromium, the packaged service and worker, local Git repositories
and PostgreSQL. The fixtures simulated GitLab, planning, server access,
activation and health responses. Additional tests delayed browser reads
and network replies, restarted the service and exercised both Nginx
proxies. No production provider or live GitLab installation took part.

## Results

| Criterion | Result | Evidence |
| --- | --- | --- |
| 3a.01 | Implemented and verified | Building the [UI package](../../packages/provider/ui/package.nix) in isolation with a pinned copy of core produced identical files. The service selected that build at `/control`. Both the [private browser](../../packages/provider/ui/test/test-browser.cjs) and the hosted worker deployed the reviewed generation. |
| 3a.02 | Implemented and verified | Saved records stayed visible after authentication while provider replies were delayed. An older IndexedDB read arriving after a preview finished preserved the review and left the completed request off the outstanding list. |
| 3a.03 | Implemented and verified | Projects and Servers reflected additions, removals and changed access. Replaying 13 changes triggered one dashboard request. Repeating an update produced no duplicate. |
| 3a.04 | Implemented and verified | The browser recovered from an interrupted write, a missed update and an expired cursor. It continued in memory with storage disabled. Restarting a private service rechecked installed profiles. |
| 3a.05 | Implemented and verified | Switching accounts during a session lookup left both tabs on the new account. A late reply could not clear the new copy. Sign-out and withdrawn access removed saved records. A connection to a different provider was rejected. |
| 3a.06 | Implemented and verified | After a lost acknowledgement and service restart, the CLI and Deployments showed the same request, generation and four confirmed targets. A simulated HTTP 503 left `node2.manual` outstanding. Each target activated once. Following either of two missing requests recovered its original proposal and identifier. |
| 3a.07 | Implemented and verified | Keyboard focus and comparisons survived unrelated updates. Changed fingerprints and revisions required a new decision. A failed branch lookup disabled deployment and preserved the preview until the same revision returned. |
| 3a.08 | Implemented and verified | [Administration checks](../../packages/provider/service/test/test-deployment-access.cjs) covered setup, registration, cancellation, publication failures and recovery. After a stale permission review, PostgreSQL showed no new grants. The second submission granted only the two selected repositories. The [migration test](../../packages/provider/service/test/test-service-migration.sh) published the reviewed change and opened Servers. |
| 3a.09 | Implemented and verified | The browser rebuilt an older saved copy. A protocol mismatch allowed a compatible update to install. The outstanding request and saved single-server review could each be recovered after restarting. |
| 3a.10 | Implemented and verified | Desktop Chromium installed and launched the application in standalone mode at `/ui` and `/management`. Mobile emulation checked the manifest, worker scope and return to Deployments after sign-in. The private session worked without installation. |
| 3a.11 | Implemented and verified | A returning tab and an installed window showed a saved project before live replies arrived. Neither downloaded the application files again. See the [measurements](#application-downloads). |
| 3a.12 | Implemented and verified | Offline results retained their observation dates and changes were disabled. Expiry hid the results, including after an offline relaunch. The service worker cached only release files. |
| 3a.13 | Implemented and verified | An interrupted stylesheet update reused the WebAssembly module. Open server, workstation and deployment reviews prevented a restart. Once the review closed, the application resumed following the original request without submitting it again. |
| 3a.14 | Implemented and verified | Clearing application files, IndexedDB and then both restored the earlier deployment from the service and resumed live updates. |

## Application downloads

Desktop Chromium ran under a virtual display against a local provider.
The browser measured application asset transfers and the time from
navigation until a project was visible. Both service versions served
the same UI. These figures describe one run at `/ui`.

| Visit | Application bytes transferred | Time |
| --- | ---: | ---: |
| First visit | 1,440,222 | 2,546 ms |
| Returning tab with saved project | 0 | 254 ms |
| Returning tab after a service upgrade, before live updates | 0 | 254 ms |
| Same tab with live project | 0 | 1,583 ms |
| Installed window with saved project after the upgrade | 0 | 291 ms |
