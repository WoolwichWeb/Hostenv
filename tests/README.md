# Tests layout

`tests/integration/` holds the full-stack suites that exercise the provider/plan
pipeline or real environment builds (`drupal*/`, `provider-*.nix`,
`public-env-json.nix`, `socket-contract.nix`, `hostname.nix`). These typically use `makeHostenv` and
import multi-module stacks.

`tests/unit/` contains fast, focused checks for individual modules (`restic.nix`,
`users-slices.nix`, `hostenv-assertions.nix`) and lean on the stubs in
`tests/support`.

Shared helpers live in `tests/support/`:

- `stubs/` – minimal root option stubs so we can call `lib.evalModules` without pulling a full NixOS config.
- `provider-view.nix` – builds provider-style environment views for tests.
- `sample-envs.nix` – tiny constructors for provider-style env attrsets used by multiple suites.
- `assert.nix` – small assertion helpers; tests prefer Nix-side assertions (`assertTrue`) to reduce shell/JQ boilerplate.

Guidelines for adding tests:

- Reuse fixtures from `tests/environments.nix` where possible.
- Use the helpers above instead of re-declaring option stubs or reshaping envs by hand.
- Evaluate only the modules you need for the branch under test (keep imports minimal).
- Assert on resulting config values, not implementation details.

The `systemd-service-path` and `postgresql-socket-permissions` checks run in ordinary CI. The more expensive
`systemd-services-vm-test` exercises real user services and is available as a
package for manual runs on hosts with KVM:

```sh
nix build .#systemd-services-vm-test -L
```

## Development shell

After changing the Haskell tools or updating nixpkgs, run these commands
from the repository root on Linux. The [shell wrapper test](integration/devshells.nix)
uses a small fixture, so it cannot detect conflicting executables in
the full development shell.

```sh
nix develop --command haskell-language-server --version
nix develop --command cabal test all --offline
```

Check that the language server reports its version and both Cabal test
suites pass.

## Deployment access

Add fingerprint comparison and review expiry cases to
[`Test.hs`](../packages/hostenv-provider-service/Test.hs). The
[webhook queue test](../packages/hostenv-provider-service/test-webhook-queue.sh)
uses PostgreSQL and local Git repositories with substitutes for GitLab,
SSH and the deployment command. Add setup and restart cases to
[`test-deployment-access.sh`](../packages/hostenv-provider-service/test-deployment-access.sh),
repository approvals and withdrawals to
[`test-repository-access.sh`](../packages/hostenv-provider-service/test-repository-access.sh),
changes to a project's own private inputs during a push to
[`test-project-inputs.sh`](../packages/hostenv-provider-service/test-project-inputs.sh),
provider branch comparisons and concurrent checks to
[`test-repository-status.sh`](../packages/hostenv-provider-service/test-repository-status.sh)
and browser interactions to
[`test-deployment-access.cjs`](../packages/hostenv-provider-service/test-deployment-access.cjs).

From the repository root on x86-64 Linux, run the following checks.
The queue test starts Chromium with a temporary browser profile.

```sh
nix build --no-link -L .#checks.x86_64-linux.hostenv-provider-service-tests .#checks.x86_64-linux.provider-webhook-queue
```

Test project lock discovery and Tack overrides with real Nix downloads
from a [local GitLab archive fixture](integration/provider-project-inputs.py).
Run the check from the same directory.

```sh
nix build --no-link -L .#checks.x86_64-linux.provider-project-inputs
```

