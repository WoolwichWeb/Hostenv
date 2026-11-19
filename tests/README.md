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

## Provider deployment VM tests

These tests check that a failed application build leaves its previous release
running while the system and another application update. They also check that
both active releases and the healthy application's rollback generation survive
Nix garbage collection. Run them from the Hostenv checkout on Linux.

```sh
# Use the host architecture for both VMs.
nix build .#provider-independent-deploy-vm-test -L

# Use an x86_64 controller and an ARM64 target.
nix build .#provider-arm64-deploy-vm-test -L
```

Run the ARM64 variant on x86_64 Linux. QEMU boots the guest in software, and
Nix needs an ARM64 builder to prepare uncached guest dependencies. To build
locally under emulation, set `boot.binfmt.emulatedSystems = [ "aarch64-linux" ];`
on NixOS and activate the host configuration. On Ubuntu 26.04, install
`qemu-user-binfmt`, add `aarch64-linux` to `extra-platforms` in
`/etc/nix/nix.conf`, and restart `nix-daemon.service`.

The test deliberately triggers a hash mismatch during deployment. A passing
run exits successfully.

## Provider build-independence check

From the Hostenv checkout on Linux, build the generated system and healthy
environment and check that the failing environment reports a fixed-output hash
mismatch.

```sh
system=$(nix eval --impure --raw --expr builtins.currentSystem)
nix run ".#checks.$system.provider-nixos-system-independent-build"
```
