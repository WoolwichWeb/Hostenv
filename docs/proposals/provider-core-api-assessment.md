# Shared provider API assessment

All eight [stage 2a criteria](provider-core-api.md#stage-2a-acceptance-criteria)
were verified at `7fcad015cb7b3b1e1cf069467a8ee358310688c7` on
`refactor/provider-core-api`. The [stage 2 assessment](provider-plan-generations-assessment.md)
records the generation, retirement and recovery checks for the same revision.

The two callers now share a deployment request and receive the same
progress events. A fresh CLI process learns about earlier deployments
by inspecting the servers. The hosted worker can also retrieve the
original request and the outcome of each attempt from PostgreSQL.

## Requests and progress

The [CLI](../../packages/hostenv-provider/cli.hs) translates options in
`requestFor` and calls `runLocalWith`. The
[worker](../../packages/hostenv-provider-service/Hostenv/Provider/Publication.hs)
previews changes with `proposal`. It passes the authorised targets to
`apply` or `applyGeneration`. Both deployment routes reach
[`runDeploy`](../../packages/hostenv-provider-core/Hostenv/Provider/Operation.hs)
with a [typed request](../../packages/hostenv-provider-core/Hostenv/Provider/Request.hs)
and separate access credentials.

The [library tests](../../packages/hostenv-provider-core/test/Spec.hs)
and [generation tests](../../packages/hostenv-provider/test-generations.sh)
used Git repositories and isolated Nix stores. The fixtures simulated
SSH, deploy-rs, DNS and application responses. The
[queue tests](../../packages/hostenv-provider-service/test-webhook-queue.sh)
ran the service with PostgreSQL, Git over HTTPS and a simulated GitLab
server.

The [packaged service tests](../../tests/unit/hostenv-provider-service.nix)
traced the processes the web service and worker started. The trace
included key setup, registration, project updates, provider pushes,
failed deployments and retries. Chromium exercised the deployment
access screens. The [module test](../../tests/integration/provider-service-module.nix)
checked the configured handoff command.

Both Cabal suites, the full flake check and all 12
[VM tests](../../tests/README.md#vm-tests) passed on x86-64 Linux.
The [migration test](../../tests/integration/provider-migration-vm.nix)
used SSH and systemd on separate source and destination machines with
a simulated backup and activation. It checked that the deployment user
could inspect root-owned migration records and finish an interrupted
move. The [Tack test](../../tests/integration/provider-tack-migration-vm.nix)
evaluated the saved system profile and simulated the connection to the
application server. Both [service handoff tests](../../tests/integration/provider-service-handoff-vm.nix)
passed, including credential renewal. These tests used isolated providers.

| Criterion | Result | Observed behaviour |
| --- | --- | --- |
| 2a.01 | Implemented and verified | Traced previews, publication alone and deployments of a profile, a server and the fleet through both callers. A remote build still ran verification. GHC rejected `ForceRemoteBuild` in the `verification` field. An unknown target failed to decode. Conflicting migration options exited with status 1 and left an empty directory untouched. |
| 2a.02 | Implemented and verified | Both routes chose the same targets in the same order. A move or removal still required a fleet deployment after a separate plan publication. Neither caller stopped services before checking the whole request. Changing the diagnostic text preserved the decision. |
| 2a.03 | Implemented and verified | The handler received the final report's events in order. Pending, passed, failed, skipped and unnecessary checks were distinguishable. A successful application deployment could not clear a failed DNS update or migration acknowledgement. See [Results after verification](#results-after-verification). |
| 2a.04 | Implemented and verified | The worker recovered the intended targets and compared the generation with the actual selection after a crash on either side of the switch. Requests awaiting a first attempt prevented removal. Both callers inspected profiles after interrupted activation. Failed inspection left services running. |
| 2a.05 | Implemented and verified | Two fresh clones deployed in turn with separate empty user state directories. File traces covered profile, server and fleet deployments and reopening the checkout. Neither used an installation identity, second reservation ledger, duplicate selection, queue or result files. The worker recovered its pending request and previous confirmation after a database restart. |
| 2a.06 | Implemented and verified | The [comparison](#publication-order) covered both publication orders. In the current implementation a failed first switch left the profile absent. After a successful switch the generation protected the new UID even if the checkout lost it. No failed publication started deployment or needed a separate journal. |
| 2a.07 | Implemented and verified | Verification failed after the first restore. With the source still live and the application output unchanged, the next activation consumed the new snapshot. Both callers held source clean-up when the receipt was absent or named another snapshot. The successful retry confirmed the snapshot before retiring the source. |
| 2a.08 | Implemented and verified | The library ran with an in-memory handler, empty stdout and stderr, and no deployment history or database connection. The CLI rendered the events without GitLab or PostgreSQL. The packaged service and worker ran without the CLI, GHC or `runghc`. |

## Results after verification

The CLI reported a successful check for `a.first` followed by a DNS
error. In a separate move to `b`, the destination passed its checks
but could not save the migration acknowledgement. The CLI reported
the failed write and left the source running.

The generation tests repeated both failures through the library entry
point used by the service. In each case an intervening deployment of
the application passed verification and reported `ApplicationVerified`.
The DNS failure preserved the earlier confirmation for `a.first`.
There was no previous confirmation for `b.first`. Both targets remained
pending until a fleet deployment completed the outstanding work.

The queue tests stopped the worker before and after profile selection,
then restarted PostgreSQL. The worker had saved `DeploymentPlanned`
with the store path and targets before it tried to switch. On restart
the selected path determined whether deployment had started. In both
cases the original request survived.

Separate tests stopped each caller immediately before and after the
simulated activation. PostgreSQL triggers also refused
`DeploymentPlanned`, `ActivationStarted` and `Activated` in turn.
A failed inspection on retry left the request intact and did not change
services. Once inspection succeeded the worker completed the request.

The [migration tests](../../packages/hostenv-provider/tests.nix)
recorded the order of events on the destination. Hostenv checked the
restored snapshot after activation and before accepting the migration.
When a migration record named a missing destination account, deployment
stopped before changing the source or clearing the record.

## Publication order

The original assessment favoured switching last because a failed lock
update left the old plan selected. The [current order](provider-core-api.md#when-to-switch-the-profile)
switches first, after the backup. The selected generation protects new
reservations without a separate record of unfinished writes. The evidence
below describes the two historical builds, including their file layouts.

Two temporary builds of the library interrupted publication at the
same steps. One wrote the checkout files first. The other completed
the backup, selected the generation and read back the profile before
copying files to the checkout. The latter ran without a journal for
ordinary publication.

### Reproduce the comparison

From the root of a clone containing commit `a7d5a36`, run the
[comparison script](evidence/publication-order/run.sh) on x86-64 Linux
with Bash, Git, GNU tar, GNU sed and Nix with flakes enabled.

```sh
bash docs/proposals/evidence/publication-order/run.sh
```

The script exports that historical revision twice into temporary
directories. The [files first](evidence/publication-order/files.patch)
and [profile first](evidence/publication-order/profile.patch) patches
recreate the experiment. Both use the same [interruption and recovery
cases](evidence/publication-order/cases.sh) and run the packaged
webhook queue tests from that revision. The [recorded results](evidence/publication-order/results.txt)
identify the Nix outputs for each order. Nix can reuse cached results.
The verification run checked the four recorded SHA-256 digests and
reproduced the four cached Nix output paths. The current generation
tests separately exercised the selected order with a single writable
reservation file.

### Results

For a first publication and an update, each build stopped immediately
before and after the following operations.

- Replace `state.json`, `flake.lock`, `generated/flake.lock`,
  `generated/flake.nix`, `generated/state.json` and `generated/plan.json`
  in turn.
- Stage the provider files in Git.
- Save the configured backup.
- Switch the Nix profile.

These 72 interruptions and 24 further cases checked the actual profile
link, UID 10042 and hostname `taken.test`, the working files and the
Git index. An unrelated file had both staged and unstaged changes.
Both survived every case. Before the first successful switch the
profile was absent. On an update the old generation remained selected
until the switch.

| Interruption | Checkout files first | Profile first |
| --- | --- | --- |
| Immediately before the reservation write | The journal identified a possible write. Recovery required review even though the file was unchanged. | The selected generation contained the new UID. Recovery required review because the checkout lacked it. |
| After the reservation write, including a second interruption during retry | The journal protected the candidate until selection. Repeating `plan` completed the writes. | The generation protected the reservation. Repeating `plan` completed the writes. |
| Concurrent lock edit | The edit survived. Publication stopped before selection. | The edit survived. The new plan was already selected. |
| Failed backup | The files were staged. Retrying after fixing the backup location could finish publication. | The checkout and selection were unchanged. |
| Lost switch reply | Reading the profile confirmed selection. The saved files matched and the retry cleared the journal. | The switch succeeded before the checkout received the UID. Recovery required review. |
| Git restored an earlier reservation file | The selected generation exposed the missing claim. Recovery restored it after review. | The same comparison and recovery worked. |
| Restored generation used different locks | The restored generation kept its locks. The checkout and staged changes were preserved. | The same differences remained after a successful restore. |

The last case explains why copying locks from the selected generation
on every retry would be unsafe. An operator can deliberately keep
different locks in the checkout. A comparison shows the difference
but cannot establish whether a copy was interrupted.

In the files-first build, resetting the checkout before the switch could erase
the only visible evidence of a new reservation. That build protected
the candidate store path and recorded it in
`.hostenv-provider/publication.json` along with the previous selection,
starting file hashes, completed writes and next step. A crash between
file replacement and the next journal update leaves the write uncertain.
It checked the candidate's reservations in either case and removed
the journal and temporary protection once it confirmed selection.

The hosted tests ran both orders with a lost push reply and a confirmed
revision awaiting a fast-forward. The worker checked the remote branch
before proceeding. When deployment failed, the managed checkout stayed
at its starting revision. Reopening the request recovered UID 2444 from
the confirmed revision and showed the outstanding deployment.
