{
  pkgs,
  inputs,
  provider,
  service,
  tack,
}:
let
  inherit (pkgs) lib;
  inherit (pkgs.stdenv.hostPlatform) system;
  # Keep Nix evaluation and the deployment decisions real. Only the
  # connection to the application server and its activation are simulated.
  deploymentTools = [
    (pkgs.writeShellScriptBin "ssh" ''
      script=$(cat)
      case "$* $script" in
        *hostenv-check-profile*system*)
          selected=$(readlink -f .hostenv-provider/provider-plan)
          nix eval --raw "path:$selected?dir=generated#deploy.nodes.node-a.profiles.system.path.outPath" ;;
        *hostenv-check-profile*) echo absent ;;
        *"/etc/os-release"*) echo ID=nixos ;;
        *"'id' '-u'"*) jq -er --arg name "$PROFILE" '.environments[$name].uid' generated/plan.json ;;
        *) echo "Unexpected server check $* $script" >&2; exit 1 ;;
      esac
    '')
    (pkgs.writeShellScriptBin "nix" ''
      if [[ $1 == run && $2 == *#deploy-rs ]]; then
        echo "''${!#}" > /root/activated
      else
        exec ${pkgs.nix}/bin/nix "$@"
      fi
    '')
  ];
  infrastructure = {
    hostenv = inputs.self;
    inherit (inputs)
      nixpkgs
      flake-parts
      phps
      deploy-rs
      sops-nix
      ;
  };
  sourceRoots = builtins.genericClosure {
    startSet = lib.mapAttrsToList (_: input: {
      key = input.outPath;
      inherit input;
    }) infrastructure;
    operator =
      { input, ... }:
      lib.mapAttrsToList (_: child: {
        key = child.outPath;
        input = child;
      }) (input.inputs or { });
  };
  lockedPaths = builtins.listToAttrs (
    map ({ input, ... }: lib.nameValuePair input.narHash (toString input.outPath)) (
      builtins.filter ({ input, ... }: input ? narHash) sourceRoots
    )
  );
  fixtureInputs =
    names:
    lib.concatMapStringsSep "\n" (
      name: ''${name}.url = "git+file:///root/infrastructure/${name}?ref=main";''
    ) names;
  fixtureFiles = pkgs.linkFarm "provider-tack-migration-fixture" (
    {
      "locked-paths.json" = pkgs.writeText "tack-fixture-locked-paths.json" (builtins.toJSON lockedPaths);
      "native-flake.nix" = pkgs.writeText "native-provider-flake.nix" ''
        {
          inputs = {
        ${fixtureInputs (builtins.attrNames infrastructure)}
            hostenv.inputs.nixpkgs.url = "git+file:///root/infrastructure/nixpkgs?ref=main";
            ${lib.concatMapStringsSep "\n"
              (
                name:
                ''
                  fixture__${name}.url = "git+file:///root/projects/${name}?ref=main&dir=.hostenv";
                ''
                + lib.optionalString (name == "site") ''
                  fixture__${name}.inputs = {
                    hostenv.follows = "hostenv";
                    nixpkgs.follows = "nixpkgs";
                    flake-parts.follows = "flake-parts";
                    phps.follows = "phps";
                  };
                ''
              )
              [
                "site"
                "other"
              ]
            }
          };
          outputs = inputs@{ flake-parts, hostenv, ... }:
            flake-parts.lib.mkFlake { inherit inputs; } {
              imports = [ hostenv.flakeModules.provider ./provider.nix ];
            };
        }
      '';
      "provider.nix" = pkgs.writeText "provider.nix" ''
        { inputs, lib, ... }:
        {
          systems = [ "${system}" ];
          flake.trialNodeModule = { networking.hostName = "node-a"; };
          provider = {
            hostenvHostname = "hosting.test";
            nodeSystems.node-a = "${system}";
            nodeRemoteBuild.node-a = true;
            nodeFor.default = "node-a";
          };
          # Evaluate the real planner in the offline guest. Writing its three
          # outputs directly avoids building the guest's nixpkgs bootstrap.
          perSystem = { system, ... }:
            let pkgs = inputs.nixpkgs.legacyPackages.${system};
            in {
              _module.args.pkgs = lib.mkForce (pkgs // {
                writeText = name: text: builtins.toFile name (builtins.unsafeDiscardStringContext text);
                writers = pkgs.writers // {
                  writeJSON = name: value: builtins.toFile name (builtins.unsafeDiscardStringContext (builtins.toJSON value));
                };
              });
            };
        }
      '';
      "node.nix" = pkgs.writeText "tack-provider-node.nix" ''
        { inputs, ... }:
        {
          imports = [ inputs.parent.trialNodeModule ];
          boot.isContainer = true;
          users.users.root.openssh.authorizedKeys.keys = [
            "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILxq4a16OKIMvNlm1mI08pppCeTpQawfLeR0ZoDpKYXc admin@fixture.test"
          ];
          system.stateVersion = "25.11";
        }
      '';
      "project-flake.nix" = pkgs.writeText "tack-project-flake.nix" ''
        {
        inputs = { ${
          fixtureInputs [
            "hostenv"
            "nixpkgs"
            "flake-parts"
            "phps"
          ]
        } };
          outputs = inputs:
            inputs.flake-parts.lib.mkFlake { inherit inputs; } {
              systems = [ "${system}" ];
              imports = [ inputs.hostenv.flakeModules.project ];
              perSystem.hostenvProject = {
                modules = [
                  ./hostenv.nix
                  {
                    hostenv = {
                      organisation = "fixture";
                      project = "site";
                      hostenvHostname = "hosting.test";
                      root = ../.;
                    };
                  }
                ];
                environmentName = null;
              };
            };
        }
      '';
      "nixpkgs-default.nix" = pkgs.writeText "fixture-nixpkgs-default.nix" ''
        import ((builtins.fetchTree {
          type = "path";
          path = "${inputs.nixpkgs.outPath}";
          narHash = "${inputs.nixpkgs.narHash}";
        }).outPath + "/default.nix")
      '';
    }
    // lib.mapAttrs' (
      name: input:
      lib.nameValuePair "${name}-source.nix" (
        pkgs.writeText "${name}-fixture-flake.nix" ''
          {
            inputs.upstream.url = "path:${input.outPath}";
            ${lib.optionalString (name == "deploy-rs") ''inputs.utils.follows = "upstream/utils";''}
            ${lib.optionalString
              (builtins.elem name [
                "deploy-rs"
                "sops-nix"
              ])
              ''
                inputs.nixpkgs.url = "path:${inputs.nixpkgs.outPath}";
                inputs.upstream.inputs.nixpkgs.follows = "nixpkgs";
              ''
            }
            ${lib.optionalString (name == "hostenv") ''
              inputs.pog.follows = "upstream/pog";
              inputs.tack.follows = "upstream/tack";
            ''}
            outputs = { upstream, ... }: upstream.outputs;
          }
        ''
      )
    ) infrastructure
  );
  gitlabFixture = pkgs.writeText "provider-gitlab-fixture.py" ''
    import base64
    import http.server
    import json
    import os
    import ssl
    import subprocess

    class GitLab(http.server.BaseHTTPRequestHandler):
        def serve_git(self):
            if self.path == "/api/v4/projects/example%2Ftest-data" and self.headers.get("Authorization") == "Bearer fixture-provider-token":
                data = json.dumps({"id": 72, "name": "Data", "path_with_namespace": "example/test-data",
                                   "http_url_to_repo": "https://gitlab.test/example/test-data.git"}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
                return
            declarations = self.path.startswith("/example/declarations.git/")
            expected = None if declarations else "Basic " + base64.b64encode(b"oauth2:fixture-provider-token").decode()
            if self.headers.get("Authorization") != expected:
                self.send_error(401)
                return
            path, _, query = self.path.partition("?")
            prefix = "/example/declarations.git/" if declarations else "/example/provider.git/"
            root = "/declarations/" if declarations else "/provider-origin/"
            if not path.startswith(prefix):
                self.send_error(404)
                return
            body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
            result = subprocess.run(
                ["${pkgs.git}/bin/git", "http-backend"], input=body, stdout=subprocess.PIPE,
                env={**os.environ, "GIT_PROJECT_ROOT": "/root", "GIT_HTTP_EXPORT_ALL": "1",
                     "PATH_INFO": root + path[len(prefix):],
                     "QUERY_STRING": query, "REQUEST_METHOD": self.command,
                     "CONTENT_TYPE": self.headers.get("Content-Type", ""),
                     "CONTENT_LENGTH": str(len(body)), "REMOTE_USER": "oauth2"},
                check=True,
            )
            head, data = result.stdout.split(b"\r\n\r\n", 1)
            headers = [line.decode().split(": ", 1) for line in head.split(b"\r\n")]
            self.send_response(next((int(value.split()[0]) for name, value in headers if name == "Status"), 200))
            for name, value in headers:
                if name.lower() not in {"status", "content-length"}:
                    self.send_header(name, value)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        do_GET = serve_git
        do_POST = serve_git

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 443), GitLab)
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain("/root/gitlab.crt", "/root/gitlab.key")
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    server.serve_forever()
  '';
  configFile = pkgs.writeText "provider-service.json" (
    builtins.toJSON {
      dataDir = "/root/provider";
      flakeRoot = ".";
      listenSocket = "/run/hostenv-provider.sock";
      webhookHost = "hosting.test";
      uiBasePath = "/ui";
      uiBaseUrl = "https://hosting.test";
      dbUri = "host=/run/postgresql dbname=hostenv_provider user=root";
      gitlabOAuthSecretsFile = pkgs.writeText "fixture-oauth" "client_id=fixture\nclient_secret=fixture\n";
      repository = {
        url = "https://gitlab.test/example/provider.git";
        branch = "main";
        identity.host = "gitlab.test";
      };
      initialAdmin = { issuer = "https://gitlab.test"; username = "admin"; };
      gitlabHosts = [ "gitlab.test" ];
      gitConfigFile = "/root/provider-state/gitconfig";
      gitCredentialsFile = "/root/provider-state/git-credentials";
    }
  );
