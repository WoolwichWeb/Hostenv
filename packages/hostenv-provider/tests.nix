{ pkgs, documentationEnabled }:
let
  src = ./.;
  providerCliPackage = pkgs.callPackage ./package.nix {
    sourceRoot = src;
    inherit documentationEnabled;
  };
  cliPkg = providerCliPackage.unwrapped;
  ghc =
    ((import ../../lib/haskell-packages.nix pkgs).ghcWithPackages.override {
      installDocumentation = documentationEnabled;
    })
      (p: [
        p.aeson
        p.async
        p.containers
        p.network
        p.process
        p.regex-tdfa
        p.scientific
        p.text
        p.turtle
      ]);
  operations = import ../hostenv-provider-core/test/fixture.nix { inherit pkgs; };
  providerCliDnsObservationCache = pkgs.runCommand "provider-cli-dns-observation-cache" { } ''
    set -euo pipefail
    ${ghc}/bin/runghc -i${../hostenv-provider-core} ${src}/TestDnsObservationCache.hs
    echo ok > "$out"
  '';
  providerCliTlsReadiness = pkgs.runCommand "provider-cli-tls-readiness" { } ''
    set -euo pipefail
    ${ghc}/bin/runghc -i${../hostenv-provider-core} ${src}/TestTlsReadiness.hs
    echo ok > "$out"
  '';
  providerCliDnsTransition = pkgs.runCommand "provider-cli-dns-transition" { } ''
    set -euo pipefail
    ${ghc}/bin/runghc -i${../hostenv-provider-core} ${src}/TestDnsTransition.hs
    echo ok > "$out"
  '';
