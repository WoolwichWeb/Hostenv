# Stage 4 assessment

**Stage 4 is complete.** All 13 revised criteria passed.
Two requirements from the original assessment remain open in
[stage 4a](#work-transferred-to-stage-4a).

The [Stage 4 criteria](provider-service-handoff.md#stage-4-acceptance-criteria)
cover a local repair and a transfer between hosted workers. The commit
that added this assessment includes the implementation and tests.
To verify those changes, run these commands from the repository root.
The result should be `26912f4d5338a914a81a570af6168989f47ea8b3`.

```sh
stage4=$(git log -1 --format=%H --diff-filter=A -- docs/proposals/provider-stage-4-assessment.md)
git diff --binary "$stage4^" "$stage4" -- modules packages tests | git hash-object --stdin
```

## Work transferred to stage 4a

The original assessment found gaps in 4.06, 4.09 and 4.13. The
[database redesign](provider-service-database.md#stage-4a-acceptance-criteria)
now owns the following two requirements. Both failures were reproduced
when reassessing stage 4.

| Stage 4a checks | Outstanding behaviour | Evidence from stage 4 |
| --- | --- | --- |
| 4a.11 and 4a.20 | Detect missing or changed holds and approvals before takeover (4.06 and 4.13). | Changing `webhook_events.move_review_generation`, `cancelled_destination`, `waiting_for_cleanup` or `provider_request.pause` independently left the transfer comparison unchanged. Changing the SSH approval requirement did change the result. |
| 4a.12 and 4a.17 | Resume an interrupted client request for a published generation at its original path and scope (4.09). | A WebSocket request stopped after selection. After a simulated move advanced the branch, the worker rejected the original revision before reassessing the request in `provider_request.task`. |

## Test installations

The [request tests](../../packages/provider/service/test/test-provider-requests.cjs)
run the CLI and hosted worker with separate Git checkouts, a local GitLab
substitute and PostgreSQL. The planner, SSH observations, health responses
and activations are simulated. The fixture runs the worker’s shell
comparison against a local symlink and a separate NixOS output path.
The local repair stops PostgreSQL and suspends the web process. The [handoff tests](../../packages/provider/service/test/test-handoff.sh)
use separate databases, real Git, database dumps and restores, and
substitutes for SSH, Nix and external services.

Both [VM runs](../../tests/integration/provider-service-handoff-vm.nix)
use the service publisher, two NixOS machines with separate stores and
databases, OpenSSH, deploy-rs, systemd and local substitutes for GitLab,
OAuth, Cloudflare and DNS. The first run publishes the reviewed commit
and switches a TLS proxy between servers for the CLI and
[Chromium](../../tests/integration/provider-handoff-client.cjs).
The second uses a different state directory for the move, starts with
the reviewed commit on the branch and renews an expired ticket. Both
runs check the installed reservation’s location, owner and permissions
and reject a private ticket owned by a different account. The service
tests check that the queue keeps buffering when the source ticket is
world-readable or a symbolic link. Cutover waits until the private file
is restored. These checks use test accounts and local integrations.

| Checkpoint | Source | Destination |
| --- | --- | --- |
| Preparing | Owns the queue, buffers deliveries and keeps 11 selected in the first run or 13 in the second. | Closed. After copying, selects the same number, including when 12 is newer than the selection. |
| Transfer recorded | Cannot deploy, even if the reply is lost. Keeps its original selection. | Holds responsibility. After selecting the move as 13 or 14 respectively, can receive notifications. Deployments wait for source retirement. |
| Forwarding complete | Returns HTTP 503 before the account is removed. | Opens the deployment queue only after checking DNS and retiring the source. Project delivery 1 still needs the SSH decision for `shipper@destination` on `destination.east`. |

The checks compare the generated request ID and store paths directly
between servers. Named records include `earlier-result`, `waiting-on-12`,
the project webhook for `fixture/site` and the separate interactive move
`deploy-move`. The four accepted project notifications advance the same
delivery to generation 4. Two reach the destination through forwarding.

## Results

| Criterion | Result | Evidence |
| --- | --- | --- |
| 4.01 | Implemented and verified | The local CLI failed a health check for `node1.main`. On resumption the worker repeated the check and retained the project notification. In a separate pause, the activation of `node1.manual` failed after installing its profile. With no health check for that application, the worker ran the script again. Personal credentials stayed on the workstation. |
| 4.02 | Implemented and verified | `Client.checkRevision` reported both commits for a stale workstation. Editing only the working configuration let the CLI deploy locally while the restarted worker still read `service`. The worker paused at the committed `local` revision and accounted for the next hosted delivery once after restart. |
| 4.03 | Implemented and verified | The worker confirmed node1 and failed on node2. With PostgreSQL stopped the CLI repaired node2 and made another change. UID 2100 and `retired.test` stayed reserved. The worker compared the installed profiles and running systems, kept project 700’s delivery and avoided both system activations. A fresh manual request redeployed both servers. A different running system required activation even with a matching profile. |
| 4.04 | Implemented and verified | An unreachable service left a fresh clone without a profile or an activation. After a local edit, missing `state.json` blocked deployment. Restoring the tracked reservations allowed the same clone to deploy without a hosted approval. |
| 4.05 | Implemented and verified | Both VM runs rejected a move when the evaluated placement differed from the committed plan. The service tests also rejected an unpublished reservation and a stale lock. Preparing a move without a saved generation left the source selection and saved preparations unchanged. `preview-move` and `save-move` left deployments running. `deploy-move` started a pause that survived restart and blocked competing writes. |
| 4.06 | Implemented and verified | A mismatched database schema, a missing generation and a missing store object for its preparation each blocked takeover. After retry the destination read the reviewed checkout, SSH approval, deployment history, permissions and prepared sources. |
| 4.07 | Implemented and verified | A failed ticket preparation and a cancelled move released temporary generation roots. Expiry before publication reopened the source only while its original placement was current. A competing push survived. Expired and replaced tickets failed. Repeating a cancelled move required confirmation. |
| 4.08 | Implemented and verified | On a branch that already contained the move, renewal after a lost checkout import reply left the source in preparation. Takeover stayed blocked until the copy was checked again. Renewal after publication also succeeded. After a lost transfer reply, retrying with a later Git revision returned the original receipt and preserved that revision. |
| 4.09 | Implemented and verified | Before the receipt the destination rejected an extra numbered link. After transfer it recovered interruptions before and after switching the selection without adding another number. The old worker stayed paused. The project retry used the current plan. With `provider_publication.requested_generation` set directly in the test database, it used the original store path. Both retries activated only `node1.registration` and kept the move selected. |
| 4.10 | Implemented and verified | The pause waited for a write in progress. A push during the exported snapshot was saved separately. During DNS cutover, a lost acknowledgement left the delivery on the source. The retry preserved a single destination receipt for that ID. Retirement waited for both forwarded IDs, consistent DNS and final acknowledgement. |
| 4.11 | Implemented and verified | Both clients resumed the same request through the new endpoint, saw each progress message once and found the earlier result and preparation. Projects and status agreed on the owner and pending SSH approval. The browser sent a follow request with a cursor. The attempt count stayed at zero until a new request was submitted. |
| 4.12 | Implemented and verified | Both VMs rejected a preparation that listed a file outside the allowed directories. They preserved 11 and 12 and repeated the transfer after `restore 11` created 13. A retained generation with a failing application profile returned the expected node names but blocked the move when Hostenv evaluated its derivation. After garbage collection both servers agreed on the exact store paths for the prepared source and its starting inputs. The CLI test released both preparation links at publication and kept the selected generation. The old preparation failed the starting selection check after cutover. |
| 4.13 | Implemented and verified | Missing reservations, a generation needed by `waiting-on-12`, a missing migration marker and a changed SSH approval each stopped takeover. After retry the project delivery still waited for the SSH decision. The generation tests recorded migration completion after reconciling an already retired source. |

To repeat the assessment, run the [provider tests](../../tests/README.md)
and both [VM variants](../../tests/README.md#vm-tests) from the repository root.
