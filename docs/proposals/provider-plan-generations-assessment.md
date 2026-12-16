# Provider plan generations assessment

[Stage 2](provider-plan-generations.md#acceptance-criteria) was verified
at `7fcad015cb7b3b1e1cf069467a8ee358310688c7` on
`refactor/provider-core-api`. All 22 criteria passed. This revision uses
one writable reservation file. The CLI selects the generation before
copying its reservations and locks into the checkout. The service
confirms the provider commit before selecting the generation.

## Verification at 7fcad01

The [generation tests](../../packages/hostenv-provider/test-generations.sh)
started with `first` on server `a` (UID 2000) and `second` on `b` (UID 2001).
They ran the CLI and the [library tests](../../packages/hostenv-provider-core/test/Spec.hs)
in disposable Git repositories with isolated Nix stores. SSH, DNS,
deploy-rs and application responses were simulated. The
[project tests](../../packages/hostenv-provider/test-project-updates.sh)
checked both the root and generated locks, including a project with
applications on two processor architectures.

The [queue tests](../../packages/hostenv-provider-service/test-webhook-queue.sh)
ran the packaged service and worker with PostgreSQL, Git over HTTPS
and a simulated GitLab server. Chromium exercised the deployment access
screens. The [shared API assessment](provider-core-api-assessment.md)
covers the requests, progress events and interruption tests.

Both Cabal test suites and all 219 checks in
`nix flake check --keep-going -L` passed on x86-64 Linux. The
[12 VM tests](../../tests/README.md#vm-tests) also passed, including the
deployment to an emulated ARM64 server. Nix reused available results.
The checks used test providers and local substitutes for external
services.

| Criterion | Result | Observed behaviour |
| --- | --- | --- |
| 2.01 | Implemented and verified | Only explicit initialisation created an empty `state.json`. Removing it after publication stopped planning without changing the selection or replacing the file. |
| 2.02 | Implemented and verified | Adoption and the first hosted publication kept active and retired reservations and the locked revisions. The project test retained UID 10042 and its hostname and allocated 10043 next. No second reservation file under `generated/` was needed. |
| 2.03 | Implemented and verified | Missing names, UIDs or reservations and separate UID and hostname conflicts stopped adoption. An edit during adoption survived and the retry retained both claims. |
| 2.04 | Implemented and verified | The incoming plan could not conceal the removal of a server with an assigned environment. The worker compared it with the existing checkout on import and the selected plan thereafter. |
| 2.05 | Implemented and verified | Missing retirement declarations, accounts, runtime files, incomplete moves and outstanding requests blocked removal. The [DNS checks](#dns-during-retirement-and-recovery) distinguished active and retired environments. A retry after a failed first switch repeated the lookups and left the profile unselected when DNS failed. |
| 2.06 | Implemented and verified | Both native flakes evaluated the updated provider input while the unrelated application kept its revision. |
| 2.07 | Implemented and verified | The incoming Tack revision kept the obsolete native deployment lock absent. The preceding native generation still evaluated. |
| 2.08 | Implemented and verified | A missing ARM activation package left both rejected pins unchanged. Hostenv published the valid update, reported both outcomes, returned an error and did not deploy. Failure of the combined plan left both changes unpublished. |
| 2.09 | Implemented and verified | A refused registration push left the accepted plan unchanged. After Git confirmed the push, the worker selected the registration without activation. The next update retained it. |
| 2.10 | Implemented and verified | After restoration, preview and preparation showed changed placements and revisions even when no file needed rewriting. Changes to a server module and a submodule appeared separately. A dry run preserved the provider records. |
| 2.11 | Implemented and verified | Two deployments used the same prepared store path and selected it once. Changes to the branch, selection, locks or reservations stopped acceptance. Neither a reset nor deployment of a saved generation could bypass newer UID reservations. |
| 2.12 | Implemented and verified | A competing planner could not obtain the checkout lock. The retry saw UID 2142 already reserved. Intervening edits to locks and reservations survived. |
| 2.13 | Implemented and verified | A failed backup or switch left the checkout intact. After selection the new generation protected the allocation across interrupted file writes and a Git reset. Losing a reservation stopped planning until recovery. No failed publication started deployment. |
| 2.14 | Implemented and verified | After a lost push reply the worker checked the remote revision, recorded a confirmed push once, held uncertain work and preserved competing changes. Its own notification did not trigger a deployment. |
| 2.15 | Implemented and verified | The running deployment kept its original tracked edit, module contents and locks while a newer plan was published. A service worktree used the pinned submodule revision after the branch advanced. An incomplete source tree was rejected. |
| 2.16 | Implemented and verified | Pruning the generation link did not release a path protected by an active deployment. Losing the path before protection stopped deployment before the first server change. |
| 2.17 | Implemented and verified | Local retries inspected installed profiles. Failed inspection left services running. Failed verification, DNS or migration acknowledgement kept the hosted work pending. The successful retry consumed the fresh backup before source clean-up. |
| 2.18 | Implemented and verified | A retry respected the original scope against a newer plan and preserved later pushes. A request for a specific generation supplied through PostgreSQL stayed pending on a different path and deployed only the authorised profile on the correct path. |
| 2.19 | Implemented and verified | Preview and the default reply left generation 12 selected. Approval restored 11's inputs with current reservations as 13. Unattended confirmation included a reservation added since preview. A lost reply did not create another generation. Conflicting ownership, lost reservations and a move of the running service stopped the operation. |
| 2.20 | Implemented and verified | Recovery retained retired UID 2050, corrected a provisional UID to 2081 and showed resolved revisions, placements and DNS destinations. Missing inventory, conflicting observations or interrupted inspections stopped recovery. Concurrent edits survived. Archive recovery repaired a broken link and protected the path from collection. |
| 2.21 | Implemented and verified | The two callers agreed on deployment targets, remote actions and results for the same inputs. A local restart inspected the fleet. The worker recovered the accepted revision and UID 2444 before the checkout advanced, then detected a later reset that lost the allocation. |
| 2.22 | Implemented and verified | The worker recovered the intended generation and targets after interruption. Publishing a plan and deploying on `b` left `a.system` outstanding. The server could be removed only after the request completed. A new local command needed no saved request. |

## DNS during retirement and recovery

The [transition checks](../../packages/hostenv-provider-core/Hostenv/Provider/PlanTransition.hs)
used the current reservations to find `first.hosting.test` after `first`
had disappeared from both plans. The record still pointed to
`a.hosting.test`. The CLI warned and allowed removal. The service's
library entry point returned a `RetiredDnsRecord` event with the same
hostname and destination. The selected snapshot and root `state.json`
both retained UID 2000 and the hostname. No lookup was made for either
customer domain in the reservation.

[Recovery](../../packages/hostenv-provider-core/Hostenv/Provider/Recovery.hs)
in a fresh clone without a saved plan produced the same warning. Removing
the record cleared it. A failed lookup stopped recovery before it wrote
any files. For an active environment assigned to `a`, the preview showed
`a.hosting.test`, then `b.hosting.test`, then the absence of a CNAME
record. The proposed placement stayed on `a`. A destination outside
the inventory stopped recovery.

The retirement test selected these temporary store paths in order.
Generation 1 placed `first` on `a`. Generation 2 retired `first` and
marked `a` as retiring. Generation 3 removed `a` and kept `second` on
`b`.

```text
/build/tmp.g08MwudIFG/store/10v3li0am4k9hi65lrff330p63fqyxz0-hostenv-provider
/build/tmp.g08MwudIFG/store/wimz60311hlhldrdk323da3x6hdrbw79-hostenv-provider
/build/tmp.g08MwudIFG/store/h8z54xhvs9rz3v2g9pvpcv2xjslwy1hl-hostenv-provider
```

A separate check used the warning captured from the library and inserted
it into the progress history in a disposable PostgreSQL database. The
packaged service returned the hostname and destination on the Projects
page before and after restarting the database and service.

## Previous results at 63da618

The following results describe `63da618088ce5c4cbde37e61186253f816347f87`
on `feature/provider-plan-generations`. That version still used a second
reservation file and switched the profile after writing the checkout.
The [earlier assessment](#earlier-assessment) records the failures that
prompted the changes to publication, deployment and recovery.

### Scope of the checks

The [generation tests](../../packages/hostenv-provider/test-generations.sh)
started with `first` on server `a` (UID 2000) and `second` on `b`
(2001). The [project tests](../../packages/hostenv-provider/test-project-updates.sh)
placed alpha, beta and zeta on `node-x86` and a beta canary on `node-arm`.
Both used Git and isolated Nix stores. The fixtures simulated SSH,
deploy-rs, DNS and HTTP. The tables use the first eight characters
of each hash to identify
a [temporary store path](#store-paths-for-this-assessment).

The [queue tests](../../packages/hostenv-provider-service/test-webhook-queue.sh)
used the packaged service and worker, PostgreSQL and Git over HTTPS.
The fixture supplied GitLab, Nix, Tack, SSH, DNS and application responses.
The provider started with `main` (UID 2000) and a retired account (2100).
The tests compared the worker's results with a local deployment that
had no service database. The local run confirmed `store.Spcy4d` on
`node1`. After verification failed at `store.1wfnGm`, reopening each
checkout returned the same previous plan and the same outstanding work.

### Importing and preparing plans

| Criterion | Result | Observed behaviour |
| --- | --- | --- |
| 2.01 | Implemented and verified | Planning in an empty checkout left `state.json` absent. Explicit initialisation created it. Removing the file after publication stopped planning without replacing the file or changing the selection. |
| 2.02 | Implemented and verified | Importing either file alone led to `ykvjgmp8`. The staged root file and generation kept the active and retired accounts, including UID 10042 and its hostname. Changes to the compatibility copy had no effect on allocation or the application pins. |
| 2.03 | Implemented and verified | Combining both files reserved 10042 and 10043, so the allocator chose 10044 at `331iayhi`. An empty root file still preserved 10042 at `d1kirwnr`. UID and hostname conflicts stopped adoption. Retrying after an edit during registration kept both 2112 and 2050. |
| 2.04 | Implemented and verified | The worker rejected the removal of `a` while `first` was assigned there. It compared the incoming revision with the imported plan at `v3mdk4qc` and, in a separate run, the selected plan at `y93r08h2`. Both selections survived. |
| 2.05 | Implemented and verified | The [retirement tests](../../packages/hostenv-provider/tests.nix) blocked removal with a missing declaration, accounts, runtime files, moves or stale DNS. Unfinished deployments blocked removal too. After an interrupted first publication a failed DNS lookup kept the profile absent. Clean retirement allowed removal. |
| 2.06 | Implemented and verified | Updating alpha advanced the selection from `ykvjgmp8` to `vxh0n6lr`. Both flakes evaluated the new provider revision. Beta kept its locked application revision. |
| 2.07 | Implemented and verified | The incoming Tack revision had already removed the native deployment lock. Publication used the Tack pin and left the lock absent. The previous native generation still evaluated. |
| 2.08 | Implemented and verified | When the ARM package was missing, the update accepted alpha, retained beta's configuration and both application pins and returned an error without deploying. A combined health check failure left both proposed updates unpublished and Git clean. |
| 2.09 | Implemented and verified | The worker selected the registration after confirming the push. Deployment results stayed byte-identical. The next project update retained the new project and its Tack pin. |
| 2.10 | Implemented and verified | After restoring the earlier placement, dry run and preparation showed `first` moving from `a` to `b` and the revision change, with no checkout rewrite. Separate edits to `node.nix` and a submodule appeared in the comparisons. The dry run preserved provider records. |
| 2.11 | Implemented and verified | Only the prepared generation `hbd7crxr` held UID 2112 initially. Two processes deployed it to `a` and `b` with one selection. Changes to the branch, lock, selection or reservations stopped acceptance. Resetting Git after a later write could not release UID 2143. |

### Publishing and deploying

| Criterion | Result | Observed behaviour |
| --- | --- | --- |
| 2.12 | Implemented and verified | A concurrent planner failed to acquire the lock. When it retried, `sp2sg6qj` already reserved UID 2142 for `one`. Edits to the root reservations and the lock survived. |
| 2.13 | Implemented and verified | Interruptions after the reservation and lock writes left the profile absent or on its previous generation. No activation ran. A reset during retry and a simulated interruption immediately after replacement both exposed the missing UID 2143 at `jbxhl425`. Recovery preserved `two.test` and the UID for `two`. |
| 2.14 | Implemented and verified | After a lost push reply the worker checked the remote branch, recorded a confirmed push once and held uncertain work. A competing revision survived. Notifications for the worker's own commits triggered no deployment. |
| 2.15 | Implemented and verified | Publishing `fd5kwx37` changed a tracked setting and a submodule during deployment of `a.first`. Its activation, lock, HTTP check and confirmation still used `q46kpklc`. |
| 2.16 | Implemented and verified | After pruning, Nix refused to delete `q46kpklc` until deployment ended. Removing `fd5kwx37` before protection stopped the next deployment before it contacted a server. |
| 2.17 | Implemented and verified | Plan-only publication created no attempts. After deployment of `a`, failed and interrupted verification preserved the last confirmation. Failed system and application inspections left services running. The [finalisation tests](#after-activation) covered DNS, fresh backups and migration acknowledgements. |
| 2.18 | Implemented and verified | On restart the worker held a server request when a neighbouring pin changed. A safe retry preserved a later push. For an explicitly requested generation, a mismatched path blocked activation. Retrying the saved request deployed only `node1.main`. |

### Restoring and reopening a provider

| Criterion | Result | Observed behaviour |
| --- | --- | --- |
| 2.19 | Implemented and verified | Restoring 11 (`mwkblaqc`) after 12 (`vg4vsa95`) selected 13 (`10c82a2p`) once, even after a lost switch reply. Its source and locks matched 11. Both reservation files retained 10042, `taken.test` and uncommitted UID 2112. Conflicting owners of 10042 and 2112 stopped activation. The next plan rejected attempts to reuse 10042 or `taken.test`. Earlier generations, Git and results stayed intact. |
| 2.20 | Implemented and verified | The [recovery tests](#recovering-a-provider) covered missing and conflicting records, backup failures, concurrent edits, interrupted selection and repair of broken links. |
| 2.21 | Implemented and verified | Local and hosted deployments agreed on the plan, reservations, five target outcomes and previous confirmations. Only `node1.main` was outstanding. After failed verification at provider commit `3e45188b` the library reopened `7sky9w8c` with UID 2444 while the managed checkout was still behind. After fast-forward, resetting `state.json` to the old revision exposed the missing UID and stopped the operation. |
| 2.22 | Implemented and verified | A lost switch reply left `a.system` outstanding at `xbcir7nr` without an attempt. A hosted publication and deployment of `b.second` preserved the request. Removal of `a` failed until its system deployment succeeded. A local command interrupted at the same point could be repeated. |

#### After activation

Both callers reported that the health checks passed before the next
step failed. A DNS failure at `vw25np7h` left the hosted request for
`a.first` pending and preserved its last confirmation at `y93r08h2`.
At `438qrf5i` the hosted caller received the SSH error from the failed
migration acknowledgement for `b.first`. The destination remained
unconfirmed.

The local migration at `bwpvlfc6` used three successive backups.
Verification failed after the first restore. The second restore passed
verification but the destination could not save the acknowledgement.
Both attempts left the source running. The third activation consumed
the fresh snapshot before source clean-up, even though the installed
output still matched.

#### Restoring an earlier plan

Two additional checks used the compiled CLI and library fixture.
Losing UID 2143 stopped `restore 1 --confirm` with `05mznccw` still
selected. A hosted restore from `5720a8rp` selected `0zi4kc96` as
generation 4. The request for `a` still had two outstanding targets.
The confirmed results on `b`, Git status and activation log stayed
unchanged.

In the generation tests an edit to `state.json` during the comparison
stopped selection. A retained plan would have removed `a`, where a
newer generation had reserved UID 2100. Both a remaining account and
an unrelated owner of that UID blocked restoration. After clean-up,
restoration preserved the root file byte for byte. A missing generation
stopped the command before it displayed any differences. A proposed
move of the running provider service required a handoff.

#### Recovering a provider

An unavailable backup destination stopped deployment. Once the
destination was available, a replacement checkout recovered the
tracked edit and locks from `j6frq8cm`. After a lost switch reply,
reopening checked the selected profile without extracting files again.
Files created during inspection or registration survived and the Git
index stayed empty.

With only the root backup, the allocator preserved retired UID 2050
and assigned 2051 to the new account. With no saved plan, the observed
UID 2081 appeared in the reviewed plan, checkout and selected generation.
When both native locks were missing, the preview showed revision
`2ef8aebb` and the proposed placements. Confirmation saved the
resolved locks.

Missing servers or hostnames stopped recovery before SSH. Contradictory
ownership, migration records and failed inspections stopped it before
publication. A broken newest link prevented allocation even with
an older generation selected. Repair recovered the exact path from
the archive and registered a garbage collection root. Without the
archive the CLI listed surviving generations and the worker held the
affected request.

### How the callers use the library

The [CLI](../../packages/hostenv-provider/cli.hs) enters
[provider-core](../../packages/hostenv-provider-core/Hostenv/Provider/Operation.hs)
through `runLocal`. The [worker](../../packages/hostenv-provider-service/Hostenv/Provider/Publication.hs)
calls `proposal` and confirms the Git revision before deployment. It
uses `reassess` for automatic retries and `applyGeneration` for a request
that specifies the generation. Both routes use the same
[planner](../../packages/hostenv-provider-core/Hostenv/Provider/ProjectUpdates.hs)
and [generation checks](../../packages/hostenv-provider-core/Hostenv/Provider/Generation.hs).

During deployment, `pin` protects the store path and `record` saves
each attempt. After verification, `finalise` confirms the application
once the required DNS and migration work has finished. The
[library fixture](../../packages/hostenv-provider-core/test/Spec.hs)
called `reopen` in a new process to compare partial results. The
worker also uses `repairProfile` before processing queued work.
[Recovery](../../packages/hostenv-provider-core/Hostenv/Provider/Recovery.hs)
uses the planner to resolve missing locks and to check the plan again
after correcting UIDs.

### Verification environment

The checks ran on x86-64 Linux. Both Cabal suites, the
[focused Nix checks](../../tests/README.md#provider-plans-and-deployment-access),
the ACME CLI check and `nix flake check --keep-going -L` passed.
The queue fixture also ran the deployment access scenarios in Chromium.

The [migration lifecycle VM](../../tests/integration/provider-migration-vm.nix)
used the deployment account over SSH to inspect migration records owned
by root. The [Tack migration VM](../../tests/integration/provider-tack-migration-vm.nix)
used local Git repositories and simulated activation. Both
[handoff tests](../../tests/integration/provider-service-handoff-vm.nix)
used NixOS guests, SSH and deploy-rs. One repeated the move after
renewing the ticket. These tests used synthetic providers and local
substitutes for GitLab and public DNS.

### Store paths for this assessment

<details>
<summary>Temporary generations used in the comparisons</summary>

```text
/build/tmp.MsMcS0jeEB/store/331iayhi88p1qw20aiv6cri7a48sg0xy-hostenv-provider
/build/tmp.MsMcS0jeEB/store/d1kirwnriw9pcp0mhjnza2zgyfr3jq59-hostenv-provider
/build/tmp.MsMcS0jeEB/store/vxh0n6lr98y1nrkypmglgmsjjilamlb4-hostenv-provider
/build/tmp.MsMcS0jeEB/store/ykvjgmp8h3yz0skvym5gk593zx0gxzlr-hostenv-provider
/tmp/hostenv-webhook.Lfv9aB/store.1wfnGm
/tmp/hostenv-webhook.Lfv9aB/store.Spcy4d
/tmp/tmp.BpcCBtrrCc/store/05mznccwvp911j41xlxgj663ck2vyga4-hostenv-provider
/tmp/tmp.BpcCBtrrCc/store/0zi4kc96djb0ibiz8avj9if273b12kw1-hostenv-provider
/tmp/tmp.BpcCBtrrCc/store/5720a8rpk3d0rcq1ch37v33lc1gcp4a9-hostenv-provider
/tmp/tmp.RJUDKWOfNG/store/10c82a2ph8b7zf7yfnwd5cpkmvsynzrk-hostenv-provider
/tmp/tmp.RJUDKWOfNG/store/438qrf5iqyd3lz6qkplckv8j8g64z450-hostenv-provider
/tmp/tmp.RJUDKWOfNG/store/7sky9w8crv0xfqcicbvkdqx9kklvrprx-hostenv-provider
/tmp/tmp.RJUDKWOfNG/store/bwpvlfc69ijdxl95b39492pslc08vn01-hostenv-provider
/tmp/tmp.RJUDKWOfNG/store/fd5kwx378whllpb11p5k7bc5y6jawzws-hostenv-provider
/tmp/tmp.RJUDKWOfNG/store/hbd7crxrdmgnnwn68qb6gwnmi7nss93h-hostenv-provider
/tmp/tmp.RJUDKWOfNG/store/j6frq8cmzmri6j4v3k84m1jb6xrhphaz-hostenv-provider
/tmp/tmp.RJUDKWOfNG/store/jbxhl42571s1hwabflswx4c96sf35gzj-hostenv-provider
/tmp/tmp.RJUDKWOfNG/store/mwkblaqch30r69yw1lwakg9f72lyslfj-hostenv-provider
/tmp/tmp.RJUDKWOfNG/store/q46kpklcz40mfpk4lmk1v9czlkzaar9l-hostenv-provider
/tmp/tmp.RJUDKWOfNG/store/sp2sg6qjyr0ynki1wq6yiw7nxgg5sj1h-hostenv-provider
/tmp/tmp.RJUDKWOfNG/store/v3mdk4qc29ms9818nd0fp4ciivwbm4dd-hostenv-provider
/tmp/tmp.RJUDKWOfNG/store/vg4vsa95zarr1g9rq4q6186hnx3yhhgp-hostenv-provider
/tmp/tmp.RJUDKWOfNG/store/vw25np7hxdavyv0bwy2ph8rsjp46frp6-hostenv-provider
/tmp/tmp.RJUDKWOfNG/store/xbcir7nr74wfnkr6yccj74jp773zz3sc-hostenv-provider
/tmp/tmp.RJUDKWOfNG/store/y93r08h2173i3vnyd8kfqkxlz6if985z-hostenv-provider
```

</details>

## Earlier assessment

<details>
<summary>Results before the fixes in 63da618</summary>

[Stage 2](provider-plan-generations.md#acceptance-criteria) was **in progress**
at the time of this assessment.
The original checks ran on `feature/provider-plan-generations` at
`7cc2d6a0f54ae55fea5849a019346ffb75cac963`. Further tests during review
exposed failures during adoption, publication, deployment and recovery.
Those tests used simulated services. The [application retry check](#deployment-and-retirement)
was repeated after the fix in `0c9c014`. The checks for adoption, first
publication and recovery of a missing profile ran again at `f6a74fa`.
Further [recovery tests](#recovery) covered migration accounts at
`da8a42f`, broken links at `2faea29` and queued deployments at `aaa66b6`.

## Test installations

The tests ran on x86-64 Linux. The paths identify the temporary
generations used in each comparison. For Nix store paths, the tables
show the first eight characters of each hash. The [full paths](#store-paths)
appear below.

- The [generation tests](../../packages/hostenv-provider/test-generations.sh)
  used Git, a submodule and an isolated Nix store (`G`). The starting
  plan assigned `first` (UID 2000) to `a` and `second` (2001) to `b`.
  The fixture supplied SSH, DNS, deploy-rs and HTTP responses.
- The [project tests](../../packages/hostenv-provider/test-project-updates.sh)
  used local Git repositories and a second Nix store (`P`). The plan
  placed alpha, beta and zeta on `node-x86`, with a beta canary on
  `node-arm`.
- The [queue tests](../../packages/hostenv-provider-service/test-webhook-queue.sh)
  ran the service and worker with PostgreSQL and Git over HTTPS.
  `Q/` stands for `/tmp/hostenv-webhook.dRYwcV/`. The fixture simulated
  GitLab, Nix, Tack, SSH, DNS and application responses. Its initial
  reservations included `main` (2000) and the retired account `retired`
  (2100).

## Initialisation and upgrades

| ID | Result | Evidence |
| --- | --- | --- |
| 2.01 | Implemented and verified | Planning in an empty checkout stopped until explicit initialisation created `state.json`. Removing it after selecting `P/wg0vp6kx` stopped planning again. The file stayed absent and the selection stayed in place. |
| 2.02 | Implemented and verified | With either reservation file alone, adoption staged the root file. The first generation, `P/yghfpg5s`, kept alpha's UID 2000, the retired UID 10042 and both hostnames. An edit claiming UID 10500 in the compatibility copy after adoption had no effect. The allocator used 10043 and all three application pins stayed fixed. |
| 2.03 | Implemented and verified | The union of the two files reserved 10042 and 10043, so `P/bwpcdyar` allocated 10044. With an empty root file, `P/xh6ssrvh` kept 10042 and allocated 10043. Separate conflicts over 10042 and `reserved.test` named both claimants, left both files intact and prevented selection. An edit during registration stopped adoption before selection. Retrying kept UID 2112 from that edit and imported retired UID 2050. The staged file matched the first generation. |
| 2.04 | Implemented and verified | The worker imported the publishing checkout as generation 1 (`G/46zk84hl`). When the incoming revision omitted server `a`, the library reported `first@a` and kept the imported plan selected. It rejected the same omission with `G/jpmrb1wa` selected. Neither attempt created deployment results. |
| 2.05 | Implemented and verified | The [retirement fixture](../../packages/hostenv-provider/tests.nix) blocked removal without a retirement declaration and with remaining accounts, runtime files, moves or DNS records. Without a previous plan, a failed lookup and a CNAME to `lost` each stopped recovery. An unfinished deployment blocked removal of `a` at `G/1sq4pdp4`. Clean-up allowed `G/042afl53` with only `b`. DNS failures blocked retries after interrupted lock writes and after a failed backup left all proposed files staged. The first successful switch selected `G/3zh8bga4`. An unchanged plan then succeeded during a DNS outage. |

## Preparing and accepting a plan

| ID | Result | Evidence |
| --- | --- | --- |
| 2.06 | Implemented and verified | Updating alpha from `63ad4bde` to `3545febc` advanced `P/yghfpg5s` to `P/wg0vp6kx`. Both flake entry points evaluated the new provider release. Beta still evaluated its original application release at `293abc0b`. |
| 2.07 | Implemented and verified | A fast-forward from native generation `G/vxcyk6lq` removed the native locks. `G/gbfb5yhn` used `tack-first` from the Tack lock. Publication succeeded with the deletion already committed and the native generation still evaluated. |
| 2.08 | Implemented and verified | From `P/sd24mpfi`, beta's missing ARM activation package caused the two-project update to return an error. `P/hjczzsfz` accepted alpha at `3545febc` and kept beta's configuration and both application pins at `293abc0b`. No deployment ran. Invalid health settings in the combined plan blocked both alpha and zeta, leaving `P/2q1c5by8` selected and Git clean. |
| 2.09 | Implemented and verified | The rejected push left `Q/store.TkRsXF` selected. Once Git confirmed `75af0b06`, the worker selected `Q/store.9vUMVS` with the new project and Tack pin. All deployment results stayed byte-identical. The next accepted update for another project at `Q/store.AtIXQl` retained the registration. |
| 2.10 | Implemented and verified | Restoring `P/2vzhp385` from `P/pjp3335c` left a move and the new revision in Git. Dry run and preparation showed both servers and revisions `57d7f67e` and `a1de14cd` even with no working file changes. The comparison from `G/j9xcxnl1` identified the edited server module. The next one from `G/2ajnkw0h` identified the submodule file. Restore showed both. Dry run preserved the checkout and local records. |
| 2.11 | Implemented and verified | Only the prepared generation `G/1z75wg32` held UID 2112 until publication. Fresh processes deployed it to `a` and then `b` with one profile switch. An intervening source edit had no effect. An unknown server stopped deployment before publication. Separate changes to the branch, lock, selection and root reservations each stopped acceptance. The unrelated UID 2143 and its hostname survived. |

## Publication and interruption

| ID | Result | Evidence |
| --- | --- | --- |
| 2.12 | Implemented and verified | A second process could not acquire the planning lock while the first reserved UID 2142 for `one`. On retry it saw `G/9gzwac5y` and refused to assign 2142 to `two`. Concurrent edits to `state.json` and `flake.lock` survived. |
| 2.13 | Partially implemented | Interruptions after the root state and each native lock write left the profile absent or on `G/kz2kcgm2`. The checkout and `G/6k71rlg1` both reserved 10042. Retry before commit reported completed writes and changed locks, rechecked the plan and kept the UID and hostname. Interruptions after the Tack manifest and lock writes also preserved the previous selection or its absence. Retried plans retained retired UID 2050. Failed publications started no deployment. A second attempt overwrote the record of the first write. After a concurrent checkout reset, the next plan reused UID 2112 and its hostname. |
| 2.14 | Implemented and verified | Starting at `Q/store.GKWXd7`, the fixture advanced the remote to `3e2240ff` before the worker recorded success. Retry checked the branch, recorded one matching push and selected `Q/store.kb6FpY`. An unconfirmed proposal stayed pending. A competing revision at `Q/store.yFtIg4` survived as the new parent. Notifications of Hostenv's own registration and update triggered no further deployment. |
| 2.15 | Implemented and verified | During deployment of `a.first` from `G/mbil3an5`, a tracked edit and a submodule change produced `G/9hcf9pc0`. The running deployment kept the first path, setting, module, lock and HTTP check through activation and confirmation. |
| 2.16 | Implemented and verified | After pruning, Nix refused to delete `G/mbil3an5` until deployment finished. Deleting `G/9hcf9pc0` before protection stopped deployment at the garbage collection root check, before SSH or DNS changes. |

## Results, retries and recovery

| ID | Result | Evidence |
| --- | --- | --- |
| 2.17 | Partially implemented | Publishing `G/vxcyk6lq` created no target results. Deploying `a` confirmed only its system and `first`. Failed verification and a process killed during verification at `G/vk82zl2v` preserved the earlier confirmation. Reopening showed `a.first` pending. The retry verified the installed output without repeating activation. In a separate test, a DNS failure after verification left the application marked as confirmed with no work pending. |
| 2.18 | Implemented and verified | After restart, the worker held the original server request at `Q/store.QaSJSo` while a neighbouring application had a changed pin. Restoring the pin allowed the retry. System and secret changes blocked profile retries. Completing a retry preserved a later push. For a specific generation, a mismatched path held the request. The worker restarted and deployed only `node1.main` at `Q/store.THrLMW`. |
| 2.19 | Partially implemented | Generation 12 (`G/dzha4x72`) reserved 10042 and `taken.test`. Comparing source and plan before confirmation preserved the selection. Restoring 11 (`G/4pp8dzhk`) showed its original reservations while the checkout kept both values. Confirmed results stayed intact. Attempts to reuse either failed. Generation 13 (`G/88mj281y`) assigned 10043 and `free.test`. Retirement, handoff and interruption checks are described below. Deploying a restored generation accepted an unrelated owner of UID 2112 on a server that stayed in the plan. |
| 2.20 | Partially implemented | A failed backup identified the missing state and locks, kept `G/9sdp0dz6` selected and started no activation. Retry backed up `G/vxcyk6lq`. A replacement checkout recovered the archived local edit and locks from `G/hd1c5z0m`, retired UID 2050 and the newer backup's UID 2100. Missing observations and conflicting ownership blocked confirmation. Recovery also restored the comparison plan and a reservation lost in a checkout reset. The [recovery tests](#recovery) now cover missing generations and destination accounts. When a lock is missing, the recovery preview still omits newly resolved revisions. |
| 2.21 | Partially implemented | The local command without PostgreSQL and the worker replayed the same revisions. They started at `Q/store.Agtiyl` and `Q/store.lv5L4Z`. After failed verification, new processes reopened `Q/store.tFrrlX` and `Q/store.uZ8BqC`. Plans, reservations, all five target results and confirmed plans matched. Only `node1.main` remained outstanding. When a fleet revision added UID 2444 and verification failed, the worker could not reopen the results from the original checkout. |
| 2.22 | Implemented and verified | The first switch to `G/kz2kcgm2` lost its reply. Reopening completed the journal once and reported UID 2000 and an unattempted `a.first`. A plan and deployment of `b.second` kept it pending. Deploying `a.first` cleared it without a second profile link. An unattempted `a.system` blocked removal of the retiring server before and after a new publication at `G/6m7819cc`. |

### Deployment and retirement

After a lost reply to the profile switch during adoption, a second
`adopt` kept generation 1 (`G/jh62n6k2`) with no deployment attempts or
pending requests. The fixture then deployed server `a` and published
a change to its system configuration (`G/ywl71lnb`). Hostenv refused
to deploy `first` alone until the system deployment succeeded.

When the system deployment failed, the fixture recorded the stop and
rollback of the retired account's services. SSH inspection failed on the
retry. The services stayed running and the previous result stayed intact.

In the application retry test, Hostenv stopped a retiring account and
activated the system before discovering that it could not inspect the
application over SSH. At `0c9c014`, verification of `a.first` failed at
`G/ywwybj3m`. The retry at `G/jjqpadv3` encountered the SSH failure
while the account was still running. The system stayed unchanged and
the previous application result remained available. Once SSH worked,
Hostenv inspected the application once, stopped the retiring account,
activated the system and verified `first` without activating it again.

For the move of `first` from `a` to `b` at `G/zdw92454`, the first activation
consumed the first snapshot. Verification failed and the source remained
live. On retry the installed output still matched. Activation consumed
the new snapshot before verification and source clean-up.

Restoring `G/042afl53` would have removed `a`. The newer plan at
`G/36gf32l9` reserved UID 2100 on that server. Both a remaining account
and an unrelated owner of that UID blocked restoration. After clean-up
the restore preserved `state.json` byte for byte. A separate hosted
restore from `G/vkkx227d` to `G/azc1zpc0` would have moved the running
service and stopped for handoff.

### Recovery

A lost reply during the switch from `G/byq16q4y` to `G/j9xcxnl1`
left a restore journal. Reopening checked the actual selection, cleared
the journal and preserved the checkout reservations. Requesting a
missing generation stopped before displaying any differences.

The recovery tests exercised four kinds of loss.

- **Checkout reset.** A failed publication had written UID 2143 to
  `state.json`. After a reset both planning and acceptance of an older
  generation stopped and identified the missing allocation in
  `G/dn4qy9qq`. Confirmed recovery restored it and the next publication
  retained it in `G/xmr5rf0d`.
- **Missing profile or plan.** After retirement, recovery selected
  the reviewed generation containing only `b`. The next plan succeeded
  and the deployment results were unchanged. With only a root backup,
  the temporary allocator kept retired UID 2050 and assigned 2051.
  With neither plan nor reservations, the observed UID 2081 replaced
  the provisional allocation in both the selected plan and `state.json`.
- **Broken generation links.** Generation 2 reserved UID 2112 and
  `reserved.example.test`. With generation 1 selected and a checkout
  reset, planning stopped both when generation 3 was missing and when
  it lacked `state.json`. Restoring its link exposed the missing UID
  in the checkout. An unattempted deployment prevented removal of its
  link. The CLI removed an unused broken link only after confirmation.
  A separate test recovered the same reservations from a matching
  backup after rejecting a backup for another generation.
- **Replacement machine.** The fixture copied the archive to a file
  cache and deleted the local path. After repair, Nix listed the
  restored link as a garbage collection root. Files created during
  SSH inspection, including one inside an archived directory, stopped
  recovery. Their contents and the Git index stayed intact. The next
  attempt in an empty checkout recovered the source and evaluated the
  saved setting.

Incomplete assignments and missing hostnames stopped recovery before
DNS or SSH. An unreachable server, empty account list, contradictory
`--unmanaged` declaration, unreadable marker or a move inconsistent with
the plan also prevented confirmation. With a migration record for
UID 2001 on `b`, recovery stopped when the simulated SSH response listed
only `root` there. It succeeded when `second` had UID 2001 on `b`.
The migration VM also checked the source and destination with real SSH
and a root-owned migration record. It rejected a plan assigning the
account to the source and accepted the matching destination.

The hosted worker kept a project delivery queued when the selected
store path was unavailable. The administrator could see the path on
**Projects**. After the fixture restored the path and removed the
profile link, an administrator retried the delivery. The worker verified
the generation, recreated the link and completed the request.

## Shared operations

The [CLI](../../packages/hostenv-provider/cli.hs) and
[worker](../../packages/hostenv-provider-service/Hostenv/Provider/Publication.hs)
use the [provider library](../../packages/hostenv-provider-core/Hostenv/Provider/Operation.hs).

1. `runLocal` and `proposal` call `preparePlan`. The
   [planner](../../packages/hostenv-provider-core/Hostenv/Provider/ProjectUpdates.hs)
   evaluates a temporary checkout. The
   [generation code](../../packages/hostenv-provider-core/Hostenv/Provider/Generation.hs)
   saves the source and checks placement, reservations and scope.
2. `accept` compares the starting inputs before first publication.
   `publish` writes reservations before locks and records the intended
   switch. The worker first confirms the Git revision. Automatic
   retries use `reassess` and `apply`. For an explicitly requested
   generation, the worker passes the stored path and permitted targets
   to `applyGeneration`. The fixture seeded the request in PostgreSQL.
   The operator interface is part of [stage 3](provider-operation.md#stage-3-acceptance-criteria).
3. `pin` protects the store path during activation and verification.
   `record` keeps the attempted and last confirmed generations.
   `resumeVerification` reads the individual target's result. A system
   call trace of 1,000 lookups over 1,000 fixture files showed 1,000
   result file opens.
4. `reopen` reconciles an interrupted switch and returns the selection,
   plan, reservations, results and outstanding requests. The
   [library fixture](../../packages/hostenv-provider-core/test/Spec.hs)
   read both installations for comparison. The
   [recovery code](../../packages/hostenv-provider-core/Hostenv/Provider/Recovery.hs)
   checks the inventory and observed accounts before saving reservations.

## Verification on x86-64 Linux

The code at `aaa66b6` passed both Cabal suites,
`nix flake check --keep-going -L` and the migration lifecycle VM test.
The focused Nix checks covered generations, project updates, server
retirement, ACME and the webhook queue. The packaged worker ran with
PostgreSQL and the deployment access tests ran in Chromium.

The original checks at `7cc2d6a` included the
[focused checks](../../tests/README.md#provider-plans-and-deployment-access),
`nix flake check --keep-going -L` and the following virtual machines.

- The [migration lifecycle VM](../../tests/integration/provider-migration-vm.nix)
  used SSH and sudo as `deploy`. Recovery found a root-only migration
  marker, refused the wrong placement and accepted the matching one.
  The fixture supplied DNS and deploy-rs responses.
- The [Tack migration VM](../../tests/integration/provider-tack-migration-vm.nix)
  used Nix, Tack and local Git repositories. It simulated SSH and the
  final activation.
- Both [handoff VMs](../../tests/integration/provider-service-handoff-vm.nix)
  ran with NixOS guests, SSH and deploy-rs, including the credential
  renewal case. The reviewed commit included the imported reservations.
  The fixture supplied the external services.

These tests used synthetic providers. They did not deploy to production
or use a live GitLab account or public DNS zone.

## Store paths

<details>
<summary>Full paths for G and P in the tables</summary>

```text
/tmp/tmp.wMg0PrZBcc/store/46zk84hlaxanp0bwl6k3zxa0xl6fbn7j-hostenv-provider
/tmp/tmp.wMg0PrZBcc/store/jpmrb1wa5rf38yff8nygrvbrilkiaj7j-hostenv-provider
/tmp/tmp.cAL7I2lsEK/store/3zh8bga4bj8kda70l6dq6bpmby1zm6kz-hostenv-provider
/tmp/tmp.X8dtwoDRf2/store/jh62n6k28n72wmqf46lnzrw1dyjxfbs5-hostenv-provider
/tmp/tmp.X8dtwoDRf2/store/ywl71lnb1dhrn535h7vrv9a7a5y6vysn-hostenv-provider
/tmp/tmp.jnYFbGi0Mo/store/ywwybj3mfl383pdqikypd8gfbqlbh72v-hostenv-provider
/tmp/tmp.jnYFbGi0Mo/store/jjqpadv3fpanjr893df6fiwfzzfz04ls-hostenv-provider
/tmp/tmp.iZsbsFUASV/store/042afl53l11n6643yszn2vsn3qzz7pdr-hostenv-provider
/tmp/tmp.iZsbsFUASV/store/1sq4pdp4i0m96g3r13aa99jqs11yi6s9-hostenv-provider
/tmp/tmp.iZsbsFUASV/store/1z75wg32rjznn8yqdxg7fg8kkchc2nm5-hostenv-provider
/tmp/tmp.iZsbsFUASV/store/2ajnkw0hdn0qy8vf9rcmqjn2c8vqaa4k-hostenv-provider
/tmp/tmp.iZsbsFUASV/store/36gf32l9zxlra8bbqxd8z9niijr1hl0z-hostenv-provider
/tmp/tmp.iZsbsFUASV/store/4pp8dzhkgazp1mw68gnyzxv874khhxal-hostenv-provider
/tmp/tmp.iZsbsFUASV/store/6k71rlg1i9zh28wl248i9mg5wm70cmbm-hostenv-provider
/tmp/tmp.iZsbsFUASV/store/6m7819cc0lx6z73if03dkr97s5wwpy8q-hostenv-provider
/tmp/tmp.iZsbsFUASV/store/88mj281y2dxcg2iargzk965dfznhx67a-hostenv-provider
/tmp/tmp.iZsbsFUASV/store/9gzwac5y4iamvj9axygj9k63ffhgv4kc-hostenv-provider
/tmp/tmp.iZsbsFUASV/store/9hcf9pc0vysxy36ygky7bgzwpkbkv5d9-hostenv-provider
/tmp/tmp.iZsbsFUASV/store/9sdp0dz6dxy900hg398k3kmx4jc2giqx-hostenv-provider
/tmp/tmp.iZsbsFUASV/store/azc1zpc009gjmgk68zflrmj056ycvwc2-hostenv-provider
/tmp/tmp.iZsbsFUASV/store/byq16q4ykj1ss59as31qgln8p5b4nb7k-hostenv-provider
/tmp/tmp.iZsbsFUASV/store/dn4qy9qqcns3xk4jlqr2xfssz9mm7kyj-hostenv-provider
/tmp/tmp.iZsbsFUASV/store/dzha4x72y9yjjm36y8k7b3bdvchgilfp-hostenv-provider
/tmp/tmp.iZsbsFUASV/store/gbfb5yhn443hn75ijqz4f3ngyxp17qxd-hostenv-provider
/tmp/tmp.iZsbsFUASV/store/ggy6zkzvi93ra55gs0bfp20gav7f7yvp-hostenv-provider
/tmp/tmp.iZsbsFUASV/store/hd1c5z0mbrck96scrb9zbry0rlkli8fj-hostenv-provider
/tmp/tmp.iZsbsFUASV/store/j9xcxnl1lmdm5wq671mn8hasaff0f44w-hostenv-provider
/tmp/tmp.iZsbsFUASV/store/kz2kcgm2ppgml9bhwdznixrzsjyy5hry-hostenv-provider
/tmp/tmp.iZsbsFUASV/store/mbil3an5s8ghh4clqs6rngb7b1zm4g2z-hostenv-provider
/tmp/tmp.iZsbsFUASV/store/vk82zl2v2mr86mmzi4y6lfrmd0q6flbs-hostenv-provider
/tmp/tmp.iZsbsFUASV/store/vkkx227d5yg4h35515isvc3hqjc56aj4-hostenv-provider
/tmp/tmp.iZsbsFUASV/store/vxcyk6lqr7xvghgba7r27l0ca9k0nsyk-hostenv-provider
/tmp/tmp.iZsbsFUASV/store/xmr5rf0dvlf5l59hacddcw4l062n9iyz-hostenv-provider
/tmp/tmp.iZsbsFUASV/store/zdw92454aj8ppp02dybn8iqkvygb3qf8-hostenv-provider
/tmp/tmp.2tmmW8UvYY/store/2q1c5by83r3q0j765bylh4w8mx5fy8x5-hostenv-provider
/tmp/tmp.2tmmW8UvYY/store/2vzhp38559lach4s5y8wmsgxgqygp1bf-hostenv-provider
/tmp/tmp.2tmmW8UvYY/store/bwpcdyarvysgcml8a5gsb92w2ysracal-hostenv-provider
/tmp/tmp.2tmmW8UvYY/store/hjczzsfz2l8lp8spc10n640aa827a89l-hostenv-provider
/tmp/tmp.2tmmW8UvYY/store/pjp3335czm81di2zs1r21wmvp7kfgkdw-hostenv-provider
/tmp/tmp.2tmmW8UvYY/store/sd24mpfi65kg9r74xkw9kkwzvr8d0rm3-hostenv-provider
/tmp/tmp.2tmmW8UvYY/store/wg0vp6kxpnknmsgxa7ffwzzrd0z7rxd5-hostenv-provider
/tmp/tmp.2tmmW8UvYY/store/xh6ssrvh1qjy2x6svamximgq38bqi0dp-hostenv-provider
/tmp/tmp.2tmmW8UvYY/store/yghfpg5sqy2ybn3ii5d6q9pcvigdpid7-hostenv-provider
```

</details>

</details>