in
{
  provider-cli-typecheck = cliPkg;
  provider-cli-generations = pkgs.runCommand "provider-cli-generations" {
    nativeBuildInputs = providerCliPackage.runtimeInputs ++ [ pkgs.git pkgs.nix pkgs.python3 ]
      ++ pkgs.lib.optional pkgs.stdenv.hostPlatform.isLinux pkgs.strace;
  } ''
    bash ${src}/test-generations.sh ${cliPkg}/bin/hostenv-provider ${operations}
    echo ok > "$out"
  '';
  provider-cli-project-updates = pkgs.runCommand "provider-cli-project-updates" {
    nativeBuildInputs = providerCliPackage.runtimeInputs ++ [ pkgs.git pkgs.nix ];
  } ''
    bash ${src}/test-project-updates.sh ${cliPkg}/bin/hostenv-provider ${operations}
    echo ok > "$out"
  '';
  provider-cli-signing-targets = pkgs.runCommand "provider-cli-signing-targets" { } ''
    set -euo pipefail
    ${ghc}/bin/runghc -i${../hostenv-provider-core} ${src}/TestSigningTargets.hs
    echo ok > "$out"
  '';
  provider-cli-dns-observation-cache = providerCliDnsObservationCache;
  provider-cli-dns-transition = providerCliDnsTransition;
  provider-cli-tls-readiness = providerCliTlsReadiness;
  provider-cli-dry-run-help = pkgs.runCommand "provider-cli-dry-run-help" { nativeBuildInputs = providerCliPackage.runtimeInputs; } ''
    set -euo pipefail
    for subcmd in plan deploy migrate-tack; do
      help_output="$(${cliPkg}/bin/hostenv-provider "$subcmd" --help)"
      ${pkgs.gnugrep}/bin/grep -q -- "--dry-run" <<<"$help_output"
    done
    echo ok > "$out"
  '';

  provider-cli-environment-deploy = pkgs.runCommand "provider-cli-environment-deploy" { } ''
    set -euo pipefail
    cli=${cliPkg}/bin/hostenv-provider
    mkdir generated fake-bin
    cat > generated/plan.json <<'EOF'
    {
      "hostenvHostname": "hosting.test",
      "nodeRemoteBuild": { "backend-b": true },
      "environments": {
        "acme-test": {
          "hostenv": {
            "userName": "acme-test",
            "runtimeDir": "/run/hostenv/user/acme-test",
            "hostname": "acme-test.hosting.test"
          },
          "uid": 2000,
          "node": "backend-b"
        }
      }
    }
    EOF
    cat > fake-bin/nix <<'EOF'
    #!${pkgs.runtimeShell}
    if [[ -n "$FAIL_EVAL" ]]; then
      echo 'Fixture plan evaluation failed.' >&2
      exit 42
    fi
    printf 'nix %s\n' "$*" >> calls
    EOF
    cat > fake-bin/ssh <<'EOF'
    #!${pkgs.runtimeShell}
    script="$(cat)"
    printf 'ssh %s\n%s\n' "$*" "$script" >> calls
    case "$* $script" in
      *backend-b.hosting.test*"'id' '-u' '--' 'acme-test'"*) printf '2000\n' ;;
      *backend-b.hosting.test*/etc/os-release*) printf 'ID=nixos\n' ;;
      *) echo "Unexpected SSH call in environment deployment: $* $script" >&2; exit 1 ;;
    esac
    EOF
    chmod +x fake-bin/*
    export PATH="$PWD/fake-bin:$PATH"

    preview="$("$cli" deploy --dry-run --environment acme-test)"
    [[ "$preview" == *acme-test*backend-b* ]]
    "$cli" deploy --expected-node backend-b --environment acme-test --dry-run

    expect_failure() {
      local expected="$1" status=0
      shift
      "$cli" "$@" > result 2>&1 || status=$?
      if [[ "$status" != "$expected" || -e calls ]]; then
        echo "Expected '$*' to exit $expected without invoking Nix or SSH. Got $status." >&2
        cat result >&2
        if [[ -e calls ]]; then cat calls >&2; fi
        exit 1
      fi
    }
    expect_failure 1 deploy --node backend-b --environment acme-test
    expect_failure 1 deploy --environment acme-test --node backend-b
    expect_failure 1 deploy --expected-node backend-b
    expect_failure 3 deploy --environment acme-test --expected-node backend-a
    grep -F backend-a result
    grep -F backend-b result
    expect_failure 3 deploy --environment missing

    mv generated/plan.json saved-plan
    printf '{' > generated/plan.json
    expect_failure 1 deploy --dry-run
    grep -F 'generated/plan.json' result
    if grep -E 'CallStack|Uncaught exception|GHC[.]|cli[.]hs' result; then
      echo 'A malformed plan exposed a Haskell diagnostic.' >&2
      exit 1
    fi
    echo '{}' > generated/plan.json
    expect_failure 1 deploy --dry-run
    grep -F hostenvHostname result
    echo '{"_tackLock": {}, "hostenvHostname": "hosting.test"}' > generated/plan.json
    FAIL_EVAL=1 expect_failure 1 deploy --dry-run
    grep -F 'Fixture plan evaluation failed.' result
    grep -F '42' result
    if grep -E 'ProcFailed|CallStack|Uncaught exception' result; then
      echo 'A failed Nix command exposed a Haskell exception.' >&2
      exit 1
    fi
    mv saved-plan generated/plan.json
    expect_failure 1 deploy --dry-run --migration-source broken
    grep -F 'ENV=NODE' result
    expect_failure 1 deploy --dry-run
    grep -F 'state.json' result

    "$cli" deploy --environment acme-test
    grep '^nix run ' calls > deploy-calls
    if [[ "$(cat deploy-calls)" != 'nix run generated/.#deploy-rs -- --checksigs generated/.#"backend-b"."acme-test"' ]]; then
      echo 'Expected deploy-rs to activate only acme-test on backend-b.' >&2
      cat calls >&2
      exit 1
    fi
    echo ok > "$out"
  '';

  provider-cli-cleanup-only-system-targets = pkgs.runCommand "provider-cli-cleanup-only-system-targets" { nativeBuildInputs = providerCliPackage.runtimeInputs; } ''
    set -euo pipefail

    work="$TMPDIR/provider"
    fakeBin="$TMPDIR/bin"
    log="$TMPDIR/nix.log"
    sshLog="$TMPDIR/ssh.log"
    mkdir -p "$work/generated" "$fakeBin"

    cat > "$work/generated/plan.json" <<'EOF'
    {
      "hostenvHostname": "hosting.test",
      "nodes": {
        "old-node": {},
        "new-node": {},
        "retired-node": {}
      },
      "environments": {
        "acme-prod": {
          "hostenv": {
            "userName": "acme-prod",
            "runtimeDir": "/run/hostenv/user/acme-prod",
            "hostname": "acme-prod.hosting.test"
          },
          "uid": 2000,
          "node": "new-node",
          "virtualHosts": {}
        }
      }
    }
    EOF
    printf '{}\n' > "$work/generated/flake.nix"

    cat > "$work/state.json" <<'EOF'
    {
      "acme-prod": {
        "userName": "acme-prod",
        "uid": 2000,
        "virtualHosts": []
      },
      "retired-prod": {
        "userName": "retired-prod",
        "uid": 2001,
        "virtualHosts": []
      },
      "orphan-prod": {
        "userName": "orphan-prod",
        "uid": 2002,
        "virtualHosts": []
      }
    }
    EOF

    cat > "$fakeBin/nix" <<'EOF'
    #!${pkgs.runtimeShell}
    printf '%s\n' "$*" >> "$NIX_LOG"
    if [ "''${FAIL_RETIRED_SYSTEM:-0}" = 1 ] \
      && printf '%s\n' "$*" | grep -Fq '#"retired-node"."system"'; then
      exit 42
    fi
    exit 0
    EOF
    chmod +x "$fakeBin/nix"

    cat > "$fakeBin/ssh" <<'EOF'
    #!${pkgs.runtimeShell}
    set -euo pipefail
    script="$(cat)"
    target="$*"
    if [ -n "''${SSH_LOG:-}" ]; then
      {
        printf 'target=%s\n' "$target"
        printf '%s\n' "$script"
      } >> "$SSH_LOG"
    fi

    if [[ "$target" == *unreachable-node.hosting.test* ]]; then
      case "''${SSH_ONLY_SOURCE:-unreachable}:$script" in
        account:*"'getent' 'passwd'"*) printf 'retired-prod:x:2001:100::/home/retired-prod:/bin/sh\n' ;;
        runtime:*"# HOSTENV_RUNTIME_PROBE"*) printf 'retired-prod\n' ;;
        unreachable:*) echo 'Connection timed out' >&2; exit 255 ;;
        no-getent:*"'getent' 'passwd'"*) echo 'getent: command not found' >&2; exit 127 ;;
        runtime-error:*"# HOSTENV_RUNTIME_PROBE"*) echo 'systemctl failed' >&2; exit 1 ;;
        deferred-uid-conflict:*"'getent' 'passwd'"*) printf 'other-user:x:2000:100::/home/other-user:/bin/sh\n' ;;
        eligible-uid-conflict:*"'getent' 'passwd'"*) printf 'other-user:x:2002:100::/home/other-user:/bin/sh\n' ;;
        deferred-uid-drift:*"'getent' 'passwd'"*) printf 'acme-prod:x:2999:100::/home/acme-prod:/bin/sh\n' ;;
      esac
      if [[ "$script" == *migration-handoffs/* && "$script" == *"sudo cat"* ]]; then
        exit 95
      fi
      exit 0
    fi
    if [[ "$target" == *retired-node.hosting.test* && "''${FAIL_DISCOVERY_SSH:-0}" = 1 ]]; then
      echo 'Permission denied (publickey).' >&2
      exit 255
    fi
    if [[ "$target" == *retired-node.hosting.test* && "''${DISCOVERY_ALPINE:-0}" = 1 ]]; then
      case "$target" in
        */etc/os-release*) printf 'ID=alpine\n'; exit 0 ;;
      esac
      echo 'getent: command not found' >&2
      exit 127
    fi
    if [[ "$target" == *new-node.hosting.test* && "''${HANDOFF_UBUNTU:-0}" = 1 ]]; then
      case "$target" in
        */etc/os-release*) printf 'ID=ubuntu\n'; exit 0 ;;
      esac
      if [[ "$script" == *migration-handoffs/2000* ]]; then
        echo 'sudo: a password is required' >&2
        exit 1
      fi
    fi
    if [[ "$target" == *new-node.hosting.test* && "$script" == *migration-handoffs/2000* && "''${FAIL_HANDOFF_READ:-0}" = 1 ]]; then
      echo 'Could not read the migration handoff' >&2
      exit 94
    fi
    if [[ "$target" == *retired-node.hosting.test* && "$script" == *migration-handoffs/2001* && "''${RETIRED_HANDOFF_STRANDED:-0}" = 1 ]]; then
      printf 'quiesced unreachable-node\n'
      exit 0
    fi
    if [[ "$script" == *migration-handoffs/* && "$script" == *"sudo cat"* ]]; then
      exit 95
    fi

    if printf '%s\n' "$script" | ${pkgs.gnugrep}/bin/grep -Fq "/etc/os-release"; then
      if [[ "$target" == *old-node.hosting.test* && "''${DEFERRED_SOURCE:-0}" = 1 ]]; then
        echo "deployment preflight reached a deferred source" >&2
        exit 1
      fi
      printf 'ID=nixos\n'
      exit 0
    fi

    if [[ "$script" == *hostenv-check-profile* ]]; then
      echo absent
      exit 0
    fi

    if printf '%s\n' "$script" | ${pkgs.gnugrep}/bin/grep -Fq "# HOSTENV_RUNTIME_PROBE"; then
      case "$target" in
        *old-node.hosting.test*)
          if [ "''${ORPHANED_ACME:-0}" = 1 ]; then
            printf 'acme-prod\n'
          fi
          if [ "''${RETIRED_OTHER_SOURCE:-0}" = runtime ]; then
            printf 'retired-prod\n'
          fi
          ;;
        *retired-node.hosting.test*)
          if [ "''${ORPHAN_RUNTIME:-0}" = 1 ]; then
            printf 'orphan-prod\n'
          fi
          ;;
      esac
      exit 0
    fi

    if printf '%s\n' "$script" | ${pkgs.gnugrep}/bin/grep -Fq "'getent' 'passwd'"; then
      case "$target" in
        *old-node.hosting.test*)
          if [ "''${ORPHANED_ACME:-0}" = 1 ] || [ "''${CLEAN_SOURCE:-0}" = 1 ]; then
            :
          elif [ "''${UID_DRIFT:-0}" = 1 ]; then
            printf 'acme-prod:x:2999:100::/home/acme-prod:/bin/sh\n'
          else
            printf 'acme-prod:x:2000:100::/home/acme-prod:/bin/sh\n'
          fi
          if [ "''${RETIRED_OTHER_SOURCE:-0}" = account ]; then
            printf 'retired-prod:x:2001:100::/home/retired-prod:/bin/sh\n'
          fi
          ;;
        *new-node.hosting.test*)
          if [ "''${DEPENDENT_MOVES:-0}" = 1 ]; then
            printf 'orphan-prod:x:2002:100::/home/orphan-prod:/bin/sh\n'
          fi
          ;;
        *retired-node.hosting.test*)
          if [ "''${RETIRED_DESTINATION_EMPTY:-0}" = 0 ]; then
            printf 'retired-prod:x:2001:100::/home/retired-prod:/bin/sh\n'
          fi
          ;;
      esac
      exit 0
    fi

    # Cleanup commands are intentionally not executed by this unit test. Their
    # presence and ordering is exercised through the CLI's SSH boundary.
    exit 0
    EOF
    chmod +x "$fakeBin/ssh"

    (
      cd "$work"

      : > "$log"
      : > "$sshLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$log" SSH_LOG="$sshLog" FAIL_DISCOVERY_SSH=1 \
        ${cliPkg}/bin/hostenv-provider deploy --node retired-node --remote-build > "$TMPDIR/discovery-ssh.out" 2>&1; then
        echo "deployment accepted a failed SSH connection during node discovery"
        exit 1
      fi
      grep -F 'Unix accounts on retired-node' "$TMPDIR/discovery-ssh.out"
      grep -F 'Permission denied (publickey).' "$TMPDIR/discovery-ssh.out"
      grep -F 'over SSH as `deploy`' "$TMPDIR/discovery-ssh.out"
      test ! -s "$log"
      if grep -Fq '/etc/os-release' "$sshLog"; then
        echo "deployment ran preflight after node discovery failed"
        exit 1
      fi

      : > "$log"
      : > "$sshLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$log" SSH_LOG="$sshLog" DISCOVERY_ALPINE=1 \
        ${cliPkg}/bin/hostenv-provider deploy --node retired-node --remote-build > "$TMPDIR/discovery-os.out" 2>&1; then
        echo "deployment accepted a target running Alpine"
        exit 1
      fi
      grep -F 'getent: command not found' "$TMPDIR/discovery-os.out"
      grep -F 'The target machine is not running NixOS' "$TMPDIR/discovery-os.out"
      grep -F 'Install NixOS' "$TMPDIR/discovery-os.out"
      test ! -s "$log"
      if grep -Fq 'Check that you can connect' "$TMPDIR/discovery-os.out"; then
        echo "deployment reported a reachable non-NixOS target as an SSH connection problem"
        exit 1
      fi

      : > "$log"
      : > "$sshLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$log" SSH_LOG="$sshLog" HANDOFF_UBUNTU=1 \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build > "$TMPDIR/handoff-os.out" 2>&1; then
        echo "deployment accepted an Ubuntu target whose recovery file could not be read"
        exit 1
      fi
      grep -F 'The target machine is not running NixOS' "$TMPDIR/handoff-os.out"
      grep -F 'Install NixOS' "$TMPDIR/handoff-os.out"
      grep -F 'sudo: a password is required' "$TMPDIR/handoff-os.out"
      if grep -Fq 'Check SSH and sudo access' "$TMPDIR/handoff-os.out"; then
        echo "deployment gave sudo advice even though the target was running Ubuntu"
        exit 1
      fi
      test ! -s "$log"

      : > "$log"
      PATH="$fakeBin:$PATH" NIX_LOG="$log" \
        ${cliPkg}/bin/hostenv-provider deploy --dry-run

      ${pkgs.gnugrep}/bin/grep -Fq '#"old-node"."system"' "$log"
      ${pkgs.gnugrep}/bin/grep -Fq '#"new-node"."system"' "$log"
      ${pkgs.gnugrep}/bin/grep -Fq '#"retired-node"."system"' "$log"
      ${pkgs.gnugrep}/bin/grep -Fq '#"new-node"."acme-prod"' "$log"
      ! ${pkgs.gnugrep}/bin/grep -Fq '#"old-node"."acme-prod"' "$log"
      test "$(wc -l < "$log")" -eq 4

      : > "$log"
      PATH="$fakeBin:$PATH" NIX_LOG="$log" \
        ${cliPkg}/bin/hostenv-provider deploy --dry-run --node old-node

      ${pkgs.gnugrep}/bin/grep -Fq '#"old-node"."system"' "$log"
      test "$(wc -l < "$log")" -eq 1

      : > "$log"
      PATH="$fakeBin:$PATH" NIX_LOG="$log" \
        ${cliPkg}/bin/hostenv-provider deploy --dry-run --node retired-node

      ${pkgs.gnugrep}/bin/grep -Fq '#"retired-node"."system"' "$log"
      ! ${pkgs.gnugrep}/bin/grep -Fq 'new-node' "$log"
      ! ${pkgs.gnugrep}/bin/grep -Fq 'acme-prod' "$log"
      test "$(wc -l < "$log")" -eq 1

      : > "$log"
      if PATH="$fakeBin:$PATH" NIX_LOG="$log" FAIL_RETIRED_SYSTEM=1 \
        ${cliPkg}/bin/hostenv-provider deploy --dry-run --node retired-node; then
        echo "cleanup-only system deployment failure was reported as success"
        exit 1
      fi

      ${pkgs.gnugrep}/bin/grep -Fq '#"retired-node"."system"' "$log"
      test "$(wc -l < "$log")" -eq 1

      # A Hostenv runtime can outlive its passwd entry. The reserved identity
      # must still be cleaned from linger, user@UID, and /run/user/UID.
      : > "$log"
      : > "$sshLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$log" SSH_LOG="$sshLog" ORPHAN_RUNTIME=1 CLEAN_SOURCE=1 RETIRED_DESTINATION_EMPTY=1 \
        ${cliPkg}/bin/hostenv-provider deploy --node retired-node --remote-build --skip-verification > "$TMPDIR/orphan" 2>&1; then
        echo "A server deployment accepted an outstanding runtime removal."
        exit 1
      fi
      grep -F 'orphan-prod on retired-node' "$TMPDIR/orphan"
      test ! -s "$log"
      if grep -Fq "loginctl disable-linger" "$sshLog"; then
        echo "The refused server deployment stopped the orphaned account."
        exit 1
      fi
      PATH="$fakeBin:$PATH" NIX_LOG="$log" SSH_LOG="$sshLog" ORPHAN_RUNTIME=1 \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification
      ${pkgs.gnugrep}/bin/grep -Fq "/var/lib/systemd/linger/orphan-prod" "$sshLog"
      ${pkgs.gnugrep}/bin/grep -Fq "user@2002.service" "$sshLog"
      ${pkgs.gnugrep}/bin/grep -Fq "/run/user/2002" "$sshLog"

      # Real deploys observe node passwd state, but state.json itself is an
      # input/reservation file and must remain byte-for-byte unchanged.
      cp state.json "$TMPDIR/state-before.json"
      : > "$log"
      : > "$sshLog"
      PATH="$fakeBin:$PATH" NIX_LOG="$log" SSH_LOG="$sshLog" \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification

      ${pkgs.diffutils}/bin/cmp "$TMPDIR/state-before.json" state.json
      ${pkgs.gnugrep}/bin/grep -Fq "loginctl disable-linger 'acme-prod'" "$sshLog"
      ${pkgs.gnugrep}/bin/grep -Fq "user@2000.service" "$sshLog"
      ${pkgs.gnugrep}/bin/grep -Fq "loginctl disable-linger 'retired-prod'" "$sshLog"
      ${pkgs.gnugrep}/bin/grep -Fq "user@2001.service" "$sshLog"
      ${pkgs.gnugrep}/bin/grep -Fq '#"old-node"."system"' "$log"
      ${pkgs.gnugrep}/bin/grep -Fq '#"new-node"."system"' "$log"
      ${pkgs.gnugrep}/bin/grep -Fq '#"retired-node"."system"' "$log"
      ${pkgs.gnugrep}/bin/grep -Fq '#"new-node"."acme-prod"' "$log"

      # Stable Hostenv UIDs are global identity. Drift must abort before any
      # system or environment deployment can make the situation worse.
      : > "$log"
      : > "$sshLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$log" SSH_LOG="$sshLog" UID_DRIFT=1 \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification; then
        echo "UID drift was reported as success"
        exit 1
      fi
      test ! -s "$log"
      ! ${pkgs.gnugrep}/bin/grep -Fq "loginctl disable-linger" "$sshLog"

      # A malformed environment entry must abort before reconciliation can
      # misclassify its live account as retired.
      cp generated/plan.json "$TMPDIR/valid-plan.json"
      ${pkgs.jq}/bin/jq 'del(.environments["acme-prod"].hostenv.hostname)'         generated/plan.json > "$TMPDIR/malformed-plan.json"
      mv "$TMPDIR/malformed-plan.json" generated/plan.json
      : > "$log"
      : > "$sshLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$log" SSH_LOG="$sshLog"         ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification; then
        echo "malformed environment plan was reported as success"
        exit 1
      fi
      test ! -s "$log"
      ! ${pkgs.gnugrep}/bin/grep -Fq "loginctl disable-linger" "$sshLog"
      mv "$TMPDIR/valid-plan.json" generated/plan.json

      cp generated/plan.json "$TMPDIR/valid-plan.json"
      ${pkgs.jq}/bin/jq '.environments["acme-prod"].deploymentVerification = {"enable":"not-a-bool"}' \
        generated/plan.json > "$TMPDIR/malformed-plan.json"
      mv "$TMPDIR/malformed-plan.json" generated/plan.json
      : > "$log"
      : > "$sshLog"
      PATH="$fakeBin:$PATH" NIX_LOG="$log" SSH_LOG="$sshLog" CLEAN_SOURCE=1 RETIRED_DESTINATION_EMPTY=1 \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --node retired-node
      grep -F '#"retired-node"."system"' "$log"
      : > "$log"
      if PATH="$fakeBin:$PATH" NIX_LOG="$log" SSH_LOG="$sshLog" \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --node new-node > "$TMPDIR/malformed-check.out" 2>&1; then
        echo "malformed health check settings on the selected node were accepted"
        exit 1
      fi
      grep -F '$.deploymentVerification.enable' "$TMPDIR/malformed-check.out"
      grep -F 'Correct environments.<name>.deploymentVerification in the project' "$TMPDIR/malformed-check.out"
      test ! -s "$log"
      ! ${pkgs.gnugrep}/bin/grep -Fq "loginctl disable-linger" "$sshLog"
      mv "$TMPDIR/valid-plan.json" generated/plan.json

      cp generated/plan.json "$TMPDIR/valid-plan.json"
      ${pkgs.jq}/bin/jq '.environments["acme-prod"].deploymentVerification.checks = [
        {request: {virtualHost: "www.example.test"}, constraints: [{rule: "stdoutRegexMustMatch", value: "healthy"}]}
      ]' "$TMPDIR/valid-plan.json" > generated/plan.json
      : > "$log"
      PATH="$fakeBin" NIX_LOG="$log" \
        ${cliPkg}/bin/hostenv-provider deploy --dry-run --node new-node > "$TMPDIR/preview-without-grep.out" 2>&1
      if grep -Fq 'a live deployment would defer' "$TMPDIR/preview-without-grep.out"; then
        echo "preview rejected a valid health check without grep on PATH"
        exit 1
      fi
      grep -F -- '--dry-activate' "$log" | grep -F '#"new-node"."acme-prod"'
      ${pkgs.jq}/bin/jq '.environments["acme-prod"].deploymentVerification.checks[0].constraints[0].value = "^errors{,2}$|^oks{,}$"' \
        generated/plan.json > "$TMPDIR/shorthand-plan.json"
      mv "$TMPDIR/shorthand-plan.json" generated/plan.json
      : > "$log"
      PATH="$fakeBin:$PATH" NIX_LOG="$log" \
        ${cliPkg}/bin/hostenv-provider deploy --dry-run --node new-node > "$TMPDIR/shorthand.out" 2> "$TMPDIR/shorthand.err"
      grep -F 'Warning: Health check for acme-prod on new-node' "$TMPDIR/shorthand.err"
      grep -F 'Use {0,2}' "$TMPDIR/shorthand.err"
      grep -F 'Use * to match zero or more repetitions' "$TMPDIR/shorthand.err"
      grep -F 'Text-Regex-TDFA.html' "$TMPDIR/shorthand.err"
      grep -F -- '--dry-activate' "$log" | grep -F '#"new-node"."acme-prod"'
      if grep -Fq 'a live deployment would defer' "$TMPDIR/shorthand.err" || grep -Fq -e '{,2}' -e '{,}' "$TMPDIR/shorthand.out"; then
        echo "the regex warning blocked the preview or appeared on standard output"
        exit 1
      fi
      mv "$TMPDIR/valid-plan.json" generated/plan.json

      cp generated/plan.json "$TMPDIR/valid-plan.json"
      ${pkgs.jq}/bin/jq '
        .nodeRemoteBuild = {"new-node": true, "retired-node": true, "old-node": false}
        | .nodeConnections["unreachable-node"] = {hostname: "unreachable-node.hosting.test", sshOpts: []}
        | .environments["acme-prod"].deploymentVerification.checks = [
          {request: {virtualHost: "www.example.test", followRedirects: true}}
        ]
        | .environments["retired-prod"] = {
            hostenv: {
              userName: "retired-prod",
              runtimeDir: "/run/hostenv/user/retired-prod",
              hostname: "retired-prod.hosting.test"
            },
            uid: 2001,
            node: "retired-node",
            virtualHosts: {}
          }
        | .environments["orphan-prod"] = {
            hostenv: {
              userName: "orphan-prod",
              runtimeDir: "/run/hostenv/user/orphan-prod",
              hostname: "orphan-prod.hosting.test"
            },
            uid: 2002,
            node: "new-node",
            virtualHosts: {}
          }
      ' "$TMPDIR/valid-plan.json" > generated/plan.json
      cat > "$fakeBin/dig" <<'EOF'
    #!${pkgs.runtimeShell}
    printf ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1\n'
    if [[ "$*" == *'retired-prod.hosting.test CNAME'* ]]; then
      if [ "''${RETIRED_DNS_STRANDED:-0}" = 1 ]; then
        printf 'retired-prod.hosting.test. 60 IN CNAME unreachable-node.hosting.test.\n'
      elif [ "''${RETIRED_DESTINATION_EMPTY:-0}" = 0 ]; then
        printf 'retired-prod.hosting.test. 60 IN CNAME retired-node.hosting.test.\n'
      fi
    fi
    EOF
      chmod +x "$fakeBin/dig"
      # retired-prod already has a matching account and CNAME at its
      # destination. A second copy, or a failed probe that could hide one,
      # must prevent activation there. Conflicts for acme-prod are separate.
      for source_state in empty deferred-uid-conflict deferred-uid-drift account unreachable no-getent runtime-error; do
        : > "$log"
        : > "$sshLog"
        if PATH="$fakeBin:$PATH" NIX_LOG="$log" SSH_LOG="$sshLog" DEFERRED_SOURCE=1 \
          SSH_ONLY_SOURCE="$source_state" \
          ${cliPkg}/bin/hostenv-provider deploy --signing-key-file "$TMPDIR/missing.key" \
            --migration-source acme-prod=unreachable-node > "$TMPDIR/old-check-error" 2>&1; then
          echo "a legacy redirect check was accepted"
          exit 1
        fi
        cat "$TMPDIR/old-check-error"
        case "$source_state" in
          empty|deferred-uid-conflict|deferred-uid-drift)
            grep -F '#"retired-node"."retired-prod"' "$log"
            ;;
          account)
            grep -Fi 'migration source unreachable-node for retired-prod' "$TMPDIR/old-check-error"
            test ! -s "$log"
            ;;
          *)
            grep -F 'Could not determine whether retired-prod needs migration' "$TMPDIR/old-check-error"
            test ! -s "$log"
            ;;
        esac
        if grep -Fq -e '#"new-node".' -e '#"old-node"."system"' "$log"; then
          echo "the blocked destination or its source received a live deployment"
          cat "$log"
          exit 1
        fi
        if grep -Fq "loginctl disable-linger 'acme-prod'" "$sshLog"; then
          echo "the deferred move attempted source cleanup"
          cat "$sshLog"
          exit 1
        fi
        grep -F 'nix run .#hostenv-provider -- plan' "$TMPDIR/old-check-error"
      done
      : > "$log"
      PATH="$fakeBin:$PATH" NIX_LOG="$log" SSH_LOG="$sshLog" \
        ${cliPkg}/bin/hostenv-provider deploy --dry-run > "$TMPDIR/old-check-preview" 2>&1
      grep -F -- '--dry-activate' "$log" | grep -F '#"new-node"."acme-prod"'
      grep -F -- '--dry-activate' "$log" | grep -F '#"new-node"."system"'
      grep -F 'nix run .#hostenv-provider -- plan' "$TMPDIR/old-check-preview"

      # A reserved UID conflict on an override host defers the affected
      # environment and leaves other environments eligible.
      cp generated/plan.json "$TMPDIR/before-uid-conflict.json"
      ${pkgs.jq}/bin/jq '
        .nodes["chain-node"] = {}
        | .environments["orphan-prod"].node = "chain-node"
        | del(.nodeConnections["unreachable-node"])
      ' "$TMPDIR/before-uid-conflict.json" > generated/plan.json
      : > "$log"
      : > "$sshLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$log" SSH_LOG="$sshLog" SSH_ONLY_SOURCE=eligible-uid-conflict \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build \
          --migration-source acme-prod=unreachable-node > "$TMPDIR/uid-conflict.out" 2>&1; then
        echo "deployment succeeded despite the reserved UID conflict for orphan-prod"
        exit 1
      fi
      grep -F 'Reserved Hostenv UID conflict on unreachable-node: orphan-prod expects UID 2002, which is owned by other-user' \
        "$TMPDIR/uid-conflict.out"
      grep -F '#"retired-node"."retired-prod"' "$log"
      if grep -Fq '#"chain-node".' "$log"; then
        echo "deployment activated chain-node despite the reserved UID conflict for orphan-prod"
        cat "$log"
        exit 1
      fi
      mv "$TMPDIR/before-uid-conflict.json" generated/plan.json

      # A deferred app's override must not hide the only source of another app.
      # There is no account on the destination and neither DNS nor a handoff
      # identifies the source. A failed probe cannot establish absence.
      for source_state in account runtime unreachable no-getent runtime-error; do
        : > "$log"
        : > "$sshLog"
        if PATH="$fakeBin:$PATH" NIX_LOG="$log" SSH_LOG="$sshLog" \
          RETIRED_DESTINATION_EMPTY=1 SSH_ONLY_SOURCE="$source_state" \
          ${cliPkg}/bin/hostenv-provider deploy --remote-build \
            --migration-source acme-prod=unreachable-node > "$TMPDIR/ssh-only-source.out" 2>&1; then
          echo "deployment treated retired-prod as new with an SSH-only source ($source_state)"
          exit 1
        fi
        case "$source_state" in
          account) grep -Fi 'migration source unreachable-node for retired-prod is reachable but is not in provider.nodeSystems' "$TMPDIR/ssh-only-source.out" ;;
          runtime) grep -F 'Hostenv runtime for retired-prod remains on unreachable-node' "$TMPDIR/ssh-only-source.out" ;;
          *)
            grep -F 'Could not determine whether retired-prod needs migration' "$TMPDIR/ssh-only-source.out"
            case "$source_state" in
              unreachable) grep -F 'Connection timed out' "$TMPDIR/ssh-only-source.out" ;;
              no-getent) grep -F 'getent: command not found' "$TMPDIR/ssh-only-source.out" ;;
              runtime-error) grep -F 'systemctl failed' "$TMPDIR/ssh-only-source.out" ;;
            esac
            ;;
        esac
        grep -F 'unreachable-node.hosting.test' "$sshLog"
        test ! -s "$log"
      done
      : > "$log"
      if PATH="$fakeBin:$PATH" NIX_LOG="$log" SSH_LOG="$sshLog" \
        RETIRED_DESTINATION_EMPTY=1 SSH_ONLY_SOURCE=empty \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build \
          --migration-source acme-prod=unreachable-node > "$TMPDIR/empty-source.out" 2>&1; then
        echo "deployment succeeded despite the deferred application"
        exit 1
      fi
      # The same application can deploy once the remaining source is inspected.
      grep -F '#"retired-node"."retired-prod"' "$log"

      # An override without a configured address uses the default SSH hostname.
      cp generated/plan.json "$TMPDIR/ssh-only-plan.json"
      ${pkgs.jq}/bin/jq 'del(.nodeConnections["unreachable-node"])' \
        "$TMPDIR/ssh-only-plan.json" > generated/plan.json
      : > "$log"
      : > "$sshLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$log" SSH_LOG="$sshLog" \
        RETIRED_DESTINATION_EMPTY=1 SSH_ONLY_SOURCE=account \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build \
          --migration-source acme-prod=unreachable-node > "$TMPDIR/override-only-source.out" 2>&1; then
        echo "deployment treated retired-prod as new even though the override host holds its account"
        exit 1
      fi
      grep -F 'unreachable-node.hosting.test' "$sshLog"
      grep -Fi 'migration source unreachable-node for retired-prod' "$TMPDIR/override-only-source.out"
      test ! -s "$log"
      mv "$TMPDIR/ssh-only-plan.json" generated/plan.json

      # Reachability must not turn ambiguous discovery into a migration from
      # the one node that answered. DNS still points at the SSH-only source.
      for source_state in account unreachable; do
        for other_source in account runtime; do
          : > "$log"
          : > "$sshLog"
          if PATH="$fakeBin:$PATH" NIX_LOG="$log" SSH_LOG="$sshLog" \
            RETIRED_DESTINATION_EMPTY=1 RETIRED_DNS_STRANDED=1 \
            SSH_ONLY_SOURCE="$source_state" RETIRED_OTHER_SOURCE="$other_source" \
            ${cliPkg}/bin/hostenv-provider deploy --remote-build \
              --migration-source acme-prod=unreachable-node > "$TMPDIR/competing-source.out" 2>&1; then
            echo "deployment accepted incomplete source discovery ($source_state, $other_source)"
            exit 1
          fi
          if [ "$source_state" = unreachable ]; then
            grep -F 'Could not determine the migration source for retired-prod' "$TMPDIR/competing-source.out"
            grep -F 'Connection timed out' "$TMPDIR/competing-source.out"
          elif [ "$other_source" = account ]; then
            grep -F 'more than one possible source node: old-node, unreachable-node' "$TMPDIR/competing-source.out"
          else
            grep -Fi 'migration source unreachable-node for retired-prod' "$TMPDIR/competing-source.out"
          fi
          test ! -s "$log"
          if grep -Fq 'loginctl disable-linger' "$sshLog"; then
            echo "deployment attempted source cleanup before establishing the migration source for retired-prod"
            exit 1
          fi
        done
      done

      # Selecting the reachable source explicitly must still leave both the
      # destination and the selected source untouched when another probe fails.
      : > "$log"
      : > "$sshLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$log" SSH_LOG="$sshLog" \
        RETIRED_DESTINATION_EMPTY=1 SSH_ONLY_SOURCE=unreachable RETIRED_OTHER_SOURCE=account \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build \
          --migration-source acme-prod=unreachable-node --migration-source retired-prod=old-node \
          > "$TMPDIR/explicit-source-incomplete.out" 2>&1; then
        echo "deployment accepted an explicit source before completing discovery"
        exit 1
      fi
      grep -F 'Could not determine the migration source for retired-prod' "$TMPDIR/explicit-source-incomplete.out"
      grep -F 'Connection timed out' "$TMPDIR/explicit-source-incomplete.out"
      test ! -s "$log"
      if grep -Fq 'loginctl disable-linger' "$sshLog"; then
        echo "deployment attempted source cleanup before completing discovery"
        exit 1
      fi

      # Invalid health check settings block old-node, which is the source for new-node.
      # New-node in turn holds the source of a move to chain-node.
      ${pkgs.jq}/bin/jq '
        .nodes["chain-node"] = {}
        | .nodeRemoteBuild = {"old-node": true, "retired-node": true, "chain-node": true, "new-node": false}
        | .environments["acme-prod"] |= (del(.deploymentVerification) | .migrations = ["demo-migrate"])
        | .environments["orphan-prod"].node = "chain-node"
        | .environments["override-prod"] = {
            hostenv: {
              userName: "override-prod",
              runtimeDir: "/run/hostenv/user/override-prod",
              hostname: "override-prod.hosting.test"
            },
            uid: 2004,
            node: "new-node",
            virtualHosts: {}
          }
        | .environments["blocked-prod"] = {
            hostenv: {
              userName: "blocked-prod",
              runtimeDir: "/run/hostenv/user/blocked-prod",
              hostname: "blocked-prod.hosting.test"
            },
            uid: 2003,
            node: "old-node",
            virtualHosts: {},
            deploymentVerification: { checks: [
              {request: {virtualHost: "www.example.test", path: "/health check"}}
            ]}
          }
      ' generated/plan.json > "$TMPDIR/dependent-moves.json"
      for invalid_setting in path virtualHost method timeoutSeconds stdoutRegexMustMatch backreference character-class malformed-class character-range repetition status-range status-type status-max; do
        ${pkgs.jq}/bin/jq --arg setting "$invalid_setting" '
          if $setting == "path" then . else
            .environments["blocked-prod"].deploymentVerification.checks[0] |=
              (del(.request.path) |
                if $setting == "method" then .request.method = ""
                elif $setting == "virtualHost" then .request.virtualHost = "www..example.test"
                elif $setting == "timeoutSeconds" then .request.timeoutSeconds = 10000000000000000
                elif $setting == "backreference" then .constraints = [{rule: "stderrRegexMustNotMatch", value: "^(ERROR) \\1$"}]
                elif $setting == "character-class" then .constraints = [{rule: "stderrRegexMustNotMatch", value: "error[[:digti:]]"}]
                elif $setting == "malformed-class" then .constraints = [{rule: "stderrRegexMustNotMatch", value: "error[[:digit]]"}]
                elif $setting == "character-range" then .constraints = [{rule: "stdoutRegexMustMatch", value: "[A-\u04ff]{4}"}]
                elif $setting == "repetition" then .constraints = [{rule: "stdoutRegexMustMatch", value: "(a{100}){100}"}]
                elif $setting == "status-range" then .constraints = [{rule: "minHttpStatus", value: 299}, {rule: "maxHttpStatus", value: 200}]
                elif $setting == "status-type" then .constraints = [{rule: "minHttpStatus", value: "200"}]
                elif $setting == "status-max" then .constraints = [{rule: "maxHttpStatus", value: 99}]
                else .constraints = [{rule: $setting, value: "["}] end)
          end
        ' "$TMPDIR/dependent-moves.json" > generated/plan.json
        : > "$log"
        : > "$sshLog"
        if PATH="$fakeBin:$PATH" NIX_LOG="$log" SSH_LOG="$sshLog" DEPENDENT_MOVES=1 SSH_ONLY_SOURCE=empty \
          ${cliPkg}/bin/hostenv-provider deploy --signing-key-file "$TMPDIR/missing.key" \
            --migration-source override-prod=unreachable-node > "$TMPDIR/dependent-moves.out" 2>&1; then
          echo "deployment succeeded with an invalid health check"
          exit 1
        fi
        cat "$TMPDIR/dependent-moves.out"
        case "$invalid_setting" in
          backreference) grep -F 'Backreferences such as \1 are unsupported' "$TMPDIR/dependent-moves.out" ;;
          character-class) grep -F 'Unknown character class [:digti:]' "$TMPDIR/dependent-moves.out" ;;
          malformed-class) grep -F 'Malformed character class' "$TMPDIR/dependent-moves.out" ;;
          character-range) grep -F 'too large after expanding repetitions or character ranges' "$TMPDIR/dependent-moves.out" ;;
          repetition) grep -F 'too large after expanding repetitions' "$TMPDIR/dependent-moves.out" ;;
          status-*) grep -F 'minHttpStatus' "$TMPDIR/dependent-moves.out" ;;
          *) grep -F "$invalid_setting" "$TMPDIR/dependent-moves.out" ;;
        esac
        grep -F '#"retired-node"."retired-prod"' "$log"
        if grep -Fq -e '#"old-node".' -e '#"new-node".' -e '#"chain-node".' "$log" \
          || grep -Fq -e 'demo-migrate' -e 'loginctl disable-linger' "$sshLog"; then
          echo "deployment changed a deferred node"
          cat "$log" "$sshLog"
          exit 1
        fi
      done

      # DNS or recovery state can still identify the SSH-only node as a
      # source for an eligible move, even when another move is deferred.
      cp "$TMPDIR/dependent-moves.json" generated/plan.json
      for source_evidence in DNS HANDOFF; do
        : > "$log"
        if env PATH="$fakeBin:$PATH" NIX_LOG="$log" SSH_LOG="$sshLog" DEPENDENT_MOVES=1 "RETIRED_''${source_evidence}_STRANDED=1" \
          ${cliPkg}/bin/hostenv-provider deploy --remote-build \
            --migration-source override-prod=unreachable-node > "$TMPDIR/stranded-source.out" 2>&1; then
          echo "deployment accepted an environment whose $source_evidence points at a removed source node"
          exit 1
        fi
        case "$source_evidence" in
          DNS) grep -F 'DNS for retired-prod.hosting.test points to provider node unreachable-node' "$TMPDIR/stranded-source.out" ;;
          HANDOFF) grep -F 'Migration recovery for retired-prod still refers to unreachable-node' "$TMPDIR/stranded-source.out" ;;
        esac
        test ! -s "$log"
      done

      # A source can be known even when its account is missing or an override fails.
      ${pkgs.jq}/bin/jq 'del(.environments["orphan-prod"], .environments["override-prod"], .nodes["chain-node"], .nodeConnections["unreachable-node"])' \
        "$TMPDIR/dependent-moves.json" > generated/plan.json
      for source_selection in automatic override unlisted bad-handoff; do
        orphaned_acme=1
        fail_handoff_read=0
        case "$source_selection" in
          automatic) source_args=() ;;
          override) source_args=(--migration-source acme-prod=old-node) ;;
          unlisted)
            orphaned_acme=0
            source_args=(--migration-source acme-prod=unreachable-node)
            ;;
          bad-handoff)
            orphaned_acme=0
            fail_handoff_read=1
            source_args=()
            ;;
        esac
        : > "$log"
        : > "$sshLog"
        if PATH="$fakeBin:$PATH" NIX_LOG="$log" SSH_LOG="$sshLog" ORPHANED_ACME="$orphaned_acme" \
          FAIL_HANDOFF_READ="$fail_handoff_read" SSH_ONLY_SOURCE=empty \
          ${cliPkg}/bin/hostenv-provider deploy --remote-build "''${source_args[@]}" > "$TMPDIR/orphaned-move.out" 2>&1; then
          echo "deployment succeeded despite the deferred source"
          exit 1
        fi
        case "$source_selection" in
          automatic) grep -F 'the Unix account is missing' "$TMPDIR/orphaned-move.out" ;;
          override) grep -F 'old-node does not contain the Hostenv account acme-prod' "$TMPDIR/orphaned-move.out" ;;
          unlisted) grep -F 'which is missing from provider.nodeSystems' "$TMPDIR/orphaned-move.out" ;;
          bad-handoff) grep -F 'Could not read the migration handoff' "$TMPDIR/orphaned-move.out" ;;
        esac
        grep -F '#"retired-node"."retired-prod"' "$log"
        if grep -Fq -e '#"old-node".' -e '#"new-node".' "$log" \
          || grep -Fq -e 'demo-migrate' -e 'loginctl disable-linger' "$sshLog"; then
          echo "deployment changed a deferred node or started a migration backup"
          cat "$log" "$sshLog"
          exit 1
        fi
      done

      # If the source is eligible, a missing account still blocks the move.
      ${pkgs.jq}/bin/jq 'del(.environments["blocked-prod"])' generated/plan.json > "$TMPDIR/orphaned-move.json"
      mv "$TMPDIR/orphaned-move.json" generated/plan.json
      : > "$log"
      if PATH="$fakeBin:$PATH" NIX_LOG="$log" SSH_LOG="$sshLog" ORPHANED_ACME=1 \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build > "$TMPDIR/orphaned-move-no-deferral.out" 2>&1; then
        echo "deployment accepted a move with a missing source account"
        exit 1
      fi
      grep -F 'the Unix account is missing' "$TMPDIR/orphaned-move-no-deferral.out"
      test ! -s "$log"

      # Once the destination is eligible, an unlisted source must still block its move.
      ${pkgs.jq}/bin/jq 'del(.environments["blocked-prod"])' "$TMPDIR/dependent-moves.json" > generated/plan.json
      : > "$log"
      if PATH="$fakeBin:$PATH" NIX_LOG="$log" SSH_LOG="$sshLog" DEPENDENT_MOVES=1 SSH_ONLY_SOURCE=empty \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build \
          --migration-source override-prod=unreachable-node > "$TMPDIR/unlisted-source.out" 2>&1; then
        echo "deployment accepted an unlisted source override for an eligible move"
        exit 1
      fi
      grep -F 'which is missing from provider.nodeSystems' "$TMPDIR/unlisted-source.out"
      test ! -s "$log"
      mv "$TMPDIR/valid-plan.json" generated/plan.json

      # A source-only deployment can observe that this is a moved environment,
      # but cannot prove the destination participates in the same transaction.
      # It must fail before deploy-rs can remove the source account.
      : > "$log"
      : > "$sshLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$log" SSH_LOG="$sshLog" \
        ${cliPkg}/bin/hostenv-provider deploy --node old-node --remote-build --skip-verification; then
        echo "node-filtered moved-source deployment was reported as success"
        exit 1
      fi
      test ! -s "$log"
      ! ${pkgs.gnugrep}/bin/grep -Fq "loginctl disable-linger" "$sshLog"
      ${pkgs.diffutils}/bin/cmp "$TMPDIR/state-before.json" state.json
    )

    echo ok > "$out"
  '';

  provider-cli-move-finalization-order = pkgs.runCommand "provider-cli-move-finalization-order" { nativeBuildInputs = providerCliPackage.runtimeInputs ++ [ pkgs.git ]; } ''
    set -euo pipefail

    work="$TMPDIR/provider"
    fakeBin="$TMPDIR/bin"
    nixLog="$TMPDIR/nix.log"
    sshLog="$TMPDIR/ssh.log"
    eventLog="$TMPDIR/events.log"
    mkdir -p "$work/generated" "$fakeBin"

    cat > "$work/generated/plan.json" <<'EOF'
    {
      "hostenvHostname": "hosting.test",
      "nodes": {
        "old-node": {},
        "new-node": {
          "services": {
            "nginx": {
              "virtualHosts": {
                "acme-prod.hosting.test": {
                  "enableACME": true,
                  "forceSSL": true
                }
              }
            }
          }
        }
      },
      "environments": {
        "acme-prod": {
          "hostenv": {
            "userName": "acme-prod",
            "runtimeDir": "/run/hostenv/user/acme-prod",
            "hostname": "acme-prod.hosting.test"
          },
          "uid": 2000,
          "node": "new-node",
          "migrations": [ "demo-migrate" ],
          "deploymentVerification": {
            "enable": true,
            "enforce": true,
            "checks": [
              {
                "name": "destination-health",
                "request": {
                  "virtualHost": "acme-prod.example.test",
                  "timeoutSeconds": 1
                },
                "constraints": [
                  {
                    "rule": "stdoutRegexMustMatch",
                    "value": "healthy"
                  }
                ]
              }
            ]
          },
          "virtualHosts": {
            "acme-prod.hosting.test": {
              "enableLetsEncrypt": true,
              "forceSSL": true
            },
            "www.example.test": {
              "enableLetsEncrypt": true,
              "forceSSL": true
            }
          }
        }
      }
    }
    EOF
    printf '{}\n' > "$work/generated/flake.nix"

    cat > "$work/state.json" <<'EOF'
    {
      "acme-prod": {
        "userName": "acme-prod",
        "uid": 2000,
        "virtualHosts": []
      }
    }
    EOF

    cat > "$fakeBin/nix" <<'EOF'
    #!${pkgs.runtimeShell}
    set -euo pipefail
    printf '%s\n' "$*" >> "$NIX_LOG"
    printf 'NIX %s\n' "$*" >> "$EVENT_LOG"

    if [[ "''${RETIRE_PROVIDER_SOURCE:-0}" == 1 && "$*" == *'#"old-node"."system"'* ]]; then
      touch "$SOURCE_STATE_DIR/provider-retired"
    fi
    if [ "''${FAIL_DEST_ENV:-0}" = 1 ] \
      && printf '%s\n' "$*" | ${pkgs.gnugrep}/bin/grep -Fq '#"new-node"."acme-prod"'; then
      exit 41
    fi

    if [ "''${FAIL_SOURCE_SYSTEM:-0}" = 1 ] \
      && printf '%s\n' "$*" | ${pkgs.gnugrep}/bin/grep -Fq '#"old-node"."system"'; then
      exit 42
    fi

    if [ "''${FAIL_DEST_SYSTEM:-0}" = 1 ] \
      && printf '%s\n' "$*" | ${pkgs.gnugrep}/bin/grep -Fq 'generated/.#"new-node"."system"'; then
      exit 48
    fi

    exit 0
    EOF
    chmod +x "$fakeBin/nix"

    cat > "$fakeBin/ssh" <<'EOF'
    #!${pkgs.runtimeShell}
    set -euo pipefail
    script="$(cat)"
    target="$*"

    if [[ "$target" == *--check-handoff-owner* ]]; then
      [[ "$target" == *new-node.hosting.test* && "$target" == *StrictHostKeyChecking=yes* && "$script" == "$(printf '%064d' 1)" ]]
      printf 'PROVIDER_HANDOFF_OWNER_CHECK\n' >> "$EVENT_LOG"
      if [[ "''${HANDOFF_NOT_OWNED:-0}" == 1 ]]; then
        echo 'Destination queue is still paused.' >&2
        exit 43
      fi
      printf 'acme-prod.hosting.test\n'
      exit 0
    fi
    if [[ "$target" == *hostenv-prepare-handoff* ]]; then
      [[ "$target" == *new-node.hosting.test* && "$target" == *StrictHostKeyChecking=yes* ]]
      reservation="''${script%%$'\n'*}"
      ticket="''${script#*$'\n'}"
      printf '%s\n' "$reservation" | grep -q '"tokenHash"'
      if [[ "$reservation" == *'"token":'* ]]; then
        echo "The public handoff reservation contains the private ticket credential." >&2
        exit 1
      fi
      printf '%s\n' "$ticket" | grep -q '"token":'
      printf 'PROVIDER_HANDOFF_TICKET acme-prod\n' >> "$EVENT_LOG"
      [ "''${FAIL_PROVIDER_HANDOFF_TICKET:-0}" != 1 ]
      exit $?
    fi

    printf 'target=%s\n%s\n' "$target" "$script" >> "$SSH_LOG"

    if printf '%s\n' "$script" | ${pkgs.gnugrep}/bin/grep -Fq "/etc/os-release"; then
      printf 'ID=nixos\n'
      exit 0
    fi

    if [[ "$script" == *hostenv-check-profile* ]]; then
      echo absent
      exit 0
    fi

    if printf '%s\n' "$script" | ${pkgs.gnugrep}/bin/grep -Fq "# HOSTENV_RUNTIME_PROBE"; then
      case "$target" in
        *old-node.hosting.test*)
          if [ "''${ORPHAN_SOURCE:-0}" = 1 ]; then
            printf 'acme-prod\n'
          fi
          ;;
      esac
      exit 0
    fi

    if printf '%s\n' "$script" | ${pkgs.gnugrep}/bin/grep -Fq "# HOSTENV_USER_MANAGER_PROBE"; then
      case "$script" in
        *acme-stage*) probe_user="acme-stage" ;;
        *) probe_user="acme-prod" ;;
      esac
      if [ -f "$SOURCE_STATE_DIR/$probe_user-quiesced" ]; then
        printf 'quiesced\n'
      else
        printf 'active\n'
      fi
      exit 0
    fi

    if printf '%s\n' "$script" | ${pkgs.gnugrep}/bin/grep -Fq "/var/lib/hostenv/provider/migration-handoffs/"; then
      case "$script" in
        *"/migration-handoffs/2001"*) handoff_user="acme-stage" ;;
        *) handoff_user="acme-prod" ;;
      esac
      case "$target" in
        *new-node.hosting.test*) handoff_file="$HANDOFF_DIR/new-node-$handoff_user" ;;
        *old-node.hosting.test*) handoff_file="$HANDOFF_DIR/old-node-$handoff_user" ;;
        *) handoff_file="$HANDOFF_DIR/unknown-$handoff_user" ;;
      esac
      if printf '%s\n' "$script" | ${pkgs.gnugrep}/bin/grep -Fq "sudo cat"; then
        sudo() {
          if [ "$1" = -n ]; then shift; fi
          "$@"
        }
        # Run the probe on the fixture and simulate a blank line from SSH startup.
        script="''${script/\/var\/lib\/hostenv\/provider\/migration-handoffs\/[0-9][0-9][0-9][0-9]/$handoff_file}"
        printf '\n'
        source /dev/stdin <<< "$script"
      elif printf '%s\n' "$script" | ${pkgs.gnugrep}/bin/grep -Fq "sudo tee"; then
        case "$script" in
          *"accepted old-node"*) handoff_phase="accepted" ;;
          *"quiesced old-node"*) handoff_phase="quiesced" ;;
          *) echo "unexpected handoff payload" >&2; exit 44 ;;
        esac
        if [ "$handoff_phase" = quiesced ] && [ "''${FAIL_QUIESCED_MARKER:-0}" = 1 ]; then
          printf 'HANDOFF_QUIESCED_WRITE_FAIL %s\n' "$handoff_user" >> "$EVENT_LOG"
          exit 45
        fi
        printf '%s old-node\n' "$handoff_phase" > "$handoff_file"
        case "$handoff_phase" in
          accepted) printf 'HANDOFF_ACCEPTED %s\n' "$handoff_user" >> "$EVENT_LOG" ;;
          quiesced) printf 'HANDOFF_QUIESCED %s\n' "$handoff_user" >> "$EVENT_LOG" ;;
        esac
      elif printf '%s\n' "$script" | ${pkgs.gnugrep}/bin/grep -Fq "sudo rm -f"; then
        if [ "''${FAIL_DEST_HANDOFF_CLEAR:-0}" = 1 ] \
          && printf '%s\n' "$target" | ${pkgs.gnugrep}/bin/grep -Fq 'new-node.hosting.test'; then
          printf 'HANDOFF_CLEAR_FAIL %s\n' "$handoff_user" >> "$EVENT_LOG"
          exit 47
        fi
        rm -f "$handoff_file"
        printf 'HANDOFF_CLEARED %s\n' "$handoff_user" >> "$EVENT_LOG"
      fi
      exit 0
    fi

    if printf '%s\n' "$script" | ${pkgs.gnugrep}/bin/grep -Fq "'getent' 'passwd'"; then
      case "$target" in
        *new-node.hosting.test*)
          if [[ -f "$HANDOFF_DIR/new-node-acme-prod" && "''${MISSING_DESTINATION:-0}" != 1 ]]; then
            printf 'acme-prod:x:2000:100::/home/acme-prod:/bin/sh\n'
          fi
          if [[ -f "$HANDOFF_DIR/new-node-acme-stage" ]]; then
            printf 'acme-stage:x:2001:100::/home/acme-stage:/bin/sh\n'
          fi
          ;;
        *old-node.hosting.test*)
          if [ "''${ORPHAN_SOURCE:-0}" != 1 ] && [ "''${SOURCE_REMOVED:-0}" != 1 ] && [ ! -f "$SOURCE_STATE_DIR/provider-retired" ]; then
            printf 'acme-prod:x:2000:100::/home/acme-prod:/bin/sh\n'
            if [ "''${MULTI_MOVE:-0}" = 1 ]; then
              printf 'acme-stage:x:2001:100::/home/acme-stage:/bin/sh\n'
            fi
          fi
          ;;
      esac
      exit 0
    fi

    if printf '%s\n' "$script" | ${pkgs.gnugrep}/bin/grep -Fq "systemctl --user show -p LoadState"; then
      printf 'LoadState=loaded\n'
      exit 0
    fi

    if printf '%s\n' "$script" | ${pkgs.gnugrep}/bin/grep -Fq "snapshots --latest 1"; then
      printf '[{"id":"0123456789abcdef"}]\n'
      exit 0
    fi

    if [[ "$script" == *hostenv-check-restore* ]]; then
      [[ "$target" == *new-node.hosting.test* && "$script" == *"/restored/demo"* ]]
      printf 'RESTORE_CHECKED\n' >> "$EVENT_LOG"
      printf '0123456789abcdef\n'
      exit 0
    fi

    if printf '%s\n' "$script" | ${pkgs.gnugrep}/bin/grep -Fq "loginctl disable-linger"; then
      case "$script" in
        *acme-stage*) cleanup_user="acme-stage" ;;
        *) cleanup_user="acme-prod" ;;
      esac
      if [ "''${SYSTEMCTL_QUERY_FAIL:-0}" = 1 ]; then
        printf 'CLEANUP_QUERY_FAIL %s\n' "$cleanup_user" >> "$EVENT_LOG"
        exit 5
      fi
      if [ "''${FAIL_CLEANUP_AFTER_QUIESCE:-0}" = 1 ]; then
        touch "$SOURCE_STATE_DIR/$cleanup_user-quiesced"
        printf 'CLEANUP_QUIESCED_FAIL %s\n' "$cleanup_user" >> "$EVENT_LOG"
        exit 43
      fi
      if [ "''${FAIL_CLEANUP:-0}" = 1 ] || { [ "$cleanup_user" = "acme-stage" ] && [ "''${FAIL_CLEANUP_STAGE:-0}" = 1 ]; }; then
        printf 'CLEANUP_FAIL %s\n' "$cleanup_user" >> "$EVENT_LOG"
        exit 43
      fi
      touch "$SOURCE_STATE_DIR/$cleanup_user-quiesced"
      printf 'CLEANUP %s\n' "$cleanup_user" >> "$EVENT_LOG"
      exit 0
    fi

    if printf '%s\n' "$script" | ${pkgs.gnugrep}/bin/grep -Fq "loginctl enable-linger"; then
      printf 'ROLLBACK acme-prod\n' >> "$EVENT_LOG"
      exit 0
    fi

    exit 0
    EOF
    chmod +x "$fakeBin/ssh"

    cat > "$fakeBin/dig" <<'EOF'
    #!${pkgs.runtimeShell}
    set -euo pipefail
    args=" $* "

    # External vanity domains may resolve through Cloudflare and must never
    # enter the direct-origin DNS convergence checks, including on migration.
    case "$args" in
      *"www.example.test"*)
        printf 'UNEXPECTED_VANITY_DNS\n' >> "$EVENT_LOG"
        printf 'unexpected vanity-domain DNS lookup: %s\n' "$args" >&2
        exit 88
        ;;
    esac

    if [ "''${DNS_NS_FAIL:-0}" = 1 ]       && printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq ' NS '; then
      printf ';; ->>HEADER<<- opcode: QUERY, status: SERVFAIL, id: 1\n'
      exit 0
    fi

    if [ "''${DNS_OBSERVATION_FAIL:-0}" = 1 ]       && printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq '@ns1.hosting.test'       && printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq ' CNAME '       && printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq 'acme-prod.hosting.test'       && { [ -z "''${DNS_STATE_DIR:-}" ] || [ ! -f "$DNS_STATE_DIR/acme-prod-new" ]; }; then
      printf ';; ->>HEADER<<- opcode: QUERY, status: SERVFAIL, id: 1\n'
      exit 0
    fi

    printf ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1\n'

    if printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq ' hosting.test NS '; then
      if [ "''${DNS_SPLIT_AUTH:-0}" = 1 ] || [ "''${DNS_SPLIT_ADDR:-0}" = 1 ]; then
        printf 'hosting.test. 60 IN NS ns1.hosting.test.\nhosting.test. 60 IN NS ns2.hosting.test.\n'
      else
        printf 'hosting.test. 60 IN NS ns1.hosting.test.\n'
      fi
      exit 0
    fi

    if [ "''${DNS_SPLIT_AUTH:-0}" = 1 ]; then
      if printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq ' CNAME ' \
        && printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq 'acme-prod.hosting.test'; then
        if printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq '@ns1.hosting.test'; then
          printf 'acme-prod.hosting.test. 60 IN CNAME old-node.hosting.test.\n'
        else
          printf 'acme-prod.hosting.test. 60 IN CNAME new-node.hosting.test.\n'
        fi
        exit 0
      fi
    fi

    if [ "''${DNS_SPLIT_ADDR:-0}" = 1 ]; then
      if printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq ' CNAME ' \
        && printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq 'acme-prod.hosting.test'; then
        exit 0
      fi
      if printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq ' A ' \
        && printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq 'new-node.hosting.test'; then
        printf 'new-node.hosting.test. 60 IN A 192.0.2.20\n'
        exit 0
      fi
      if printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq ' A ' \
        && printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq 'acme-prod.hosting.test'; then
        if printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq '@ns1.hosting.test'; then
          printf 'acme-prod.hosting.test. 60 IN A 192.0.2.10\n'
        else
          printf 'acme-prod.hosting.test. 60 IN A 192.0.2.20\n'
        fi
        exit 0
      fi
      if printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq ' AAAA '; then
        exit 0
      fi
    fi

    if printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq ' CNAME ' \
      && { printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq 'acme-prod.hosting.test' \
        || printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq 'acme-stage.hosting.test'; }; then
      case "$args" in
        *acme-stage.hosting.test*) dns_user="acme-stage" ;;
        *) dns_user="acme-prod" ;;
      esac
      if [ "''${DNS_OLD:-0}" = 1 ]; then
        printf '%s.hosting.test. 60 IN CNAME old-node.hosting.test.\n' "$dns_user"
        printf 'DNS_OLD %s\n' "$dns_user" >> "$EVENT_LOG"
      elif [ "''${DNS_AUTOMATIC:-0}" = 1 ] && [ ! -f "$DNS_STATE_DIR/$dns_user-new" ]; then
        printf '%s.hosting.test. 60 IN CNAME old-node.hosting.test.\n' "$dns_user"
        printf 'DNS_OLD %s\n' "$dns_user" >> "$EVENT_LOG"
      else
        printf '%s.hosting.test. 60 IN CNAME new-node.hosting.test.\n' "$dns_user"
        printf 'DNS_NEW %s\n' "$dns_user" >> "$EVENT_LOG"
      fi
    fi
    EOF
    chmod +x "$fakeBin/dig"

    cat > "$fakeBin/curl" <<'EOF'
    #!${pkgs.runtimeShell}
    set -euo pipefail
    args=" $* "
    if printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq 'api.cloudflare.com'; then
      case "$args" in
        *"/zones/zone/dns_records?per_page=1000&name="*)
          printf '{"success":true,"result":[{"id":"old-record","type":"CNAME","name":"acme-prod.hosting.test","content":"old-node.hosting.test","proxied":false}]}\n'
          ;;
        *"-X PUT "*"dns_records/old-record"*)
          touch "$DNS_STATE_DIR/acme-prod-new"
          printf 'DNS_UPSERT acme-prod\n' >> "$EVENT_LOG"
          printf '{"success":true,"errors":[]}\n'
          ;;
        *"/zones/zone"*)
          printf '{"success":true,"result":{"name":"hosting.test"}}\n'
          ;;
        *)
          echo "unexpected Cloudflare curl invocation: $args" >&2
          exit 46
          ;;
      esac
      exit 0
    fi

    if printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq -- '--head' \
      && printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq 'https://acme-prod.hosting.test/'; then
      printf 'HTTPS_READY acme-prod\n' >> "$EVENT_LOG"
      exit 0
    fi

    if printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq -- '--head' \
      && printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq 'https://www.example.test/'; then
      printf 'HTTPS_READY_VANITY acme-prod\n' >> "$EVENT_LOG"
      exit 0
    fi

    if [ "''${VERIFY_FAIL:-0}" = 1 ]; then
      printf 'VERIFY_FAILED %s\n' "$args" >> "$EVENT_LOG"
      printf '%s' broken
    else
      printf 'VERIFY_PASSED %s\n' "$args" >> "$EVENT_LOG"
      # A 64 KiB health page exercises pipe draining in the compiled CLI.
      printf '%65529s%s' "" healthy
    fi
    printf '\n__HOSTENV_PROVIDER_HTTP_STATUS__:200\n'
    EOF
    chmod +x "$fakeBin/curl"

    (
      cd "$work"
      export HANDOFF_DIR="$TMPDIR/handoff"
      export SOURCE_STATE_DIR="$TMPDIR/source-state"
      export DNS_STATE_DIR="$TMPDIR/dns-state"
      mkdir -p "$HANDOFF_DIR" "$SOURCE_STATE_DIR" "$DNS_STATE_DIR"
      cp state.json "$TMPDIR/state-before.json"
      cp generated/plan.json "$TMPDIR/canonical-plan.json"

      forbidEvent() {
        if grep "$1" "$2" "$3" >&2; then
          echo "$4 See $3 at test line $BASH_LINENO." >&2
          exit 1
        else
          test "$?" = 1 || exit 1
        fi
      }

      handoff_file="$HANDOFF_DIR/new-node-acme-prod"
      for bad_handoff in directory malformed whitespace; do
        case "$bad_handoff" in
          directory) mkdir "$handoff_file" ;;
          malformed) printf '%s\n' 'unexpected recovery file contents' > "$handoff_file" ;;
          whitespace) printf ' \n' > "$handoff_file" ;;
        esac
        : > "$nixLog"
        : > "$sshLog"
        : > "$eventLog"
        if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" \
          ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification > "$TMPDIR/bad-handoff.out" 2>&1; then
          echo "deployment accepted unreadable migration recovery state"
          exit 1
        fi
        grep -F 'Could not read migration recovery state for acme-prod on new-node' "$TMPDIR/bad-handoff.out"
        grep -F 'Keep both nodes in provider.nodeSystems' "$TMPDIR/bad-handoff.out"
        case "$bad_handoff" in
          directory)
            grep -F 'not a regular file' "$TMPDIR/bad-handoff.out"
            rmdir "$handoff_file"
            ;;
          malformed)
            grep -F 'Invalid migration recovery file' "$TMPDIR/bad-handoff.out"
            rm "$handoff_file"
            ;;
          whitespace)
            grep -F 'The file contains only whitespace' "$TMPDIR/bad-handoff.out"
            rm "$handoff_file"
            ;;
        esac
        test ! -s "$nixLog"
        test ! -s "$eventLog"
      done

      # Pointing --migration-source at the destination must not suppress a
      # real observed source. --skip-migrations is the explicit no-migrate path.
      : > "$nixLog"
      : > "$sshLog"
      : > "$eventLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog"         ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification           --migration-source acme-prod=new-node; then
        echo "destination migration-source override suppressed an observed source"
        exit 1
      fi
      test ! -s "$nixLog"
      forbidEvent -F 'CLEANUP acme-prod' "$eventLog" "Unexpected CLEANUP acme-prod during move recovery."

      # A destination-only filtered deploy must not activate the destination
      # while silently leaving its discovered migration source live.
      : > "$nixLog"
      : > "$sshLog"
      : > "$eventLog"
      moveStatus=0
      PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" \
        ${cliPkg}/bin/hostenv-provider deploy --node new-node --remote-build --skip-verification \
        > "$TMPDIR/filtered-move.out" 2>&1 || moveStatus=$?
      if [[ $moveStatus != 3 ]]; then
        cat "$TMPDIR/filtered-move.out"
        echo "destination-only filtered migration should request an unfiltered deploy with exit status 3, got $moveStatus"
        exit 1
      fi
      grep -F 'run an unfiltered deploy' "$TMPDIR/filtered-move.out"
      test ! -s "$nixLog"
      forbidEvent -F 'snapshots --latest 1' "$sshLog" "Unexpected snapshots --latest 1 during move recovery."
      forbidEvent -F 'CLEANUP acme-prod' "$eventLog" "Unexpected CLEANUP acme-prod during move recovery."

      # The same guard applies to a move with no backup hooks. Moving between
      # nodes is a lifecycle transaction even when there is no data snapshot.
      ${pkgs.jq}/bin/jq '.environments["acme-prod"].migrations = []' generated/plan.json > "$TMPDIR/no-backup-plan.json"
      mv "$TMPDIR/no-backup-plan.json" generated/plan.json
      : > "$nixLog"
      : > "$sshLog"
      : > "$eventLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" \
        ${cliPkg}/bin/hostenv-provider deploy --node new-node --remote-build --skip-verification; then
        echo "destination-only filtered move without backup hooks was reported as success"
        exit 1
      fi
      test ! -s "$nixLog"
      forbidEvent -F 'CLEANUP acme-prod' "$eventLog" "Unexpected CLEANUP acme-prod during move recovery."
      cp "$TMPDIR/canonical-plan.json" generated/plan.json

      : > "$nixLog"
      : > "$sshLog"
      : > "$eventLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" FAIL_DEST_ENV=1 \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification; then
        echo "destination environment failure was reported as success"
        exit 1
      fi

      ${pkgs.gnugrep}/bin/grep -Fq '#"new-node"."system"' "$nixLog"
      ${pkgs.gnugrep}/bin/grep -Fq '#"new-node"."acme-prod"' "$nixLog"
      forbidEvent -F '#"old-node"."system"' "$nixLog" "Unexpected #old-node.system during move recovery."
      forbidEvent -F 'CLEANUP acme-prod' "$eventLog" "Unexpected CLEANUP acme-prod during move recovery."
      ${pkgs.diffutils}/bin/cmp "$TMPDIR/state-before.json" state.json

      # Activation alone is not enough to retire the source when verification
      # is enforced. A failed destination health check must leave the source
      # account and source system untouched.
      : > "$nixLog"
      : > "$sshLog"
      : > "$eventLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" VERIFY_FAIL=1 \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build > "$TMPDIR/verification-failure.out" 2>&1; then
        cat "$TMPDIR/verification-failure.out"
        echo "enforced destination verification failure was reported as success"
        exit 1
      fi
      cat "$TMPDIR/verification-failure.out"
      ${pkgs.gnugrep}/bin/grep -Fq 'Environment activation succeeded for acme-prod on new-node' "$TMPDIR/verification-failure.out"
      ${pkgs.gnugrep}/bin/grep -Fq 'Deployment verification failed for: acme-prod' "$TMPDIR/verification-failure.out"
      if ${pkgs.gnugrep}/bin/grep -Fq 'Environment deployment succeeded for acme-prod' "$TMPDIR/verification-failure.out"; then
        echo "Destination deployment was reported as complete after verification failed"
        exit 1
      fi
      ${pkgs.gnugrep}/bin/grep -Fq '#"new-node"."acme-prod"' "$nixLog"
      forbidEvent -F '#"old-node"."system"' "$nixLog" "Unexpected #old-node.system during move recovery."
      forbidEvent -F 'CLEANUP acme-prod' "$eventLog" "Unexpected CLEANUP acme-prod during move recovery."
      ${pkgs.diffutils}/bin/cmp "$TMPDIR/state-before.json" state.json

      : > "$nixLog"
      : > "$sshLog"
      : > "$eventLog"
      PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification --skip-migrations acme-prod

      ${pkgs.gnugrep}/bin/grep -Fq '#"new-node"."system"' "$nixLog"
      ${pkgs.gnugrep}/bin/grep -Fq '#"new-node"."acme-prod"' "$nixLog"
      forbidEvent -F '#"old-node"."system"' "$nixLog" "Unexpected #old-node.system during move recovery."
      forbidEvent -F 'CLEANUP acme-prod' "$eventLog" "Unexpected CLEANUP acme-prod during move recovery."

      : > "$sshLog"
      : > "$eventLog"
      : > "$nixLog"
      result=0
      PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification --cancelled-handoff acme-prod=old-node \
        >cancelled.out 2>&1 || result=$?
      if [[ "$result" != 4 ]] || ! grep -Fq 'Skipped old-node' cancelled.out; then
        cat cancelled.out >&2
        echo "Expected a cancelled move to defer old-node with exit status 4, got $result." >&2
        exit 1
      fi
      forbidEvent -F '#"old-node"."system"' "$nixLog" "Recovery deployed the cancelled destination."
      grep -Fq '#"new-node"."acme-prod"' "$nixLog"
      forbidEvent -F 'snapshots --latest 1' "$sshLog" "Recovery looked for backups on the cancelled destination."
      forbidEvent -E 'HANDOFF_ACCEPTED|CLEANUP' "$eventLog" "A cancelled copy was used for migration or removed during recovery."

      # Provision a provider service destination without the ordinary migration
      # or DNS phase. The system creates the account before SSH writes the ticket.
      git init -q -b main
      git add generated/plan.json state.json
      git -c user.name=Fixture -c user.email=fixture@example.test commit -qm 'Review provider service move.'
      reviewed=$(git rev-parse HEAD)
      ticket="$TMPDIR/provider-handoff-ticket.json"
      (umask 077; printf '{"handoff":"%048d","revision":"%s","profile":"acme-prod","source":"old-node","destination":"new-node","token":"%064d","tokenHash":"%064d","ownershipHash":"%064d"}\n' 1 "$reviewed" 1 2 3 > "$ticket")
      : > "$nixLog"
      : > "$eventLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification --prepare-provider-handoff "$ticket"; then
        echo "Preparing the provider service move accepted --skip-verification."
        exit 1
      fi
      test ! -s "$nixLog"
      cat > "$fakeBin/git" <<'EOF'
    #!${pkgs.runtimeShell}
    if [[ $1 == diff ]]; then
      echo 'Fixture cannot read the Git index.' >&2
      exit 128
    fi
    exec ${pkgs.git}/bin/git "$@"
    EOF
      chmod +x "$fakeBin/git"
      if PATH="$fakeBin:$PATH" ${cliPkg}/bin/hostenv-provider cutover-provider-handoff --ticket "$ticket" >git-error 2>&1; then
        echo "Cutover continued after Git could not compare the checkout."
        exit 1
      fi
      grep -Fq 'Fixture cannot read the Git index.' git-error || { cat git-error; exit 1; }
      rm "$fakeBin/git"
      if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" FAIL_PROVIDER_HANDOFF_TICKET=1 \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --prepare-provider-handoff "$ticket"; then
        echo "The destination activation continued after SSH failed to write the handoff ticket."
        exit 1
      fi
      forbidEvent -F '#"new-node"."acme-prod"' "$nixLog" "Hostenv activated the destination after ticket installation failed."
      : > "$nixLog"
      : > "$eventLog"
      PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --prepare-provider-handoff "$ticket"
      awk '
        /NIX .*#"new-node"."system"/ { sysOrder = NR }
        /PROVIDER_HANDOFF_TICKET acme-prod/ { ticketOrder = NR }
        /NIX .*#"new-node"."acme-prod"/ { profileOrder = NR }
        END { exit !(sysOrder && sysOrder < ticketOrder && ticketOrder < profileOrder) }
      ' "$eventLog"
      forbidEvent -E 'old-node.*system|CLEANUP|DNS_UPSERT|HTTPS_READY' "$eventLog" "Destination preparation changed the source or started cutover."

      : > "$eventLog"
      : > "$nixLog"
      rm -f "$DNS_STATE_DIR/acme-prod-new"
      if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" \
        DNS_AUTOMATIC=1 HANDOFF_NOT_OWNED=1 \
        ${cliPkg}/bin/hostenv-provider cutover-provider-handoff --ticket "$ticket" --cf-token fixture --cf-zone zone; then
        echo "DNS cutover accepted a destination without queue ownership."
        exit 1
      fi
      forbidEvent -E 'DNS_UPSERT' "$eventLog" "Hostenv changed DNS before confirming ownership."
      grep -q PROVIDER_HANDOFF_OWNER_CHECK "$eventLog"
      : > "$eventLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" \
        DNS_AUTOMATIC=1 VERIFY_FAIL=1 \
        ${cliPkg}/bin/hostenv-provider cutover-provider-handoff --ticket "$ticket" --cf-token fixture --cf-zone zone; then
        echo "DNS cutover continued after an enforced destination health check failed."
        exit 1
      fi
      grep -Eq 'VERIFY_FAILED .*new-node\.hosting\.test' "$eventLog"
      forbidEvent -E 'DNS_UPSERT|HTTPS_READY|CLEANUP' "$eventLog" "Hostenv continued cutover after the health check failed."
      test ! -e "$DNS_STATE_DIR/acme-prod-new"

      : > "$eventLog"
      PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" DNS_AUTOMATIC=1 \
        ${cliPkg}/bin/hostenv-provider cutover-provider-handoff --ticket "$ticket" --cf-token fixture --cf-zone zone
      awk '
        /PROVIDER_HANDOFF_OWNER_CHECK/ { if (!first) first = NR; last = NR }
        /VERIFY_PASSED .*new-node\.hosting\.test/ { verify = NR }
        /DNS_UPSERT acme-prod/ { dns = NR }
        /HTTPS_READY acme-prod/ { https = NR }
        END { exit !(first && first < verify && verify < dns && dns < https && https < last) }
      ' "$eventLog"
      test ! -s "$nixLog"
      forbidEvent -E 'CLEANUP' "$eventLog" "Hostenv removed the old account during DNS cutover."

      : > "$eventLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" DNS_OLD=1 \
        ${cliPkg}/bin/hostenv-provider cutover-provider-handoff --ticket "$ticket" --cf-token fixture --cf-zone zone --verify-only; then
        echo "The resumed drain accepted DNS pointing back to the old server." >&2
        exit 1
      fi
      grep -Fq 'DNS_OLD acme-prod' "$eventLog" || { echo "The resumed drain did not check DNS." >&2; exit 1; }
      forbidEvent -F 'DNS_UPSERT' "$eventLog" "The resumed drain overwrote the DNS rollback."
      PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" \
        ${cliPkg}/bin/hostenv-provider cutover-provider-handoff --ticket "$ticket" --cf-token fixture --cf-zone zone --verify-only

      : > "$eventLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" RETIRE_PROVIDER_SOURCE=1 VERIFY_FAIL=1 \
        ${cliPkg}/bin/hostenv-provider retire-provider-source "$reviewed" acme-prod old-node new-node --remote-build --webhook-host acme-prod.hosting.test; then
        echo "The old provider service account was retired despite an enforced health check failure."
        exit 1
      fi
      grep -Eq 'VERIFY_FAILED .*new-node\.hosting\.test' "$eventLog"
      forbidEvent -E 'old-node.*system|CLEANUP' "$eventLog" "Hostenv changed the source despite a failed retirement health check."
      test ! -e "$SOURCE_STATE_DIR/provider-retired"

      : > "$eventLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" RETIRE_PROVIDER_SOURCE=1 DNS_OLD=1 \
        ${cliPkg}/bin/hostenv-provider retire-provider-source "$reviewed" acme-prod old-node new-node --remote-build --webhook-host acme-prod.hosting.test; then
        echo "Hostenv retired the source after DNS changed back to it." >&2
        exit 1
      fi
      grep -Fq 'DNS_OLD acme-prod' "$eventLog" || { echo "Retirement did not check DNS." >&2; exit 1; }
      forbidEvent -E 'DNS_UPSERT|old-node.*system|CLEANUP' "$eventLog" "Retirement changed DNS or the source after a DNS rollback."

      : > "$eventLog"
      PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" RETIRE_PROVIDER_SOURCE=1 \
        ${cliPkg}/bin/hostenv-provider retire-provider-source "$reviewed" acme-prod old-node new-node --remote-build --webhook-host acme-prod.hosting.test
      awk '
        /CLEANUP acme-prod/ { cleanup = NR }
        /NIX .*#"old-node"."system"/ { sourceSystem = NR }
        END { exit !(cleanup && cleanup < sourceSystem) }
      ' "$eventLog"
      test -f "$SOURCE_STATE_DIR/provider-retired"
      forbidEvent -E 'new-node.*system|new-node.*acme-prod|DNS_UPSERT' "$eventLog" "Retirement redeployed the destination or changed DNS."
      rm -f "$SOURCE_STATE_DIR/provider-retired" "$SOURCE_STATE_DIR/acme-prod-quiesced"

      # A completed marker from an older lifecycle cannot suppress a real live
      # source. It must be discarded and a fresh backup attempted.
      printf 'quiesced old-node\n' > "$HANDOFF_DIR/new-node-acme-prod"
      rm -f "$SOURCE_STATE_DIR/acme-prod-quiesced"
      : > "$nixLog"
      : > "$sshLog"
      : > "$eventLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" MISSING_DESTINATION=1 \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build >"$TMPDIR/missing-destination" 2>&1; then
        echo "Hostenv accepted a migration record without the destination account." >&2
        exit 1
      fi
      grep -F 'destination account and UID' "$TMPDIR/missing-destination"
      test ! -s "$nixLog"
      forbidEvent -E 'CLEANUP|HANDOFF_CLEARED' "$eventLog" "Hostenv changed the source or its migration record without a destination account."
      : > "$sshLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" FAIL_DEST_ENV=1 \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification; then
        echo "stale completed handoff suppressed a fresh migration"
        exit 1
      fi
      ${pkgs.gnugrep}/bin/grep -Fq 'snapshots --latest 1' "$sshLog"
      test ! -f "$HANDOFF_DIR/new-node-acme-prod"

      # An indeterminate systemd query must fail cleanup closed. Acceptance is
      # durable, but the source is not marked quiesced and its system is not
      # deployed.
      rm -f "$HANDOFF_DIR"/* "$SOURCE_STATE_DIR"/*
      : > "$nixLog"
      : > "$sshLog"
      : > "$eventLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" SYSTEMCTL_QUERY_FAIL=1 \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification; then
        echo "systemctl query failure was reported as successful cleanup"
        exit 1
      fi
      ${pkgs.gnugrep}/bin/grep -Fq 'HANDOFF_ACCEPTED acme-prod' "$eventLog"
      ${pkgs.gnugrep}/bin/grep -Fq 'CLEANUP_QUERY_FAIL acme-prod' "$eventLog"
      forbidEvent -F 'HANDOFF_QUIESCED acme-prod' "$eventLog" "Unexpected HANDOFF_QUIESCED acme-prod during move recovery."
      forbidEvent -F '#"old-node"."system"' "$nixLog" "Unexpected #old-node.system during move recovery."
      ${pkgs.gnugrep}/bin/grep -Fq 'could not inspect user@2000.service' "$sshLog"
      ${pkgs.gnugrep}/bin/grep -Fq 'could not verify user@2000.service after clean-up' "$sshLog"

      # If promotion to quiesced fails after source cleanup, the atomic marker
      # writer must leave the earlier accepted state intact for recovery.
      rm -f "$HANDOFF_DIR"/* "$SOURCE_STATE_DIR"/*
      : > "$nixLog"
      : > "$sshLog"
      : > "$eventLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" FAIL_QUIESCED_MARKER=1 \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification; then
        echo "quiesced marker write failure was reported as success"
        exit 1
      fi
      ${pkgs.gnugrep}/bin/grep -Fq 'HANDOFF_ACCEPTED acme-prod' "$eventLog"
      ${pkgs.gnugrep}/bin/grep -Fq 'HANDOFF_QUIESCED_WRITE_FAIL acme-prod' "$eventLog"
      ${pkgs.gnugrep}/bin/grep -qx 'accepted old-node' "$HANDOFF_DIR/new-node-acme-prod"
      forbidEvent -F '#"old-node"."system"' "$nixLog" "Unexpected #old-node.system during move recovery."

      : > "$nixLog"
      : > "$sshLog"
      : > "$eventLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" FAIL_SOURCE_SYSTEM=1 \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification; then
        echo "retry after quiesced marker write failure was reported as success"
        exit 1
      fi
      forbidEvent -F 'snapshots --latest 1' "$sshLog" "Unexpected snapshots --latest 1 during move recovery."
      ${pkgs.gnugrep}/bin/grep -Fq 'HANDOFF_QUIESCED acme-prod' "$eventLog"

      # Migration finalization waits for every authoritative nameserver. If
      # one still serves the source while another serves the destination, the
      # source system must not be removed.
      rm -f "$HANDOFF_DIR"/* "$SOURCE_STATE_DIR"/* "$DNS_STATE_DIR"/*
      : > "$nixLog"
      : > "$sshLog"
      : > "$eventLog"
      set +e
      PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" DNS_SPLIT_AUTH=1 \
        ${pkgs.coreutils}/bin/timeout 3 ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification
      split_status=$?
      set -e
      test "$split_status" -eq 124
      ${pkgs.gnugrep}/bin/grep -Fq 'CLEANUP acme-prod' "$eventLog"
      ${pkgs.gnugrep}/bin/grep -Fq 'HANDOFF_QUIESCED acme-prod' "$eventLog"
      forbidEvent -F '#"old-node"."system"' "$nixLog" "Unexpected #old-node.system during move recovery."

      # The same rule applies when the vhost uses direct A/AAAA records
      # instead of a CNAME. A union of split authoritative answers is not enough
      # to prove that traffic has left the source.
      rm -f "$HANDOFF_DIR"/* "$SOURCE_STATE_DIR"/* "$DNS_STATE_DIR"/*
      : > "$nixLog"
      : > "$sshLog"
      : > "$eventLog"
      set +e
      PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" DNS_SPLIT_ADDR=1 \
        ${pkgs.coreutils}/bin/timeout 3 ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification
      split_addr_status=$?
      set -e
      test "$split_addr_status" -eq 124
      ${pkgs.gnugrep}/bin/grep -Fq 'CLEANUP acme-prod' "$eventLog"
      ${pkgs.gnugrep}/bin/grep -Fq 'HANDOFF_QUIESCED acme-prod' "$eventLog"
      forbidEvent -F '#"old-node"."system"' "$nixLog" "Unexpected #old-node.system during move recovery."

      # Failure to discover authoritative nameservers is indeterminate, not a
      # reason to fall back to the recursive resolver. The source stays
      # quiesced and its system account is not removed.
      rm -f "$HANDOFF_DIR"/* "$SOURCE_STATE_DIR"/* "$DNS_STATE_DIR"/*
      : > "$nixLog"
      : > "$sshLog"
      : > "$eventLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" DNS_STATE_DIR="$DNS_STATE_DIR" DNS_NS_FAIL=1 CF_API_TOKEN=test-token CF_ZONE_ID=zone         ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification > "$TMPDIR/ns-fail.out" 2>&1; then
        echo "migration finalized despite failed authoritative nameserver discovery"
        exit 1
      fi
      ${pkgs.gnugrep}/bin/grep -Fq 'CLEANUP acme-prod' "$eventLog"
      ${pkgs.gnugrep}/bin/grep -Fq 'HANDOFF_QUIESCED acme-prod' "$eventLog"
      forbidEvent -F '#"old-node"."system"' "$nixLog" "Unexpected #old-node.system during move recovery."
      ${pkgs.gnugrep}/bin/grep -Fq 'Migration cannot finish after the source was stopped' "$TMPDIR/ns-fail.out"
      ${pkgs.gnugrep}/bin/grep -Fq 'Hostenv could not confirm the DNS updates for acme-prod.hosting.test' "$TMPDIR/ns-fail.out"
      ${pkgs.gnugrep}/bin/grep -Fq 'Check that their nameservers are responding, then rerun deploy.' "$TMPDIR/ns-fail.out"
      forbidEvent -F 'DNS server returned SERVFAIL' "$TMPDIR/ns-fail.out" "Unexpected DNS server returned SERVFAIL during move recovery."

      # DNS is part of migration finalization. If automatic updates are
      # unavailable, a moved source is quiesced but its account is not removed
      # until DNS is changed and deploy is rerun.
      rm -f "$HANDOFF_DIR"/* "$SOURCE_STATE_DIR"/* "$DNS_STATE_DIR"/*
      : > "$nixLog"
      : > "$sshLog"
      : > "$eventLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" DNS_OLD=1 \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification; then
        echo "migration finalized before DNS cutover"
        exit 1
      fi
      ${pkgs.gnugrep}/bin/grep -Fq 'CLEANUP acme-prod' "$eventLog"
      ${pkgs.gnugrep}/bin/grep -Fq 'HANDOFF_QUIESCED acme-prod' "$eventLog"
      ${pkgs.gnugrep}/bin/grep -Fq 'DNS_OLD acme-prod' "$eventLog"
      forbidEvent -F '#"old-node"."system"' "$nixLog" "Unexpected #old-node.system during move recovery."

      : > "$nixLog"
      : > "$sshLog"
      : > "$eventLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" FAIL_SOURCE_SYSTEM=1 \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification; then
        echo "manual DNS cutover retry was reported as success"
        exit 1
      fi
      forbidEvent -F 'snapshots --latest 1' "$sshLog" "Unexpected snapshots --latest 1 during move recovery."
      ${pkgs.gnugrep}/bin/grep -Fq 'DNS_NEW acme-prod' "$eventLog"
      ${pkgs.gnugrep}/bin/grep -Fq '#"old-node"."system"' "$nixLog"

      # A destination system failure is a real deployment failure. Hostenv
      # must not guess that ACME caused it or retry with a weaker configuration.
      cp "$TMPDIR/canonical-plan.json" generated/plan.json
      rm -f "$HANDOFF_DIR"/* "$SOURCE_STATE_DIR"/* "$DNS_STATE_DIR"/*
      : > "$nixLog"
      : > "$sshLog"
      : > "$eventLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" FAIL_DEST_SYSTEM=1 DNS_AUTOMATIC=1 CF_API_TOKEN=test-token CF_ZONE_ID=zone \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification; then
        echo "destination system failure was reported as success"
        exit 1
      fi
      test "$(${pkgs.gnugrep}/bin/grep -Fc '#"new-node"."system"' "$nixLog")" -eq 1
      forbidEvent -F '#"new-node"."acme-prod"' "$nixLog" "Unexpected #new-node.acme-prod during move recovery."
      forbidEvent -F 'DNS_UPSERT acme-prod' "$eventLog" "Unexpected DNS_UPSERT acme-prod during move recovery."
      forbidEvent -F 'CLEANUP acme-prod' "$eventLog" "Unexpected CLEANUP acme-prod during move recovery."
      ${pkgs.diffutils}/bin/cmp "$TMPDIR/canonical-plan.json" generated/plan.json

      # If cleanup mutates the source and then reports failure, the accepted
      # marker plus a live source probe makes the interruption recoverable.
      rm -f "$HANDOFF_DIR"/* "$SOURCE_STATE_DIR"/*
      : > "$nixLog"
      : > "$sshLog"
      : > "$eventLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" FAIL_CLEANUP_AFTER_QUIESCE=1 \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification; then
        echo "cleanup-after-quiesce failure was reported as success"
        exit 1
      fi
      ${pkgs.gnugrep}/bin/grep -Fq 'HANDOFF_ACCEPTED acme-prod' "$eventLog"
      ${pkgs.gnugrep}/bin/grep -Fq 'CLEANUP_QUIESCED_FAIL acme-prod' "$eventLog"
      forbidEvent -F 'HANDOFF_QUIESCED acme-prod' "$eventLog" "Unexpected HANDOFF_QUIESCED acme-prod during move recovery."
      forbidEvent -F '#"old-node"."system"' "$nixLog" "Unexpected #old-node.system during move recovery."

      : > "$nixLog"
      : > "$sshLog"
      : > "$eventLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" FAIL_SOURCE_SYSTEM=1 \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification; then
        echo "quiesced-source retry was reported as success"
        exit 1
      fi
      forbidEvent -F 'snapshots --latest 1' "$sshLog" "Unexpected snapshots --latest 1 during move recovery."
      ${pkgs.gnugrep}/bin/grep -Fq 'HANDOFF_QUIESCED acme-prod' "$eventLog"

      # A cleanup failure that leaves the source live records only acceptance.
      # The next retry must take a fresh source backup before trying cleanup again.
      rm -f "$HANDOFF_DIR"/* "$SOURCE_STATE_DIR"/*
      : > "$nixLog"
      : > "$sshLog"
      : > "$eventLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" FAIL_CLEANUP=1 \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification; then
        echo "source cleanup failure was reported as success"
        exit 1
      fi

      ${pkgs.gnugrep}/bin/grep -Fq '#"new-node"."acme-prod"' "$nixLog"
      ${pkgs.gnugrep}/bin/grep -Fq 'CLEANUP_FAIL acme-prod' "$eventLog"
      ${pkgs.gnugrep}/bin/grep -Fq 'HANDOFF_ACCEPTED acme-prod' "$eventLog"
      forbidEvent -F 'HANDOFF_QUIESCED acme-prod' "$eventLog" "Unexpected HANDOFF_QUIESCED acme-prod during move recovery."
      forbidEvent -F '#"old-node"."system"' "$nixLog" "Unexpected #old-node.system during move recovery."

      # On retry the accepted marker does not suppress a fresh backup while the
      # source is still live. Successful cleanup promotes it to quiesced before
      # source-system removal is attempted.
      : > "$nixLog"
      : > "$sshLog"
      : > "$eventLog"
      cp "$TMPDIR/canonical-plan.json" generated/plan.json
      rm -f "$DNS_STATE_DIR"/*
      if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" FAIL_SOURCE_SYSTEM=1 DNS_AUTOMATIC=1 CF_API_TOKEN=test-token CF_ZONE_ID=zone \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification; then
        echo "source system failure was reported as success"
        exit 1
      fi

      ${pkgs.gnugrep}/bin/grep -Fq 'snapshots --latest 1' "$sshLog"
      ${pkgs.gnugrep}/bin/grep -Fq 'HANDOFF_ACCEPTED acme-prod' "$eventLog"
      ${pkgs.gnugrep}/bin/grep -Fq 'HANDOFF_QUIESCED acme-prod' "$eventLog"
      ${pkgs.gnugrep}/bin/grep -Fq 'CLEANUP acme-prod' "$eventLog"
      forbidEvent -F 'ROLLBACK acme-prod' "$eventLog" "Unexpected ROLLBACK acme-prod during move recovery."
      forbidEvent -F 'UNEXPECTED_VANITY_DNS' "$eventLog" "Unexpected UNEXPECTED_VANITY_DNS during move recovery."
      ${pkgs.gnugrep}/bin/grep -Fq 'HTTPS_READY_VANITY acme-prod' "$eventLog"
      dest_system_line="$(${pkgs.gnugrep}/bin/grep -n -F '#"new-node"."system"' "$eventLog" | head -n1 | cut -d: -f1)"
      dest_env_line="$(${pkgs.gnugrep}/bin/grep -n -F '#"new-node"."acme-prod"' "$eventLog" | head -n1 | cut -d: -f1)"
      receipt_line="$(${pkgs.gnugrep}/bin/grep -n -F 'RESTORE_CHECKED' "$eventLog" | head -n1 | cut -d: -f1)"
      accepted_line="$(${pkgs.gnugrep}/bin/grep -n -F 'HANDOFF_ACCEPTED acme-prod' "$eventLog" | head -n1 | cut -d: -f1)"
      cleanup_line="$(${pkgs.gnugrep}/bin/grep -n -F 'CLEANUP acme-prod' "$eventLog" | head -n1 | cut -d: -f1)"
      quiesced_line="$(${pkgs.gnugrep}/bin/grep -n -F 'HANDOFF_QUIESCED acme-prod' "$eventLog" | head -n1 | cut -d: -f1)"
      dns_line="$(${pkgs.gnugrep}/bin/grep -n -F 'DNS_UPSERT acme-prod' "$eventLog" | head -n1 | cut -d: -f1)"
      https_ready_line="$(${pkgs.gnugrep}/bin/grep -n -F 'HTTPS_READY acme-prod' "$eventLog" | head -n1 | cut -d: -f1)"
      source_system_line="$(${pkgs.gnugrep}/bin/grep -n -F '#"old-node"."system"' "$eventLog" | head -n1 | cut -d: -f1)"
      test "$dest_system_line" -lt "$dest_env_line"
      test "$dest_env_line" -lt "$receipt_line"
      test "$receipt_line" -lt "$accepted_line"
      test "$accepted_line" -lt "$cleanup_line"
      test "$cleanup_line" -lt "$quiesced_line"
      test "$quiesced_line" -lt "$dns_line"
      test "$dns_line" -lt "$https_ready_line"
      test "$https_ready_line" -lt "$source_system_line"
      test "$(${pkgs.gnugrep}/bin/grep -Fc '#"new-node"."system"' "$eventLog")" -eq 1
      ${pkgs.jq}/bin/jq -e '
        .environments["acme-prod"].virtualHosts["acme-prod.hosting.test"].enableLetsEncrypt == true
        and .environments["acme-prod"].virtualHosts["acme-prod.hosting.test"].forceSSL == true
        and .nodes["new-node"].services.nginx.virtualHosts["acme-prod.hosting.test"].enableACME == true
        and .nodes["new-node"].services.nginx.virtualHosts["acme-prod.hosting.test"].forceSSL == true
      ' generated/plan.json >/dev/null
      ${pkgs.diffutils}/bin/cmp "$TMPDIR/canonical-plan.json" generated/plan.json
      ${pkgs.diffutils}/bin/cmp "$TMPDIR/state-before.json" state.json

      # If the source system succeeds but clearing the destination handoff
      # fails, the next deploy can see that the old account and runtime are
      # already gone and remove the stale marker.
      completion='Environment acme-prod moved from old-node to new-node'
      rm -f "$HANDOFF_DIR"/* "$SOURCE_STATE_DIR"/* "$DNS_STATE_DIR"/*
      : > "$nixLog"
      : > "$sshLog"
      : > "$eventLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" FAIL_DEST_HANDOFF_CLEAR=1 DNS_AUTOMATIC=1 CF_API_TOKEN=test-token CF_ZONE_ID=zone \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification > "$TMPDIR/move.out" 2>&1; then
        echo "destination handoff clear failure was reported as success"
        exit 1
      fi
      cat "$TMPDIR/move.out"
      if ${pkgs.gnugrep}/bin/grep -Fq "$completion" "$TMPDIR/move.out"; then
        echo "move completion was reported before clearing the destination handoff"
        exit 1
      fi
      ${pkgs.gnugrep}/bin/grep -Fq '#"old-node"."system"' "$nixLog"
      ${pkgs.gnugrep}/bin/grep -Fq 'HANDOFF_CLEAR_FAIL acme-prod' "$eventLog"
      ${pkgs.gnugrep}/bin/grep -qx 'quiesced old-node' "$HANDOFF_DIR/new-node-acme-prod"

      # A failed check on the old node must not block updates on the destination
      # once the source account and runtime have already been removed.
      ${pkgs.jq}/bin/jq '.environments["blocked-prod"] = {
        hostenv: {userName: "blocked-prod", runtimeDir: "/run/hostenv/user/blocked-prod", hostname: "blocked-prod.hosting.test"},
        uid: 2002,
        node: "old-node",
        virtualHosts: {},
        deploymentVerification: {checks: [{request: {virtualHost: "www.example.test", path: "/health check"}}]}
      }' "$TMPDIR/canonical-plan.json" > generated/plan.json
      : > "$nixLog"
      : > "$sshLog"
      : > "$eventLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" SOURCE_REMOVED=1 \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build > "$TMPDIR/deferred-marker.out" 2>&1; then
        echo "deploy reported success despite the invalid check on the old node"
        exit 1
      fi
      grep -F '#"new-node"."system"' "$nixLog"
      grep -F '#"new-node"."acme-prod"' "$nixLog"
      grep -F 'Environment deployment succeeded for acme-prod on new-node' "$TMPDIR/deferred-marker.out"
      grep -qx 'quiesced old-node' "$HANDOFF_DIR/new-node-acme-prod"
      if grep -Fq '#"old-node".' "$nixLog" || grep -Fq -e 'HANDOFF_CLEARED' -e 'CLEANUP acme-prod' "$eventLog"; then
        echo "deployment reconciled a deferred source or cleared its handoff"
        cat "$nixLog" "$eventLog"
        exit 1
      fi
      cp "$TMPDIR/canonical-plan.json" generated/plan.json

      : > "$nixLog"
      : > "$sshLog"
      : > "$eventLog"
      PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" SOURCE_REMOVED=1 \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification | tee "$TMPDIR/move.out"
      ${pkgs.gnugrep}/bin/grep -Fq "$completion" "$TMPDIR/move.out"
      ${pkgs.gnugrep}/bin/grep -Fq 'HANDOFF_CLEARED acme-prod' "$eventLog"
      ${pkgs.gnugrep}/bin/grep -Fq '#"old-node"."system"' "$nixLog"
      source_system_line="$(${pkgs.gnugrep}/bin/grep -n -F '#"old-node"."system"' "$eventLog" | head -n1 | cut -d: -f1)"
      handoff_clear_line="$(${pkgs.gnugrep}/bin/grep -n -F 'HANDOFF_CLEARED acme-prod' "$eventLog" | head -n1 | cut -d: -f1)"
      test "$source_system_line" -lt "$handoff_clear_line"
      test ! -f "$HANDOFF_DIR/new-node-acme-prod"
      forbidEvent -F 'snapshots --latest 1' "$sshLog" "Unexpected snapshots --latest 1 during move recovery."

      # A matching accepted handoff is also sufficient to resume finalization
      # when the source passwd entry has disappeared but runtime survives. There
      # is no source account left from which another migration backup could run.
      rm -f "$SOURCE_STATE_DIR/acme-prod-quiesced"
      printf 'accepted old-node\n' > "$HANDOFF_DIR/new-node-acme-prod"
      : > "$nixLog"
      : > "$sshLog"
      : > "$eventLog"
      PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" ORPHAN_SOURCE=1 \
        ${pkgs.coreutils}/bin/timeout --kill-after=5 20 \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build | tee "$TMPDIR/move.out"
      ${pkgs.gnugrep}/bin/grep -Fq 'Verification check destination-health passed for acme-prod' "$TMPDIR/move.out"
      ${pkgs.gnugrep}/bin/grep -Fq 'Environment activation succeeded for acme-prod on new-node' "$TMPDIR/move.out"
      ${pkgs.gnugrep}/bin/grep -Fq "$completion" "$TMPDIR/move.out"
      ${pkgs.gnugrep}/bin/grep -Fq '#"old-node"."system"' "$nixLog"
      forbidEvent -F 'snapshots --latest 1' "$sshLog" "Unexpected snapshots --latest 1 during move recovery."
      ${pkgs.gnugrep}/bin/grep -Fq 'CLEANUP acme-prod' "$eventLog"
      ${pkgs.gnugrep}/bin/grep -Fq 'HANDOFF_QUIESCED acme-prod' "$eventLog"
      forbidEvent -F 'ROLLBACK acme-prod' "$eventLog" "Unexpected ROLLBACK acme-prod during move recovery."
      ${pkgs.gnugrep}/bin/grep -Fq '/var/lib/systemd/linger/acme-prod' "$sshLog"
      ${pkgs.gnugrep}/bin/grep -Fq '/run/user/2000' "$sshLog"

      # When multiple moved users share a source node, one cleanup failure must
      # not hide successful quiescing of another moved user. The successful
      # user needs its handoff marker before the node-level failure is returned,
      # otherwise the next deploy would try to back it up from a stopped manager.
      rm -f "$HANDOFF_DIR"/*
      ${pkgs.jq}/bin/jq '
        .environments["acme-stage"] = {
          "hostenv": {
            "userName": "acme-stage",
            "runtimeDir": "/run/hostenv/user/acme-stage",
            "hostname": "acme-stage.hosting.test"
          },
          "uid": 2001,
          "node": "new-node",
          "migrations": [ "demo-migrate" ],
          "virtualHosts": {
            "acme-stage.hosting.test": {}
          }
        }
      ' generated/plan.json > "$TMPDIR/multi-plan.json"
      mv "$TMPDIR/multi-plan.json" generated/plan.json
      ${pkgs.jq}/bin/jq '
        .["acme-stage"] = {
          "userName": "acme-stage",
          "uid": 2001,
          "virtualHosts": []
        }
      ' state.json > "$TMPDIR/multi-state.json"
      mv "$TMPDIR/multi-state.json" state.json

      : > "$nixLog"
      : > "$sshLog"
      : > "$eventLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$nixLog" SSH_LOG="$sshLog" EVENT_LOG="$eventLog" MULTI_MOVE=1 FAIL_CLEANUP_STAGE=1 \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification; then
        echo "partial multi-user source cleanup failure was reported as success"
        exit 1
      fi

      ${pkgs.gnugrep}/bin/grep -Fq '#"new-node"."acme-prod"' "$nixLog"
      ${pkgs.gnugrep}/bin/grep -Fq '#"new-node"."acme-stage"' "$nixLog"
      ${pkgs.gnugrep}/bin/grep -Fq 'CLEANUP acme-prod' "$eventLog"
      ${pkgs.gnugrep}/bin/grep -Fq 'CLEANUP_FAIL acme-stage' "$eventLog"
      ${pkgs.gnugrep}/bin/grep -Fq 'HANDOFF_ACCEPTED acme-prod' "$eventLog"
      ${pkgs.gnugrep}/bin/grep -Fq 'HANDOFF_ACCEPTED acme-stage' "$eventLog"
      ${pkgs.gnugrep}/bin/grep -Fq 'HANDOFF_QUIESCED acme-prod' "$eventLog"
      forbidEvent -F 'HANDOFF_QUIESCED acme-stage' "$eventLog" "Unexpected HANDOFF_QUIESCED acme-stage during move recovery."
      forbidEvent -F '#"old-node"."system"' "$nixLog" "Unexpected #old-node.system during move recovery."
    )

    echo ok > "$out"
  '';

  provider-cli-new-environment-deploy = pkgs.runCommand "provider-cli-new-environment-deploy" { nativeBuildInputs = providerCliPackage.runtimeInputs; } ''
    set -euo pipefail

    work="$TMPDIR/provider"
    fakeBin="$TMPDIR/bin"
    log="$TMPDIR/nix.log"
    digLog="$TMPDIR/dig.log"
    mkdir -p "$work/generated" "$fakeBin"

    cat > "$work/generated/plan.json" <<'EOF'
    {
      "hostenvHostname": "hosting.test",
      "nodes": {
        "new-node": {
          "services": {
            "nginx": {
              "virtualHosts": {
                "fresh-prod.hosting.test": {
                  "enableACME": true,
                  "forceSSL": true
                },
                "www-fresh-prod.hosting.test": {
                  "enableACME": true,
                  "forceSSL": true
                }
              }
            }
          }
        }
      },
      "environments": {
        "fresh-prod": {
          "hostenv": {
            "userName": "fresh-prod",
            "runtimeDir": "/run/hostenv/user/fresh-prod",
            "hostname": "fresh-prod.hosting.test"
          },
          "uid": 3000,
          "node": "new-node",
          "migrations": [ "demo-migrate" ],
          "virtualHosts": {
            "fresh-prod.hosting.test": {
              "enableLetsEncrypt": true,
              "forceSSL": true
            },
            "www-fresh-prod.hosting.test": {
              "enableLetsEncrypt": true,
              "forceSSL": true
            }
          }
        }
      }
    }
    EOF
    printf '{}\n' > "$work/generated/flake.nix"
    cp "$work/generated/plan.json" "$TMPDIR/fresh-canonical-plan.json"

    cat > "$work/state.json" <<'EOF'
    {
      "fresh-prod": {
        "userName": "fresh-prod",
        "uid": 3000,
        "virtualHosts": []
      }
    }
    EOF

    cat > "$fakeBin/nix" <<'EOF'
    #!${pkgs.runtimeShell}
    printf '%s\n' "$*" >> "$NIX_LOG"
    exit 0
    EOF
    chmod +x "$fakeBin/nix"

    cat > "$fakeBin/ssh" <<'EOF'
    #!${pkgs.runtimeShell}
    set -euo pipefail
    script="$(cat)"

    if printf '%s\n' "$script" | ${pkgs.gnugrep}/bin/grep -Fq "/etc/os-release"; then
      printf 'ID=nixos\n'
      exit 0
    fi

    if printf '%s\n' "$script" | ${pkgs.gnugrep}/bin/grep -Fq "'getent' 'passwd'"; then
      if [ "''${EXISTING_DEST:-0}" = 1 ]; then
        printf 'fresh-prod:x:3000:100::/home/fresh-prod:/bin/sh\n'
      fi
      exit 0
    fi

    if [[ "$script" == *migration-handoffs/* && "$script" == *"sudo cat"* ]]; then
      exit 95
    fi

    exit 0
    EOF
    chmod +x "$fakeBin/ssh"

    cat > "$fakeBin/dig" <<'EOF'
    #!${pkgs.runtimeShell}
    set -euo pipefail
    args=" $* "
    printf '%s\n' "$*" >> "$DIG_LOG"

    if [ "''${DNS_HINT_FAIL:-0}" = 1 ]       && ! printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq '@'       && printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq ' CNAME'       && printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq 'fresh-prod.hosting.test'; then
      printf ';; ->>HEADER<<- opcode: QUERY, status: SERVFAIL, id: 1\n'
      exit 0
    fi

    if [ "''${DNS_OBSERVATION_FAIL:-0}" = 1 ]       && printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq '@ns1.hosting.test'       && printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq ' CNAME'       && printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq 'fresh-prod.hosting.test'       && [ ! -f "$DNS_STATE_DIR/fresh-prod-new" ]; then
      printf ';; ->>HEADER<<- opcode: QUERY, status: SERVFAIL, id: 1\n'
      exit 0
    fi

    printf ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1\n'
    if printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq ' hosting.test NS '; then
      printf 'hosting.test. 60 IN NS ns1.hosting.test.\n'
      exit 0
    fi

    if printf '%s\n' "$args" | ${pkgs.gnugrep}/bin/grep -Fq ' CNAME'; then
      if [ "''${DNS_STRANDED:-0}" = 1 ]; then
        printf 'fresh-prod.hosting.test. 60 IN CNAME old-node.hosting.test.\n'
      elif [ -f "$DNS_STATE_DIR/fresh-prod-new" ]; then
        printf 'fresh-prod.hosting.test. 60 IN CNAME new-node.hosting.test.\n'
      fi
    fi
    EOF
    chmod +x "$fakeBin/dig"

    cat > "$fakeBin/curl" <<'EOF'
    #!${pkgs.runtimeShell}
    set -euo pipefail
    args=" $* "
    case "$args" in
      *"/zones/zone/dns_records?per_page=1000&name="*)
        printf '{"success":true,"result":[]}\n'
        ;;
      *"-X POST "*"zones/zone/dns_records"*)
        touch "$DNS_STATE_DIR/fresh-prod-new"
        printf '{"success":true,"errors":[]}\n'
        ;;
      *"/zones/zone"*)
        printf '{"success":true,"result":{"name":"hosting.test"}}\n'
        ;;
      *)
        echo "unexpected curl invocation: $args" >&2
        exit 46
        ;;
    esac
    EOF
    chmod +x "$fakeBin/curl"

    (
      cd "$work"

      mkdir -p "$TMPDIR/dns-state"

      # Fresh environment: deploy the canonical end state first. Current
      # nixpkgs supplies a baseline self-signed certificate while ACME catches
      # up; Hostenv then reconciles DNS without a staging flake.
      : > "$log"
      : > "$digLog"
      rm -f "$TMPDIR/dns-state/fresh-prod-new"
      PATH="$fakeBin:$PATH" NIX_LOG="$log" DIG_LOG="$digLog" DNS_STATE_DIR="$TMPDIR/dns-state" CF_API_TOKEN=test-token CF_ZONE_ID=zone \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification > "$TMPDIR/fresh.out" 2>&1
      ${pkgs.gnugrep}/bin/grep -Fq 'DNS for fresh-prod will be checked after deployment:' "$TMPDIR/fresh.out"
      ! ${pkgs.gnugrep}/bin/grep -Fq 'Migration backup for fresh-prod' "$TMPDIR/fresh.out"
      test "$(${pkgs.gnugrep}/bin/grep -Ec 'new-node\.hosting\.test A$' "$digLog")" -eq 2
      test "$(${pkgs.gnugrep}/bin/grep -Ec 'new-node\.hosting\.test AAAA$' "$digLog")" -eq 2
      ! ${pkgs.gnugrep}/bin/grep -Fq 'path:' "$log"
      ${pkgs.gnugrep}/bin/grep -Fq 'generated/.#"new-node"."system"' "$log"
      ${pkgs.gnugrep}/bin/grep -Fq '#"new-node"."fresh-prod"' "$log"
      ${pkgs.diffutils}/bin/cmp "$TMPDIR/fresh-canonical-plan.json" generated/plan.json

      # An indeterminate authoritative read can still be repaired when
      # Cloudflare is configured. The failed read is reported, the CNAME is
      # written, and the post-update authoritative check must then succeed.
      : > "$log"
      : > "$digLog"
      rm -f "$TMPDIR/dns-state/fresh-prod-new"
      PATH="$fakeBin:$PATH" NIX_LOG="$log" DIG_LOG="$digLog" DNS_STATE_DIR="$TMPDIR/dns-state" DNS_OBSERVATION_FAIL=1 CF_API_TOKEN=test-token CF_ZONE_ID=zone         ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification > "$TMPDIR/lookup-repair.out" 2>&1
      ${pkgs.gnugrep}/bin/grep -Fq 'Updating DNS fresh-prod.hosting.test -> new-node.hosting.test' "$TMPDIR/lookup-repair.out"
      ! ${pkgs.gnugrep}/bin/grep -Fq 'could not verify current DNS' "$TMPDIR/lookup-repair.out"
      ! ${pkgs.gnugrep}/bin/grep -Fq 'DNS server returned SERVFAIL' "$TMPDIR/lookup-repair.out"
      test -f "$TMPDIR/dns-state/fresh-prod-new"
      ${pkgs.diffutils}/bin/cmp "$TMPDIR/fresh-canonical-plan.json" generated/plan.json

      # Existing environment on the same node follows the same canonical
      # deploy/DNS-reconciliation flow and is classified from live username+UID observation.
      : > "$log"
      : > "$digLog"
      rm -f "$TMPDIR/dns-state/fresh-prod-new"
      PATH="$fakeBin:$PATH" NIX_LOG="$log" DIG_LOG="$digLog" DNS_STATE_DIR="$TMPDIR/dns-state" EXISTING_DEST=1 CF_API_TOKEN=test-token CF_ZONE_ID=zone \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification > "$TMPDIR/existing.out" 2>&1
      ${pkgs.gnugrep}/bin/grep -Fq 'DNS for fresh-prod will be checked after deployment:' "$TMPDIR/existing.out"
      ! ${pkgs.gnugrep}/bin/grep -Fq 'Migration backup for fresh-prod' "$TMPDIR/existing.out"
      test "$(${pkgs.gnugrep}/bin/grep -Ec 'new-node\.hosting\.test A$' "$digLog")" -eq 2
      test "$(${pkgs.gnugrep}/bin/grep -Ec 'new-node\.hosting\.test AAAA$' "$digLog")" -eq 2
      ! ${pkgs.gnugrep}/bin/grep -Fq 'path:' "$log"
      ${pkgs.gnugrep}/bin/grep -Fq 'generated/.#"new-node"."system"' "$log"
      ${pkgs.diffutils}/bin/cmp "$TMPDIR/fresh-canonical-plan.json" generated/plan.json

      # If DNS explicitly identifies a provider node that has been removed from
      # inventory, do not silently reinterpret the deployment as fresh.
      : > "$log"
      : > "$digLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$log" DIG_LOG="$digLog" DNS_STATE_DIR="$TMPDIR/dns-state" DNS_STRANDED=1 \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification; then
        echo "environment pointing at a removed provider node was treated as fresh"
        exit 1
      fi
      test ! -s "$log"

      # If this safety lookup itself fails, the CLI cannot safely conclude that
      # the environment is fresh. Preserve the exact DNS failure and abort
      # before any deployment.
      : > "$log"
      : > "$digLog"
      if PATH="$fakeBin:$PATH" NIX_LOG="$log" DIG_LOG="$digLog" DNS_STATE_DIR="$TMPDIR/dns-state" DNS_HINT_FAIL=1 \
        ${cliPkg}/bin/hostenv-provider deploy --remote-build --skip-verification > "$TMPDIR/hint-fail.out" 2>&1; then
        echo "failed removed-inventory DNS lookup was treated as fresh"
        exit 1
      fi
      test ! -s "$log"
      ${pkgs.gnugrep}/bin/grep -Fq 'Cannot treat the environment as new until DNS can be verified' "$TMPDIR/hint-fail.out"
      ${pkgs.gnugrep}/bin/grep -Fq 'DNS server returned SERVFAIL' "$TMPDIR/hint-fail.out"
    )

    echo ok > "$out"
  '';


  provider-cli-node-retirement-plan = pkgs.runCommand "provider-cli-node-retirement-plan" { nativeBuildInputs = providerCliPackage.runtimeInputs ++ [ pkgs.git pkgs.nix ]; } ''
    set -euo pipefail

    work="$TMPDIR/provider"
    fakeBin="$TMPDIR/bin"
    newPlan="$TMPDIR/new-plan.json"
    newState="$TMPDIR/new-state.json"
    newFlake="$TMPDIR/new-flake.nix"
    mkdir -p "$work/generated" "$fakeBin"

    cat > "$work/generated/plan.json" <<'EOF'
    {
      "hostenvHostname": "hosting.test",
      "deployUser": "deploy",
      "nodeStatus": {
        "old-node": "active",
        "new-node": "active"
      },
      "nodes": {
        "old-node": {},
        "new-node": {}
      },
      "nodeConnections": {
        "old-node": {
          "hostname": "old-node.hosting.test",
          "sshOpts": []
        },
        "new-node": {
          "hostname": "new-node.hosting.test",
          "sshOpts": []
        }
      },
      "environments": {
        "acme-prod": {
          "uid": 2000,
          "node": "old-node",
          "hostenv": {
            "userName": "acme-prod",
            "hostname": "acme-prod.hosting.test"
          }
        }
      }
    }
    EOF

    cat > "$work/state.json" <<'EOF'
    {
      "acme-prod": {
        "userName": "acme-prod",
        "uid": 2000,
        "virtualHosts": []
      },
      "retired": {
        "userName": "retired",
        "uid": 2002,
        "virtualHosts": []
      }
    }
    EOF

    cat > "$newPlan" <<'EOF'
    {
      "hostenvHostname": "hosting.test",
      "deployUser": "deploy",
      "nodeStatus": {
        "new-node": "active"
      },
      "nodes": {
        "new-node": {}
      },
      "nodeConnections": {
        "new-node": {
          "hostname": "new-node.hosting.test",
          "sshOpts": []
        }
      },
      "environments": {
        "acme-prod": {
          "uid": 2000,
          "node": "new-node",
          "hostenv": {
            "userName": "acme-prod",
            "hostname": "acme-prod.hosting.test"
          }
        }
      }
    }
    EOF

    cat > "$newState" <<'EOF'
    {
      "acme-prod": {
        "userName": "acme-prod",
        "uid": 2000,
        "virtualHosts": []
      },
      "retired": {
        "userName": "retired",
        "uid": 2002,
        "virtualHosts": []
      }
    }
    EOF

    cat > "$newFlake" <<'EOF'
    { }
    EOF

    export NIX_REMOTE="local?store=$TMPDIR/store&state=$TMPDIR/nix-state&log=$TMPDIR/nix-log"
    export NIX_CONFIG="experimental-features = nix-command flakes"
    export XDG_CACHE_HOME="$TMPDIR/cache" XDG_STATE_HOME="$TMPDIR/state"
    cat > "$fakeBin/nix" <<'EOF'
    #!${pkgs.runtimeShell}
    set -euo pipefail
    args=" $* "
    case "$args" in
      *" eval "*" .#lib.provider.pinBackend "*)
        printf 'native\n'
        ;;
      *" eval "*"#deploy.nodes "*)
        printf '["node-a","node-b"]\n'
        ;;
      *" eval "*)
        printf 'x86_64-linux\n'
        ;;
      *" build "*"planPaths.x86_64-linux.plan"*)
        printf '%s\n' "$NEW_PLAN"
        ;;
      *" build "*"planPaths.x86_64-linux.state"*)
        printf '%s\n' "$NEW_STATE"
        ;;
      *" build "*"planPaths.x86_64-linux.flake"*)
        printf '%s\n' "$NEW_FLAKE"
        ;;
      *" store add-path "*) exec ${pkgs.nix}/bin/nix "$@" ;;
      *" flake lock "*)
        if [[ $args == *" flake lock ./generated "* && -n "''${FAIL_STAGE:-}" ]]; then
          echo update >> "$STAGES"
          if [[ "$FAIL_STAGE" == update ]]; then echo 'Fixture Nix failure' >&2; exit 42; fi
        fi
        touch flake.lock generated/flake.lock
        exit 0
        ;;
      *)
        echo "unexpected nix invocation: $*" >&2
        exit 2
        ;;
    esac
    EOF
    chmod +x "$fakeBin/nix"

    cat > "$fakeBin/git" <<'EOF'
    #!${pkgs.runtimeShell}
    if [[ $1 == add && -n "''${FAIL_STAGE:-}" ]]; then
      stage=
      if [[ $PWD == "$PUBLISHER" ]]; then
        stage=last
      elif [[ $* == *"generated/flake.nix generated/plan.json" ]]; then
        stage=first
      fi
      if [[ -n $stage ]]; then
        echo "$stage" >> "$STAGES"
        if [[ "$FAIL_STAGE" == "$stage" ]]; then echo 'Fixture Git failure' >&2; exit 42; fi
      fi
    fi
    exec ${pkgs.git}/bin/git "$@"
    EOF
    chmod +x "$fakeBin/git"

    cat > "$fakeBin/ssh" <<'EOF'
    #!${pkgs.runtimeShell}
    set -euo pipefail
    script="$(cat)"

    if printf '%s\n' "$script" | ${pkgs.gnugrep}/bin/grep -Fq "# HOSTENV_RUNTIME_PROBE"; then
      if [ "''${ORPHAN_RUNTIME:-0}" = 1 ]; then
        printf 'acme-prod\n'
      fi
      exit 0
    fi

    if printf '%s\n' "$script" | ${pkgs.gnugrep}/bin/grep -Fq "'getent' 'passwd'"; then
      if [ "''${NODE_EMPTY:-0}" != 1 ]; then
        printf 'acme-prod:x:2000:100::/home/acme-prod:/bin/sh\n'
      fi
      exit 0
    fi

    if printf '%s\n' "$script" | ${pkgs.gnugrep}/bin/grep -Fq "/var/lib/hostenv/provider/migration-handoffs"; then
      if [ "''${HANDOFF_PROBE_FAIL:-0}" = 1 ]; then
        echo "unexpected migration handoff probe" >&2
        exit 97
      fi
      if [ "''${HANDOFF_PENDING:-0}" = 1 ]; then
        if [[ "$script" == *"sudo cat"* ]]; then
          printf 'quiesced old-node\n'
        else
          printf 'f/var/lib/hostenv/provider/migration-handoffs/2000\0'
        fi
      fi
      exit 0
    fi

    exit 0
    EOF
    chmod +x "$fakeBin/ssh"

    cat > "$fakeBin/dig" <<'EOF'
    #!${pkgs.runtimeShell}
    set -euo pipefail
    if [ "''${DNS_FAIL:-0}" = 1 ]; then
      printf ';; ->>HEADER<<- opcode: QUERY, status: SERVFAIL, id: 1\n'
      exit 0
    fi

    printf ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1\n'
    if [ "''${DNS_RETIRED:-0}" = 1 ] \
      && printf '%s\n' "$*" | ${pkgs.gnugrep}/bin/grep -Fq 'CNAME' \
      && printf '%s\n' "$*" | ${pkgs.gnugrep}/bin/grep -Fq 'retired.hosting.test'; then
      printf 'retired.hosting.test. 60 IN CNAME old-node.hosting.test.\n'
    elif [ "''${DNS_OLD:-0}" = 1 ] && printf '%s\n' "$*" | ${pkgs.gnugrep}/bin/grep -Fq 'CNAME'; then
      printf 'acme-prod.hosting.test. 60 IN CNAME old-node.hosting.test.\n'
    fi
    EOF
    chmod +x "$fakeBin/dig"

    (
      cd "$work"
      git init -q
      touch flake.nix
      git add flake.nix generated state.json
      ${cliPkg}/bin/hostenv-provider adopt

      # Check the candidate before publishing any files, even for a check
      # configured to warn after deployment.
      cp -R generated "$TMPDIR/previous-generated"
      printf 'previous flake\n' > generated/flake.nix
      printf 'previous lock\n' > generated/flake.lock
      cp generated/flake.nix generated/flake.lock "$TMPDIR/previous-generated/"
      for setting in enforced warn-only invalid-enable; do
        invalidPlan="$TMPDIR/invalid-health-plan.json"
        ${pkgs.jq}/bin/jq --arg setting "$setting" '
          .environments["acme-prod"] |= (
            .hostenv += {organisation: "acme", project: "website", environmentName: "production"}
            | .providerInput = "acme____website"
            | .deploymentVerification = {
                enforce: ($setting != "warn-only"),
                checks: [
                  {request: {virtualHost: "site.example.test"}},
                  {
                    request: {virtualHost: "site.example.test"},
                    constraints: [{rule: "stdoutRegexMustMatch", value: "["}]
                  }
                ]
              }
            | if $setting == "invalid-enable" then .deploymentVerification.enable = "yes" else . end
          )' generated/plan.json > "$invalidPlan"
        for mode in live preview; do
          args=()
          if [ "$mode" = preview ]; then args+=(--dry-run); fi
          if PATH="$fakeBin:$PATH" NEW_PLAN="$invalidPlan" NEW_STATE="$newState" NEW_FLAKE="$newFlake" \
            ${cliPkg}/bin/hostenv-provider plan "''${args[@]}" > "$TMPDIR/invalid-health-plan.out" 2>&1; then
            echo "plan accepted the $setting health check in $mode mode"
            exit 1
          fi
          grep -F 'Health check for environment production, Unix account acme-prod, provider input acme____website.' \
            "$TMPDIR/invalid-health-plan.out"
          case "$setting" in
            invalid-enable) grep -F 'deploymentVerification.enable' "$TMPDIR/invalid-health-plan.out" ;;
            *)
              grep -F 'verification-check' "$TMPDIR/invalid-health-plan.out" \
                | grep -F 'deploymentVerification.checks[1]' \
                | grep -F 'stdoutRegexMustMatch'
              ;;
          esac
          grep -F 'Plan rejected before publishing generated files' "$TMPDIR/invalid-health-plan.out"
          diff -r "$TMPDIR/previous-generated" generated
        done
      done

      mkdir "$TMPDIR/fresh-provider"
      (
        cd "$TMPDIR/fresh-provider"
        git init -q
        touch flake.nix
        git add flake.nix
        ${cliPkg}/bin/hostenv-provider initialise
        if PATH="$fakeBin:$PATH" NEW_PLAN="$invalidPlan" NEW_STATE="$newState" NEW_FLAKE="$newFlake" \
          ${cliPkg}/bin/hostenv-provider plan > "$TMPDIR/fresh-invalid-health-plan.out" 2>&1; then
          echo "first plan accepted invalid health check settings"
          exit 1
        fi
        grep -F 'Plan rejected before publishing generated files' "$TMPDIR/fresh-invalid-health-plan.out"
        test ! -e generated
        PATH="$fakeBin:$PATH" NEW_PLAN="$newPlan" NEW_STATE="$newState" NEW_FLAKE="$newFlake" NODE_EMPTY=1 \
          ${cliPkg}/bin/hostenv-provider plan
        cmp "$newState" state.json
      )

      for stage in first update last; do
        (
          mkdir "$TMPDIR/$stage"
          cd "$TMPDIR/$stage"
          git init -q
          touch flake.nix
          git add flake.nix
          ${cliPkg}/bin/hostenv-provider initialise
          export PUBLISHER="$PWD" STAGES="$PWD/stages"
          status=0
          PATH="$fakeBin:$PATH" NEW_PLAN="$newPlan" NEW_STATE="$newState" NEW_FLAKE="$newFlake" NODE_EMPTY=1 FAIL_STAGE="$stage" \
            ${cliPkg}/bin/hostenv-provider plan > result 2>&1 || status=$?
          case "$stage" in
            first) expected="first"; message="could not stage the candidate plan" ;;
            update) expected="first update"; message="could not update generated/flake.lock" ;;
            last) expected="first update last"; message="git diff --cached" ;;
          esac
          if [[ $status != 1 || $(paste -sd ' ' stages) != "$expected" ]] ||
              ! grep -Fq "$message" result || ! grep -Eq 'Fixture (Git|Nix) failure' result ||
              ! grep -Fq 'status 42' result; then
            cat result >&2
            echo "Expected plan to stop at $stage with the command error and recovery advice. Exit status was $status." >&2
            exit 1
          fi
          if [[ $stage == last ]]; then
            cmp "$newState" state.json
            cmp "$newFlake" generated/flake.nix
            jq -S . "$newPlan" | cmp - generated/plan.json
            cmp state.json .hostenv-provider/provider-plan/state.json
            test ! -e .hostenv-provider/publication.json
          else
            test ! -e .hostenv-provider/provider-plan
            test ! -e generated
            test ! -e .hostenv-provider/publication.json
          fi
        )
      done

      # DNS is a node-removal safeguard, not a prerequisite for an ordinary
      # replan. A DNS outage must not block planning when the provider inventory
      # is unchanged and valid previous-plan history is available.
      cp generated/plan.json "$TMPDIR/unchanged-plan.json"
      PATH="$fakeBin:$PATH" NEW_PLAN="$TMPDIR/unchanged-plan.json" NEW_STATE="$newState" NEW_FLAKE="$newFlake" DNS_FAIL=1 \
        ${cliPkg}/bin/hostenv-provider plan --dry-run

      # The previous plan is useful evidence when it exists: an environment
      # cannot jump away from a node that disappears in the same plan.
      if PATH="$fakeBin:$PATH" NEW_PLAN="$newPlan" NEW_STATE="$newState" NEW_FLAKE="$newFlake" \
        ${cliPkg}/bin/hostenv-provider plan --dry-run; then
        echo "node disappeared while its previous environment assignment still referenced it"
        exit 1
      fi

      # Even an empty server must be declared retiring first.
      cp generated/plan.json "$TMPDIR/assigned.json"
      jq '.environments["acme-prod"].node = "new-node" | .nodeStatus["old-node"]="active"' \
        "$TMPDIR/assigned.json" >"$TMPDIR/active-plan.json"
      PATH="$fakeBin:$PATH" NEW_PLAN="$TMPDIR/active-plan.json" NEW_STATE="$newState" NEW_FLAKE="$newFlake" \
        ${cliPkg}/bin/hostenv-provider plan
      if PATH="$fakeBin:$PATH" NEW_PLAN="$newPlan" NEW_STATE="$newState" NEW_FLAKE="$newFlake" NODE_EMPTY=1 \
        ${cliPkg}/bin/hostenv-provider plan --dry-run >result 2>&1; then
        echo "Hostenv accepted an empty server without a retirement declaration."
        exit 1
      fi
      grep -F 'provider.nodeStatus.old-node' result

      # A proper drain first moves the environment while keeping the source
      # node in inventory as retiring.
      ${pkgs.jq}/bin/jq \
        '.nodeStatus["old-node"] = "retiring" | .environments["acme-prod"].node = "new-node"' \
        generated/plan.json > "$TMPDIR/retiring-plan.json"
      PATH="$fakeBin:$PATH" NEW_PLAN="$TMPDIR/retiring-plan.json" NEW_STATE="$newState" NEW_FLAKE="$newFlake" \
        ${cliPkg}/bin/hostenv-provider plan
      if PATH="$fakeBin:$PATH" NEW_PLAN="$newPlan" NEW_STATE="$newState" NEW_FLAKE="$newFlake" \
        ${cliPkg}/bin/hostenv-provider plan --dry-run; then
        echo "retiring node with a live Hostenv account was removed"
        exit 1
      fi

      if PATH="$fakeBin:$PATH" NEW_PLAN="$newPlan" NEW_STATE="$newState" NEW_FLAKE="$newFlake" NODE_EMPTY=1 ORPHAN_RUNTIME=1 \
        ${cliPkg}/bin/hostenv-provider plan --dry-run; then
        echo "retiring node with orphan Hostenv runtime was removed"
        exit 1
      fi

      # Even with valid previous-plan history and a clean retiring source,
      # a destination handoff must keep that source in inventory until deploy
      # has cleared the marker.
      if PATH="$fakeBin:$PATH" NEW_PLAN="$newPlan" NEW_STATE="$newState" NEW_FLAKE="$newFlake" NODE_EMPTY=1 HANDOFF_PENDING=1 \
        ${cliPkg}/bin/hostenv-provider plan --dry-run; then
        echo "valid previous plan ignored pending migration handoff"
        exit 1
      fi

      PATH="$fakeBin:$PATH" NEW_PLAN="$newPlan" NEW_STATE="$newState" NEW_FLAKE="$newFlake" NODE_EMPTY=1 \
        ${cliPkg}/bin/hostenv-provider plan --dry-run

      # An account name alone does not establish which hostname it used.
      PATH="$fakeBin:$PATH" NEW_PLAN="$newPlan" NEW_STATE="$newState" NEW_FLAKE="$newFlake" NODE_EMPTY=1 DNS_RETIRED=1 \
        ${cliPkg}/bin/hostenv-provider plan --dry-run 2>result
      if grep -F 'retired.hosting.test' result; then
        echo "Inferred a hostname from the retired account name."
        exit 1
      fi

      # Editing or removing the generated copy cannot erase the retirement
      # or bypass a pending migration on the selected generation.
      for change in missing malformed; do
        if [[ $change == missing ]]; then
          rm generated/plan.json
        else
          printf 'deliberately not JSON\n' > generated/plan.json
        fi
        if PATH="$fakeBin:$PATH" NEW_PLAN="$newPlan" NEW_STATE="$newState" NEW_FLAKE="$newFlake" NODE_EMPTY=1 HANDOFF_PENDING=1 \
          ${cliPkg}/bin/hostenv-provider plan --dry-run >result 2>&1; then
          echo "A $change checkout plan allowed removal during migration"
          exit 1
        fi
        grep -F 'migration clean-up' result
      done

      # DNS is checked before the candidate plan is published. If live Hostenv
      # DNS still identifies a node outside proposed inventory, the old file
      # remains untouched so the failure is repeatable.
      if PATH="$fakeBin:$PATH" NEW_PLAN="$newPlan" NEW_STATE="$newState" NEW_FLAKE="$newFlake" NODE_EMPTY=1 DNS_OLD=1 \
        ${cliPkg}/bin/hostenv-provider plan; then
        echo "plan published despite Hostenv DNS pointing at a removed node"
        exit 1
      fi
      grep -Fxq 'deliberately not JSON' generated/plan.json

      # A DNS transport/server failure is not equivalent to "no removed-node
      # CNAME". The safety check must fail closed and leave the old plan intact.
      if PATH="$fakeBin:$PATH" NEW_PLAN="$newPlan" NEW_STATE="$newState" NEW_FLAKE="$newFlake" NODE_EMPTY=1 DNS_FAIL=1 \
        ${cliPkg}/bin/hostenv-provider plan; then
        echo "plan published despite an indeterminate DNS lookup"
        exit 1
      fi
      grep -Fxq 'deliberately not JSON' generated/plan.json

      # Once the safety checks pass, a non-dry plan atomically replaces the
      # generated plan. No same-directory candidate should remain.
      PATH="$fakeBin:$PATH" NEW_PLAN="$newPlan" NEW_STATE="$newState" NEW_FLAKE="$newFlake" NODE_EMPTY=1 \
        ${cliPkg}/bin/hostenv-provider plan

      ${pkgs.jq}/bin/jq -S . generated/plan.json > "$TMPDIR/published.json"
      ${pkgs.jq}/bin/jq -S . "$newPlan" > "$TMPDIR/expected.json"
      ${pkgs.diffutils}/bin/cmp "$TMPDIR/expected.json" "$TMPDIR/published.json"
      ${pkgs.jq}/bin/jq -e '.retired.uid == 2002' state.json >/dev/null
      test -z "$(find generated -maxdepth 1 -name '.plan.json.tmp-*' -print -quit)"
    )

    echo ok > "$out"
  '';

  provider-cli-dns-backoff = pkgs.runCommand "provider-cli-dns-backoff" { } ''
    set -euo pipefail
    ${ghc}/bin/runghc -i${../hostenv-provider-core} ${src}/TestDnsBackoff.hs
    echo ok > "$out"
  '';
  provider-cli-environment-state = pkgs.runCommand "provider-cli-environment-state" { } ''
    set -euo pipefail
    ${ghc}/bin/runghc -i${../hostenv-provider-core} ${src}/TestEnvironmentState.hs
    echo ok > "$out"
  '';
  provider-cli-migration-handoff = pkgs.runCommand "provider-cli-migration-handoff" { } ''
    set -euo pipefail
    ${ghc}/bin/runghc -i${../hostenv-provider-core} ${src}/TestMigrationHandoff.hs
    echo ok > "$out"
  '';
  provider-cli-deploy-verification = pkgs.runCommand "provider-cli-deploy-verification" {
    nativeBuildInputs = [ pkgs.curl ];
    __darwinAllowLocalNetworking = pkgs.stdenv.hostPlatform.isDarwin;
  } ''
    set -euo pipefail
    ${ghc}/bin/runghc -i${../hostenv-provider-core} ${src}/TestDeployVerification.hs
    export CURL_HOME="$TMPDIR"
    printf '%s\n' location > "$CURL_HOME/.curlrc"
    ${ghc}/bin/runghc -i${../hostenv-provider-core} ${src}/TestDeployVerification.hs loopback
    echo ok > "$out"
  '';
}
