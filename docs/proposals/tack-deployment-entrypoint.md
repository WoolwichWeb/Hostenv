# Deploy Tack providers from the root flake

A provider that uses Tack declares its infrastructure, project
configuration and application inputs in `.tack/pins.toml`. Tack
records the chosen revisions in `.tack/pins.lock.json`. Hostenv uses
these revisions to decide where each environment will run and what
to deploy.

The provider currently commits a second `flake.nix` under `generated/`,
alongside the plan and a copy of the account reservations. This flake
exposes the system and application profiles that deploy-rs builds and
activates.

## Scope of stage 6

By [stage 3](provider-operation.md#stage-3-acceptance-criteria), the
CLI and hosted service can deploy a [saved generation](provider-plan-generations.md).
Each generation contains the plan, source and locked inputs. Its root
flake can therefore expose the deployment profiles directly.

Stage 6 moves Tack deployments to the root flake and removes
`generated/` from the provider's Git repository. Given the same plan,
source and locked inputs, both entry points must select the same
profiles and build the same packages. Providers using native Nix
inputs keep their root `flake.lock`, `generated/flake.nix` and
`generated/flake.lock`.

## How this fits with plan generations

The provider keeps the inputs for the next plan in Git. For example,
a repository with its server configuration under `nodes/` would include
the following entries.

```text
flake.nix
nodes/
state.json
.tack/default.nix
.tack/pins.toml
.tack/pins.lock.json
```

Hostenv prepares a generation in a temporary copy of this source. It
reads the latest reservations from the root `state.json` and assigns
account names, numeric Unix user IDs (UIDs) and hostnames to new
environments. It saves the updated `state.json` at the root of the
generation. The only file under `generated/` in the generation is the
evaluated plan, `generated/plan.json`.

After publication the checkout contains the updated `state.json` and
Tack lock. A fresh clone has all the tracked inputs needed to prepare
the next plan. The plan itself stays in the Nix store. The operator
can inspect the selected plan through the profile at
`.hostenv-provider/provider-plan/generated/plan.json`.

## Preparing and accepting a plan

When the provider fetches a branch, Hostenv shows changes to the
declarations and lock. Preparing a deployment resolves new inputs and
keeps existing revisions locked. If the declarations and lock conflict,
Hostenv identifies the affected inputs for review.

From the directory containing the provider's `flake.nix`, the operator
can preview project updates with `hostenv-provider update --dry-run`
and save them with `hostenv-provider update`. Both commands work in
a temporary copy of the repository. For a single project update, Hostenv
checks that the other projects keep their effective dependencies and
deployment profiles. A rejected project keeps its previous configuration
and application pins.

The CLI and service compare the proposed changes with the selected
generation. An operator who [prepares a generation for review](provider-operation.md#review-an-exact-generation)
can deploy it to several servers in turn. Each deployment uses the
same saved pins.

## Deploying from the root flake

The [native library](provider-operation.md#share-the-provider-types-and-decisions),
`hostenv-provider-operations`, opens the root flake
at the generation's store path. It reads the deploy-rs application
to run on the machine managing the deployment and the `deploy.nodes`
output describing each server's profiles. For both local and hosted
requests, the library uses that flake to select profiles, check
activation paths and invoke deploy-rs.

Nix evaluates the profiles using the saved plan and Tack pins. The
target server's architecture determines the system and application
packages, including when deploy-rs builds on the remote server.

Both routes use the revisions recorded in the generation's lock.
Local deployments use the operator's Git and Nix settings. With
[stage 1d repository access](provider-service-repository-access.md#fetch-private-sources-separately-from-evaluation),
the hosted service fetches private sources with the approved accounts
and keeps their credentials out of evaluation and builds.
If evaluation fails, Hostenv reports the selected generation and the
Nix error before making any changes to servers or DNS.

## Moving existing providers over

A provider switching from native Nix inputs first follows the
[guide to adopting Tack](../provider-service-reference.md#migrate-a-provider-to-tack).
Before removing `generated/` from Git, check that Hostenv allocates
accounts from the root `state.json` and that each operation reads
the right generation.

- Registration and project updates check the proposed generation.
- The service shows the selected plan alongside confirmed deployments.
- A deployment uses the generation it started with, including during a
  service move.

The first generation using the root flake carries forward the existing
project and application revisions and all reservations, including
retired accounts. Hostenv compares it with the previous generation
and checks the deployment outputs before publishing the change. After
successful publication the provider removes `generated/` from Git.
The Tack template and setup instructions use the new layout from the
first plan.

A [move between hosted servers](provider-service-handoff.md#records-required-at-the-destination)
copies the required generations and the latest checkout `state.json`.
If those generations are lost, [recovery](provider-plan-generations.md#an-existing-provider-recovering-after-loss-of-the-local-store)
can prepare a comparison plan from the provider source, locked pins
and restored reservations.

[Restoring an earlier configuration](provider-plan-generations.md#restoring-a-previous-generation)
creates a new generation with the retained entry point and locked
revisions, together with the latest reservations. A plan saved before
the move to the root flake still needs its generated flake in the new
generation. The checkout stays on the root flake and remains free of
`generated/`. Local deployment reads the publisher setting from the
working configuration before opening the new generation.

## Acceptance criteria

Use a provider with two projects and separate production and testing
revisions. Save the generated entry point before switching. Evaluate
both entry points with the same source, plan, resolver and lock so that
a change of input cannot disguise a difference in deployment behaviour.

| Criterion | Core and operations | provider-cli | provider-service |
| --- | --- | --- | --- |
| 6.01 | Compare profiles, build systems and outputs. | — | — |
| 6.02 | Select the entry point and preserve reservations. | Publish locally from the root flake. | Publish from the managed checkout. |
| 6.03 | Isolate project changes and diagnose conflicts. | Preview and accept updates. | Request updates within the same limits. |
| 6.04 | Pin inputs and evaluate the selected generation. | Deploy from a fresh clone. | Register projects and deploy through the worker. |
| 6.05 | Report failed evaluation and recover selection. | Show the failing step and actual selection. | Retain affected requests. |
| 6.06 | Create a generation with the retained entry point and current reservations. | Restore and deploy the new generation. | Use the same inputs for a hosted restore. |
| 6.07 | Use the selected flake on both build paths. | Exercise deployment from the controller. | — |

- **6.01** Compare the complete set of nodes and profiles, target systems
  and activation derivation paths. Every system and environment profile
  has a matching entry and identical derivation under both flakes.
- **6.02** Publish the first Tack generation using the root flake.
  Confirm that revisions, UIDs and hostname reservations, including
  retired ones, are unchanged. Remove `generated/` from Git and start
  from a fresh clone. Prepare and publish another generation. Its
  `generated/` directory contains just `plan.json` and its root
  `state.json` matches the published reservations. The checkout remains
  free of `generated/`. A native Nix provider keeps its generated entry
  point and both native locks.
- **6.03** Preview a named project update and then accept it. Inspect
  the resulting profiles and effective dependencies of the other project.
  They stay unchanged. Reject an update that would alter either and
  retain the previous pins. Conflicting declarations and locks identify
  the inputs the operator needs to review.
- **6.04** Deploy from a fresh clone locally and repeat through the
  hosted worker. Register a project and inspect its placement in the
  service. Include a generation prepared for review. Profile
  evaluation, activation checks and deploy-rs all use the chosen
  generation's root flake, resolver, plan and lock. Publish a newer
  plan during deployment. The running deployment keeps its inputs.
- **6.05** Supply a deployment output that fails to evaluate. In another
  run, interrupt publication before the profile switch. Identify the
  candidate and failing step, including the Nix error when evaluation
  fails. The previous generation stays selected and neither servers
  nor DNS change. For interruption after the switch, apply the
  [publication recovery checks](provider-plan-generations.md#publication-and-interruption).
- **6.06** Reserve a new UID and hostname after moving to the root
  flake. Restore a configuration saved before the move. The profile
  selects a new generation with the earlier generated flake and locks
  and the current reservations. Check that the earlier generation,
  checkout and servers are unchanged. Deploy the new generation and
  verify that deploy-rs uses its generated flake. Plan again from the
  root flake, then repeat planning during recovery. The UID and
  hostname remain reserved and `generated/` stays out of the checkout.
- **6.07** Extend the [deployment VM tests](../../tests/README.md#vm-tests)
  to deploy a saved Tack generation through its root flake. Exercise a
  local build and a remote ARM64 build from an x86-64 controller. Check
  the flake passed to deploy-rs, the system that built the profiles
  and the running applications on the target.

Include the profile comparison and the results for both build paths in
the [stage assessment](README.md#assessing-a-stage). Record a build
that could not run as awaiting verification or blocked.