in
pkgs.testers.runNixOSTest {
  name = "provider-tack-migration";
  requiredFeatures.kvm = false;
  nodes.controller = {
    nix.settings = {
      experimental-features = [
        "nix-command"
        "flakes"
        "fetch-tree"
      ];
      substituters = lib.mkForce [ ];
    };
    environment.systemPackages = [
      (pkgs.callPackage ../../packages/provider/ui/test/client.nix { })
      provider
      service
      tack
      pkgs.git
      pkgs.jq
      pkgs.curl
      pkgs.postgresql
    ];
    networking.nameservers = [ "127.0.0.1" ];
    networking.hosts."127.0.0.1" = [ "gitlab.test" ];
    services.dnsmasq = {
      enable = true;
      settings = {
        no-resolv = true;
        local = [ "/hosting.test/" ];
        listen-address = [ "127.0.0.1" ];
      };
    };
    virtualisation = {
      cores = 2;
      memorySize = 3072;
      additionalPaths = [
        fixtureFiles
        ../../packages/provider/service/test/service-fixture.sql
        pkgs.jq
        pkgs.bash
        # The offline planner reads the fixture's secret names from YAML.
        pkgs.stdenvNoCC
        pkgs.remarshal
      ]
      ++ map (n: n.input.outPath) sourceRoots;
    };
    services.postgresql = {
      enable = true;
      ensureDatabases = [ "hostenv_provider" ];
      ensureUsers = [ { name = "root"; } ];
    };
    systemd.services.provider-fixture = {
      environment.GIT_SSL_CAINFO = "/root/gitlab.crt";
      environment.SSL_CERT_FILE = "/root/gitlab.crt";
      after = [ "postgresql.service" ];
      path = [
        pkgs.jq
        pkgs.diffutils
        pkgs.bind.dnsutils
        pkgs.git
        pkgs.nix
        pkgs.openssh
        tack
      ];
      serviceConfig.ExecStart = "${pkgs.strace}/bin/strace -f -e execve -o /root/service.trace ${service}/bin/hostenv-provider-service --config ${configFile}";
    };
  };
  testScript = ''
    from datetime import timedelta

    start_all()
    controller.wait_for_unit("postgresql-setup.service")
    controller.wait_for_unit("dnsmasq.service")
    controller.succeed("runuser -u postgres -- psql -c 'ALTER DATABASE hostenv_provider OWNER TO root'")
    controller.succeed("""
      set -eu
      git config --global user.email test@example.test
      git config --global user.name Hostenv
      mkdir /root/gitlab-provider
      cd /root/gitlab-provider
      printf '%s\n' '{ inputs = import ./inputs.nix; }' > flake.nix
      printf '%s\n' '{' \
        'fixture__site.url = "gitlab:fixture%2Fgroup/site?ref=feature%2Ftest&%64ir=.hostenv+local&host=gitlab.test";' \
        'fixture__site.inputs.nixpkgs.url = "github:NixOS/nixpkgs";' \
        'fixture__git.url = "git+file:///root/projects/site?ref=main&submodules=1";' \
        'fixture__git.inputs.nixpkgs.follows = "alternate";' \
        'alternate.url = "github:NixOS/nixpkgs";' \
        '}' > inputs.nix
      for mode in --dry-run --json; do
        case "$mode" in
          --dry-run) other_mode=--json ;;
          --json) other_mode=--dry-run ;;
        esac
        if hostenv migrate-tack --import-only "$mode" "$other_mode" >/root/mixed-modes.out 2>/root/mixed-modes.log; then
          echo "Migration accepted both $mode and $other_mode." >&2
          exit 1
        fi
        test ! -s /root/mixed-modes.out
        test ! -e .tack
      done
      hostenv migrate-tack --import-only --dry-run >/root/import.diff 2>/root/import-preview.log
      grep -F 'diff --git a/.tack/pins.toml b/.tack/pins.toml' /root/import.diff
      grep -F 'fixture__site.inputs.nixpkgs.url' /root/import-preview.log
      test ! -e .tack
      if hostenv migrate-tack >/root/custom-import.log 2>&1; then
        echo 'Migration accepted a custom flake without --import-only.' >&2
        exit 1
      fi
      grep -F -- '--import-only' /root/custom-import.log
      test ! -e .tack
      hostenv migrate-tack --import-only 2>/root/import.log
      grep -F 'fixture__site.inputs.nixpkgs.url' /root/import.log
      nix eval --impure --json --expr '(builtins.fromTOML (builtins.readFile /root/gitlab-provider/.tack/pins.toml)).inputs' |
        jq -e '
          (.fixture__site | .group == "projects" and .dir == ".hostenv+local" and .url == "gitlab:fixture%2Fgroup/site?ref=feature%2Ftest&host=gitlab.test") and
          (.fixture__git | .url == "git+file:///root/projects/site?ref=main" and .submodules == true and
            .follows == {hostenv: "hostenv", nixpkgs: "alternate", "flake-parts": "flake-parts", phps: "phps"})
        '
      mkdir /root/linked-provider
      cd /root/linked-provider
      touch actual.nix
      ln -s actual.nix flake.nix
      if hostenv migrate-tack >/root/linked-import.log 2>&1; then
        echo 'Migration rewrote a symlinked flake.nix.' >&2
        exit 1
      fi
      grep -F 'flake.nix is a symbolic link' /root/linked-import.log
      mkdir -p /root/provider/nodes/node-a /root/provider-state
      for name in ${lib.concatStringsSep " " (builtins.attrNames infrastructure)}; do
        repo=/root/infrastructure/$name
        mkdir -p "$repo"
        cd "$repo"
        cp ${fixtureFiles}/"$name-source.nix" flake.nix
        git init -qb main
        git add flake.nix
        if test "$name" = nixpkgs; then
          cp ${fixtureFiles}/nixpkgs-default.nix default.nix
          git add default.nix
        fi
        nix flake lock
        # Point transitive fixture locks at the store copies already in the
        # guest. Tack's resolver can then evaluate them with a cold cache.
        jq --slurpfile paths ${fixtureFiles}/locked-paths.json '
          .nodes |= map_values(
            .locked as $locked
            | if (($locked.type // "") | IN("github", "gitlab", "git", "tarball"))
                and $paths[0][$locked.narHash] != null
              then .locked = (
                {type: "path", path: $paths[0][$locked.narHash], narHash: $locked.narHash}
                + ($locked | with_entries(select(.key == "dir" or .key == "lastModified")))
              )
              else .
              end
          )
        ' flake.lock > offline-lock
        mv offline-lock flake.lock
        git add flake.lock
        git commit -qm 'Pin the fixture infrastructure source.'
      done
      for name in site other; do
        repo=/root/projects/$name
        mkdir -p "$repo/.hostenv"
        cp ${fixtureFiles}/project-flake.nix "$repo/.hostenv/flake.nix"
        printf '{ environments.main.enable = true; }\n' > "$repo/.hostenv/hostenv.nix"
        git -C "$repo" init -qb main
        git -C "$repo" add .hostenv
        git -C "$repo" commit -qm 'Create project fixture.'
      done
      cd /root/provider
      cp ${fixtureFiles}/native-flake.nix flake.nix
      cp ${fixtureFiles}/provider.nix provider.nix
      cp ${fixtureFiles}/node.nix nodes/node-a/configuration.nix
      mkdir secrets
      printf '%s\n' 'access_tokens: fixture' 'fixture:' \
        '  backups_env: fixture' '  backups_secret: fixture' > secrets/secrets.yaml
      git init -qb main
      git commit --allow-empty -qm 'Create the provider repository.'
      git add .
      nix flake lock
      git add flake.lock
      git status --porcelain >/root/before-preview.status
      hostenv migrate-tack --dry-run >/root/provider.diff
      git status --porcelain >/root/after-preview.status
      cmp /root/before-preview.status /root/after-preview.status
      cmp flake.nix ${fixtureFiles}/native-flake.nix
      test ! -e .tack
      grep -F 'diff --git a/flake.nix b/flake.nix' /root/provider.diff
      grep -F 'diff --git a/.tack/pins.toml b/.tack/pins.toml' /root/provider.diff
      git apply --check /root/provider.diff
      hostenv initialise
      hostenv deploy --publish-only
      jq -e '.projectInputs == ["fixture__other", "fixture__site"]' generated/plan.json
      cp generated/plan.json /root/native-plan.json
      git init -qb main /root/declarations
      echo '{ url = "path:./vendor"; flake = false; }' > /root/declarations/vendor.nix
      git -C /root/declarations add vendor.nix
      git -C /root/declarations commit -qm 'Declare a local input.'
      git -c protocol.file.allow=always submodule add /root/declarations declarations
      git config -f .gitmodules submodule.declarations.url ../declarations.git
      mkdir vendor
      echo local > vendor/data
      sed -i '/^ *inputs = {$/a vendor = import ./declarations/vendor.nix;' flake.nix
      git add .
      git commit -qm 'Prepare the native provider.'
      git init --bare -qb main /root/provider-origin
      git remote add origin /root/provider-origin
      git push -u origin main
      cd /root
      mv provider native
      git clone provider-origin provider
      cd provider
      git remote set-url origin https://gitlab.test/example/provider.git
      git -C /root/provider-origin config http.receivepack true
      ${pkgs.openssl}/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=gitlab.test \\
        -addext subjectAltName=DNS:gitlab.test -keyout /root/gitlab.key -out /root/gitlab.crt
      systemd-run --unit provider-gitlab-fixture ${pkgs.python3}/bin/python ${gitlabFixture}
      git rev-parse HEAD > /root/native-revision
    """)
    controller.succeed("systemctl start provider-fixture.service")
    controller.wait_until_succeeds("curl --fail --silent --unix-socket /run/hostenv-provider.sock http://localhost/ui/login")
    controller.succeed("""
      set -eu
      export PGOPTIONS=-chostenv.credential_key=${builtins.hashString "sha256" "hostenv.gitlab.credentials/fixture"}
      psql hostenv_provider -v ON_ERROR_STOP=1 -1 \
        -f ${../../packages/provider/service/test/service-fixture.sql} \
        -c "SELECT fixture.add_user('gitlab.test',1,'admin','Admin','admin');
            SELECT fixture.add_user('gitlab.test',2,'viewer','Viewer','user');
            INSERT INTO repository.provider_git_account(provider_id,provider_url,user_id)
              SELECT provider_id,provider_url,id FROM repository.configuration CROSS JOIN fixture.users WHERE username='admin';
            WITH connected AS (
              INSERT INTO identity.connections(account_id) SELECT id FROM identity.accounts WHERE username='admin' RETURNING id
            ), period AS (INSERT INTO identity.connection_periods(connection_id) SELECT id FROM connected)
            INSERT INTO identity.credentials(connection_id,access_token,scopes)
              SELECT id,identity.pgp_sym_encrypt('fixture-provider-token',current_setting('hostenv.credential_key')),'api read_repository' FROM connected;
            INSERT INTO identity.sessions(session_key,user_id,csrf_token,expires_at)
              SELECT username,person,'fixture-csrf',now()+interval '1 day' FROM fixture.users"
      url=http://localhost/ui/migration
      socket=/run/hostenv-provider.sock
      test "$(admin-client -s -o /dev/null -w '%{http_code}' --unix-socket "$socket" "$url")" = 403
      test "$(admin-client -s -o /dev/null -w '%{http_code}' --unix-socket "$socket" -b hostenv_session=viewer "$url")" = 403
      test "$(admin-client -s -o /dev/null -w '%{http_code}' --unix-socket "$socket" -b hostenv_session=admin -d csrf=wrong "$url")" = 403
      test "$(curl -s -o /dev/null -w '%{http_code}' --unix-socket "$socket" -X POST http://localhost/webhook/fixture)" = 503
      admin-client --fail --silent --unix-socket "$socket" -b hostenv_session=admin http://localhost/ui/repository-access?migration > /root/import-review.html
      grep -Fq 'id="permissions-form"' /root/import-review.html || { cat /root/import-review.html; exit 1; }
      if grep -Fq vendor /root/import-review.html; then
        echo 'The access review treated local files as a repository.' >&2
        exit 1
      fi
      # The project's main branch names a second environment. Only the
      # generated environment pin reveals its private data repository.
      cd /root/projects/site
      git branch original main
      echo '{ environments.main.enable = true; environments.testing.enable = true; }' > .hostenv/hostenv.nix
      git commit -qam 'Declare the testing environment.'
      git switch -qc testing
      jq -n '{root:"root",version:7,nodes:{root:{inputs:{testData:"data"}},
        data:{flake:false,locked:{type:"git",url:"https://gitlab.test/example/test-data.git",
          rev:("a"*40),narHash:("sha256-"+("A"*43)+"=")}}}}' > .hostenv/flake.lock
      git add .hostenv/flake.lock
      git commit -qm 'Use a private input in testing only.'
      admin-client --fail --silent --unix-socket "$socket" -b hostenv_session=admin -d csrf=fixture-csrf "$url"
    """)
    migration_page = "admin-client --fail --silent --unix-socket /run/hostenv-provider.sock -b hostenv_session=admin http://localhost/ui/migration"
    blocked = controller.wait_until_succeeds(
      migration_page + " | grep -E 'Commit and push|Could not complete the Tack migration'",
      timeout=timedelta(seconds=210),
    )
    if "example/test-data" not in blocked:
      print(controller.succeed(migration_page))
      raise Exception("The migration did not identify the private dependency of the testing environment.")
    controller.succeed("""
      set -eu
      socket=/run/hostenv-provider.sock
      admin-client --fail --silent --unix-socket "$socket" -b hostenv_session=admin http://localhost/ui/repository-access?migration > /root/retry-review.html
      grep -Fq 'example/test-data' /root/retry-review.html &&
        grep -Fq '.testData' /root/retry-review.html &&
        grep -Fq 'name="use" value=' /root/retry-review.html || { cat /root/retry-review.html; exit 1; }
      test ! -e /root/provider/.tack
      # Restore the original branch for the native and Tack plan comparison.
      cd /root/projects/site
      git branch -f main original
      git switch -q main
      admin-client --fail --silent --unix-socket "$socket" -b hostenv_session=admin -d csrf=fixture-csrf http://localhost/ui/migration
    """)
    try:
      preview = controller.wait_until_succeeds(
        migration_page + " | grep -E 'Commit and push|Could not complete the Tack migration'",
        timeout=timedelta(seconds=210),
      )
      if "Commit and push" not in preview:
        raise Exception("The service could not prepare the migration.")
    except Exception:
      print(controller.succeed(migration_page))
      raise
    controller.succeed("""
      set -eu
      cd /root/provider
      test "$(git rev-parse HEAD)" = "$(cat /root/native-revision)"
      test ! -e .tack
      url=http://localhost/ui/migration
      socket=/run/hostenv-provider.sock
      html=$(admin-client --fail --silent --unix-socket "$socket" -b hostenv_session=admin "$url")
      grep -Fq 'hostenv.inputs.nixpkgs.url' <<< "$html"
      tree=$(printf '%s' "$html" | grep -o 'name="tree" value="[0-9a-f]*"' | cut -d'"' -f4)
      test -n "$tree"
      test "$(admin-client -s -o /dev/null -w '%{http_code}' --unix-socket "$socket" -b hostenv_session=admin -d csrf=fixture-csrf -d tree=wrong "$url")" = 409
      printf '%s' "$tree" > /root/reviewed-tree
      git -C /root/provider-origin update-ref refs/heads/main HEAD^
      admin-client --fail --silent --unix-socket "$socket" -b hostenv_session=admin -d csrf=fixture-csrf -d "tree=$tree" "$url"
    """)
    conflict = controller.wait_until_succeeds(
      migration_page + " | grep -E 'The upstream branch has moved|Command failed|The branch is missing'",
      timeout=timedelta(seconds=30),
    )
    if "The upstream branch has moved" not in conflict:
      raise Exception(conflict)
    controller.succeed("""
      set -eu
      cd /root/provider
      test "$(git rev-parse HEAD)" = "$(cat /root/native-revision)"
      test "$(git -C /root/provider-origin rev-parse main)" = "$(git rev-parse HEAD^)"
      git -C /root/provider-origin update-ref refs/heads/main "$(cat /root/native-revision)"
      url=http://localhost/ui/migration
      socket=/run/hostenv-provider.sock
      tree=$(cat /root/reviewed-tree)
      admin-client --fail --silent --unix-socket "$socket" -b hostenv_session=admin -d csrf=fixture-csrf -d "tree=$tree" "$url"
    """)
    controller.wait_until_succeeds("admin-client --fail --silent --unix-socket /run/hostenv-provider.sock -b hostenv_session=admin http://localhost/ui | grep -F 'Add project from GitLab'")
    controller.wait_until_succeeds(migration_page + " | grep -F 'Set up deployment access'")
    controller.succeed("""
      set -eu
      for path in repository-access repository-access?branch; do
        admin-client --fail --silent --unix-socket /run/hostenv-provider.sock -b hostenv_session=admin "http://localhost/ui/$path" > /root/review.html
        grep -Fq 'id="permissions-form"' /root/review.html || { cat /root/review.html; exit 1; }
        grep -Fq fixture__site /root/review.html
      done
      key=/root/provider-state/deployment-ssh/id_ed25519
      test "$(readlink /root/.ssh/id_ed25519)" = "$key"
      test "$(stat -c %a "$key")" = 600
      admin-client --fail --silent --unix-socket /run/hostenv-provider.sock -b hostenv_session=admin http://localhost/ui/host-keys > /root/host-keys.html
      grep -Fq "$(cut -d' ' -f1,2 "$key.pub")" /root/host-keys.html
    """)
    controller.succeed("""
      admin-client --fail --silent --unix-socket /run/hostenv-provider.sock -b hostenv_session=admin http://localhost/ui > /root/projects.html
      grep -Fq /root/projects/site /root/projects.html
      grep -Fq /root/projects/other /root/projects.html
      grep -Fq 'Unavailable' /root/projects.html
    """)
    controller.succeed(migration_page + " | grep -F 'hostenv.inputs.nixpkgs.url'")
    controller.succeed("bash ${./provider-tack-access.sh}")
    controller.succeed("""
      set -eu
      cd /root/provider
      test "$(git rev-parse HEAD)" = "$(git -C /root/provider-origin rev-parse main)"
      test "$(git rev-parse HEAD^)" = "$(cat /root/native-revision)"
      jq -e '.fixture__site.rev and .fixture__other.rev' .tack/pins.lock.json
      jq -e '.vendor.type == "path" and .vendor.path == "../vendor"' .tack/pins.lock.json
      nix eval --impure --json --expr '(builtins.fromTOML (builtins.readFile /root/provider/.tack/pins.toml)).inputs.fixture__other.follows' |
        jq -e '. == {hostenv: "hostenv", nixpkgs: "nixpkgs", "flake-parts": "flake-parts", phps: "phps"}'
      jq -S 'del(._tackLock, ._tackManifest)' generated/plan.json > /root/tack-plan.json
      jq -S . /root/native-plan.json > /root/native-plan-sorted.json
      cmp /root/tack-plan.json /root/native-plan-sorted.json
      test ! -e flake.lock
      test "$(nix eval --no-update-lock-file --raw .#lib.provider.pinBackend)" = tack
      test ! -e generated/flake.lock
      nix eval --no-update-lock-file --json generated/.#deploy.nodes --apply builtins.attrNames | jq -e '. == ["node-a"]'
      cp flake.nix /root/migrated-flake.nix
      cp generated/flake.nix /root/deployment-flake.nix
      sha256sum flake.nix .tack/pins.toml .tack/pins.lock.json > /root/provider.sha256
    """)
    controller.wait_until_succeeds("curl --fail --silent --unix-socket /run/hostenv-provider.sock http://localhost/ui/login")
    controller.succeed("cd /root/provider && sha256sum --check /root/provider.sha256")
    controller.succeed("""
      set -eu
      cd /root/provider
      systemctl stop provider-fixture.service
      if grep -E '/(hostenv|runghc|ghc)"|#provider-cli"' /root/service.trace; then
        echo 'The migration started a provider command or compiler.' >&2
        exit 1
      fi
      cd /root
      mv provider hosted
      git clone hosted provider
      cd provider
      git config submodule.declarations.url /root/declarations
      git -c protocol.file.allow=always submodule update --init --recursive
      hostenv adopt
      cp .tack/pins.lock.json /root/initial-pins.json
      sha256sum flake.nix .tack/pins.toml .tack/pins.lock.json generated/* > /root/accepted.sha256
      printf 'throw "Broken Tack project fixture."\n' > /root/projects/other/.hostenv/hostenv.nix
      git -C /root/projects/other commit -qam 'Create a broken project revision.'
      if hostenv update fixture__other --webhook-project fixture__other >/root/rejected.log 2>&1; then
        echo 'The provider accepted the broken project revision' >&2
        exit 1
      fi
      grep -F 'Broken Tack project fixture.' /root/rejected.log
      sha256sum -c /root/accepted.sha256
      git -C /root/projects/site commit --allow-empty -qm 'Advance the site project.'
      printf '\n# Unstaged provider edit.\n' >> .tack/pins.toml
      if nix eval --no-update-lock-file --json generated/.#deploy.nodes --apply builtins.attrNames >/root/stale.log 2>&1; then
        echo 'Deployment accepted edited pins without a new plan.' >&2
        exit 1
      fi
      grep -F 'differ from the accepted deployment plan' /root/stale.log
      export TACK_DIR=/root/unrelated-tack
      hostenv update fixture__site --webhook-project fixture__site
      git diff --cached --exit-code -- .tack/pins.toml
      grep -Fq '# Unstaged provider edit.' .tack/pins.toml
      test ! -e "$TACK_DIR"
      app=$(jq -r '.environments | to_entries[] | select(.value.providerInput == "fixture__site") | "env-" + .key' generated/plan.json)
      jq -e --arg app "$app" --slurpfile before /root/initial-pins.json '
        .fixture__site.rev != $before[0].fixture__site.rev
        and .[$app].rev == .fixture__site.rev
        and .[$app].rev != $before[0][$app].rev
        and (del(.fixture__site, .[$app]) == ($before[0] | del(.fixture__site, .[$app])))
      ' .tack/pins.lock.json
      test ! -e flake.lock
      test ! -e generated/flake.lock
      cmp flake.nix /root/migrated-flake.nix
      cmp generated/flake.nix /root/deployment-flake.nix
      export PROFILE="''${app#env-}"
      export PATH="${lib.makeBinPath deploymentTools}:$PATH"
      hostenv deploy --environment "$PROFILE" --expected-node node-a | tee /root/deployment
      selected=$(readlink -f .hostenv-provider/provider-plan)
      grep -Fx "path:$selected?dir=generated#\\"node-a\\".\\"$PROFILE\\"" /root/activated
      grep -Fx "Confirmed node-a.$PROFILE." /root/deployment
      test ! -e .hostenv-provider/results

      # The next plan must edit the manifest. Accept the earlier fixture edit first.
      git add .tack/pins.toml
      printf '{ environments.main.enable = false; }\n' > /root/projects/site/.hostenv/hostenv.nix
      git -C /root/projects/site commit -qam 'Disable the last site environment.'
      hostenv update fixture__site --webhook-project fixture__site
      jq -e --arg app "$app" 'has($app) == false and (."$declared" | has($app) == false)' .tack/pins.lock.json
      jq -e 'all(.environments[]; .providerInput != "fixture__site")' generated/plan.json
      nix eval --offline --json --no-update-lock-file ./generated#deploy.nodes --apply builtins.attrNames
    """)
  '';
}
