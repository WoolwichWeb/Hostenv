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

## VM tests

Run `nix build --no-link -L .#provider-tack-migration-vm-test` to exercise
preparation, review and publication through provider-service for a provider
with existing project inputs. The test uses local repositories and a
PostgreSQL service in the VM.

Heavier tests run in a VM (or VMs) and allow end-to-end testing of Hostenv
builds and deployments.

These tests are not run by CI, instead they must be run manually by developers.

For example:

```sh
nix build .#provider-independent-deploy-vm-test -L

# This is designed to test running a deployment from an x86_64 controller to
# an ARM64 target.
nix build .#provider-arm64-deploy-vm-test -L
```

Note that running the ARM64 test on x86_64 Linux (which is the intention),
requires special software be installed on the machine where the test is running.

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
