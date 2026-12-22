# Hostenv packages

The five provider packages live under `provider/`. The server runtime
supplies helpers for both the hosting system and individual environments.
Each package has a Cabal file and a `package.nix` file that defines how
Nix builds it.

| Directory | Cabal package | Purpose |
| --- | --- | --- |
| [provider/cli](provider/cli/) | `hostenv-provider-cli` | Builds the provider's `hostenv` command. |
| [provider/core](provider/core/) | `hostenv-provider-core` | Defines provider decisions and the versioned JSON protocol. |
| [provider/operations](provider/operations/) | `hostenv-provider-operations` | Reads provider files and runs Git, Nix and SSH for the CLI and service. |
| [provider/service](provider/service/) | `hostenv-provider-service` | Serves the web interface and API and runs the deployment worker. |
| [provider/ui](provider/ui/) | `hostenv-ui` | Builds the Projects page in Miso for WebAssembly. |
| [server-runtime](server-runtime/) | `hostenv-runtime` | Manages HTTPS certificates and private network endpoints. |

## Using a package

Use `config.flake.lib.hostenv.packagesFor` to look up a package in a
module. This example adds the runtime helpers to an environment.

```nix
{ config, ... }:
let
  packagesFor = config.flake.lib.hostenv.packagesFor;
in
{
  flake.modules.hostenv.example = { pkgs, ... }: {
    profile = [ (packagesFor pkgs).server-runtime ];
  };
}
```

Nix follows the directory structure under `packages/`. For example,
`(packagesFor pkgs).provider.cli` builds the command in `provider/cli/`
with the supplied Nixpkgs package set.

## Testing a package

Keep tests, scripts and fixtures in the package's `test/` directory.
Use `test/Spec.hs` for the Cabal test suite. The [test guide](../tests/README.md#deployment-access)
lists the individual provider checks and how to run them.

## Adding a package

Create a directory for the package and add a `package.nix` file containing
a Nix function that returns a derivation. For a new provider component,
use `packages/provider/<name>/package.nix`. Nix discovers it automatically
as `(packagesFor pkgs).provider.<name>`.

Put the package's tests and fixtures in `test/`. Define its Nix checks in
`test/default.nix` and import them in [the test registry](../tests/unit/default.nix).
See the [test guide](../tests/README.md) for how to run the checks.

Environment activation scripts and generated service configuration stay
with the feature modules that produce them, because their contents depend
on each environment's evaluated settings.
