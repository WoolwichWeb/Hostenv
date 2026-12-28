{ pkgs, deploy-rs, provider, service, tack, renewTicket ? false }:
let
  inherit (pkgs.stdenv.hostPlatform) system;
  deploy = deploy-rs.packages.${system}.deploy-rs;
  home = "/home/provider";
  runtime = "/run/hostenv/user/provider";
  stateDir = "${home}/.local/state/hostenv-provider";
  handoffState = if renewTicket then "${home}/.local/move-state" else "${home}/.local/state";
  reservation = "${handoffState}/hostenv-provider/handoff-reservation.json";
  webhook = "project-000000000000000000000000000000000000000000000001";
  remote = "https://source/example/provider.git";
  oldHostname = "provider.hosting.test";
  newHostname = "renamed.hosting.test";
  destinationNode = "destination.east";
  webhookHost = node: if renewTicket && node == "destination" then newHostname else oldHostname;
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
    handoffDirectories = { stateDir = handoffState; runtimeDir = runtime; };
    serviceProfile = "provider";
    repository = { url = remote; branch = "main"; identity.host = "source"; };
    initialAdmin.username = "admin";
    gitlabHosts = [ "source" ];
  };
  fixtureGhc = (import ../../lib/haskell-packages.nix pkgs).ghcWithPackages (p: [
    (pkgs.callPackage ../../packages/provider/core/package.nix { })
    (pkgs.callPackage ../../packages/provider/operations/package.nix { })
  ] ++ map (name: p.${name}) service.haskellDeps);
  fixture = pkgs.runCommand "provider-handoff-fixture" { nativeBuildInputs = [ fixtureGhc ]; } ''
    cp -R ${service.src}/db .
    ghc -XGHC2021 -XOverloadedRecordDot -XOverloadedStrings -XLambdaCase -XDerivingStrategies \
      -hide-all-packages -package base -package bytestring -package text -package transformers \
      -package containers -package aeson -package time -package cryptonite -package memory \
      -package filepath -package directory -package temporary -package typed-process -package template-haskell \
      -package postgresql-simple -package postgresql-libpq -package uuid-types \
      -package hostenv-provider-core -package hostenv-provider-operations -idb -outputdir build ${./provider-handoff-fixture.hs} -o "$out"
  '';
  browser = pkgs.writeShellScript "follow-provider" ''
    export PLAYWRIGHT_CORE=${pkgs.playwright-driver}
    export CHROMIUM=${pkgs.playwright-driver.components.chromium-headless-shell}/chrome-headless-shell-linux64/chrome-headless-shell
    export FONTCONFIG_FILE=${pkgs.makeFontsConf { fontDirectories = [ pkgs.dejavu_fonts ]; }}
    exec ${pkgs.nodejs}/bin/node ${./provider-handoff-client.cjs} "$@"
  '';
  serviceTools = [ pkgs.git pkgs.nix pkgs.openssh pkgs.postgresql pkgs.curl pkgs.bind.dnsutils pkgs.diffutils pkgs.jq tack ];
  interruptedSwitch = pkgs.writeShellScriptBin "nix-env" ''
    if [[ "''${3:-}" == --set && -f ${runtime}/interrupt-switch ]]; then
      rm ${runtime}/interrupt-switch
      # Preserve exactly the state between creating the new numbered
      # generation and switching the selected profile.
      nix-store --realise "$4" --add-root "$2-13-link"
      exit 75
    fi
    exec ${pkgs.nix}/bin/nix-env "$@"
  '';
  serviceCommand = pkgs.writeShellApplication {
    name = "hostenv-provider-handoff";
    runtimeInputs = [ interruptedSwitch ] ++ serviceTools;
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
      # Match the test-only view dependencies on both servers before
      # comparing schema dumps. The first credential import installs the schema.
      if [[ "''${1:-}" == --restore-handoff-snapshot && $(psql -h /run/postgresql -XAtc "SELECT to_regnamespace('fixture') IS NULL") == t ]]; then
        PGOPTIONS="-csearch_path=fixture,public,local,deployment,repository,identity,handoff" \
          psql -h /run/postgresql -Xq -v ON_ERROR_STOP=1 -f ${../../packages/provider/service/test/service-fixture.sql} </dev/null
      fi
      if [[ "''${1:-}" == --import-handoff-checkout && -f ${runtime}/withhold-generation ]]; then
        read -r path < ${runtime}/withhold-generation
        rm ${runtime}/withhold-generation
        nix-store --delete "$path"
      fi
      if [[ "''${1:-}" == --import-handoff-checkout && -f ${runtime}/lose-import-reply ]]; then
        rm ${runtime}/lose-import-reply
        ${service}/bin/hostenv-provider-service "$@" --config "$config"
        exit 75
      fi
      if [[ "''${1:-}" == --transfer-handoff && -f ${runtime}/lose-transfer-reply ]]; then
        rm ${runtime}/lose-transfer-reply
        ${service}/bin/hostenv-provider-service "$@" --config "$config" >/dev/null
        exit 75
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
  # This independent system profile runs on the shop VM. It keeps
  # the same configuration and SSH connection when the provider moves.
  shopSystem = profile "shop-system" ''
    if test ! -e /run/allow-shop; then
      touch /run/shop-started
      while test ! -e /run/interrupt-shop; do sleep 0.1; done
      exit 1
    fi
    echo shop >> /run/shop-activations
  '';
  shopApp = profile "storefront" ''
    echo active >> /home/storefront/activations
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
        deploy.nodes.shop = node "shop" {
          storefront = { user = "storefront"; path = profile "storefront" "${shopApp}"; };
          system = (root "shop-system" "${shopSystem}") // { profilePath = "/nix/var/nix/profiles/shop-system"; };
        };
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
        lib.provider.pinBackend = "tack";
        lib.provider.tackProjects = {};
        lib.provider.tackPinDeclarations.${system} = {};
        lib.provider.planPaths.${system} = {
          plan = builtins.toFile "plan.json" (builtins.readFile ./desired.json);
          state = builtins.toFile "state.json" (builtins.readFile ./state.json);
          flake = builtins.toFile "flake.nix" (builtins.readFile ./generated/flake.nix);
        };
        lib.provider.deployment.publisher = "service";
      };
    }
  '';
  makePlan = node: pkgs.writers.writeJSON "plan-${node}.json" {
    projectInputs = [ ];
    hostenvHostname = "hosting.test";
    cloudflare.zoneId = "fixture-zone";
    deployUser = "shipper";
    nodes = { shop = { }; source = { }; ${destinationNode} = { }; };
    nodeRemoteBuild = { shop = true; source = true; ${destinationNode} = true; };
    nodeConnections = {
      shop.hostname = "shop";
      source.hostname = "source";
      ${destinationNode}.hostname = "destination";
    };
    environments.storefront = {
      node = "shop";
      uid = 2050;
      canonicalHost = "storefront.hosting.test";
      hostenv = { userName = "storefront"; runtimeDir = "/run/hostenv/user/storefront"; hostname = "storefront.hosting.test"; };
      virtualHosts."storefront.hosting.test" = { };
    };
    environments.provider = {
      node = if node == "destination" then destinationNode else node;
      uid = 2000;
      canonicalHost = webhookHost node;
      providerServiceRepository = { url = remote; branch = "main"; };
      hostenv = { userName = "provider"; stateDir = handoffState; runtimeDir = runtime; hostname = "provider.hosting.test"; };
      virtualHosts = { ${oldHostname} = { }; } // pkgs.lib.optionalAttrs (node == "destination") {
        ${newHostname} = { };
      };
    };
  };
  planSource = makePlan "source";
  planDestination = makePlan "destination";
  state = pkgs.writers.writeJSON "provider-handoff-state.json" {
    storefront = { userName = "storefront"; uid = 2050; virtualHosts = [ "storefront.hosting.test" ]; };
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

    records = {host: Path(f"/run/handoff-dns-{host}") for host in ("${oldHostname}", "${newHostname}", "storefront.hosting.test")}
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
    destination = "--dns-only" in sys.argv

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
                    expected = "shop.hosting.test" if item["name"] == "storefront.hosting.test" else "${destinationNode}.hosting.test"
                    assert item["name"] in records and item["content"] == expected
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

    server = http.server.ThreadingHTTPServer(("127.0.0.2" if destination else "0.0.0.0", 443), GitLab)
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain("/run/shop-api.crt" if destination else "/etc/gitlab-fixture.crt", "/root/gitlab-fixture.key")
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
  # Keep the fixed test tools and activation inputs available across
  # collection. The service must protect all generations created by the VM.
  handoffTools = pkgs.linkFarm "handoff-tools" ({
    inherit fixture provider deploy prepareSystem retireSystem shopSystem shopApp serviceProfile gitlabFixture;
    dns = pkgs.python3.withPackages (p: [ p.dnslib ]);
  } // pkgs.lib.optionalAttrs (!renewTicket) { inherit browser; reports = ./provider-reports.sql; });
  common = { lib, ... }: {
    environment.systemPackages = serviceTools ++ [ (pkgs.callPackage ../../packages/provider/ui/test/client.nix { }) serviceCommand pkgs.openssl pkgs.socat ];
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
      additionalPaths = [ deploy prepareSystem retireSystem shopSystem shopApp serviceProfile ];
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "provider-service-handoff";
  requiredFeatures.kvm = false;
  node.pkgsReadOnly = false;
  nodes.shop = {
    imports = [ common ];
    users.users.storefront = { isNormalUser = true; uid = 2050; };
  };
  nodes.source = {
    imports = [ common account ];
    environment.etc."handoff-tools".source = handoffTools;
    networking.hosts."127.0.0.1" = [ "api.cloudflare.com" "ns.hosting.test" ];
    networking.hosts."127.0.0.2" = [ "ns2.hosting.test" ];
    networking.nameservers = [ "127.0.0.1" ];
    networking.dhcpcd.extraConfig = "nohook resolv.conf";
    specialisation.retired.configuration.users.users.provider.enable = false;
  };
  nodes.destination = {
    imports = [ common ];
    networking.hosts."127.0.0.1" = [ "ns.hosting.test" oldHostname ];
    environment.etc."handoff-tools".source = handoffTools;
    networking.hosts."127.0.0.2" = [ "ns2.hosting.test" "api.cloudflare.com" ];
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
    for machine in (source, destination, shop):
        machine.wait_for_unit("sshd.service")
        machine.wait_for_unit("postgresql.service")

    def as_provider(command):
        # The fixture also exercises credential renewal through psql.
        key = "${builtins.hashString "sha256" "hostenv.gitlab.credentials/fixture"}"
        return f"sudo -H -u provider -- env PGOPTIONS='-chostenv.credential_key={key} -csearch_path=fixture,public,local,deployment,repository,identity,handoff' bash -lc {shlex.quote(command)}"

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
      cp ${planSource} desired.json
      jq '.retired = {userName:"retired",uid:2100,virtualHosts:["retired.example.test"]}' ${state} >state.json
      touch .tack/default.nix
      printf '%s\n' '[inputs.provider.env-provider]' 'url = "path:./generated"' 'flake = false' '[inputs.provider.env-storefront]' 'url = "path:./generated"' 'flake = false' > .tack/pins.toml
      echo '{"$declared":{"env-provider":"path:./generated","env-storefront":"path:./generated"},"env-provider":{"type":"path","path":"../generated"},"env-storefront":{"type":"path","path":"../generated"}}' > .tack/pins.lock.json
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
      set -eu
      ${fixture} setup ${webhook} https://${oldHostname}/webhook/${webhook}
      psql -h /run/postgresql -v ON_ERROR_STOP=1 -f ${../../packages/provider/service/test/service-fixture.sql}
    """))

    # Compare one set of offers with all three consoles. Opening the review
    # again for each key can trigger sshd's limit on unauthenticated scans.
    admin = "admin-client --unix-socket ${runtime}/provider.sock --fail --cookie hostenv_session=review "
    access = admin + "http://localhost/ui/host-keys"
    forms = re.findall(r'<form [^>]*class="comparison"[^>]*>(.*?)</form>', source.succeed(access), re.S)
    fields = [dict(re.findall(r'type="hidden" name="(\w+)" value="([^"]*)"', form)) for form in forms]
    receipts = []
    for machine in (source, destination, shop):
        output = machine.succeed("ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub").strip()
        fingerprint = output.split()[1]
        reviewed_key = next(form for form in fields if form["fingerprint"] == fingerprint)
        reviewed_key.update(csrf="fixture", action="approve", console=output)
        receipt = source.succeed(access + " --write-out '%{redirect_url}' --data " + shlex.quote(urlencode(reviewed_key)))
        assert receipt.startswith("http://localhost/ui/host-keys?saved="), receipt
        receipts.append(receipt)
    for receipt in receipts:
        result = source.succeed(admin + shlex.quote(receipt))
        assert "Hostenv saved the host key" in result and "Sign-in refused" in result, result
    source.succeed("systemctl --user --machine=provider@.host restart provider-web.service")
    source.wait_until_succeeds("curl --fail --silent http://source:8080/ui/login")
    key = source.succeed("cat ${stateDir}/deployment-ssh/id_ed25519.pub")
    for machine in (source, destination, shop):
        machine.succeed("install -d -m 0700 -o shipper -g users /home/shipper/.ssh")
        machine.succeed("printf %s " + shlex.quote(key) + " > /home/shipper/.ssh/authorized_keys")
        machine.succeed("chown shipper:users /home/shipper/.ssh/authorized_keys")
        expected_count = 1 if machine == source else 2 if machine == destination else 3
        source.wait_until_succeeds(as_provider(
            f"psql -h /run/postgresql -Atc 'SELECT count(*) FROM provider_ssh_success' | grep -Fx {expected_count}"
        ))
    assert "Deployment access verified" in source.succeed(access + "?status")

    def deliver(machine, expected, delivery=None):
        notification = f"-H 'X-Gitlab-Event-UUID: {delivery}' " if delivery else ""
        status = source.succeed(
            f"curl --silent --output /dev/null --write-out '%{{http_code}}' "
            f"-H 'Content-Type: application/json' -H 'X-Gitlab-Token: fixture-webhook' "
            f"{notification}--data '{{}}' http://{machine}:8080/webhook/${webhook}"
        )
        assert status == str(expected), (machine, status, expected)

    deliver("source", 202, "initial-push")
    deliver("source", 202, "initial-push")
    source.succeed(as_provider("""
      psql -h /run/postgresql -v ON_ERROR_STOP=1 <<'SQL'
      INSERT INTO deployment.holds(provider_id,operation_id,reason)
        SELECT provider_id,operation_id,'ssh' FROM deployment.next_deliveries WHERE queue_number IS NOT NULL RETURNING id AS hold \\gset
      INSERT INTO deployment.waiting_connections(provider_id,hold_id,position,server_name,destination)
        SELECT provider_id,:'hold',1,'${destinationNode}','shipper@destination' FROM repository.configuration;
      UPDATE webhook_events SET waiting_for_host_key=true,ssh_hold_id=:'hold';
    SQL
    """))
    # A rollback can leave the selected number below the newest publication.
    # In the second run, exercise an actual restore with later reservations.
    profile = "${home}/repo/.hostenv-provider/provider-plan"
    source.succeed(as_provider("""
      set -eu
      cd ${home}/repo
      mkdir -p .hostenv-provider
      profile=$PWD/.hostenv-provider/provider-plan
      mkdir -p ~/generation/generated
      cp -r flake.nix desired.json .tack generated ~/generation/
      cp ${state} ~/generation/state.json
      echo '"generated"' > ~/generation/generated/entry-point.json
      git rev-parse HEAD > ~/generation/generated/provider-revision
      old=$(nix store add-path --name hostenv-provider ~/generation)
      nix-store --realise "$old" --add-root "$profile-11-link"
      cp --remove-destination state.json ~/generation/state.json
      echo later > ~/generation/notes
      later=$(nix store add-path --name hostenv-provider ~/generation)
      nix-store --realise "$later" --add-root "$profile-12-link"
      nix-env --profile "$profile" --switch-generation 12
      ${if renewTicket then "${provider}/bin/hostenv restore 11 --confirm" else ''nix-env --profile "$profile" --switch-generation 11''}
    """))
    selected = ${if renewTicket then "13" else "11"}
    def selection(machine):
        return machine.succeed(as_provider(f"readlink {profile}")).strip().split("/")[-1]
    def retained(machine):
        return machine.succeed(as_provider(f"readlink -e {profile}-*-link")).strip().splitlines()
    paths = retained(source)
    assert len(paths) == (3 if selected == 13 else 2), paths
    assert selection(source) == f"provider-plan-{selected}-link"
    # Save an independent review with its original selection and file hashes.
    prepared = source.succeed(as_provider("""
      set -eu
      cd ${home}/repo
      git rev-parse HEAD > ~/generation/generated/provider-revision
      echo prepared > ~/generation/notes
      store=$(nix store add-path --name hostenv-provider ~/generation)
      review=.hostenv-provider/prepared/$(basename "$store")
      mkdir -p "$review"
      nix-store --realise "$store" --add-root "$review/source" >/dev/null
      git status --porcelain=v2 --branch -uno | head -2 > ~/review-head
      for file in state.json flake.lock .tack/pins.toml .tack/pins.lock.json generated/flake.lock generated/flake.nix generated/plan.json; do
        value=
        if test -f "$file"; then value=$(git hash-object --no-filters -- "$file"); fi
        jq -nc --arg path "$file" --arg value "$value" '[$path, (if $value == "" then null else $value end)]'
      done | jq -s --arg store "$store" --arg selected "$(readlink -e .hostenv-provider/provider-plan)" --rawfile revision ~/review-head \
        '{store:$store, selected:$selected, revision:$revision, hashes:., files:["state.json","generated/plan.json"]}' > ~/starting-inputs
      inputs=$(nix store add-path --name hostenv-provider-inputs.json ~/starting-inputs)
      nix-store --realise "$inputs" --add-root "$review/inputs" >/dev/null
      rm ~/starting-inputs
      echo "$store"
    """)).strip()
    review = f"${home}/repo/.hostenv-provider/prepared/{prepared.split('/')[-1]}"
    inputs = source.succeed(as_provider(f"readlink -e {review}/inputs")).strip()
    original_inputs = source.succeed(as_provider(f"jq -cS . {inputs}"))
    base = source.succeed(as_provider("git -C ${home}/repo rev-parse HEAD")).strip()
    mismatch = source.succeed(as_provider("""
      set -euo pipefail
      git -C ${home}/repo worktree add -b reviewed ${home}/review
      cd ${home}/review
      ${provider}/bin/hostenv adopt
      git show :state.json | cmp - state.json
      cp --remove-destination ${planDestination} generated/plan.json
      git -c user.name=Fixture -c user.email=fixture@example.test commit -am 'Change only the generated placement.'
      git rev-parse HEAD
    """)).splitlines()[-1]
    status, detail = source.execute(as_provider(f"hostenv-provider-handoff --begin-handoff {base} {mismatch}") + " 2>&1")
    assert status != 0 and "evaluated plan differs" in detail, detail
    assert selection(source) == f"provider-plan-{selected}-link" and retained(source) == paths
    assert source.succeed(as_provider("psql -h /run/postgresql -Atc 'SELECT count(*) FROM provider_move'")).strip() == "0"
    reviewed = source.succeed(as_provider("""
      set -eu
      cd ${home}/review
      cp --remove-destination ${planDestination} desired.json
      git -c user.name=Fixture -c user.email=fixture@example.test commit -am 'Move the provider service.'
      git rev-parse HEAD
    """)).splitlines()[-1]
    source.succeed(as_provider(f"""
      set -eu
      mv {review}/inputs ~/original-inputs
      jq '.files += [".tack/patches/../outside"]' ~/original-inputs > ~/edited-inputs
      ln -s "$(nix store add-path --name hostenv-provider-inputs.json ~/edited-inputs)" {review}/inputs
    """))
    status, detail = source.execute(as_provider(f"hostenv-provider-handoff --begin-handoff {base} {reviewed}") + " 2>&1")
    assert status != 0 and "unexpected provider files" in detail and prepared.split("/")[-1] in detail, detail
    assert selection(source) == f"provider-plan-{selected}-link" and retained(source) == paths
    source.succeed(as_provider(f"mv ~/original-inputs {review}/inputs"))
    ${pkgs.lib.optionalString renewTicket ''
    # No numbered link or open preparation protects this request.
    waiting = source.succeed(as_provider("""
      set -eu
      cp -r ~/generation ~/waiting
      echo waiting > ~/waiting/notes
      nix store add-path --name hostenv-provider ~/waiting
    """)).strip()
    source.succeed(as_provider(f"${fixture} waiting {base} {waiting}"))
    ''}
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
    # A profile expression can fail even though all server names evaluate.
    temporary = "${home}/repo/.hostenv-provider/handoff-temporary"
    source.succeed(as_provider(f'test -z "$(find {temporary} -type l -print -quit)"'))
    ${pkgs.lib.optionalString renewTicket ''
    source.succeed("nix-store --gc")
    pending_root = "${home}/repo/.hostenv-provider/handoff/" + waiting.split("/")[-1]
    assert source.succeed(as_provider(f"readlink -e {pending_root}")).strip() == waiting
    source.succeed(as_provider(f'nix-store --verify-path {waiting} && test -z "$(find {temporary} -type l -print -quit)"'))
    assert retained(source) == paths and selection(source) == "provider-plan-13-link"
    ''}
    broken = source.succeed(as_provider(f"""
      set -eu
      cp -r ~/generation ~/broken
      sed -i 's/path = profile "provider-environment" [^;]*/path = throw "missing activation input"/' ~/broken/generated/flake.nix
      store=$(nix store add-path --name hostenv-provider ~/broken)
      nix-store --realise "$store" --add-root "{profile}-14-link" >/dev/null
      echo "$store"
    """)).strip()
    source.succeed(as_provider(f"nix eval --no-update-lock-file --json 'path:{broken}?dir=generated#deploy.nodes' --apply builtins.attrNames"))
    status, detail = source.execute(as_provider(f"hostenv-provider-handoff --begin-handoff {base} {reviewed}") + " 2>&1")
    assert status != 0 and broken in detail and "missing activation input" in detail, detail
    source.succeed(as_provider(f'rm {profile}-14-link && test -z "$(find {temporary} -type l -print -quit)"'))
    tip = base
    ${pkgs.lib.optionalString (!renewTicket) ''
    # The workstation and browser use a single TLS endpoint. Changing the
    # proxy target closes existing WebSockets as the old account goes away.
    def expose(unit, host):
        destination.succeed(f"systemd-run --unit={unit} ${pkgs.socat}/bin/socat OPENSSL-LISTEN:443,bind=127.0.0.1,reuseaddr,fork,verify=0,cert=/run/client.crt,key=/run/client.key TCP:{host}:8080")
        destination.wait_until_succeeds("curl --fail --silent --cacert /run/client.crt https://${oldHostname}/ui/login")

    destination.succeed("""
      set -eu
      openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=${oldHostname} \
        -addext subjectAltName=DNS:${oldHostname} -keyout /run/client.key -out /run/client.crt
      GIT_SSL_CAINFO=/etc/gitlab-fixture.crt git -c http.extraHeader="Authorization: Basic $(printf oauth2:fixture-provider-token | base64)" clone -b main ${remote} /root/workstation
      mkdir -p /root/.local/state/hostenv/workstations
      key=$(printf '%s' '${remote} (main) at https://${oldHostname}' | sha256sum | cut -d' ' -f1)
      secret=$(openssl rand -hex 32)
      printf '%s' "$secret" >/root/.local/state/hostenv/workstations/$key
      printf '%s' "$secret" | sha256sum | cut -d' ' -f1 >/run/device
    """)
    cli = "cd /root/workstation && export SYSTEM_CERTIFICATE_PATH=/run/client.crt SSL_CERT_FILE=/run/client.crt && ${provider}/bin/hostenv "
    destination.fail(cli + "deploy")
    expose("old-endpoint","source")
    device = destination.succeed("cat /run/device").strip()
    source.succeed(f"admin-client --unix-socket ${runtime}/provider.sock --fail --cookie hostenv_session=review --data 'csrf=fixture&action=allow' http://localhost/ui/workstations?device={device}")
    source.succeed(as_provider(f"""
      ${fixture} prepare {base} {inputs}
    """))
    assert prepared.split("/")[-1] in destination.succeed(cli + "status")
    pinned = paths[0]
    assert source.succeed(as_provider(f"readlink -e {profile}")).strip() == pinned
    destination.succeed("systemd-run --unit=cli-follow /run/current-system/sw/bin/bash -lc " +
        shlex.quote(cli + f"deploy --generation {pinned.split('/')[-1]} --node shop >/run/client.log 2>&1"))
    destination.wait_until_succeeds("grep -q '^Request ' /run/client.log")
    request = destination.succeed("awk '/^Request / {print $2}' /run/client.log").strip()
    source.wait_until_succeeds(as_provider(f"""psql -h /run/postgresql -Atc "SELECT id FROM provider_request WHERE id='{request}' AND success IS NULL" | grep -Fx {request}"""))
    source.succeed(as_provider(f"""${fixture} message {request} 'Saved on the source' """))
    destination.wait_until_succeeds("grep -q 'Saved on the source' /run/client.log")
    destination.succeed(f"systemd-run --unit=browser-follow ${browser} https://${oldHostname} {request} {prepared.split('/')[-1]}")
    def wait_client(file):
        try:
            destination.wait_until_succeeds(f"test -f /run/{file}", timeout=timedelta(seconds=60))
        except Exception:
            print(destination.succeed("journalctl --no-pager -u browser-follow -u cli-follow -u old-endpoint | tail -60; cat /run/client.log"))
            raise
    wait_client("browser-following")
    source.succeed("systemctl --user --machine=provider@.host start provider-worker.service")
    try:
        shop.wait_until_succeeds("test -e /run/shop-started", timeout=timedelta(seconds=60))
    except Exception:
        print(destination.succeed("cat /run/client.log"))
        print(source.succeed("journalctl --no-pager _SYSTEMD_USER_UNIT=provider-worker.service | tail -30"))
        raise
    source.succeed("systemctl --user --machine=provider@.host kill --signal=KILL provider-worker.service")
    shop.succeed("touch /run/interrupt-shop")
    source.succeed(as_provider(f"""psql -h /run/postgresql -Atc "SELECT g.store_path,s.generation_number FROM deployment.client_requests c
      JOIN deployment.publications p USING(provider_id,operation_id) JOIN deployment.selections s ON s.publication_id=p.id
      JOIN deployment.generations g ON g.id=p.generation_id WHERE c.public_request_id='{request}' AND p.confirmed_at IS NOT NULL" | grep -Fx '{pinned}|{selected}'"""))
    source.succeed(as_provider(f"""psql -h /run/postgresql -Atc "SELECT count(*) FROM deployment.deployment_history h
      JOIN deployment.requirements r ON r.target_id=h.target_id LEFT JOIN deployment.requirement_evidence e ON e.requirement_id=r.id
      WHERE h.public_request_id='{request}' AND h.profile_name='storefront' AND r.requirement_type='dns' AND e.event_id IS NULL" | grep -Fx 1"""))
    source.succeed(as_provider(f"""psql -h /run/postgresql -Atc "SELECT store_path,server_name,profile_name FROM deployment.deployment_history WHERE public_request_id='{request}'" | grep -Fx '{pinned}|shop|system'"""))
    ''}
    ${pkgs.lib.optionalString renewTicket ''
    # Keep a previous request and its migration receipt with the move.
    source.succeed(as_provider(f"""
      ${fixture} migration {base} {paths[1]} ${destinationNode}
    """))
    marker = "/var/lib/hostenv/provider/migration-handoffs/2100"
    destination.succeed(f"mkdir -p $(dirname {marker}); echo accepted source > {marker}")
    ''}
    ${pkgs.lib.optionalString (!renewTicket) ''
    # Here the operator has already pushed the reviewed commit.
    source.succeed("git -c safe.directory=${home}/repo --git-dir=/root/provider-origin fetch ${home}/repo refs/heads/reviewed:refs/heads/main")
    tip = reviewed
    ''}
    source.succeed(as_provider(f"umask 077; hostenv-provider-handoff --begin-handoff {base} {reviewed} > {ticket}"))
    handoff = source.succeed(as_provider(f"jq -er .handoff {ticket}")).strip()
    deliver("source", 202, "in-transit")
    deliver("source", 202, "in-transit")
    # Root can read the service account's private ticket, but does not own it.
    status, detail = source.execute(f"cd ${home}/review && ${provider}/bin/hostenv deploy --prepare-provider-handoff {ticket} 2>&1")
    assert status != 0 and "regular file owned by" in detail, detail
    source.succeed(as_provider(f"cd ${home}/review && ${provider}/bin/hostenv deploy --prepare-provider-handoff {ticket}"))
    destination.succeed("test $(stat -c %U:%a ${reservation}) = provider:600")
    ${pkgs.lib.optionalString renewTicket ''
    destination.succeed("test ! -e ${stateDir}/handoff-reservation.json")
    ''}
    destination.wait_for_unit("user@2000.service")
    stage = as_provider(f"jq -er .token {ticket} | hostenv-provider-handoff --stage-handoff-data {handoff} {reviewed} ${destinationNode}")
    for missing in [paths[1], inputs]:
        destination.succeed(as_provider(f"echo {missing} >${runtime}/withhold-generation"))
        status, detail = source.execute(stage + " 2>&1")
        assert status != 0 and missing in detail, detail
        source.succeed(as_provider("psql -h /run/postgresql -Atc 'SELECT phase, staged FROM provider_handoff_source' | grep -Fx 'preparing|f'"))
        destination.fail(as_provider("hostenv-provider-handoff --take-over-handoff ${runtime}/hostenv-provider-handoff.json"))
        assert selection(source) == f"provider-plan-{selected}-link"
    ${pkgs.lib.optionalString (!renewTicket) ''
    # The import completes but the source loses its reply. Expiry must
    # allow a fresh copy without treating the first one as verified.
    destination.succeed(as_provider("touch ${runtime}/lose-import-reply"))
    source.fail(stage)
    destination.succeed(as_provider(f"test $(git -C ${home}/repo rev-parse HEAD) = {reviewed}"))
    source.succeed(as_provider("psql -h /run/postgresql -c \"UPDATE provider_handoff_source SET deadline = clock_timestamp() - interval '1 second'\""))
    source.fail(stage)
    source.succeed(as_provider(f"hostenv-provider-handoff --renew-published-handoff {handoff} {reviewed}"))
    source.fail(stage)
    source.succeed(as_provider(f"cp ${reservation}.source {ticket}"))
    source.succeed(as_provider("psql -h /run/postgresql -Atc 'SELECT phase, staged FROM provider_handoff_source' | grep -Fx 'preparing|f'"))
    destination.fail(as_provider("hostenv-provider-handoff --take-over-handoff ${runtime}/hostenv-provider-handoff.json"))
    ''}
    source.succeed(stage)
    destination.succeed("nix-store --gc")
    ${pkgs.lib.optionalString renewTicket ''
    assert destination.succeed(as_provider(f"readlink -e {pending_root}")).strip() == waiting
    ''}
    assert retained(destination) == paths
    assert selection(destination) == selection(source)
    assert destination.succeed(as_provider(f"readlink -e {review}/inputs")).strip() == inputs
    assert destination.succeed(as_provider(f"jq -cS . {inputs}")) == original_inputs
    destination.succeed(as_provider(f"test ! -e {review}/inputs.json && nix-store --verify-path {inputs}"))
    assert destination.succeed(as_provider(f"readlink -e {review}/source")).strip() == prepared
    for path in paths + [prepared]:
        destination.succeed(as_provider(f"nix eval --no-update-lock-file --json 'path:{path}?dir=generated#deploy.nodes' --apply builtins.attrNames"))
    if selected == 13:
        destination.succeed(as_provider(f"jq -e '.retired.uid == 2100' {profile}/state.json"))
    destination.wait_until_succeeds(f"test \"$(sudo -H -u provider git -C ${home}/repo rev-parse HEAD)\" = {reviewed}")
    deliver("destination", 503)
    ${pkgs.lib.optionalString renewTicket ''
    destination.succeed(as_provider(f"""psql -h /run/postgresql -Atc "SELECT requested_generation_name FROM deployment.client_requests WHERE public_request_id='waiting-on-12'" | grep -Fx {paths[1].split("/")[-1]}"""))
    destination.succeed(f"mv {marker} /run/saved-marker")
    result, detail = destination.execute(as_provider("hostenv-provider-handoff --take-over-handoff ${runtime}/hostenv-provider-handoff.json") + " 2>&1")
    assert result != 0 and "migration of retired from source to ${destinationNode}" in detail, detail
    source.succeed(as_provider("psql -h /run/postgresql -Atc 'SELECT phase FROM provider_handoff_source' | grep -Fx preparing"))
    destination.succeed(f"mv /run/saved-marker {marker}")
    ''}
    # A change to the required SSH approval must not pass readiness.
    destination.succeed(as_provider("""psql -h /run/postgresql -v ON_ERROR_STOP=1 -c "UPDATE deployment.waiting_connections SET destination='shipper@wrong' WHERE destination='shipper@destination'" """))
    status, detail = destination.execute(as_provider(f"hostenv-provider-handoff --check-handoff-destination {handoff} {reviewed}") + " 2>&1")
    assert status != 0 and "deployment.waiting_connections key" in detail, detail
    source.succeed(as_provider("psql -h /run/postgresql -Atc 'SELECT phase FROM provider_handoff_source' | grep -Fx preparing"))
    destination.succeed(as_provider("""psql -h /run/postgresql -v ON_ERROR_STOP=1 -c "UPDATE deployment.waiting_connections SET destination='shipper@destination' WHERE destination='shipper@wrong'" """))
    # Simulate expiry without introducing a discrepancy in the sealed copy.
    source.succeed(as_provider("""
      psql -h /run/postgresql -v ON_ERROR_STOP=1 -1 <<'SQL'
      UPDATE identity.credentials SET expires_at=now();
      UPDATE handoff.copy_rows c SET row_digest=i.row_digest FROM handoff.inventory() i
        WHERE c.relation_name='identity.credentials' AND c.relation_name=i.relation_name AND c.key_digest=i.key_digest;
    SQL
    """))
    assert source.succeed("git --git-dir=/root/provider-origin rev-parse main").strip() == tip
    publish = as_provider(
        f"jq -er .token {ticket} | hostenv-provider-handoff --publish-handoff {handoff} {reviewed} ${destinationNode}"
    )
    competitor = source.succeed(
        f"git --git-dir=/root/provider-origin -c user.name=Fixture -c user.email=fixture@example.test "
        f"commit-tree {base}^{{tree}} -p {base} -m 'Competing provider change.'"
    ).strip()
    source.succeed(f"git --git-dir=/root/provider-origin update-ref refs/heads/main {competitor} {tip}")
    source.fail(publish)
    assert source.succeed("git --git-dir=/root/provider-origin rev-parse main").strip() == competitor
    source.succeed(f"git --git-dir=/root/provider-origin update-ref refs/heads/main {tip} {competitor}")
    source.succeed(publish)
    source.succeed(as_provider(f"jq -e --slurpfile issued {ticket} '. == $issued[0]' ${reservation}.source"))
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
    ticket = "${reservation}.source"
    move_path = source.succeed(as_provider(f"jq -er .generation {ticket}")).strip()
    take_over = as_provider("hostenv-provider-handoff --take-over-handoff ${runtime}/hostenv-provider-handoff.json")
    ${pkgs.lib.optionalString (!renewTicket) ''
    source.succeed(as_provider("touch ${runtime}/lose-transfer-reply"))
    destination.fail(take_over)
    source.succeed(as_provider("psql -h /run/postgresql -Atc 'SELECT phase FROM provider_handoff_source' | grep -Fx transferred"))
    destination.succeed(as_provider("psql -h /run/postgresql -Atc 'SELECT receipt_received FROM provider_handoff_destination' | grep -Fx f"))
    destination.succeed(as_provider("touch ${runtime}/interrupt-switch"))
    destination.fail(take_over)
    assert selection(destination) == selection(source)
    assert retained(destination) == paths + [move_path]
    destination.succeed(as_provider("psql -h /run/postgresql -Atc 'SELECT receipt_received FROM provider_handoff_destination' | grep -Fx t"))
    deliver("destination",503)
    ''}
    destination.succeed(take_over)
    assert retained(destination) == paths + [move_path]
    assert destination.succeed(as_provider(f"readlink -e {review}/inputs")).strip() == inputs
    assert destination.succeed(as_provider(f"readlink -e {profile}")).strip() == move_path
    assert selection(source) == f"provider-plan-{selected}-link"
    destination.succeed(as_provider("psql -h /run/postgresql -Atc 'SELECT consumer, repo_path, repo_id, connection_id FROM repository.active_reads' | grep -Fx 'fixture__site|example/site|2|1'"))
    destination.succeed(as_provider("psql -h /run/postgresql -Atc 'SELECT refresh_token FROM gitlab_tokens WHERE project_id IS NULL ORDER BY id DESC LIMIT 1' | grep -Fx fixture-refresh-1"))
    destination.succeed(as_provider("psql -h /run/postgresql -c 'UPDATE identity.credentials SET expires_at = now()'"))
    destination.wait_until_succeeds("curl --fail --silent http://destination:8080/ui/login")
    deliver("destination", 202, "new-owner")
    ${pkgs.lib.optionalString (!renewTicket) ''
    destination.succeed(as_provider(f"""${fixture} message {request} 'Resumed at the destination' """))
    destination.succeed("systemctl stop old-endpoint.service")
    expose("new-endpoint","127.0.0.1")
    destination.succeed("touch /run/new-endpoint-ready")
    wait_client("browser-reconnected")
    try:
        destination.wait_until_succeeds("grep -q 'Resumed at the destination' /run/client.log", timeout=timedelta(seconds=60))
    except Exception:
        print(destination.succeed("journalctl --no-pager -u cli-follow | tail -20; cat /run/client.log"))
        raise
    assert destination.succeed("grep -c 'Saved on the source' /run/client.log").strip() == "1"
    report = destination.succeed(cli + "status")
    for detail in [request, "earlier-result", prepared.split("/")[-1], "destination.east is responsible for deployments", "waiting for SSH host key approval"]:
        assert detail in report, report
    assert "Confirmed before the move" in destination.succeed(cli + "status --request earlier-result")
    destination.succeed(as_provider(f"""psql -h /run/postgresql -Atc "SELECT outcome FROM deployment.attempts JOIN provider_request r USING(operation_id) WHERE r.id='{request}'" | grep -Fx interrupted"""))
    shop.succeed("touch /run/allow-shop")
    ''}
    destination.succeed(as_provider("touch ${runtime}/lose-delivery-receipt"))
    drain = as_provider(
        f"jq -er .token {ticket} | hostenv-provider-handoff --drain-handoff {handoff} {reviewed} ${destinationNode}"
    )
    source.fail(drain)
    source.succeed(as_provider("psql -h /run/postgresql -Atc 'SELECT count(*) FROM local.forwarding_queue WHERE acknowledged_at IS NULL' | grep -Fx 1"))
    destination.succeed(as_provider("psql -h /run/postgresql -Atc 'SELECT count(*) FROM provider_forwarded_delivery' | grep -Fx 1"))
    source.succeed(drain)
    source.succeed("getent passwd provider")
    source.succeed("systemctl --user --machine=provider@.host start provider-worker.service")
    source.wait_until_succeeds(as_provider("psql -h /run/postgresql -Atc 'SELECT operator_detail FROM provider_handoff_source' | grep -F 'The VM has paused DNS updates.'"), timeout=timedelta(seconds=100))
    deliver("source", 202, "later-push")
    source.succeed("getent passwd provider")
    # DNS initially appears correct through the recursive resolver, while the
    # second authoritative server still serves the old webhook target.
    source.succeed("touch /run/allow-handoff-dns /run/split-handoff-dns")
    for host in ("${oldHostname}", "${newHostname}"):
        source.succeed(f"printf %s ${destinationNode}.hosting.test. > /run/handoff-dns-{host}")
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
        answer = source.succeed(f"dig +short {host} CNAME").strip()
        assert answer == "${destinationNode}.hosting.test.", (host,answer)
    destination.succeed(as_provider("psql -h /run/postgresql -Atc 'SELECT count(*) FROM provider_forwarded_delivery' | grep -Fx 2"))
    delivered = destination.succeed(as_provider("psql -h /run/postgresql -Atc 'SELECT external_delivery_id FROM repository.deliveries'")).splitlines()
    assert sorted(delivered) == ["in-transit","initial-push","later-push","new-owner"], delivered
    destination.succeed(as_provider("psql -h /run/postgresql -Atc 'SELECT waiting_for_host_key AND generation = 4 FROM webhook_events' | grep -Fx t"))
    # Simulate DNS pointing back to the source between draining and retirement.
    destination.succeed("""
        openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=api.cloudflare.com \
          -addext subjectAltName=DNS:api.cloudflare.com -keyout /root/gitlab-fixture.key -out /run/shop-api.crt
        cat /run/shop-api.crt >>/etc/gitlab-fixture.crt
        touch /run/allow-handoff-dns
    """)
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
    destination.succeed(as_provider(f"""psql -h /run/postgresql -Atc "SELECT string_agg(a.outcome,',' ORDER BY a.attempt_number), count(DISTINCT a.installation_id)
      FROM handoff.moves m JOIN deployment.attempts a ON a.operation_id=m.deployment_id WHERE m.handoff_id='{handoff}'" | grep -Fx 'paused,succeeded|2'"""))
    destination.succeed(as_provider(f"""psql -h /run/postgresql -Atc "SELECT count(*) FROM handoff.moves m JOIN deployment.publications p ON p.operation_id=m.deployment_id
      JOIN deployment.selections s ON s.publication_id=p.id WHERE m.handoff_id='{handoff}' AND m.generation_id=p.generation_id" | grep -Fx 1"""))
    ${pkgs.lib.optionalString (!renewTicket) ''
    try:
        destination.wait_until_succeeds(as_provider(f"""psql -h /run/postgresql -Atc "SELECT success FROM provider_request WHERE id='{request}'" | grep -Fx t"""), timeout=timedelta(seconds=90))
    except Exception:
        print(destination.succeed("cat /run/client.log"))
        print(destination.succeed("journalctl --no-pager _SYSTEMD_USER_UNIT=provider-worker.service | tail -30"))
        raise
    assert shop.succeed("cat /run/shop-activations").strip() == "shop"
    history = destination.succeed(as_provider(f"""psql -h /run/postgresql -Atc "SELECT attempt_number,store_path,server_name,profile_name,attempt_outcome FROM deployment.deployment_history WHERE public_request_id='{request}' ORDER BY attempt_number,profile_name" """))
    assert history.splitlines() == [f"{number}|{pinned}|shop|{target}|{outcome}"
        for number,outcome in [(1,"interrupted"), (2,"succeeded")] for target in ["storefront","system"]], history
    assert shop.succeed("cat /home/storefront/activations").strip() == "active"
    for ns in ("127.0.0.1","127.0.0.2"):
        assert destination.succeed(f"dig +short @{ns} storefront.hosting.test CNAME").strip() == "shop.hosting.test."
    destination.succeed(as_provider(f"""psql -h /run/postgresql -Atc "SELECT count(*) FROM deployment.deployment_history h
      JOIN deployment.requirements r ON r.target_id=h.target_id JOIN deployment.requirement_evidence e ON e.requirement_id=r.id
      WHERE h.public_request_id='{request}' AND h.confirmation_id IS NOT NULL AND h.profile_name='storefront'
        AND r.requirement_type='dns'" | grep -Fx 1"""))
    assert destination.succeed(as_provider(f"readlink -e {profile}")).strip() == move_path
    assert "Completed" in destination.succeed(cli + "status --request " + request)

    result, detail = destination.execute(cli + "deploy --dry-run 2>&1")
    assert result != 0 and base in detail and reviewed in detail and "No workstation files were sent" in detail, detail
    # A new request at the current revision must still check the inputs
    # saved on the source, including the selection at the time of review.
    destination.succeed(as_provider("git -C ${home}/repo bundle create ${runtime}/reviewed.bundle HEAD"))
    destination.succeed("cd /root/workstation && git fetch ${runtime}/reviewed.bundle HEAD && git merge --ff-only FETCH_HEAD")
    result, detail = destination.execute(cli + "deploy --generation " + prepared.split("/")[-1] + " 2>&1")
    assert result != 0 and "generation has expired" in detail and "selected generation" in detail, detail
    assert retained(destination) == paths + [move_path]
    assert destination.succeed(as_provider(f"readlink -e {profile}")).strip() == move_path
    assert destination.succeed(as_provider(f"readlink -e {review}/inputs")).strip() == inputs
    assert destination.succeed(as_provider(f"jq -cS . {inputs}")) == original_inputs
    ''}
    destination.succeed("systemctl --user --machine=provider@.host stop provider-worker.service")
    review = "admin-client --unix-socket ${runtime}/provider.sock --fail --cookie hostenv_session=review http://localhost/ui/host-keys"
    page = destination.succeed(review)
    assert "${destinationNode} · SSH access verified" in page, page
    assert "Retry will queue Project fixture/site." in page, page
    assert "Hostenv can connect to ${destinationNode}." in page, page
    assert 'name="action" value="retry"' in page, page
    destination.succeed(review + " --data 'csrf=fixture&action=retry'")
    destination.succeed(as_provider("psql -h /run/postgresql -Atc 'SELECT NOT waiting_for_host_key AND ssh_hold_id IS NULL AND generation = 4 FROM webhook_events' | grep -Fx t"))
    ${pkgs.lib.optionalString (!renewTicket) ''
    # Keep the browser subscribed across a failed check, two inspections
    # and a DNS retry. Compare each complete status row with the CLI.
    destination.succeed("systemd-run --unit=release-reports ${browser} https://${oldHostname} reports")
    def observed(stage):
        try:
            destination.wait_until_succeeds("test -f /run/"+stage, timeout=timedelta(seconds=50))
        except Exception:
            print(destination.succeed("journalctl --no-pager -u release-reports | tail -50"))
            raise
    observed("reports-loading")
    def release(stage, configured, confirmed, failure="", observed_server="reachable", installed="installed"):
        destination.succeed(as_provider(f"${fixture} report {stage} {reviewed} {configured}"))
        query = f"psql -h /run/postgresql -XqAt -v stage={stage} -v revision={reviewed} -v generation={configured} -f ${./provider-reports.sql}"
        row = destination.succeed(as_provider(query)).strip()
        assert row == "|".join([configured,confirmed,failure,observed_server,installed]), row
        state = {"installed":"Installed /nix/store/shop", "unknown":"Server unreachable. Installed profile unknown.",
                 "missing":"Server reachable. Profile missing."}[installed]
        expected = f"node-b.shop Configured {configured} Last confirmed {confirmed} {state}"
        if failure:
            expected += " Failed. "+failure
        rows = [" ".join(line.split()) for line in destination.succeed(cli + "status").splitlines()
                if line.startswith("node-b.shop ") and "Configured " in line]
        assert rows == [expected], rows
        destination.succeed(f"printf %s {shlex.quote(expected)} > /run/expect-{stage}.new && mv /run/expect-{stage}.new /run/expect-{stage}")
        observed("observed-"+stage)
    release("release",paths[0],paths[0])
    release("health",paths[1],paths[0],"Shop health check failed")
    release("unreachable",paths[1],paths[0],"Shop health check failed","unreachable","unknown")
    release("missing",paths[1],paths[0],"Shop health check failed","reachable","missing")
    release("health-retry",paths[1],paths[1])
    release("dns",move_path,paths[1],"Shop DNS update failed")
    release("verify",move_path,paths[1],"Shop DNS update failed")
    release("dns-retry",move_path,move_path)
    destination.succeed(as_provider("""psql -h /run/postgresql -Atc "SELECT count(DISTINCT attempt),count(*) FILTER (WHERE event->>'tag'='Activated'
      AND event#>>'{contents,profileName}'='system' AND event#>>'{contents,serverName}'='node-a'),
      count(*) FILTER (WHERE event->>'tag'='TargetFailed')
      FROM provider_progress p JOIN provider_request r ON p.operation_id=r.operation_id WHERE r.id='shop-dns'" | grep -Fx '2|1|1'"""))
    ''}
    source.fail("getent passwd provider")
  '';
}
