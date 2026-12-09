# Deploy Tack providers from the root flake

Hostenv helps hosting providers run client projects on NixOS servers. A
project can define several environments, such as a live website and a test
site. Each environment has a Unix account, a hostname and an application
revision. The provider repository defines which servers to use and how to
place environments on them.

A provider uses `hostenv-provider plan` to prepare a deployment. Planning
reads each project's configuration and selects the application revision for
each environment. The configuration for a project might come from its main
branch while its test environment runs the application from another branch.
Hostenv then uses deploy-rs to build and activate a system profile for each
server and a separate application profile for each environment.

Nix reads deployment outputs through a file called `flake.nix`. Tack is
a dependency manager. Its pin declarations specify where to find the
provider's infrastructure, project configuration and application code,
and its lock records the exact versions selected. The small
`generated/flake.nix` entry point presents the deployment outputs to Nix
and deploy-rs. Under this proposal, the provider would prepare and review
a plan, then deploy-rs would use the root flake to build and activate the
profiles described by that plan.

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

An operator could run `tack update` in the working checkout to prepare new
revisions. Hostenv would use a temporary copy of the repository to update
the environment pins and prepare a plan. The operator could preview the
plan and pin changes before publication.

When updating one project, Hostenv would verify that the proposed change
leaves other projects' effective dependencies and deployment profiles
intact. If a project update fails validation, its configuration and
application pins would remain at their previous accepted revisions.
Once the plan passes validation, Hostenv would
publish the complete source as the current generation so that deployment
sees the accepted plan and its Tack lock together.

## Deploying from the root flake

The provider would use the same Hostenv commands and options. When
`hostenv-provider deploy` selects a generation, it would look in that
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
- The root entry point passes the deployment VM checks for local builds
  and for remote builds from an x86-64 controller to an ARM64 server.
- An existing provider can move to the root entry point without changing
  accepted application revisions or existing account and hostname
  reservations. A retained generation with the old entry point can still
  be selected and deployed.
