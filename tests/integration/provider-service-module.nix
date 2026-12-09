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
  locations = env.config.services.nginx.virtualHosts.${expectedHost}.locations;
  proxySocket = "http://unix:${env.config.services.hostenv-provider.listenSocket}:";
  servicePath = env.config.systemd.services.hostenv-provider.path;
  tackOnPath = lib.any (pkg: (pkg.pname or "") == "tack") servicePath;
  providerOnPath = lib.any (pkg: lib.getName pkg == "hostenv-provider") servicePath;
  worker = env.config.systemd.services.hostenv-provider-worker;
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
  "Provider-service should preserve request paths, use the nginx vhost defaults, include Tack and the provider CLI, and keep an in-flight worker running through activation."
