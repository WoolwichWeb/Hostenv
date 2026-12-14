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

When `hostenv-provider deploy` selects a generation, it would look in that
generation's root flake for the deploy-rs application and `deploy.nodes`,
which describes the profiles to deploy. The root flake would expose these
alongside its existing tools. Hostenv would use that same flake to check
activation paths, select profiles and invoke deploy-rs.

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

- For the same accepted plan and Tack lock, the root and generated entry
  points produce the same activation derivation for every system and
  environment profile.
- A deployment continues using its selected generation when a newer plan
  is published or the working checkout changes. A failed publication
  leaves the previous generation selected.
- Updating one project's pins preserves the deployment profiles of
  unrelated projects. A rejected update preserves the previous accepted
  pins for that project.
- A local deployment, a request through the hosted service and a
  deployment of the same reviewed generation all use the same saved
  resolver and lock. Fetching a newer lock leaves a running deployment
  untouched.
- The root entry point passes the deployment VM checks for local builds
  and for remote builds from an x86-64 controller to an ARM64 server.
- An existing provider can move to the root entry point without changing
  accepted application revisions or existing account and hostname
  reservations. A retained generation with the old entry point can still
  be selected and deployed.
