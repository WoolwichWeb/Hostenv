# Deploy Tack providers from the root flake

Hostenv helps hosting providers run client projects on NixOS servers. A
project can define several environments, such as a live website and a test
site. Each environment has a Unix account, a hostname and an application
revision. The provider repository defines which servers to use and how to
place environments on them.

With the [proposed CLI](provider-operation.md#deploy-from-the-command-line),
`hostenv-provider deploy` prepares a plan and applies it. The plan
records the application revision for each environment. A project's
configuration might come from its main branch while its test site runs
code from another branch. Hostenv uses deploy-rs to build and activate
a system profile for each server and an application profile for each
environment.

Nix reads deployment outputs through a file called `flake.nix`. Tack is
a dependency manager. Its pin declarations specify where to find the
provider's infrastructure, project configuration and application code,
and its lock records the exact versions selected. The small
`generated/flake.nix` entry point currently presents the deployment
outputs to Nix and deploy-rs. Under this proposal, deploy-rs would read
those outputs from the provider's root flake in the selected generation.

## Scope of stage 6

Once [stage 3](provider-operation.md#stage-3-acceptance-criteria) can
deploy a saved generation, a Tack provider can change where Nix finds
its deployment outputs. Given the same source, plan and locked inputs,
both entry points must select the same profiles and build the same
packages. The [shared provider library](provider-operation.md#stage-1a-extract-the-shared-provider-library)
chooses the entry point recorded in the generation. Its rules for
selecting targets, accepting plans and retrying deployments stay the
same. Stage 6 can be tested on existing local and hosted providers
independently of transfers and automatic setup.

## How this fits with plan generations

The [plan generations proposal](provider-plan-generations.md) describes
saving each accepted plan as a read-only copy of the provider source in the
Nix store. Each saved copy is a generation. A Nix profile points to the
current generation, and a deployment holds on to the copy it selected at
startup. That lets a provider publish a new plan while a deployment
continues using the earlier one.

To evaluate the root flake from a generation, Hostenv would save it
alongside the server and provider configuration, the accepted plan, and
the Tack resolver, declarations, lock and any source files those
declarations require. The generation would also record the hostname and
numeric Unix user ID (UID) reservations used when the plan was prepared.
New plans would read the latest reservations from the publishing checkout,
including those of retired environments.

## Preparing and accepting a plan

Both local and hosted deployments would use the saved Tack revisions.
Fetching a branch would show any changes to its declarations and lock.
Preparing a deployment would resolve newly declared inputs while keeping
existing revisions locked. If the lock conflicts with the declarations,
Hostenv would identify the affected inputs for review.

An operator could use `hostenv-provider update` to refresh project
revisions without deploying. Hostenv would update the requested pins
and their environment revisions in a temporary copy of the repository.
The `--dry-run` option would show the proposed plan and pin changes.

When updating one project, Hostenv would verify that the proposed change
leaves other projects' effective dependencies and deployment profiles
intact. If a project update fails validation, its configuration and
application pins would remain at their previous accepted revisions.
Hostenv would keep the plan and its complete Tack inputs together through
preview, review and publication. A deployment of a reviewed generation
would use that exact lock even if a different copy of the repository
has since been updated.

## Deploying from the root flake

For a generation using the new entry point, `hostenv-provider-core`
would read the deploy-rs application and `deploy.nodes` from the root
flake in that generation's store path. The application runs on the
controller and `deploy.nodes` describes the profiles for each server.
The library would use that same flake to check activation paths, select
profiles and invoke deploy-rs for both local and hosted requests.

Nix would evaluate those profiles using the saved plan and Tack pins.
The target server's architecture would still determine the system
and environment packages, including when deploy-rs builds on the remote
server. When Nix needs to fetch source code, it would fetch the revision
recorded in the generation's lock and use the deployment account's Nix
configuration to authenticate to private repositories.

Hostenv would check that Nix can evaluate the selected plan and pins before
changing servers or DNS. If evaluation fails, it would stop and report
the selected generation alongside the Nix error.

## Moving existing providers over

The switch would take effect when a Tack-backed provider publishes its
first generation with deployment outputs in the root flake. Hostenv
would carry forward the accepted environment revisions and the existing
UID and hostname reservations. The provider could review the proposed
plan and pin changes before publishing that generation.

When deploying a restored generation, Hostenv would use the entry point
saved with it. If the provider then prepares a new plan, Hostenv would
use the latest reservations from the publishing checkout so that accounts
and hostnames assigned since the restored generation stay reserved.

Providers using native Nix inputs would continue to deploy through their
existing generated flake and native lock. A provider that also wants to
adopt Tack would follow the
[provider-service migration guide](../provider-service-reference.md#migrate-a-provider-to-tack)
before moving to the root deployment outputs.

## Acceptance criteria

Use a provider with two projects and separate production and testing
revisions. Save the generated entry point before switching. Evaluate
both entry points with the same source, plan, resolver and lock so that
a change of input cannot disguise a difference in deployment behaviour.

- **6.01** Compare the complete set of nodes and profiles, target systems
  and activation derivation paths. Every system and environment profile
  has a matching entry and identical derivation under both flakes.
- **6.02** Publish the first generation using the root flake. Confirm that
  project revisions, UIDs and hostname reservations, including retired
  ones, are unchanged. Repeat with a native Nix provider. Its generated
  entry point and native locks remain in use.
- **6.03** Preview a named project update and then accept it. Inspect
  the resulting profiles and effective dependencies of the other project.
  They stay unchanged. Reject an update that would alter either and
  retain the previous pins. Conflicting declarations and locks identify
  the inputs the operator needs to review.
- **6.04** Deploy locally, through the hosted service and from an exact
  review. Observe the flake used to evaluate profiles, check activation
  paths and invoke deploy-rs. Each uses the selected generation's root
  flake and saved resolver and lock. Change the checkout and publish a
  newer plan during deployment. The running deployment keeps its inputs.
- **6.05** Fail evaluation of a deployment output, then separately
  interrupt publication before the profile switch. Identify the
  candidate and failing step, including the Nix error when evaluation
  fails. The previous generation stays selected and neither servers
  nor DNS change. For interruption after the switch, apply the
  [publication recovery checks](provider-plan-generations.md#results-retries-and-recovery).
- **6.06** Restore a retained generation from before the switch. Confirm
  that selecting it leaves servers untouched. Ask the library to deploy
  that exact generation while the checkout still contains the new root
  flake. It uses the saved generated flake. A subsequent plan uses the
  latest reservations, including those added since that generation.
- **6.07** Extend the [deployment VM tests](../../tests/README.md#vm-tests)
  to deploy a saved Tack generation through its root flake. Exercise a
  local build and a remote ARM64 build from an x86-64 controller. Check
  the flake passed to deploy-rs, the system that built the profiles
  and the running applications on the target. A test that supplies
  only a generated flake cannot establish that the switch works.

Include the profile comparison and the results for both build paths in
the [stage assessment](README.md#assessing-a-stage). Record a build
that could not run as awaiting verification or blocked.
