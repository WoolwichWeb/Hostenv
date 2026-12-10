{ pkgs, makeHostenv }:
let
  lib = pkgs.lib;
  support = import ../support { inherit pkgs lib; };
  asserts = support.asserts;

  env = makeHostenv [
    ({ ... }: {
      hostenv = {
        organisation = "acme";
        project = "demo";
        hostenvHostname = "hosting.test";
        root = ./.;
      };
      services.hostenv-provider.enable = true;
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
    modules = [ { environments.main.virtualHosts."console.example.test".canonical = true; } ];
  };
  explicitHostEnv = canonicalEnv.extendModules {
    modules = [ {
      services.hostenv-provider.webhookHost = "hooks.example.test";
      services.hostenv-provider.gitlabOAuthSecretsFile = null;
    } ];
  };
  externalDbEnv = env.extendModules {
    modules = [ { services.hostenv-provider.dbUri = "host=/run/shared-postgresql dbname=provider"; } ];
  };
  disabledDbEnv = env.extendModules {
    modules = [ { services.postgresql.enable = false; } ];
  };
  managed = (env.extendModules {
    modules = [ {
      services.hostenv-provider.repository = {
        url = "ssh://git@gitlab.com/example/provider.git";
        branch = "main";
        identity = {
          host = "gitlab.com";
          id = "123456";
        };
      };
      services.hostenv-provider.initialAdmin = {
        issuer = "https://gitlab.com";
        username = "hosting-admin";
      };
    } ];
  }).config;
  locations = env.config.services.nginx.virtualHosts.${expectedHost}.locations;
  proxySocket = "http://unix:${env.config.services.hostenv-provider.listenSocket}:";
  service = env.config.systemd.services.hostenv-provider;
  servicePath = service.path;
  tackOnPath = lib.any (pkg: (pkg.pname or "") == "tack") servicePath;
  providerOnPath = lib.any (pkg: lib.getName pkg == "hostenv-provider") servicePath;
  worker = env.config.systemd.services.hostenv-provider-worker;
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
    ) [ cfg.systemd.services.hostenv-provider cfg.systemd.services.hostenv-provider-worker ];
  ok =
    vhostNames.success
    && builtins.elem expectedHost vhostNames.value
    && fallbackServerName.success
    && fallbackServerName.value == "example.test"
    && nginxPreStart.success
    && locations."/ui".proxyPass == proxySocket
    && locations."~ ^/webhook/".proxyPass == proxySocket
    && canonicalEnv.config.services.hostenv-provider.webhookHost == "console.example.test"
    && canonicalEnv.config.services.hostenv-provider.uiHost == "console.example.test"
    && canonicalEnv.config.services.nginx.virtualHosts."console.example.test".locations."~ ^/webhook/".proxyPass == proxySocket
    && explicitHostEnv.config.services.hostenv-provider.uiHost == "hooks.example.test"
    && env.config.services.hostenv-provider.gitlabOAuthSecretsFile == "${env.config.hostenv.stateDir}/hostenv-provider/gitlab-oauth"
    && explicitHostEnv.config.services.hostenv-provider.gitlabOAuthSecretsFile == null
    && db.enable
    && db.user == env.config.hostenv.userName
    && db.runtimeDir == env.config.hostenv.runtimeDir
    && db.ensureDatabases == [ "hostenv-provider" ]
    && env.config.services.hostenv-provider.dbUri == "host=${db.runtimeDir} dbname=hostenv-provider user=${db.user}"
    && hasDatabaseDependency service
    && hasDatabaseDependency worker
    && independentOfDatabaseUnit externalDbEnv
    && externalDbEnv.config.services.postgresql.ensureDatabases == [ ]
    && independentOfDatabaseUnit disabledDbEnv
    && managed.services.hostenv-provider.initialAdmin.username == "hosting-admin"
    && managed.services.hostenv-provider.repository.identity.id == "123456"
    && managed.systemd.services.hostenv-provider.serviceConfig.WorkingDirectory == "/"
    && managed.systemd.services.hostenv-provider-worker.serviceConfig.WorkingDirectory == "/"
    && tackOnPath
    && providerOnPath
    && !worker.restartIfChanged
    && !worker.stopIfChanged
    && worker.unitConfig."X-SwitchMethod" == "keep-old"
    && lib.hasInfix "--worker --config" worker.serviceConfig.ExecStart
    && lib.hasInfix "try-restart hostenv-provider.service" env.config.activate;
in
asserts.assertTrue "provider-service-module-eval"
  ok
  "Check the provider service's nginx routes, OAuth file, PostgreSQL defaults and systemd units."
