{ pkgs, makeHostenv }:
let
  lib = pkgs.lib;

  env = makeHostenv [
    ({ ... }: {
      hostenv = {
        organisation = "acme";
        project = "demo";
        hostenvHostname = "hosting.test";
        root = ./.;
      };
      services.hostenv-provider.enable = true;
      services.hostenv-provider.repository = {
        url = "https://gitlab.com/example/provider.git";
        branch = "main";
        identity.host = "gitlab.com";
      };
      services.hostenv-provider.initialAdmin.username = "hosting-admin";
      services.nginx.virtualHosts."example.test" = { };
      environments.main = {
        enable = true;
        type = "testing";
      };
    })
  ] "main";

  vhostNames = builtins.tryEval (builtins.attrNames env.config.services.nginx.virtualHosts);
  fallbackServerName = builtins.tryEval env.config.services.nginx.virtualHosts."example.test".serverName;
  nginxPreStart = builtins.tryEval env.config.systemd.services.nginx.preStart;
  expectedHost = env.config.hostenv.hostname;
  canonicalEnv = env.extendModules {
    modules = [ {
      environments.main.virtualHosts = {
        "console.example.test".canonical = true;
        "previous.example.test" = { };
        "redirect.example.test".globalRedirect = "console.example.test";
      };
    } ];
  };
  canonicalServiceConfig =
    lib.last (lib.splitString " --config " canonicalEnv.config.systemd.services.hostenv-provider.serviceConfig.ExecStart);
  retainedGeneratedHostEnv = canonicalEnv.extendModules {
    modules = [ { environments.main.virtualHosts.${expectedHost}.globalRedirect = lib.mkForce null; } ];
  };
  noOAuthEnv = canonicalEnv.extendModules {
    modules = [ { services.hostenv-provider.gitlabOAuthSecretsFile = null; } ];
  };
  alternateIssuerEnv = env.extendModules {
    modules = [ {
      services.hostenv-provider.gitlabHosts = [ "gitlab.com" "gitlab.example.test" ];
      services.hostenv-provider.initialAdmin.issuer = "https://gitlab.example.test";
    } ];
  };
  customDatabaseSocketEnv = env.extendModules {
    modules = [ { services.postgresql.runtimeDir = "/run/provider-postgresql"; } ];
  };
  customConnectionEnv = env.extendModules {
    modules = [ { services.hostenv-provider.dbUri = "host=/run/provider-postgresql dbname=provider"; } ];
  };
  disabledDbEnv = env.extendModules {
    modules = [ {
      services.postgresql.enable = false;
      services.hostenv-provider.dbUri = "host=/run/provider-postgresql dbname=provider";
    } ];
  };
  locations = env.config.services.nginx.virtualHosts.${expectedHost}.locations;
  proxySocket = "http://unix:${env.config.services.hostenv-provider.listenSocket}:";
  service = env.config.systemd.services.hostenv-provider;
  servicePath = service.path;
  executable = "${env.config.services.hostenv-provider.package}/bin/hostenv-provider-service";
  handoff = lib.findFirst (pkg: lib.getName pkg == "hostenv-provider-handoff")
    (throw "The provider service profile must include the handoff command.") env.config.profile;
  tackOnPath = lib.any (pkg: (pkg.pname or "") == "tack") servicePath;
  providerOnPath = lib.any (pkg: lib.getName pkg == "hostenv") servicePath;
  worker = env.config.systemd.services.hostenv-provider-worker;
  tackCredentialsMatch = evaluatedEnv: expected:
    let units = evaluatedEnv.config.systemd.services;
    in lib.all (unit: unit.environment.TACK_NIX_CONF_TOKENS == expected)
      [ units.hostenv-provider units.hostenv-provider-worker ];
  db = env.config.services.postgresql;
  hasDatabaseDependency = unit:
    builtins.elem "postgresql.service" unit.after
    && builtins.elem "postgresql.service" unit.requires;
  independentOfDatabaseUnit = evaluatedEnv:
    let
      cfg = evaluatedEnv.config;
    in
    !cfg.services.postgresql.enable
    && lib.all (unit:
      !builtins.elem "postgresql.service" unit.after
      && !builtins.elem "postgresql.service" unit.requires
      && builtins.elem cfg.services.postgresql.package unit.path
    ) [ cfg.systemd.services.hostenv-provider cfg.systemd.services.hostenv-provider-worker ];
  ok =
    vhostNames.success
    && builtins.elem expectedHost vhostNames.value
    && fallbackServerName.success
    && fallbackServerName.value == "example.test"
    && nginxPreStart.success
    && locations."/ui".proxyPass == proxySocket
    && locations."/api/".proxyPass == proxySocket
    && locations."/api/".proxyWebsockets
    && canonicalEnv.config.services.nginx.virtualHosts."console.example.test".locations."/api/".proxyWebsockets
    && locations."~ ^/webhook/".proxyPass == proxySocket
    && canonicalEnv.config.services.nginx.virtualHosts."console.example.test".locations."/ui".proxyPass == proxySocket
    && canonicalEnv.config.services.nginx.virtualHosts."console.example.test".locations."~ ^/webhook/".proxyPass == proxySocket
    && canonicalEnv.config.services.nginx.virtualHosts."previous.example.test".locations."~ ^/webhook/".proxyPass == proxySocket
    && !(canonicalEnv.config.services.nginx.virtualHosts."previous.example.test".locations ? "/ui")
    && !(canonicalEnv.config.services.nginx.virtualHosts ? "redirect.example.test")
    && !(canonicalEnv.config.services.nginx.virtualHosts ? ${expectedHost})
    && retainedGeneratedHostEnv.config.services.nginx.virtualHosts.${expectedHost}.locations."~ ^/webhook/".proxyPass == proxySocket
    && env.config.services.hostenv-provider.gitlabOAuthSecretsFile == "${env.config.hostenv.stateDir}/hostenv-provider/gitlab-oauth"
    && noOAuthEnv.config.services.hostenv-provider.gitlabOAuthSecretsFile == null
    && db.enable
    && db.user == env.config.hostenv.userName
    && db.runtimeDir == env.config.hostenv.runtimeDir
    && db.ensureDatabases == [ "hostenv-provider" ]
    && env.config.services.hostenv-provider.dbUri == "host=${db.runtimeDir} dbname=hostenv-provider user=${db.user}"
    && hasDatabaseDependency service
    && hasDatabaseDependency worker
    && builtins.elem db.package servicePath
    && builtins.elem db.package worker.path
    && customDatabaseSocketEnv.config.services.hostenv-provider.dbUri == "host=/run/provider-postgresql dbname=hostenv-provider user=${db.user}"
    && customConnectionEnv.config.services.postgresql.enable
    && hasDatabaseDependency customConnectionEnv.config.systemd.services.hostenv-provider
    && hasDatabaseDependency customConnectionEnv.config.systemd.services.hostenv-provider-worker
    && independentOfDatabaseUnit disabledDbEnv
    && env.config.services.hostenv-provider.initialAdmin.username == "hosting-admin"
    && env.config.services.hostenv-provider.initialAdmin.issuer == "https://gitlab.com"
    && alternateIssuerEnv.config.services.hostenv-provider.initialAdmin.issuer == "https://gitlab.example.test"
    && env.config.systemd.services.hostenv-provider.serviceConfig.WorkingDirectory == "/"
    && env.config.systemd.services.hostenv-provider-worker.serviceConfig.WorkingDirectory == "/"
    && tackOnPath
    && lib.all (unit: lib.hasPrefix executable unit.serviceConfig.ExecStart) [ service worker ]
    && !providerOnPath && !lib.any (pkg: lib.hasPrefix "ghc" (lib.getName pkg)) (servicePath ++ worker.path)
    && !worker.restartIfChanged
    && !worker.stopIfChanged
    && worker.unitConfig."X-SwitchMethod" == "keep-old"
    && lib.hasInfix "--worker --config" worker.serviceConfig.ExecStart
    && lib.hasInfix "try-restart hostenv-provider.service" env.config.activate;
in
assert lib.assertMsg (tackCredentialsMatch env "0")
  "The provider web service and worker should disable host-wide Nix credentials for Tack.";
assert lib.assertMsg ok "Check the provider service's nginx routes, OAuth file, PostgreSQL defaults and systemd units.";
pkgs.runCommand "provider-service-module-eval" { } ''
  if ${pkgs.strace}/bin/strace -f -e execve -o trace ${handoff}/bin/hostenv-provider-handoff --invalid >output 2>&1; then
    echo "The handoff command accepted an unknown option." >&2
    exit 1
  fi
  grep -F 'execve("${executable}"' trace
  grep -F 'Usage: hostenv-provider-service' output
  ${lib.getExe pkgs.jq} -e '
    .uiBaseUrl == "https://console.example.test" and .uiBasePath == "/ui" and
    .handoffDirectories == ${builtins.toJSON { inherit (canonicalEnv.config.hostenv) stateDir runtimeDir; }}
  ' ${lib.escapeShellArg canonicalServiceConfig} > "$out"
''
