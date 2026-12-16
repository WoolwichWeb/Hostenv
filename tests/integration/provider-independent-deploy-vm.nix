{ pkgs, deploy-rs, hostenvTopLevelModule, targetPkgs ? pkgs }:
let
  system = pkgs.stdenv.hostPlatform.system;
  targetSystem = targetPkgs.stdenv.hostPlatform.system;
  deployPackage = deploy-rs.packages.${system}.deploy-rs;
  targetDeployPackage = deploy-rs.packages.${targetSystem}.deploy-rs;
  provider = pkgs.callPackage ../../packages/hostenv-provider/package.nix { };
  apps = { a-broken = 2000; z-healthy = 2001; };
  node = "test-node";
  domain = "hosting.test";
  runtimeRoot = "/run/hostenv";
  port = 2222;
  sshOpts = [ "-p" (toString port) "-o" "StrictHostKeyChecking=no" "-o" "UserKnownHostsFile=/dev/null" ];
  environments = builtins.mapAttrs (user: uid: {
    inherit node uid;
    hostenv = {
      userName = user;
      runtimeDir = "${runtimeRoot}/user/${user}";
      hostname = "${user}.${domain}";
    };
    virtualHosts = { };
  }) apps;
  plan = pkgs.writers.writeJSON "plan.json" {
    inherit environments;
    hostenvHostname = domain;
    deployUser = "shipper";
    nodeRemoteBuild.${node} = true;
    nodes.${node} = { };
    nodeConnections.${node} = { hostname = "target"; inherit sshOpts; };
  };
  state = pkgs.writers.writeJSON "state.json" (builtins.mapAttrs (userName: uid: {
    inherit userName uid;
    virtualHosts = [ ];
  }) apps);
  tools = pkgs.linkFarm "hostenv-deployment-fixture-tools" {
    bash = targetPkgs.runtimeShell;
    bin = "${targetPkgs.coreutils}/bin";
    activate-rs = "${targetDeployPackage}/bin/activate";
    systemctl = "${targetPkgs.systemd}/bin/systemctl";
    fixtureUnit = targetPkgs.writeText "fixture.service" ''
      [Service]
      ExecStart=${targetPkgs.python3}/bin/python3 ${fixtureServer}
    '';
  };
  directUpload = targetPkgs.writeShellScriptBin "fixture-release" ''
    echo direct
  '';
  fixtureServer = targetPkgs.writeText "fixture-server.py" ''
    from http.server import BaseHTTPRequestHandler
    from pathlib import Path
    from socketserver import UnixStreamServer
    from subprocess import check_output

    home = Path.home()
    socket = Path("${runtimeRoot}/user") / home.name / "fixture.sock"
    release = check_output(["fixture-release"])

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(200)
            self.end_headers()
            self.wfile.write(release)

        def log_message(self, format, *args):
            pass

    socket.unlink(missing_ok=True)
    with UnixStreamServer(str(socket), Handler) as server:
        server.serve_forever()
  '';
  # Evaluate and build the fixture profiles at deploy time, inside the VM.
  flake = pkgs.writeText "deployment-flake.nix" ''
    {
      outputs = { self }:
      let
        # The two test stores already contain these fixture tools. Carry their
        # Nix string context into the generated derivation for sandbox builds.
        tools = builtins.appendContext "${tools}" { "${tools}".path = true; };
        next = builtins.pathExists ./next-generation;
        release = if next then "v2" else "v1";
        mkDerivation = name: script: extra: derivation ({
          inherit name;
          system = ${builtins.toJSON targetSystem};
          builder = "''${tools}/bash";
          args = [ "-e" "-c" script ];
        } // extra);
        bad = mkDerivation "hostenv-fixture-bad-release" "echo v2 > $out" {
          outputHash = "${pkgs.lib.fakeHash}";
          outputHashAlgo = "sha256";
          outputHashMode = "flat";
        };
        profile = user: command: extra: {
          inherit user;
          sshUser = "shipper";
          path = mkDerivation "hostenv-fixture-''${user}-''${release}" (builtins.concatStringsSep "\n" [
            "mkdir -p $out/bin"
            "ln -s ''${tools}/activate-rs $out/activate-rs"
            "cat > $out/bin/fixture-release <<'EOF'"
            "#!''${tools}/bash"
            "echo ''${release}"
            "EOF"
            "chmod +x $out/bin/fixture-release"
            "cat > $out/deploy-rs-activate <<'EOF'"
            "#!''${tools}/bash"
            "set -eu"
            command
            "EOF"
            "chmod +x $out/deploy-rs-activate"
          ]) (extra // { PATH = "''${tools}/bin"; });
        };
        environment = user: uid: extra: profile user (builtins.concatStringsSep "\n" [
          "test \"$(id -un)\" = \"''${user}\""
          "test \"$(cat /etc/hostenv-test-generation)\" = \"''${release}\""
          "export XDG_RUNTIME_DIR=/run/user/''${toString uid}"
          "export DBUS_SESSION_BUS_ADDRESS=unix:path=$XDG_RUNTIME_DIR/bus"
          "mkdir -p \"$HOME/.config/systemd/user\""
          "ln -sfn ''${tools}/fixtureUnit \"$HOME/.config/systemd/user/fixture.service\""
          "''${tools}/systemctl --user daemon-reload"
          "''${tools}/systemctl --user restart fixture.service"
        ]) extra;
      in {
        apps.${system}.deploy-rs = {
          type = "app";
          program = "${deployPackage}/bin/deploy";
        };
        deploy.nodes.${node} = {
          hostname = "target";
          sshOpts = ${pkgs.lib.generators.toPretty { } sshOpts};
          remoteBuild = next;
          profiles = {
            system = profile "root"
              "exec /run/booted-system/specialisation/''${release}/bin/switch-to-configuration test" {}
              // { profilePath = "/nix/var/nix/profiles/fixture-system"; };
            a-broken = environment "a-broken" 2000 (if next then { inherit bad; } else {});
            z-healthy = environment "z-healthy" 2001 {};
          };
        };
      };
    }
  '';
in
pkgs.testers.runNixOSTest {
  name = if targetSystem == system then "provider-independent-deploy-vm-test" else "provider-arm64-deploy-vm-test";
  requiredFeatures.kvm = false;
  node.pkgsReadOnly = false;

  nodes.controller = {
    nix.settings.experimental-features = [ "nix-command" "flakes" ];
    virtualisation = { cores = 2; memorySize = 1536; additionalPaths = [ flake ]; };
    environment.systemPackages = [ provider pkgs.openssh ];
    services.dnsmasq = {
      enable = true;
      settings = {
        no-resolv = true;
        local = [ "/${domain}/" ];
        host-record = [ "${node}.${domain},192.0.2.10" ];
        cname = pkgs.lib.mapAttrsToList (user: _: "${user}.${domain},${node}.${domain}") apps;
      };
    };
  };

  nodes.target = { lib, ... }: lib.optionalAttrs (targetSystem != system) {
    nixpkgs.pkgs = targetPkgs;
  } // {
    imports = [ hostenvTopLevelModule ];
    provider.plan = { inherit environments runtimeRoot; };
    users.groups.nginx = { };
    users.users.shipper = { isNormalUser = true; extraGroups = [ "wheel" ]; };
    services.openssh = { enable = true; ports = [ port ]; };
    security.sudo.wheelNeedsPassword = false;
    nix.settings = {
      experimental-features = [ "nix-command" "flakes" ];
      trusted-users = [ "root" "shipper" ];
      substituters = lib.mkForce [ ];
    };
    virtualisation = { cores = 2; memorySize = 2048; additionalPaths = [ tools directUpload ]; };
    specialisation = pkgs.lib.genAttrs [ "v1" "v2" ] (release: {
      configuration.environment.etc."hostenv-test-generation".text = release;
    });
    environment.systemPackages = [ targetPkgs.curl ];
  };

  testScript = ''
    start_all()
    assert controller.succeed("uname -m").strip() == "${pkgs.stdenv.hostPlatform.parsed.cpu.name}"
    assert target.succeed("uname -m").strip() == "${targetPkgs.stdenv.hostPlatform.parsed.cpu.name}"
    controller.wait_for_unit("dnsmasq.service")
    assert (
        controller.succeed("${pkgs.bind.dnsutils}/bin/dig +short a-broken.${domain} CNAME").strip()
        == "${node}.${domain}."
    )
    target.wait_for_unit("sshd.service")
    for uid in (2000, 2001):
        target.wait_for_unit(f"user@{uid}.service")
    target.succeed("install -d -m 0755 -o a-broken /nix/var/nix/profiles/per-user/a-broken")
    controller.succeed("ssh-keygen -q -t ed25519 -N \"\" -f /root/.ssh/id_ed25519")
    public_key = controller.succeed("cat /root/.ssh/id_ed25519.pub").strip()
    target.succeed("install -d -m 0700 -o shipper /home/shipper/.ssh")
    target.succeed(f"echo '{public_key}' > /home/shipper/.ssh/authorized_keys")
    target.succeed("chown shipper /home/shipper/.ssh/authorized_keys")
    controller.succeed("mkdir -p /root/provider/generated")
    controller.succeed("cp ${flake} /root/provider/generated/flake.nix")
    controller.succeed("cp ${plan} /root/provider/generated/plan.json")
    controller.succeed("cp ${state} /root/provider/state.json")

    deploy = "cd /root/provider && hostenv-provider deploy --skip-verification"

    def profile_path(user):
        if user == "a-broken":
            return f"/nix/var/nix/profiles/per-user/{user}/{user}"
        return f"/home/{user}/.local/state/nix/profiles/{user}"

    def app_state(user, uid, release):
        target.wait_until_succeeds(
            f"test \"$(curl --silent --fail --unix-socket ${runtimeRoot}/user/{user}/fixture.sock http://localhost/)\" = {release}",
            timeout=30,
        )
        pid = target.succeed(
            f"sudo -u {user} env XDG_RUNTIME_DIR=/run/user/{uid} systemctl --user show -p MainPID --value fixture.service"
        ).strip()
        assert int(pid) > 0
        path = target.succeed(f"readlink -e {profile_path(user)}").strip()
        return (path, pid)

    controller.succeed(deploy + " --node=${node} --remote-build 2>&1")
    broken_before = app_state("a-broken", 2000, "v1")
    healthy_before = app_state("z-healthy", 2001, "v1")

    controller.succeed("touch /root/provider/generated/next-generation")
    status, output = controller.execute(deploy + " 2>&1")
    assert status == 1, output
    assert "hash mismatch" in output, output
    assert "System deployment succeeded for ${node}" in output, output
    deploy_command = 'nix run generated/.#deploy-rs -- --skip-checks --checksigs generated/.#"${node}".'
    broken_command = deploy_command + '"a-broken"'
    healthy_command = deploy_command + '"z-healthy"'
    assert any(line.startswith("Command failed") and line.endswith(broken_command) for line in output.splitlines()), output
    activation = "Environment activation succeeded for z-healthy"
    completion = "Environment deployment succeeded for z-healthy"
    assert activation in output and completion in output, output
    assert output.index(activation) < output.index(completion), output
    assert output.index("Running " + broken_command) < output.index("Running " + healthy_command), output
    target.succeed("test \"$(cat /etc/hostenv-test-generation)\" = v2")
    assert app_state("a-broken", 2000, "v1") == broken_before
    healthy_after, _ = app_state("z-healthy", 2001, "v2")
    assert healthy_after != healthy_before[0]
    controller.fail(f"test -e {healthy_after}")

    for user, uid in (("a-broken", 2000), ("z-healthy", 2001)):
        target.succeed(
            f"sudo -u {user} env XDG_RUNTIME_DIR=/run/user/{uid} systemctl --user stop fixture.service"
        )
    # Keep the direct-upload fixture available for the later PATH test.
    target.succeed("nix-store --realise ${directUpload} --add-root /tmp/direct-upload-fixture")
    unrooted_path = target.succeed(
        "printf 'unrooted GC test file' > /tmp/unrooted && nix-store --add /tmp/unrooted"
    ).strip()
    target.succeed("nix-store --gc")
    target.fail(f"test -e {unrooted_path}")

    for profile, expected in (
        (profile_path("a-broken"), broken_before[0]),
        (profile_path("z-healthy"), healthy_after),
        (profile_path("z-healthy") + "-1-link", healthy_before[0]),
    ):
        assert target.succeed(f"readlink -e {profile}").strip() == expected
        target.succeed(f"test -x {expected}/bin/fixture-release")

    for user, uid, release in (("a-broken", 2000, "v1"), ("z-healthy", 2001, "v2")):
        # The service removes any socket left behind by the previous process.
        target.succeed(
            f"sudo -u {user} env XDG_RUNTIME_DIR=/run/user/{uid} systemctl --user start fixture.service"
        )
        app_state(user, uid, release)

    assert target.succeed("sudo -iu z-healthy fixture-release").strip() == "v2"
    target.succeed("sudo -iu z-healthy nix profile install ${directUpload}")
    assert target.succeed("sudo -iu z-healthy fixture-release").strip() == "direct"
    target.succeed(
        "sudo -u z-healthy env XDG_RUNTIME_DIR=/run/user/2001 systemctl --user restart fixture.service"
    )
    assert app_state("z-healthy", 2001, "direct")[0] == healthy_after
  '';
}