Use the [handoff VM test](#vm-tests) for OpenSSH connections to two
servers. Compare the running service with the
[interactive design](../docs/proposals/provider-service-usability.html)
using the [interface scenarios](../docs/proposals/provider-service-usability.md#acceptance-tests).
Check which actions are visible before a decision and what the service
saved afterwards. Record the [unaided administrator exercise](../docs/proposals/provider-service-setup.md#usability-acceptance-tests)
separately from the browser tests.

## Deployment health checks

Changes to how the verifier reads check settings or decides whether a
check passes belong in the unit tests. Changes that depend on curl's
behaviour belong in the loopback tests, which use a local HTTP server.
Both are in
[TestDeployVerification.hs](../packages/hostenv-provider/TestDeployVerification.hs).

The following command runs the unit and loopback tests from the repository
root on x86-64 Linux.

```sh
nix build --no-link -L .#checks.x86_64-linux.provider-cli-deploy-verification
```

Changes to defaults supplied by a service module belong in its Nix
configuration tests. Changes to what `plan` or `deploy` does when a check
fails belong in the [provider CLI tests](../packages/hostenv-provider/tests.nix).

## Provider plans and deployment access

Add shared planning, deployment and retry decisions to
[the library tests](../packages/hostenv-provider-core/test/Spec.hs).
Run them on their own with `cabal test hostenv-provider-core:operations`
from the repository root in the development shell.

Add publication, recovery and deployment scope tests to
[test-generations.sh](../packages/hostenv-provider/test-generations.sh).
Use [test-project-updates.sh](../packages/hostenv-provider/test-project-updates.sh)
for changes to project selection and pinned revisions. Both use an isolated
Nix store. Add service-specific tests to
[Test.hs](../packages/hostenv-provider-service/Test.hs) and exercise the
HTTP handlers, Git operations and queue in
[test-webhook-queue.sh](../packages/hostenv-provider-service/test-webhook-queue.sh).

Run the checks from the repository root on x86-64 Linux.

```sh
nix build --no-link -L \
  .#checks.x86_64-linux.hostenv-provider-core \
  .#checks.x86_64-linux.provider-cli-generations \
  .#checks.x86_64-linux.provider-cli-node-retirement-plan \
  .#checks.x86_64-linux.provider-cli-project-updates \
  .#checks.x86_64-linux.hostenv-provider-service-tests \
  .#checks.x86_64-linux.provider-webhook-queue
```

## VM tests

Run the VM tests manually from the repository root. They check how Hostenv
builds and deploys services on NixOS.

Use the migration test when changing how the provider service moves
project revisions from Nix flake inputs to Tack. The test checks that
an administrator can preview, review and publish the change in the
web interface.

```sh
nix build --no-link -L .#provider-tack-migration-vm-test
```

Use the handoff test when changing how Hostenv moves the provider service.
It deploys to two VMs and sends push notifications to both. The test checks
that the new server has saved the notifications before Hostenv removes
the old account. It uses deploy-rs and local substitutes for GitLab and
Cloudflare. Run both variants to cover the original ticket and recovery
after the ticket expires.

```sh
nix build --no-link -L .#provider-service-handoff-vm-test .#provider-service-handoff-renewal-vm-test
```

To check deployment to another server with the same processor architecture,
run the first command. To test deployment from x86-64 to ARM64,
[set up ARM64 emulation](#running-cross-arch-tests-arm64-target-x86_64-host)
and run the second command.

```sh
nix build .#provider-independent-deploy-vm-test -L
nix build .#provider-arm64-deploy-vm-test -L
```

### Running cross-arch tests (ARM64 target, x86_64 host)

QEMU boots the guest in software emulation, and Nix needs an ARM64 builder to
prepare uncached guest dependencies. So, we build locally under emulation.

To do this on NixOS set `boot.binfmt.emulatedSystems = [ "aarch64-linux" ];`
and activate the host configuration. On Ubuntu 26.04, install
`qemu-user-binfmt`, add `aarch64-linux` to `extra-platforms` in
`/etc/nix/nix.conf`, and restart `nix-daemon.service`.

### Running all VM checks

VM checks are heavy, CI usually does not have the virtualisation required
to support them, so they are run locally be developers.

To run all VM checks, you may use this script:

```sh
set -o pipefail
NIX_GET_COMPLETIONS=2 nix build '.#' |
  cut -f1 |
  grep -E '^\.#.*-vm-test$' |
  xargs -r nix build --no-link --keep-going -L
```
