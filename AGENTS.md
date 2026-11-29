# Hostenv - what you need to know

## One-liner

hostenv is “the PaaS you control”: a Nix module library and standard flake layout that lets each project describe its hosting environments declaratively, and lets the hosting platform turn those descriptions into real services on a NixOS box. Think Home Manager for web apps.

## Mental model

There are four layers:

1. **Project config** (in the client repo)  
    This is where the project says “I am a Drupal site, with these modules and cron jobs, and I have these environments: main, user-testing, feature/foo, etc.”

2. **Project flake `template/project/.hostenv/flake.nix`** (also in the client repo)  
    This glues the project config to the hostenv module library and exposes build artefacts like “activate this environment”.

3. **Provider/system flake** (lives with the hosting provider)  
    This is the NixOS config for the actual server(s). It creates Unix users for each environment and uses deploy-rs to push and activate the per-environment packages produced by the project flake.

4. **Project/environment library flake** (lives in a public repo on gitlab/github)
    This is the hostenv module library. It takes project config and exposes build artefacts, an environment list, and environment details based on that config.

If you already speak NixOS module system, the key idea is: **each environment is an evaluated module tree** that produces a single `activatePackage`, and the machine flake just runs that package as the relevant Unix user.

## 1. Project config: `.hostenv/hostenv.nix`

In each client repo you have a module file, e.g.:

```nix
{ pkgs, config, ... }: {
  # Service-level configuration (Drupal here, could be others).
  services.drupal.enable = true;
  services.drupal.backups.enable = true;
  services.drupal.phpVersion = "8.3";
  # Per-project environment definitions.
  environments.main = {
    enable = true;
    type = "production";
    hosts."example.ca".globalRedirect = "www.example.ca";
  };
  environments."user-testing" = { enable = true; type = "testing"; };
  # etc.
}
```

A few points for an experienced Nix dev:

* `hostenv.nix` is a **normal NixOS-style module**:

  * Takes `{ pkgs, config, ... }`.
  * Declares options like `services.drupal.*` and `environments.*`.

* The **`services.*`** subtree is hostenv’s “application layer”: Drupal, PHP-FPM, backups, cron, etc.
* The **`environments` attrset** is the place you define environments for the project:

  * Keys are usually git branches or tags (e.g. `main`, `user-testing`, `feature/foo`).
  * Values are small pieces of data: type (production, testing, etc.), hostnames, switches like `enable`.

There is no machine-specific stuff here. It is purely “what this project looks like and which environments exist”.

### 2. Project flake: `.hostenv/flake.nix`

This file is boilerplate that gets templated into each project, and it does two jobs:

1. **Evaluate the project’s environments as metadata.**
2. **Provide a package per environment that can be deployed and activated.**

Under the dendritic and flake-parts based layout this repo follows,

## Constraints and security

1. Environment and project configuration should be separated from system configuration where possible.
2. **Parse, don't validate.** Parse external data such as `plan.json` into types
   that can only represent valid states. Check invariants when constructing
   those values so system configuration and other callers can use them directly.
3. Environments are not allowed to bind to numeric ports, only sockets inside the hostenv runtime directory. The workaround for this is if the service is inside a systemd-nspawn container. There a service may bind to a port, that port bound to a Unix socket in the hostenv runtime directory, which is itself bind mounted to the host OS so other services can see the socket and communicate with the service through it.
4. Inter machine communication between services is facilitated by tunneling sockets through SSH connections.

## Documentation and Messages

These rules apply to guides, examples, code comments, error and status messages,
development-shell messages, generated merge requests and package descriptions.

### Writing for the Reader

- Use plain, simple British English. Assume the reader has not seen this
  conversation and knows little about the project's internal architecture.
- Lead with the task and the steps needed to complete it. Explain internal
  details only when they help the reader use the project or resolve a failure.
  Link to further documentation for optional background.
- Give complete, minimal examples with the required inputs and their order,
  where to run commands, what to replace and what result to expect. Explain
  how to find placeholder values, including system names, revisions and paths.
- Describe the development environment by its purpose rather than copying its
  tool inventory into prose. Make sure it provides the tools that the documented
  commands require. Name individual tools when the reader needs to invoke or
  diagnose them.
- Keep related ideas together. Avoid unrelated reassurances, implementation
  commentary and conversational digressions.
- Keep lasting instructions separate from evidence about a particular run.
  Put test results and platform coverage in merge requests, CI results or audit
  records. Do not turn a past test result into a lasting support claim.

### Recovery Instructions and Error Messages

- Represent expected CLI failures with `Either` or a suitable error type.
  Report them at the command boundary and exit with an error status when the
  command cannot continue. Avoid partial functions and exceptions for these
  failures.
- State what failed, identify the affected version, file, field or stage, and
  give a useful next step. Link to the matching recovery section. A label such
  as "invalid" or "unsafe" alone does not explain how to proceed.
- Preserve the underlying command error alongside the project's explanation.
  Avoid suppressing the evidence that the recovery instructions ask the reader
  to inspect. Make fixture, assertion and audit-runner failures actionable too.
- Explain how to distinguish a retryable service failure from a correction that
  needs review. Distinguish changed contents from a failed comparison, and an
  absent remote branch from a failed lookup. Ensure the code makes the same
  distinctions as its messages.
- Explain how to obtain and compare current and proposed state, including
  moved environments and retired accounts. Say which files or settings to
  update after review and which checks to run. Do not suggest accepting a
  hash or bypassing migration or verification checks merely to clear an error.
- Account for partial completion. Say which stages may have finished and which
  later stages did not run. Do not promise that records or remote state are
  unchanged after a failure that can occur after replacement, upload, commit,
  push or cleanup. Explain how to check the actual state before retrying.
- Link to maintained instructions rather than copying long workflows into
  startup messages or generated text. Keep the short message useful on its own.

### Reviewing and Verifying Documentation

- Review each message against all six criteria: plain British English,
  standalone context, a practical next step, necessary detail only, accurate
  and durable claims, and relevant recovery guidance with coherent transitions.
- Check instructions against the implementation. Verify local links and anchors,
  command syntax and examples; run examples where practical. Syntax checks alone
  do not establish that an example works.
- For a complete error-message audit, inventory the message templates and their
  failure paths, exercise them, and retain the commands, exit statuses and
  captured output. Include parameter variants, security checks, test assertions,
  command failures and cleanup failures. Keep focused regression tests for bugs
  found during an audit; keep temporary audit tools with the review evidence
  unless they will be maintained and run regularly.
- Distinguish manual wording review, exercised failures, simulated service
  failures and live-service evidence. State gaps explicitly. Do not call an
  audit exhaustive merely because the messages were read or existing tests
  passed.

## Reviewing deployment health checks

Use the [deployment health check requirements and review criteria](tests/README.md#deployment-health-checks)
when reviewing changes to the verifier or its built-in checks.
