{ pkgs, deploy-rs, provider, service, tack, renewTicket ? false }:
let
  inherit (pkgs.stdenv.hostPlatform) system;
  deploy = deploy-rs.packages.${system}.deploy-rs;
  home = "/home/provider";
  runtime = "/run/hostenv/user/provider";
  stateDir = "${home}/.local/state/hostenv-provider";
  webhook = "project-000000000000000000000000000000000000000000000001";
  remote = "https://source/example/provider.git";
  oldHostname = "provider.hosting.test";
  newHostname = "renamed.hosting.test";
  destinationNode = "destination.east";
  webhookHost = node: if node == "destination" then newHostname else oldHostname;
  configFile = node: pkgs.writers.writeJSON "provider-handoff-${node}-service.json" {
    dataDir = "${home}/repo";
    flakeRoot = ".";
    listenSocket = "${runtime}/provider.sock";
    webhookHost = webhookHost node;
    uiBasePath = "/ui";
    uiBaseUrl = "https://${webhookHost node}";
    dbUri = "host=/run/postgresql dbname=provider user=provider";
    gitlabOAuthSecretsFile = "${stateDir}/gitlab-oauth";
    gitConfigFile = "${stateDir}/gitconfig";
    gitCredentialsFile = "${stateDir}/git-credentials";
    workerGenerationFile = "${stateDir}/worker-generation";
    handoffReservationFile = "${stateDir}/handoff-reservation.json";
    handoffTicketFile = "${runtime}/hostenv-provider-handoff.json";
    serviceProfile = "provider";
    repository = { url = remote; branch = "main"; identity.host = "source"; };
    initialAdmin.username = "admin";
    gitlabHosts = [ "source" ];
  };
  serviceTools = [ pkgs.git pkgs.nix pkgs.openssh pkgs.postgresql pkgs.curl pkgs.bind.dnsutils pkgs.diffutils pkgs.jq tack ];
  serviceCommand = pkgs.writeShellApplication {
    name = "hostenv-provider-handoff";
    runtimeInputs = serviceTools;
    text = ''
      export GIT_SSL_CAINFO=/etc/gitlab-fixture.crt
      export CURL_CA_BUNDLE=/etc/gitlab-fixture.crt
      export SSL_CERT_FILE=/etc/gitlab-fixture.crt
      export CF_API_TOKEN=fixture-cloudflare-token
      read -r machine < /proc/sys/kernel/hostname
      config=${configFile "source"}
      if [[ "$machine" == destination ]]; then
        config=${configFile "destination"}
      fi
      if [[ "''${1:-}" == --receive-handoff-delivery && -f ${runtime}/lose-delivery-receipt ]]; then
        rm ${runtime}/lose-delivery-receipt
        ${service}/bin/hostenv-provider-service "$@" --config "$config"
        exit 75
      fi
      exec ${service}/bin/hostenv-provider-service "$@" --config "$config"
    '';
  };
  profile = name: command: pkgs.linkFarm "provider-handoff-${name}" {
    activate-rs = "${deploy}/bin/activate";
    deploy-rs-activate = pkgs.writeShellScript "provider-handoff-${name}-activate" command;
  };
  prepareSystem = profile "prepare-system" ''
    exec /run/booted-system/specialisation/prepared/bin/switch-to-configuration test
  '';
  retireSystem = profile "retire-system" ''
    exec /run/booted-system/specialisation/retired/bin/switch-to-configuration test
  '';
  serviceProfile = profile "environment" ''
    export XDG_RUNTIME_DIR=/run/user/2000
    export DBUS_SESSION_BUS_ADDRESS=unix:path=$XDG_RUNTIME_DIR/bus
    mkdir -p ${stateDir}
    printf 'fixture\n' > ${stateDir}/worker-generation
    ${pkgs.systemd}/bin/systemctl --user restart provider-web.service provider-proxy.service
  '';
  generatedFlake = pkgs.writeText "deployment-flake.nix" ''
    {
      outputs = { self }: let
        store = path: builtins.appendContext path { "''${path}".path = true; };
        profile = name: original: derivation {
          inherit name;
          system = "${system}";
          builder = "''${store "${pkgs.bash}"}/bin/bash";
          args = [ "-e" "-c" "mkdir -p \"$out\"; ln -s \"$original/activate-rs\" \"$original/deploy-rs-activate\" \"$out/\"" ];
          PATH = "''${store "${pkgs.coreutils}"}/bin";
          original = store original;
        };
        node = hostname: profiles: {
          inherit hostname profiles;
          sshUser = "shipper";
          remoteBuild = true;
          sshOpts = [ "-o" "StrictHostKeyChecking=yes" ];
        };
        root = name: path: { user = "root"; path = profile name path; profilePath = "/nix/var/nix/profiles/fixture-system"; };
      in {
        apps.${system}.deploy-rs = { type = "app"; program = "${deploy}/bin/deploy"; };
        deploy.nodes.source = node "source" { system = root "retire-source" "${retireSystem}"; };
        deploy.nodes."${destinationNode}" = node "destination" {
          system = root "prepare-destination" "${prepareSystem}";
          provider = { user = "provider"; path = profile "provider-environment" "${serviceProfile}"; };
        };
      };
    }
  '';
  providerFlake = pkgs.writeText "provider-flake.nix" ''
    {
      outputs = { self }: {
        lib.provider.tackProjects = {};
      };
    }
  '';
  makePlan = node: pkgs.writers.writeJSON "plan-${node}.json" {
    hostenvHostname = "hosting.test";
    cloudflare.zoneId = "fixture-zone";
    deployUser = "shipper";
    nodes = { source = { }; ${destinationNode} = { }; };
    nodeRemoteBuild = { source = true; ${destinationNode} = true; };
    nodeConnections = {
      source.hostname = "source";
      ${destinationNode}.hostname = "destination";
    };
    environments.provider = {
      node = if node == "destination" then destinationNode else node;
      uid = 2000;
      canonicalHost = webhookHost node;
      providerServiceRepository = { url = remote; branch = "main"; };
      hostenv = { userName = "provider"; runtimeDir = runtime; hostname = "provider.hosting.test"; };
      virtualHosts = { ${oldHostname} = { }; } // pkgs.lib.optionalAttrs (node == "destination") {
        ${newHostname} = { };
      };
    };
  };
  planSource = makePlan "source";
  planDestination = makePlan "destination";
  state = pkgs.writers.writeJSON "provider-handoff-state.json" {
    provider = { userName = "provider"; uid = 2000; virtualHosts = [ ]; };
  };
  gitlabFixture = pkgs.writeText "handoff-gitlab.py" ''
    import base64
    import http.server
    import json
    import os
    from pathlib import Path
    from urllib.parse import parse_qs, urlsplit
    import ssl
    import subprocess
    from dnslib import CNAME, NS, QTYPE, RR
    from dnslib.server import BaseResolver, DNSServer

    records = {host: Path(f"/run/handoff-dns-{host}") for host in ("${oldHostname}", "${newHostname}")}
    for record in records.values():
        record.write_text("source.hosting.test.")

    class DNS(BaseResolver):
        def __init__(self, secondary=False):
            self.secondary = secondary

        def resolve(self, request, handler):
            reply = request.reply(aa=1, ra=1)
            name = str(request.q.qname)
            if name == "hosting.test." and request.q.qtype == QTYPE.NS:
                reply.add_answer(RR(name, QTYPE.NS, rdata=NS("ns.hosting.test."), ttl=1))
                reply.add_answer(RR(name, QTYPE.NS, rdata=NS("ns2.hosting.test."), ttl=1))
            if name.rstrip(".") in records and request.q.qtype == QTYPE.CNAME:
                value = records[name.rstrip(".")].read_text()
                if self.secondary and name == "${oldHostname}." and Path("/run/split-handoff-dns").exists():
                    value = "source.hosting.test."
                    with Path("/run/split-handoff-queries").open("a") as queries:
                        queries.write("old answer\n")
                reply.add_answer(RR(name, QTYPE.CNAME, rdata=CNAME(value), ttl=1))
            return reply

    dns = DNSServer(DNS(), address="127.0.0.1")
    dns.start_thread()
    secondary_dns = DNSServer(DNS(secondary=True), address="127.0.0.2")
    secondary_dns.start_thread()
    import sys
    if "--dns-only" in sys.argv:
        import threading
        threading.Event().wait()

    oauth_serial = Path("/run/oauth-serial")
    oauth_serial.write_text("0")
    access_tokens = ["fixture-provider-token", "fixture-renewed-token", "fixture-destination-token"]

    class GitLab(http.server.BaseHTTPRequestHandler):
        def refresh_oauth(self):
            params = parse_qs(self.rfile.read(int(self.headers["Content-Length"])).decode())
            serial = int(oauth_serial.read_text())
            if (params.get("grant_type") != ["refresh_token"]
                    or params.get("refresh_token") != [f"fixture-refresh-{serial}"]
                    or params.get("redirect_uri") != ["https://provider.hosting.test/ui/oauth/gitlab/callback"]
                    or serial >= 2):
                self.send_error(400)
                return
            serial += 1
            oauth_serial.write_text(str(serial))
            body = json.dumps({"access_token": access_tokens[serial], "expires_in": 7200,
                               "refresh_token": f"fixture-refresh-{serial}"}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def cloudflare(self):
            if self.headers.get("Authorization") != "Bearer fixture-cloudflare-token":
                self.send_error(403)
                return
            if self.command == "PUT":
                item = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                if not Path("/run/allow-handoff-dns").exists():
                    response = {"success": False, "errors": [{"message": "The VM has paused DNS updates."}]}
                else:
                    assert item["name"] in records and item["content"] == "${destinationNode}.hosting.test"
                    record = records[item["name"]]
                    pending = record.with_name(record.name + ".new")
                    pending.write_text(item["content"] + ".")
                    pending.replace(record)
                    response = {"success": True}
            elif self.path.endswith("/fixture-zone"):
                response = {"success": True, "result": {"name": "hosting.test"}}
            else:
                name = parse_qs(urlsplit(self.path).query)["name"][0]
                response = {"success": True, "result": [{"id": name, "type": "CNAME",
                            "name": name, "content": records[name].read_text().rstrip(".")}]}
            data = json.dumps(response).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def serve_git(self):
            if self.path == "/oauth/token" and self.command == "POST":
                self.refresh_oauth()
                return
            if self.path.startswith("/client/v4/zones/fixture-zone"):
                self.cloudflare()
                return
            access = access_tokens[int(oauth_serial.read_text())]
            expected = "Basic " + base64.b64encode(f"oauth2:{access}".encode()).decode()
            if self.headers.get("Authorization") != expected:
                self.send_response(401)
                self.send_header("WWW-Authenticate", 'Basic realm="GitLab fixture"')
                self.end_headers()
                return
            path, _, query = self.path.partition("?")
            prefix = "/example/provider.git/"
            if not path.startswith(prefix):
                self.send_error(404)
                return
            body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
            result = subprocess.run(
                ["${pkgs.git}/bin/git", "http-backend"], input=body, stdout=subprocess.PIPE,
                env={**os.environ, "GIT_PROJECT_ROOT": "/root", "GIT_HTTP_EXPORT_ALL": "1",
                     "PATH_INFO": "/provider-origin/" + path[len(prefix):],
                     "QUERY_STRING": query, "REQUEST_METHOD": self.command,
                     "CONTENT_TYPE": self.headers.get("Content-Type", ""),
                     "CONTENT_LENGTH": str(len(body)), "REMOTE_USER": "fixture"},
                check=True,
            )
            head, data = result.stdout.split(b"\r\n\r\n", 1)
            headers = [line.decode().split(": ", 1) for line in head.split(b"\r\n")]
            self.send_response(next((int(v.split()[0]) for k, v in headers if k == "Status"), 200))
            for name, value in headers:
                if name.lower() not in {"status", "content-length"}:
                    self.send_header(name, value)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        do_GET = serve_git
        do_POST = serve_git
        do_PUT = cloudflare

    server = http.server.ThreadingHTTPServer(("0.0.0.0", 443), GitLab)
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain("/etc/gitlab-fixture.crt", "/root/gitlab-fixture.key")
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    server.serve_forever()
  '';
  account = { config, lib, ... }: {
    users.users.provider = {
      isNormalUser = true;
      uid = 2000;
      linger = if config.users.users.provider.enable then true else null;
    };
    systemd.tmpfiles.rules = lib.optional config.users.users.provider.enable "d ${runtime} 0700 provider users -";
  };
  common = { lib, ... }: {
    environment.systemPackages = serviceTools ++ [ serviceCommand pkgs.openssl pkgs.socat ];
    networking.firewall.allowedTCPPorts = [ 22 443 8080 ];
    services.openssh.enable = true;
    users.mutableUsers = false;
    users.users.shipper = { isNormalUser = true; extraGroups = [ "wheel" ]; };
    security.sudo.wheelNeedsPassword = false;
    nix.settings = {
      experimental-features = [ "nix-command" "flakes" ];
      trusted-users = [ "root" "shipper" "provider" ];
      substituters = lib.mkForce [ ];
    };
    services.postgresql = {
      enable = true;
      ensureDatabases = [ "provider" ];
      ensureUsers = [ { name = "provider"; ensureDBOwnership = true; } ];
    };
    systemd.user.services.provider-web.serviceConfig = {
      ExecStart = "${serviceCommand}/bin/hostenv-provider-handoff";
      Restart = "on-failure";
      RestartSec = "1s";
    };
    systemd.user.services.provider-proxy.serviceConfig.ExecStart =
      "${pkgs.socat}/bin/socat TCP-LISTEN:8080,reuseaddr,fork UNIX-CONNECT:${runtime}/provider.sock";
    systemd.user.services.provider-worker.serviceConfig.ExecStart =
      "${serviceCommand}/bin/hostenv-provider-handoff --worker";
    virtualisation = {
      cores = 2;
      memorySize = 2048;
      additionalPaths = [ deploy prepareSystem retireSystem serviceProfile ];
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "provider-service-handoff";
  requiredFeatures.kvm = false;
  node.pkgsReadOnly = false;
  nodes.source = {
    imports = [ common account ];
    networking.hosts."127.0.0.1" = [ "api.cloudflare.com" "ns.hosting.test" ];
    networking.hosts."127.0.0.2" = [ "ns2.hosting.test" ];
    networking.nameservers = [ "127.0.0.1" ];
    networking.dhcpcd.extraConfig = "nohook resolv.conf";
    specialisation.retired.configuration.users.users.provider.enable = false;
  };
  nodes.destination = {
    imports = [ common ];
    networking.hosts."127.0.0.1" = [ "ns.hosting.test" ];
    networking.hosts."127.0.0.2" = [ "ns2.hosting.test" ];
    networking.nameservers = [ "127.0.0.1" ];
    networking.dhcpcd.extraConfig = "nohook resolv.conf";
    specialisation.prepared.configuration = account;
  };
  testScript = ''
    from datetime import timedelta
    import shlex
    import re
    from urllib.parse import urlencode

    start_all()
    for machine in (source, destination):
        machine.wait_for_unit("sshd.service")
        machine.wait_for_unit("postgresql.service")

    def as_provider(command):
        return f"sudo -H -u provider -- bash -lc {shlex.quote(command)}"

    source.succeed("""
      openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=source \
        -addext subjectAltName=DNS:source,DNS:api.cloudflare.com -keyout /root/gitlab-fixture.key -out /etc/gitlab-fixture.crt
      git init --bare -b main /root/provider-origin
      install -d -o provider -g users ${home}/repo ${home}/.local ${home}/.local/state ${stateDir}
      install -m 0600 -o provider -g users /dev/null ${stateDir}/gitlab-oauth
      printf 'client_id=fixture\nclient_secret=fixture\n' > ${stateDir}/gitlab-oauth
      systemd-run --unit=gitlab-fixture ${pkgs.python3.withPackages (p: [ p.dnslib ])}/bin/python3 ${gitlabFixture}
    """)
    source.wait_until_succeeds("dig +short provider.hosting.test CNAME | grep -Fx source.hosting.test.", timeout=timedelta(seconds=30))
    cert = source.succeed("cat /etc/gitlab-fixture.crt")
    destination.succeed("printf %s " + shlex.quote(cert) + " > /etc/gitlab-fixture.crt")
    source.succeed(as_provider("""
      cd ${home}/repo
      git init -b main
      mkdir -p generated .tack
      cp ${providerFlake} flake.nix
      cp ${generatedFlake} generated/flake.nix
      cp ${planSource} generated/plan.json
      cp ${state} state.json
      touch .tack/default.nix .tack/pins.toml
      printf '{}\n' > .tack/pins.lock.json
      git add .
      git -c user.name=Fixture -c user.email=fixture@example.test commit -m 'Place the provider service on the source.'
      git remote add origin ${remote}
    """))
    source.succeed("git -c safe.directory=${home}/repo --git-dir=/root/provider-origin fetch ${home}/repo HEAD:refs/heads/main")
    source.succeed(as_provider("""
      install -d -m 0700 ${stateDir}/deployment-ssh ~/.ssh
      ssh-keygen -q -t ed25519 -N "" -f ${stateDir}/deployment-ssh/id_ed25519
      ln -s ${stateDir}/deployment-ssh/id_ed25519 ~/.ssh/id_ed25519
    """))
    source.succeed("systemctl --user --machine=provider@.host start provider-web.service provider-proxy.service")
    source.wait_until_succeeds("curl --fail --silent http://source:8080/ui/login")
    source.succeed(as_provider("""
      psql -h /run/postgresql -v ON_ERROR_STOP=1 <<'SQL'
      INSERT INTO users (gitlab_host, gitlab_user_id, username, name, role)
      VALUES ('source', 1, 'admin', 'Fixture Admin', 'admin');
      INSERT INTO sessions (id, user_id, csrf_token, expires_at) VALUES ('review', 1, 'fixture', now() + interval '1 day');
      INSERT INTO provider_git_account VALUES ('${remote}', 1);
      INSERT INTO gitlab_tokens (user_id, git_host, token, scopes, refresh_token, expires_at, oauth_redirect_uri)
      VALUES (1, 'source', 'fixture-provider-token', 'api read_repository', 'fixture-refresh-0', now() + interval '1 hour',
              'https://provider.hosting.test/ui/oauth/gitlab/callback');
      INSERT INTO repository_permissions (provider_url,consumer,git_host,repo_path,repo_id,connection_id)
      VALUES ('${remote}', 'fixture__site', 'source', 'example/site', 2, 1);
      INSERT INTO projects (org, project, git_host, repo_id, repo_url, repo_path, flake_input, webhook_address)
      VALUES ('fixture', 'site', 'source', 2, 'https://source/example/site.git', 'example/site', 'fixture__site', '${webhook}');
      INSERT INTO webhooks (project_id, secret, webhook_url) VALUES (1, 'fixture-webhook', 'https://${oldHostname}/webhook/${webhook}');
    SQL
    """))

    # Compare both keys with the VM consoles before authorising sign-in.
    access = "curl --silent --fail --cookie hostenv_session=review http://source:8080/ui/host-keys"
    for machine in (source, destination):
        output = machine.succeed("ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub").strip()
        fingerprint = output.split()[1]
        forms = re.findall(r'<form [^>]*class="comparison">(.*?)</form>', source.succeed(access), re.S)
        fields = [dict(re.findall(r'type="hidden" name="(\w+)" value="([^"]*)"', form)) for form in forms]
        [reviewed_key] = [fields_for_key for fields_for_key in fields if fields_for_key["fingerprint"] == fingerprint]
        reviewed_key.update(action="approve", console=output)
        result = source.succeed(access + " --location --max-redirs 1 --data " + shlex.quote(urlencode(reviewed_key)))
        assert "Hostenv saved the host key" in result and "Sign-in refused" in result, result
    source.succeed("systemctl --user --machine=provider@.host restart provider-web.service")
    source.wait_until_succeeds("curl --fail --silent http://source:8080/ui/login")
    key = source.succeed("cat ${stateDir}/deployment-ssh/id_ed25519.pub")
    for machine in (source, destination):
        machine.succeed("install -d -m 0700 -o shipper -g users /home/shipper/.ssh")
        machine.succeed("printf %s " + shlex.quote(key) + " > /home/shipper/.ssh/authorized_keys")
        machine.succeed("chown shipper:users /home/shipper/.ssh/authorized_keys")
        expected_count = 1 if machine == source else 2
        source.wait_until_succeeds(as_provider(
            f"psql -h /run/postgresql -Atc 'SELECT count(*) FROM provider_ssh_success' | grep -Fx {expected_count}"
        ))
    assert "Deployment access verified" in source.succeed(access + "?status")

    def deliver(machine, expected):
        status = source.succeed(
            f"curl --silent --output /dev/null --write-out '%{{http_code}}' "
            f"-H 'Content-Type: application/json' -H 'X-Gitlab-Token: fixture-webhook' "
            f"--data '{{}}' http://{machine}:8080/webhook/${webhook}"
        )
        assert status == str(expected), (machine, status, expected)

    deliver("source", 202)
    source.succeed(as_provider("""
      psql -h /run/postgresql -v ON_ERROR_STOP=1 <<'SQL'
      UPDATE webhook_events SET waiting_for_host_key = TRUE, pending_ssh = '[["${destinationNode}","shipper@destination",[]]]';
    SQL
    """))
    base = source.succeed(as_provider("git -C ${home}/repo rev-parse HEAD")).strip()
    reviewed = source.succeed(as_provider("""
      set -euo pipefail
      git -C ${home}/repo worktree add -b reviewed ${home}/review
      cd ${home}/review
      ${provider}/bin/hostenv-provider adopt
      git show :state.json | cmp - state.json
      cp --remove-destination ${planDestination} generated/plan.json
      git -c user.name=Fixture -c user.email=fixture@example.test commit -am 'Move the provider service.'
      git rev-parse HEAD
    """)).splitlines()[-1]
    ticket = "${stateDir}/fixture-source-ticket.json"
    source.succeed(as_provider(f"umask 077; hostenv-provider-handoff --begin-handoff {base} {reviewed} --deadline-seconds 4 > {ticket}"))
    expired = source.succeed(as_provider(f"jq -er .handoff {ticket}")).strip()
    source.succeed("systemctl --user --machine=provider@.host start provider-worker.service")
    source.wait_until_succeeds(as_provider("psql -h /run/postgresql -Atc 'SELECT phase FROM provider_handoff_source' | grep -Fx cancelled"))
    source.succeed("systemctl --user --machine=provider@.host stop provider-worker.service")
    source.fail(as_provider(
        f"jq -er .token {ticket} | hostenv-provider-handoff --publish-handoff {expired} {reviewed} ${destinationNode}"
    ))
    assert source.succeed("git --git-dir=/root/provider-origin rev-parse main").strip() == base
    source.succeed(as_provider(f"umask 077; hostenv-provider-handoff --begin-handoff {base} {reviewed} > {ticket}"))
    handoff = source.succeed(as_provider(f"jq -er .handoff {ticket}")).strip()
    deliver("source", 202)
    source.succeed(as_provider(f"cd ${home}/review && ${provider}/bin/hostenv-provider deploy --prepare-provider-handoff {ticket}"))
    destination.wait_for_unit("user@2000.service")
    source.succeed(as_provider(
        f"jq -er .token {ticket} | hostenv-provider-handoff --stage-handoff-data {handoff} {reviewed} ${destinationNode}"
    ))
    destination.wait_until_succeeds(f"test \"$(sudo -H -u provider git -C ${home}/repo rev-parse HEAD)\" = {reviewed}")
    deliver("destination", 503)
    source.succeed(as_provider("psql -h /run/postgresql -c 'UPDATE gitlab_tokens SET expires_at = now()'"))
    assert source.succeed("git --git-dir=/root/provider-origin rev-parse main").strip() == base
    publish = as_provider(
        f"jq -er .token {ticket} | hostenv-provider-handoff --publish-handoff {handoff} {reviewed} ${destinationNode}"
    )
    competitor = source.succeed(
        f"git --git-dir=/root/provider-origin -c user.name=Fixture -c user.email=fixture@example.test "
        f"commit-tree {base}^{{tree}} -p {base} -m 'Competing provider change.'"
    ).strip()
    source.succeed(f"git --git-dir=/root/provider-origin update-ref refs/heads/main {competitor} {base}")
    source.fail(publish)
    assert source.succeed("git --git-dir=/root/provider-origin rev-parse main").strip() == competitor
    source.succeed(f"git --git-dir=/root/provider-origin update-ref refs/heads/main {base} {competitor}")
    source.succeed(publish)
    source.succeed(as_provider(f"jq -e --slurpfile issued {ticket} '. == $issued[0]' ${stateDir}/handoff-reservation.json.source"))
    ${pkgs.lib.optionalString renewTicket ''
    source.succeed(as_provider("psql -h /run/postgresql -c \"UPDATE provider_handoff_source SET deadline = clock_timestamp() - interval '1 second'\""))
    for machine in (source, destination):
        machine.succeed("systemctl --user --machine=provider@.host restart provider-web.service")
        machine.wait_until_succeeds("curl --fail --silent http://localhost:8080/ui/login", timeout=timedelta(seconds=40))
        machine.succeed("systemctl --user --machine=provider@.host start provider-worker.service")
    destination.wait_until_succeeds(
        "journalctl --no-pager _SYSTEMD_USER_UNIT=provider-worker.service | grep -F 'The provider service handoff deadline expired'",
        timeout=timedelta(seconds=45),
    )
    source.wait_until_succeeds(as_provider("psql -h /run/postgresql -Atc 'SELECT state FROM provider_queue_state' | grep -Fx buffering"))
    destination.wait_until_succeeds(as_provider("psql -h /run/postgresql -Atc 'SELECT state FROM provider_queue_state' | grep -Fx closed"))
    deliver("destination", 503)
    for machine in (source, destination):
        machine.succeed("systemctl --user --machine=provider@.host stop provider-worker.service")
    destination.fail(as_provider("hostenv-provider-handoff --take-over-handoff ${runtime}/hostenv-provider-handoff.json"))
    source.fail(as_provider(f"hostenv-provider-handoff --resume-restored-handoff-source {handoff} {reviewed}"))
    source.succeed(as_provider(f"hostenv-provider-handoff --renew-published-handoff {handoff} {reviewed}"))
    source.fail(as_provider(
        f"jq -er .token {ticket} | hostenv-provider-handoff --transfer-handoff {handoff} {reviewed} ${destinationNode}"
    ))
    ''}
    ticket = "${stateDir}/handoff-reservation.json.source"
    destination.succeed(as_provider("hostenv-provider-handoff --take-over-handoff ${runtime}/hostenv-provider-handoff.json"))
    destination.succeed(as_provider("psql -h /run/postgresql -Atc 'SELECT consumer, repo_path, repo_id, connection_id FROM repository_permissions' | grep -Fx 'fixture__site|example/site|2|1'"))
    destination.succeed(as_provider("psql -h /run/postgresql -Atc 'SELECT refresh_token FROM gitlab_tokens ORDER BY id DESC LIMIT 1' | grep -Fx fixture-refresh-1"))
    destination.succeed(as_provider("psql -h /run/postgresql -c 'UPDATE gitlab_tokens SET expires_at = now()'"))
    destination.wait_until_succeeds("curl --fail --silent http://destination:8080/ui/login")
    deliver("destination", 202)
    destination.succeed(as_provider("touch ${runtime}/lose-delivery-receipt"))
    drain = as_provider(
        f"jq -er .token {ticket} | hostenv-provider-handoff --drain-handoff {handoff} {reviewed} ${destinationNode}"
    )
    source.fail(drain)
    source.succeed(as_provider("psql -h /run/postgresql -Atc 'SELECT count(*) FROM provider_delivery_buffer' | grep -Fx 1"))
    destination.succeed(as_provider("psql -h /run/postgresql -Atc 'SELECT count(*) FROM provider_forwarded_delivery' | grep -Fx 1"))
    source.succeed(drain)
    source.succeed("getent passwd provider")
    source.succeed("systemctl --user --machine=provider@.host start provider-worker.service")
    source.wait_until_succeeds(as_provider("psql -h /run/postgresql -Atc 'SELECT operator_detail FROM provider_handoff_source' | grep -F 'The VM has paused DNS updates.'"), timeout=timedelta(seconds=100))
    deliver("source", 202)
    source.succeed("getent passwd provider")
    # DNS initially appears correct through the recursive resolver, while the
    # second authoritative server still serves the old webhook target.
    source.succeed("touch /run/allow-handoff-dns /run/split-handoff-dns")
    for host in ("${oldHostname}", "${newHostname}"):
        source.succeed(f"echo ${destinationNode}.hosting.test. > /run/handoff-dns-{host}")
    source.wait_until_succeeds(
        "test -f /run/split-handoff-queries && test \"$(wc -l < /run/split-handoff-queries)\" -ge 2",
        timeout=timedelta(seconds=70),
    )
    source.succeed(as_provider("psql -h /run/postgresql -Atc \"SELECT NOT drain_completed AND state = 'buffering' FROM provider_handoff_source JOIN provider_queue_state USING (singleton)\" | grep -Fx t"))
    source.succeed("grep -Fx 2 /run/oauth-serial")
    source.succeed("rm /run/split-handoff-dns")
    source.wait_until_succeeds(as_provider("psql -h /run/postgresql -Atc \"SELECT drain_completed AND state = 'closed' FROM provider_handoff_source JOIN provider_queue_state USING (singleton)\" | grep -Fx t"), timeout=timedelta(seconds=100))
    deliver("source", 503)
    for host in ("${oldHostname}", "${newHostname}"):
        assert source.succeed(f"dig +short {host} CNAME").strip() == "${destinationNode}.hosting.test."
    destination.succeed(as_provider("psql -h /run/postgresql -Atc 'SELECT count(*) FROM provider_forwarded_delivery' | grep -Fx 2"))
    destination.succeed(as_provider("psql -h /run/postgresql -Atc 'SELECT waiting_for_host_key AND generation = 4 FROM webhook_events' | grep -Fx t"))
    # Simulate DNS pointing back to the source between draining and retirement.
    destination.succeed("systemd-run --unit=dns-fixture ${pkgs.python3.withPackages (p: [ p.dnslib ])}/bin/python3 ${gitlabFixture} --dns-only")
    destination.succeed("systemctl --user --machine=provider@.host start provider-worker.service")
    destination.wait_until_succeeds(as_provider("psql -h /run/postgresql -Atc 'SELECT retirement_error FROM provider_handoff_destination' | grep -F 'on all authoritative nameservers'"), timeout=timedelta(seconds=100))
    source.succeed("id provider")
    for host in ("${oldHostname}", "${newHostname}"):
        destination.succeed(f"printf %s ${destinationNode}.hosting.test. > /run/handoff-dns-{host}")
        for ns in ("127.0.0.1", "127.0.0.2"):
            answer = destination.succeed(f"dig +short @{ns} {host} CNAME").strip()
            assert answer == "${destinationNode}.hosting.test.", (ns, host, answer)
    destination.succeed(as_provider("psql -h /run/postgresql -c 'UPDATE provider_handoff_destination SET retirement_retry_at = NULL'"))
    try:
        destination.wait_until_succeeds(as_provider("psql -h /run/postgresql -Atc \"SELECT retired AND state = 'open' FROM provider_handoff_destination JOIN provider_queue_state USING (singleton)\" | grep -Fx t"), timeout=timedelta(seconds=100))
    except Exception:
        print(destination.succeed(as_provider("psql -h /run/postgresql -Atc 'SELECT retirement_error FROM provider_handoff_destination'")))
        raise
    destination.succeed("systemctl --user --machine=provider@.host stop provider-worker.service")
    review = "curl --fail --silent --cookie hostenv_session=review http://destination:8080/ui/host-keys"
    page = destination.succeed(review)
    assert "${destinationNode} · SSH access verified" in page, page
    assert "Retry will queue Project fixture/site." in page, page
    assert "Hostenv can connect to ${destinationNode}." in page, page
    assert 'name="action" value="retry"' in page, page
    destination.succeed(review + " --data 'csrf=fixture&action=retry'")
    destination.succeed(as_provider("psql -h /run/postgresql -Atc 'SELECT NOT waiting_for_host_key AND pending_ssh IS NULL AND generation = 4 FROM webhook_events' | grep -Fx t"))
    source.fail("getent passwd provider")
  '';
}
