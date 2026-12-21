# Stage 1c assessment, 14 December 2026

**Verified.** All six
[repository status criteria](provider-service-setup.md#stage-1c-acceptance-criteria)
passed on `feature/provider-service-repository-status`, based on
`cb6abb0485e046f6e8ff2ca956e58dc599206a86`. The implementation and test
patch for that run had SHA-256 `937ac4a314944f65e83d697c6fff9569b799097a1d123ca74550223c7749db13`.

## Rebase check, 16 December 2026

After the rebase onto `d801ce29ad0c90ef3e0a20b838b64158f6552849`, the service
build, service tests and full webhook queue suite passed, including the
browser scenarios and a check that reads a pinned provider submodule.
The separate GitLab CE and VM results below are from the original run.

The reviewed revision `4c3ba90` included the change to return the parsed
plan from the provider library. Its patch had SHA-256
`e44989d5e72d5a80d8c6a9aa3723beffa68c3984ad5ff1b6a077f1e81aa28560`
before the next rebase.

## Merge check, 16 December 2026

The provider library, CLI, service, browser and queue checks passed with
`9d141dd` merged into `63ebbf8`. The queue fixture expired a private
project owner's GitLab grant while the provider account still had access.
Git could read the renewed token through the manual evaluation's temporary
configuration. The worker's credential files stayed unchanged and the
temporary directory was removed. The worker also deployed a new revision
while a manual check was paused.

To verify the feature branch patch before the merge, run this command
from the repository root. The SHA-256 digest should be
`6e3fe5adafa85eef98d7d8825629c987e07d5c1a19bff08a29883d5c59396f34`.

```sh
git diff --no-ext-diff --no-textconv --no-color --full-index --binary \
  --no-renames --diff-algorithm=myers --no-indent-heuristic \
  --src-prefix=a/ --dst-prefix=b/ -U3 \
  bd16e00082203d62d054dec1a961be788faf4370 \
  9d141dd970325f717fdac0c04dbd3fa0604bd79b \
  -- packages tests docs/provider-service-quickstart.md \
  docs/provider-service-reference.md docs/proposals/README.md | sha256sum
```

## Test conditions

The service build and [service and queue tests](../../tests/README.md#deployment-access)
passed on x86-64 Linux. The [repository checks](../../packages/hostenv-provider-service/test/test-repository-status.sh)
exercise the HTTP service with PostgreSQL and Git over HTTPS. The fixture
simulates the GitLab API, SSH, Nix commands and deployment. It checks
`main` from **Projects** and **Set up deployment access** with no provider
webhook, then with a registered webhook and no notification. Project
deployments remain on hold. Each check reads the result on both pages.

Both [handoff VM variants and the Tack migration VM](../../tests/README.md#vm-tests)
passed with the packaged service.

A separate integration check used that package with a private project
on an isolated GitLab CE 18.5.3 instance. Git pushes and fetches,
PostgreSQL and Nix evaluation ran locally. A small test flake read the two servers’ key
lists from `keys.nix`. The test supplied a GitLab token and an administrator
session and simulated SSH and Tack. It left two project deliveries waiting.
The test deliberately registered a webhook between runs. Its address was
unreachable, so GitLab recorded delivery failures. The service received
no notification.

## Results

### 1c.01. Compare the branches

**Implemented and verified.** [RepositoryCheck.hs](../../packages/hostenv-provider-service/Hostenv/Provider/RepositoryCheck.hs)
counts commits unique to each revision. Both pages distinguished equal
histories, GitLab ahead, Hostenv ahead and divergence. They showed the
branch, revisions, last successful check and automatic deployment setting.
With automatic deployments off, **Check for updates** was the primary
repository action. Chromium and Firefox exercised the button on both
pages and opened the compared revisions.

### 1c.02. Recognise a corrected key

**Implemented and verified.** The manual check and worker use the same
comparison. The provider library evaluates a disposable checkout. A
correction for node-1 replaced its failed preview on both pages while
node-2 kept its instructions. A restricted key retained its options.
After the second correction, neither server had instructions to add
the key. Both still reported refused SSH sign-in. The GitLab test
repeated these changes with automatic deployments off and then with
missed notifications.

The GitLab commits below identify the pushes in the disposable project.
The managed checkout stayed at `3d27ae82a45d` throughout.

| Configuration on GitLab | No webhook | Missed notification |
| --- | --- | --- |
| Restricted key on node-1 | `6c10149c045f` | `7d08b3e30b5a` |
| Key on both servers | `28a2060a305b` | `efa1063c5a11` |
| Broken Nix expression | `92630e121bda` | `58fc84e83674` |
| Key missing on both servers | `be178670f8ff` | `2b7f78981a7f` |
| Key added to node-1 | `8f4819ba46ee` | `5b2a35316d5b` |

### 1c.03. Check sign-in independently

**Implemented and verified.** Allowing SSH on node-1 before committing
its key showed successful sign-in and warned that the next deployment
could remove access. Neither page reported a deployment. Changing only
the server address in the GitLab configuration prevented the old
connection result from being applied to the new address.

### 1c.04. Keep the last successful comparison

**Implemented and verified.** Removing the branch, returning HTTP 503
during lookup and breaking evaluation produced three different messages.
Both pages labelled the previous result historical. The saved comparison,
including its repository, branch, revisions, time and public key, stayed
unchanged. The evaluation error identified the failing commit. Retrying
after each repair cleared the error and kept the unresolved key warning.
The GitLab test also exercised a failing Nix expression and a later repair.

### 1c.05. Reject late results

**Implemented and verified.** The fixture paused evaluation, completed a
second check and released the first. It repeated this with a different
branch, service key, working revision and a failed lookup. An older
success could neither replace the newer observation nor dismiss its
warning. The failed lookup never reported a current branch. Additional
runs changed the key or working revision without a second request. The
service detected the changed inputs and retained the previous success
as historical.

### 1c.06. Isolate the check from deployment

**Implemented and verified.** The manual path fetched into a temporary
Git repository. File hashes, the index, Git references and database
records for deployments, queued work and webhooks matched before and
after successful and failed checks. The GitLab API showed no webhook
after the first set of checks and the same registered hook throughout
the second set.

With a check paused, the packaged worker deployed one new revision in
the fixture. Its checkout advanced and an unrelated delivery stayed on
hold. Releasing the check left the worker’s files and database records
unchanged. Additional runs with an accepted plan, saved reservations
and per-server results repeated the snapshots on each failure path and
released a failing evaluation after the worker succeeded.
