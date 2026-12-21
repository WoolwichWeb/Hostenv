# Stage 1b assessment, 14 December 2026

**Verified and awaiting merge.** All nine
[deployment access criteria](provider-service-setup.md#stage-1b-acceptance-criteria)
passed. The [roadmap](README.md#progress) keeps stage 1b in progress until
the changes have merged.

The full review covered commit `44bca67`. After the typography changes,
we repeated the browser checks for initial setup and changed keys.
The SHA-256 of the implementation and test patch including those changes is
`f82d0869016b7b93974b39f9db65f47e42266b75fec47887d0b46376ef6a9630`.
To compare a working tree with this review, run the following from its root.

```sh
git diff --binary abfd8cf7 -- packages tests docs/provider-service-quickstart.md docs/provider-service-reference.md docs/proposals/README.md | sha256sum
```

## Evidence

The provider service build, [service and queue tests](../../tests/README.md#deployment-access),
both [handoff variants and the Tack migration VM test](../../tests/README.md#vm-tests)
passed on x86-64 Linux. The queue tests used the HTTP service, PostgreSQL and
local Git repositories. They simulated GitLab, SSH and the planning and
deployment commands. Chromium used the same service through a loopback
proxy. The [handoff test](../../tests/integration/provider-service-handoff-vm.nix)
used OpenSSH on two NixOS virtual machines. No production servers or live
GitLab accounts were involved.

## Implemented and verified

- **1b.01** The [two-server test](../../packages/hostenv-provider-service/test/test-deployment-access.sh)
  used an existing connection and imported the key list from `keys.nix`.
  The failed preview named the problem and counted two unverified servers.
  Both approvals were possible with the error still present. In Chromium,
  authorisation opened first and the completed tasks collapsed. Once the
  only verified server allowed access, reopening the page went straight
  to the remaining identity checks.
- **1b.02** The warning named `provider.deployPublicKeys` and the imported
  `keys.nix` file, including after a restart. The
  [parser tests](../../packages/hostenv-provider-service/test/Spec.hs) withheld
  file suggestions for computed and ambiguous lists and paths outside the
  flake. Chromium read the complete public key back from the clipboard.
  Confirmation appeared beside the focused button and the instructions
  stayed closed. Blocking clipboard access selected the same text.
  Opening the instructions revealed the repository, branch, working
  directory, quoted line, commands and server list. In a disposable
  two-server provider with native pins, adding that line to
  `hosting/keys.nix` and running `nix run .#hostenv-provider -- plan --dry-run`
  from `hosting/` showed both additions and left the generated files
  unchanged. Running `plan` saved both keys for each server in the plan.
  One `deploy --dry-run` selected each server’s system profile once.
  A substitute for deploy-rs recorded the targets without contacting
  servers. The technical details retained the preview error. The simulated
  GitLab failure redacted the access token and encoded HTTP credential.
- **1b.03** The [queue test](../../packages/hostenv-provider-service/test/test-webhook-queue.sh)
  preserved an existing identity and created a missing one once. Repeated
  requests and a restart left the private key unchanged. In the
  [publication test](../../packages/hostenv-provider-service/test/test-publication.sh),
  only the supported edit offered publication, with the branch and both
  diffs. Existing, restricted and overridden entries offered no push.
  Advancing the branch prevented publication and left the new branch
  tip intact. After a successful retry, the publication log identified
  the commit at the tip of the test provider branch. A separate check
  using Hostenv’s Nix plan generator with two synthetic servers
  confirmed that both read the external list after a manual edit. In the
  literal list the editor kept the operator key and refused to duplicate
  the service key with or without restrictions.
- **1b.04** The page showed the address with port 2222 and followed the
  configured Ed25519 and RSA SHA-2 preferences. Chromium copied the
  Ed25519 command. Both a fingerprint and a complete console line revealed
  the named trust button. Comparison alone left `known_hosts` unchanged.
  In the VMs, each console’s output approved only the matching host.
- **1b.05** [Comparison tests](../../packages/hostenv-provider-service/test/Spec.hs)
  and Chromium rejected truncated, multiple and internally altered
  fingerprints. Editing a match hid approval. With clipboard access
  blocked, manual comparison required ticking the confirmation box.
  Direct submissions with neither comparison method, both methods or an
  incorrect fingerprint returned HTTP 409 without changing trust or work.
- **1b.06** A changed key appeared first with both fingerprints and a
  separate replacement action. Changing the offered key, saved key or
  waiting destination caused HTTP 409. Missing authorisation or a missing
  form token caused HTTP 403. A separate check advanced the service clock
  by 901 seconds with a signed form open. The expired submission returned
  HTTP 409 and the same form succeeded before expiry. Rejections left
  trust and waiting work intact. A fresh approval preserved unrelated keys.
- **1b.07** Both VMs saved host keys while the deployment account refused
  sign-in. The page distinguished verification from refusal and linked to
  key authorisation. The simulated outage showed the address, previous
  successful sign-in and a connection check.
- **1b.08** After restart, without a browser, the VM service recorded one
  successful connection and then two as each server authorised the key.
  In the queue fixture, the warning survived the first repair. Only the
  single-server project was offered and released for retry. The two-server
  request stayed on hold. The second repair cleared the advice and the SSH
  call count stayed constant for another check interval. Background and
  manual checks preserved the trust file and queue rows. A manual check
  with a changed key also left both intact. An empty queue offered only
  a connection check. A separate HTTP check used a project that needed
  only `node-1` and one that needed both servers. The first approval
  named and queued only the single-server project. The second named and
  queued the two-server project. The waiting rows in PostgreSQL matched
  both results.
- **1b.09** In the [20-server Chromium scenarios](../../packages/hostenv-provider-service/test/test-deployment-access.cjs),
  only one comparison was open at a time. An unrelated sign-in update
  preserved keyboard focus, the expanded row, the pasted value and the
  match. When the destination changed, the page cleared the comparison
  and the service rejected the old form. The link from Projects led to the
  changed server with authorisation collapsed. A separate Firefox run
  repeated the service scenarios with a simulated clipboard. In read-only
  examples, Chromium and Firefox at 320 and 1100 CSS pixels showed no
  horizontal overflow on the initial warning, manual instructions, comparison,
  Projects or replacement review. With forced colours at 320 CSS pixels,
  the warning, match and changed key remained clear in text. In the
  follow-up, code and fingerprints used regular type at 15 CSS pixels.
  The console input used regular type at 16 CSS pixels with a muted
  placeholder. Both browsers showed the complete fingerprints above the
  approval button with their labels still in bold. Both browsers moved
  focus to the match result and reached approval with one more Tab.
  The revised examples used 20 distinct test keys with output from
  `ssh-keygen -lf`. For each of the five unverified servers and the one
  changed server, both browsers rejected a different server’s output.
  The matching line revealed the approval action for the named server.
  Both browsers followed the simulated approvals through to **Deployment
  access verified** and the queued deployment on **Projects**. The
  examples assume the workstation deployment succeeded. No real keys or
  jobs were changed in this walkthrough. The administrator completed
  both [browser scenarios](provider-service-setup.md#usability-acceptance-tests).
  The review below records the difficulties and subsequent changes.

### Administrator review of 1b.09

**Initial setup, first attempt.** The administrator recognised the numbered
tasks and saw that Hostenv could not add its key. They found the repeated
red warning alarming and could not tell where to put the key. They tried
the preview again, then found the copy button. The server counts and
waiting deployment did not explain what to do next. They stopped before
comparing a fingerprint or identifying how to recognise success.

Two problems with the example interrupted the review. Submitting the
preview led to an error page and **Back to projects** led to the other
scenario. The changed key seen there was part of the initial setup
feedback.

**Initial setup, second attempt.** The examples were separate and only
the first task was open. The administrator found the page less busy.
Copying the key opened the instructions and they missed the confirmation.
They considered editing `flake.nix` but could not tell which file to
change or whether they needed twenty deployments. The instructions about
SSH options, plan files, automatic deployments and sign-in obscured the
next action. They stopped before comparing a fingerprint.

**Initial setup, third attempt.** The administrator identified the SSH
connection problem, recognised the copy confirmation and found the
imported file. They understood that one deployment would apply the key
to all servers. They completed authorisation without help but were unsure
whether the page would update. They stopped at the list of identities.
The screenshot showed two comparison forms open, followed by the other
servers and a second list of refused connections.

**Returning after several months, first attempt.** The administrator
followed the link from Projects directly to the changed server and
recognised that its fingerprint had changed. They found the command and
understood where to run it. They could not tell what to do with its
output, how to compare the new key or how to recognise success. The
link landed below the explanation and the page repeated the new
fingerprint. The review did not establish when they would stop to
investigate a change.

**Follow-up walkthrough.** The revised page explained automatic updates,
opened one comparison at a time and grouped verified servers. The
administrator verified `node-1` and also used **Can’t copy? Compare
manually** successfully. On the return visit, they recognised why the
key change needed investigation and completed the task. The observer
confirmed that the walkthrough was successful overall.

They found the different type sizes distracting and could not tell what
approval would do or why the waiting deployment mattered. They were
unsure why `node-2` opened or where to go after setup.

**Checks after the walkthrough.** The [access page](../../packages/hostenv-provider-service/Hostenv/Provider/UI/Access.hs)
now aligns the saved and new fingerprints in one warning. A match leaves
one primary action and explains that Hostenv will save the key and try to
connect. In the service tests, the confirmation named `node-1` and linked
to a fresh comparison for `node-2`. The final action opened **Projects**.
In the simulated fleet, both browsers completed the comparisons out of
order. The retry explanation appeared beside approval only for the last
required server. Clearing the manual confirmation hid approval again.
These final refinements were checked in browsers after the administrator’s
review.
