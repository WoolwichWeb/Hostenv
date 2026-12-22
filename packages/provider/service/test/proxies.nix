{ pkgs, hostenv }:
let
  inherit (pkgs) lib;
  system = pkgs.stdenv.hostPlatform.system;
  environment = (hostenv.lib.hostenv.makeHostenv.${system} [
    {
      hostenv = {
        organisation = "example";
        project = "provider";
        hostenvHostname = "example.test";
        root = ./.;
      };
      services.hostenv-provider = {
        enable = true;
        repository = {
          url = "https://gitlab.com/example/provider.git";
          branch = "main";
          identity.host = "gitlab.com";
        };
        initialAdmin.username = "admin";
      };
      environments.main = {
        enable = true;
        type = "testing";
        virtualHosts."hosting.test".canonical = true;
      };
    }
  ] "main").config;
  config = lib.findFirst (pkg: lib.getName pkg == "nginx-conf")
    (throw "Missing environment nginx.conf") environment.profile;
  public = hostenv.inputs.nixpkgs.lib.nixosSystem {
    inherit system;
    modules = [
      (hostenv.lib.hostenv.nginxFrontdoor.mkNodeNginxConfig {
        inherit lib;
        inherit (environment.hostenv) runtimeRoot;
        defaultEnableLetsEncrypt = true;
        envs.provider = {
          inherit (environment) hostenv;
          inherit (environment.environments.main) enable type virtualHosts;
          providerServiceRepository = environment.services.hostenv-provider.repository;
        };
      })
      {
        system.stateVersion = "25.11";
      }
    ];
  };
in
pkgs.runCommand "provider-proxies" { } ''
  mkdir -p "$out"
  cp ${config}/etc/nginx/nginx.conf "$out/environment"
  cp ${public.config.environment.etc."nginx/nginx.conf".source} "$out/public"
  ln -s ${environment.services.nginx.package}/bin/nginx "$out/environment-nginx"
  ln -s ${public.config.services.nginx.package}/bin/nginx "$out/public-nginx"
''
