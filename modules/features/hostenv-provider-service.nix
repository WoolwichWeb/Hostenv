{ config, ... }:
let
  packagesFor = config.flake.lib.hostenv.packagesFor;
  tackPackage = config.flake.lib.hostenv.tackPackage;
in
{
  flake.modules.hostenv.hostenv-provider-service =
    {
      lib,
      config,
      pkgs,
      ...
    }:
    let
      cfg = config.services.hostenv-provider;
      providerService = (packagesFor pkgs).provider.service;
      workerGenerationFile = "${config.hostenv.stateDir}/hostenv-provider/worker-generation";
      databaseName = "hostenv-provider";
      databaseUnits = lib.optional config.services.postgresql.enable "postgresql.service";
      servicePath = [
        pkgs.coreutils
        pkgs.curl
        pkgs.git
        pkgs.bind.dnsutils
        pkgs.diffutils
        pkgs.nix
        pkgs.openssh
        config.services.postgresql.package
        pkgs.jq
        (tackPackage pkgs.stdenv.hostPlatform.system)
      ];
      environment = config.environments.${config.hostenv.environmentName};
      webhookHost = environment.canonicalHost;
      webhookHosts = lib.filterAttrs (_: host: host.globalRedirect == null) environment.virtualHosts;
      configFile = pkgs.writeText "hostenv-provider-config.json" (
        builtins.toJSON {
          dataDir = cfg.dataDir;
          flakeRoot = cfg.flakeRoot;
          listenSocket = cfg.listenSocket;
          inherit webhookHost;
          uiBasePath = cfg.uiBasePath;
          uiBaseUrl = "${cfg.uiScheme}://${webhookHost}";
          dbUri = cfg.dbUri;
          gitlabOAuthSecretsFile = cfg.gitlabOAuthSecretsFile;
          repository = cfg.repository;
          initialAdmin = cfg.initialAdmin;
          gitlabHosts = cfg.gitlabHosts;
          gitCredentialsFile = cfg.gitCredentialsFile;
          gitConfigFile = cfg.gitConfigFile;
          inherit workerGenerationFile;
          handoffDirectories = { inherit (config.hostenv) stateDir runtimeDir; };
          serviceProfile = config.hostenv.userName;
        }
      );
      handoffCommand = pkgs.writeShellApplication {
        name = "hostenv-provider-handoff";
        runtimeInputs = servicePath;
        text = ''
          exec ${cfg.package}/bin/hostenv-provider-service "$@" --config ${configFile}
        '';
      };

    in
    {
      options.services.hostenv-provider = {
        enable = lib.mkEnableOption "Hostenv provider service";

        repository = lib.mkOption {
          type = lib.types.submodule {
            options = {
              url = lib.mkOption {
                type = lib.types.strMatching "https://[^/@?#[:space:]]+/[^?#[:space:]]+";
                description = "HTTPS clone URL on repository.identity.host, without credentials.";
              };
              branch = lib.mkOption {
                type = lib.types.str;
                description = "Branch that holds the provider configuration and saved deployment plan.";
              };
              identity = lib.mkOption {
                type = lib.types.submodule {
                  options = {
                    host = lib.mkOption {
                      type = lib.types.strMatching "[^/@?#[:space:]]+";
                      example = "gitlab.com";
                      description = "Hostname in the provider repository's GitLab address. Include the port if the address specifies one.";
                    };
                  };
                };
                description = "GitLab host used to recognise pushes from this provider service.";
              };
            };
          };
          description = "GitLab repository that holds the provider configuration and the plan the service deploys.";
        };

        initialAdmin = lib.mkOption {
          type = lib.types.submodule {
            options = {
              issuer = lib.mkOption {
                type = lib.types.str;
                default = "https://${cfg.repository.identity.host}";
                defaultText = lib.literalExpression ''"https://''${config.services.hostenv-provider.repository.identity.host}"'';
                example = "https://gitlab.com";
                description = "HTTPS origin of repository.identity.host.";
              };
              username = lib.mkOption {
                type = lib.types.strMatching "[a-zA-Z0-9][a-zA-Z0-9_.-]*";
                description = "GitLab username of the initial administrator. Enter the username without the @ prefix.";
              };
            };
          };
          description = "GitLab account that becomes the first Hostenv administrator when it signs in.";
        };

        package = lib.mkOption {
          type = lib.types.package;
          default = providerService;
          defaultText = lib.literalExpression "hostenv-provider-service";
          description = "Package providing the hostenv-provider-service executable.";
        };

        uiPackage = lib.mkOption {
          type = lib.types.nullOr lib.types.package;
          default = null;
          description = "Optional Hostenv web application release. Leave unset to use the release supplied with the service.";
        };

        dataDir = lib.mkOption {
          type = lib.types.str;
          default = "${config.hostenv.dataDir}/hostenv-provider";
          description = "Directory containing the provider's Git clone, owned by the provider account.";
        };

        listenSocket = lib.mkOption {
          type = lib.types.str;
          default = "${config.hostenv.runtimeDir}/hostenv-provider.sock";
          description = "Unix socket on which the provider service listens.";
        };

        uiBasePath = lib.mkOption {
          type = lib.types.str;
          default = "/ui";
          description = "URL path for the administration interface.";
        };

        uiScheme = lib.mkOption {
          type = lib.types.str;
          default = "https";
          description = "URL scheme used for GitLab sign-in redirects.";
        };

        dbUri = lib.mkOption {
          type = lib.types.str;
          default = "host=${config.services.postgresql.runtimeDir} dbname=${databaseName} user=${config.hostenv.userName}";
          description = "PostgreSQL connection string. The default uses the local PostgreSQL socket and the service account.";
        };

        gitlabOAuthSecretsFile = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = "${config.hostenv.stateDir}/hostenv-provider/gitlab-oauth";
          description = "Path to the private file containing the GitLab application's ID and secret.";
        };

        gitlabHosts = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ "gitlab.com" ];
          description = "GitLab hosts from which users may sign in.";
        };

        gitCredentialsFile = lib.mkOption {
          type = lib.types.str;
          default = "${config.hostenv.stateDir}/hostenv-provider/git-credentials";
          description = "Former service credential file. Hostenv clears this file on upgrade. Keep it outside the provider repository.";
        };

        gitConfigFile = lib.mkOption {
          type = lib.types.str;
          default = "${config.hostenv.stateDir}/hostenv-provider/gitconfig";
          description = "Hostenv stores its deployment keys and repository setup lock in the parent directory. It leaves the Git configuration file untouched.";
        };

        flakeRoot = lib.mkOption {
          type = lib.types.str;
          default = ".";
          description = "Subdirectory within the Git clone that contains flake.nix.";
        };
      };

      config = lib.mkIf cfg.enable {
        assertions = [
          {
            assertion =
              cfg.gitlabOAuthSecretsFile != null
              && cfg.initialAdmin.issuer == "https://${cfg.repository.identity.host}"
              && builtins.elem cfg.initialAdmin.issuer (map (host: "https://${host}") cfg.gitlabHosts);
            message = "To connect the provider repository, set gitlabOAuthSecretsFile and choose an initialAdmin account from repository.identity.host. Include that host in gitlabHosts.";
          }
        ];

        services.postgresql = {
          enable = lib.mkDefault true;
          user = lib.mkDefault config.hostenv.userName;
          ensureDatabases = [ databaseName ];
        };

        services.nginx.enable = lib.mkDefault true;
        services.nginx.virtualHosts = lib.mkMerge [
          (lib.mapAttrs (name: _: {
            serverName = lib.mkDefault name;
            locations."~ ^/webhook/" = {
              recommendedProxySettings = true;
              proxyPass = "http://unix:${cfg.listenSocket}:";
            };
          }) webhookHosts)
          {
            "${webhookHost}".locations = {
              "/api/" = {
                recommendedProxySettings = true;
                proxyWebsockets = true;
                proxyPass = "http://unix:${cfg.listenSocket}:";
              };
              "${cfg.uiBasePath}" = {
                recommendedProxySettings = true;
                proxyPass = "http://unix:${cfg.listenSocket}:";
              };
            };
          }
        ];

        systemd.services.hostenv-provider = {
          description = "Hostenv provider service";
          environment = { TACK_NIX_CONF_TOKENS = "0"; } // lib.optionalAttrs (cfg.uiPackage != null) {
            HOSTENV_UI = toString cfg.uiPackage;
          };
          wantedBy = [ "default.target" ];
          after = [ "network.target" ] ++ databaseUnits;
          requires = databaseUnits;
          restartIfChanged = false;
          unitConfig."X-SwitchMethod" = "keep-old";
          path = servicePath;
          serviceConfig = {
            ExecStart = "${cfg.package}/bin/hostenv-provider-service --config ${configFile}";
            WorkingDirectory = "/";
            Restart = "on-failure";
            RestartSec = "5s";
          };
        };

        systemd.services.hostenv-provider-worker = {
          description = "Hostenv deployment queue";
          wantedBy = [ "default.target" ];
          after = databaseUnits;
          requires = databaseUnits;
          # Activation can reload both units while this process awaits
          # deploy-rs confirmation and records the delivery outcome.
          restartIfChanged = false;
          stopIfChanged = false;
          unitConfig."X-SwitchMethod" = "keep-old";
          environment = config.systemd.services.hostenv-provider.environment;
          path = servicePath;
          serviceConfig = {
            ExecStart = "${cfg.package}/bin/hostenv-provider-service --worker --config ${configFile}";
            WorkingDirectory = "/";
            Restart = "always";
            RestartSec = "5s";
          };
        };

        activate = lib.mkAfter (
          let
            systemctl = "${config.systemd.package}/bin/systemctl";
            curl = "${lib.getExe pkgs.curl}";
            generation = builtins.hashString "sha256" (
              config.systemd.units."hostenv-provider.service".text
              + config.systemd.units."hostenv-provider-worker.service".text
            );
            loginPath =
              if cfg.uiBasePath == "/" then "/login" else "${lib.removeSuffix "/" cfg.uiBasePath}/login";
          in
          ''
            # sd-switch has installed the new units. The worker will pick up
            # this generation after completing its current delivery.
            providerGenerationFile=${lib.escapeShellArg workerGenerationFile}
            providerGeneration=${lib.escapeShellArg generation}
            providerPrevious=$(cat "$providerGenerationFile" 2>/dev/null || true)
            if [ -n "$providerPrevious" ] && [ "$providerPrevious" != "$providerGeneration" ]; then
              ${systemctl} --user try-restart hostenv-provider.service || exit 1
            fi

            # An existing deployment should have its HTTP endpoint back before
            # deploy-rs confirms activation. The first activation can precede
            # provisioning of the checkout and database.
            if [ -n "$providerPrevious" ]; then
              providerReady=
              for providerAttempt in $(seq 1 45); do
                if ${curl} --noproxy '*' --fail --silent --max-time 2 \
                    --unix-socket ${lib.escapeShellArg cfg.listenSocket} \
                    ${lib.escapeShellArg "http://localhost${loginPath}"} >/dev/null; then
                  providerReady=1
                  break
                fi
                sleep 1
              done
              if [ -z "$providerReady" ]; then
                echo 'Provider-service did not become ready. Check the user journal for hostenv-provider.service before retrying.' >&2
                exit 1
              fi
            fi
            mkdir -p "$(dirname "$providerGenerationFile")" || exit 1
            providerMarker=$(mktemp "$providerGenerationFile.XXXXXX") || exit 1
            printf '%s\n' "$providerGeneration" > "$providerMarker" &&
              mv -f "$providerMarker" "$providerGenerationFile" || exit 1
          ''
        );
        profile = [
          cfg.package
          handoffCommand
        ];
      };
    };
}
