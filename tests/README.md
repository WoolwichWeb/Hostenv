# Tests layout

Keep each package's tests and fixtures in its `test/` directory, such as
[`packages/provider/cli/test/`](../packages/provider/cli/test/) or
[`packages/server-runtime/test/`](../packages/server-runtime/test/).
Use `Spec.hs` as the entry point for a Cabal test suite. Each package's
`test/default.nix` defines its flake checks. Register them in
[`tests/unit/default.nix`](unit/default.nix).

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

Check that the language server reports its version and that the core,
operations and service suites pass.

## Deployment access

Run the check for the behaviour you changed. For example, to test the
interface in Chromium, run this from the repository root on x86-64 Linux.

```sh
nix build --no-link -L .#checks.x86_64-linux.provider-service-browser
```

For another check, replace `provider-service-browser` with a name from the
table. CI runs all of these checks.

| Check | Where to add tests |
| --- | --- |
| `hostenv-provider-service-tests` | [Fingerprint comparisons, review expiry and other service decisions](../packages/provider/service/test/Spec.hs) |
| `provider-service-migration` | [Move a provider from native inputs to Tack](../packages/provider/service/test/test-service-migration.sh) in Chromium |
| `provider-service-pwa` | [Saved records, reconnection and release changes](../packages/provider/service/test/test-provider-ui.cjs) |
| `provider-service-api` | [The shared protocol through both proxies](../packages/provider/service/test/test-provider-api.cjs) and [interactive requests](../packages/provider/service/test/test-provider-requests.cjs) |
| `provider-database` | [Credential races and ownership recovery](../packages/provider/service/test/database/Main.hs), [automatic deployments](../packages/provider/service/test/database/Automatic.hs), [transaction rollback](../packages/provider/service/test/database/Fixture.hs) and [database setup and restores](../packages/provider/service/test/test-database.sh) |
| `provider-database-operations` | [CLI and browser replay of the replies recorded by `provider-database`](../packages/provider/service/test/database/clients.sh) |
| `provider-service-browser` | [Browser interactions](../packages/provider/service/test/test-deployment-access.cjs) with a temporary Chromium profile |
| `provider-repository-access` | [Repository approvals, withdrawals and recovery](../packages/provider/service/test/test-repository-access.sh) |
| `provider-repository-status` | [Provider branch comparisons and concurrent checks](../packages/provider/service/test/test-repository-status.sh), [deployment access and restarts](../packages/provider/service/test/test-deployment-access.sh) |
| `provider-webhook-queue` | [Push notifications, retries and recovery](../packages/provider/service/test/test-webhook-queue.sh), [changes to private project inputs](../packages/provider/service/test/test-project-inputs.sh) |
| `provider-publication` | [Publishing keys, project updates and provider changes](../packages/provider/service/test/test-publication.sh), [automatic repository checks during deployment](../packages/provider/service/test/test-worker-status.sh) |
| `provider-handoff` | [Moving the service and its pending work to another server](../packages/provider/service/test/test-handoff.sh) |
| `provider-project-inputs` | [Project locks and Tack overrides](../packages/provider/service/test/provider-project-inputs.py) with real Nix downloads from a local GitLab archive fixture |

To run the service integration checks, pass them to one command.
Nix can run them in parallel and reuse unchanged results.

```sh
nix build --no-link -L \
  .#checks.x86_64-linux.provider-service-api \
  .#checks.x86_64-linux.provider-service-migration \
  .#checks.x86_64-linux.provider-service-pwa \
  .#checks.x86_64-linux.provider-service-browser \
  .#checks.x86_64-linux.provider-repository-access \
  .#checks.x86_64-linux.provider-repository-status \
  .#checks.x86_64-linux.provider-webhook-queue \
  .#checks.x86_64-linux.provider-publication \
  .#checks.x86_64-linux.provider-handoff
```

Each service integration check starts its own PostgreSQL instance and
local Git repositories. The [shared fixture](../packages/provider/service/test/fixture.sh)
simulates GitLab, SSH and deployment commands. When adding a script, include
it in the [check that uses it](../packages/provider/service/test/default.nix).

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
[TestDeployVerification.hs](../packages/provider/operations/test/TestDeployVerification.hs).

The following command runs the unit and loopback tests from the repository
root on x86-64 Linux.

```sh
nix build --no-link -L .#checks.x86_64-linux.provider-cli-deploy-verification
```

Changes to defaults supplied by a service module belong in its Nix
configuration tests. Changes to what `plan` or `deploy` does when a check
fails belong in the [provider CLI tests](../packages/provider/cli/test/default.nix).

## Provider plans and deployment access

Add protocol tests to [the core suite](../packages/provider/core/test/Spec.hs)
and tests for planning, deployment and retries to
[the operations suite](../packages/provider/operations/test/Spec.hs).
Run both from the repository root in the development shell.

```sh
cabal test hostenv-provider-core:core hostenv-provider-operations:operations
```

Add publication, recovery and deployment scope tests to
[test-generations.sh](../packages/provider/cli/test/test-generations.sh).
Use [test-project-updates.sh](../packages/provider/cli/test/test-project-updates.sh)
for changes to project selection and pinned revisions. Both use an isolated
Nix store. Add service-specific tests to
[Spec.hs](../packages/provider/service/test/Spec.hs) and exercise the
HTTP handlers, Git operations and queue in
[test-webhook-queue.sh](../packages/provider/service/test/test-webhook-queue.sh).

Add browser tests for the private session to
[test-browser.cjs](../packages/provider/ui/test/test-browser.cjs). Use
[test-provider-api.cjs](../packages/provider/service/test/test-provider-api.cjs)
for hosted subscriptions and permissions through the public and environment
Nginx proxies. Add tests for interactive requests and automatic deliveries to
[test-provider-requests.cjs](../packages/provider/service/test/test-provider-requests.cjs).
Both use the webhook queue’s PostgreSQL fixture. Put publisher changes
and CLI repairs with the database offline in the interactive request
tests. Use the [handoff fixture](../packages/provider/service/test/test-handoff.sh)
to interrupt a transfer or retry an earlier delivery against a new plan.

Add hosted browser tests
for storage, updates and reconnection to
[test-provider-ui.cjs](../packages/provider/service/test/test-provider-ui.cjs).
Run them with `nix build .#checks.x86_64-linux.provider-service-pwa`.
Use the [deployment access tests](#deployment-access) for changes to the
administration screens.

The service fixtures use [a native Miso test client](../packages/provider/ui/test/AdminClient.hs)
for administration. It opens an authenticated WebSocket, submits the
same typed commands as the browser and renders the results locally.
The numbers and redirect addresses in these shell assertions describe
the test client's interpretation of the result. Use Playwright to
check navigation, focus and the controls available during a review.
Use HTTP directly for the application files, session lookup, GitLab
sign-in, sign-out and webhooks.

Run the checks from the repository root on x86-64 Linux.

```sh
nix build --no-link -L \
  .#checks.x86_64-linux.provider-service-api \
  .#checks.x86_64-linux.provider-cli-browser \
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
It runs the old and new provider installations and a separate deployment target on three VMs. The test checks
that the new server has saved the notifications before Hostenv removes
the old account. It uses deploy-rs and local substitutes for GitLab and
Cloudflare. Run both variants. The first uses the CLI and
[Chromium](integration/provider-handoff-client.cjs) to follow a request
across the change of server and compare [release reports](integration/provider-reports.sql).
It renews an expired copy and interrupts the switch between generation links.
The second changes the service hostname and renews an expired ticket after
publication. Both check generation numbers,
selection and prepared sources after garbage collection.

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
