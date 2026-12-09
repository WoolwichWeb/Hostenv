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
  servicePath = env.config.systemd.services.hostenv-provider.path;
  tackOnPath = lib.any (pkg: (pkg.pname or "") == "tack") servicePath;
  providerOnPath = lib.any (pkg: lib.getName pkg == "hostenv-provider") servicePath;
  ok =
    vhostNames.success
    && builtins.elem expectedHost vhostNames.value
    && fallbackServerName.success
    && fallbackServerName.value == "example.test"
    && nginxPreStart.success
    && tackOnPath
    && providerOnPath;
in
asserts.assertTrue "provider-service-module-eval"
  ok
  "Provider-service should use the nginx vhost defaults and include Tack and the provider CLI in the service path."
