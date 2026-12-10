{ config, ... }:
let
  packagesFor = config.flake.lib.hostenv.packagesFor;
  tackPackage = config.flake.lib.hostenv.tackPackage;
in
{
  flake.modules.hostenv.hostenv-provider-service =
    { lib, config, pkgs, ... }:
    let
      cfg = config.services.hostenv-provider;
      providerService = (packagesFor pkgs).hostenv-provider-service;
      serviceBin = providerService.override {
        sourceRoot = cfg.source;
        haskellDeps = cfg.haskellDeps;
      };
      ghc = serviceBin.ghc;
      proxySocket = "http://unix:${cfg.listenSocket}:";
      workerGenerationFile = "${config.hostenv.stateDir}/hostenv-provider/worker-generation";
      databaseName = "hostenv-provider";
      defaultDbUri = "host=${config.hostenv.runtimeDir} dbname=${databaseName} user=${config.hostenv.userName}";
      usesLocalPostgresql = cfg.dbUri == defaultDbUri;
      databaseUnits = lib.optional (usesLocalPostgresql && config.services.postgresql.enable) "postgresql.service";
      command = "${cfg.package}/bin/hostenv-provider-service";
      servicePath = [
        pkgs.coreutils
        pkgs.curl
        pkgs.git
        pkgs.bind
        pkgs.nix
        pkgs.openssh
        (packagesFor pkgs).hostenv-provider
        (tackPackage pkgs.stdenv.hostPlatform.system)
        ghc
      ];
      configFile = pkgs.writeText "hostenv-provider-config.json" (builtins.toJSON {
        dataDir = cfg.dataDir;
        flakeRoot = cfg.flakeRoot;
        listenSocket = cfg.listenSocket;
        webhookHost = cfg.webhookHost;
        uiBasePath = cfg.uiBasePath;
        uiBaseUrl = "${cfg.uiScheme}://${cfg.uiHost}";
        dbUri = cfg.dbUri;
        gitlabOAuthSecretsFile = cfg.gitlabOAuthSecretsFile;
        repository = cfg.repository;
        initialAdmin = cfg.initialAdmin;
        gitlabHosts = cfg.gitlabHosts;
        gitCredentialsFile = cfg.gitCredentialsFile;
        gitConfigFile = cfg.gitConfigFile;
        inherit workerGenerationFile;
        serviceProfile = config.hostenv.userName;
      });

    in
    {
      options.services.hostenv-provider = {
        enable = lib.mkEnableOption "Hostenv provider service";

        repository = lib.mkOption {
          type = lib.types.nullOr (lib.types.submodule {
            options = {
              url = lib.mkOption {
                type = lib.types.strMatching "(https://|ssh://(git@)?)[^/@?#[:space:]]+/[^?#[:space:]]+";
                description = "Git remote URL for the provider repository, without credentials.";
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
                      description = "Canonical Git service hostname and optional port for the repository identity.";
                    };
                    id = lib.mkOption {
                      type = lib.types.strMatching "[^[:space:][:cntrl:]]+";
                      example = "123456";
                      description = "Repository ID assigned by the Git service, as a string.";
                    };
                  };
                };
                description = "Repository identity used to recognise the provider's own pushes.";
              };
            };
          });
          default = null;
          description = "Provider repository to connect during setup. Existing installations can keep using their manually configured checkout.";
        };

        initialAdmin = lib.mkOption {
          type = lib.types.nullOr (lib.types.submodule {
            options = {
              issuer = lib.mkOption {
                type = lib.types.str;
                example = "https://gitlab.com";
                description = "HTTPS origin of the GitLab instance that issues the administrator's identity.";
              };
              username = lib.mkOption {
                type = lib.types.strMatching "[a-zA-Z0-9][a-zA-Z0-9_.-]*";
                description = "GitLab username of the initial administrator. Enter the username without the @ prefix.";
              };
            };
          });
          default = null;
          description = "Account authorised to claim the initial administrator role.";
        };

        source = lib.mkOption {
          type = lib.types.path;
          default = providerService.src;
          defaultText = lib.literalExpression "hostenv-provider-service.src";
          description = "Path to the hostenv-provider-service source tree.";
        };

        haskellDeps = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = providerService.haskellDeps;
          defaultText = lib.literalExpression "hostenv-provider-service.haskellDeps";
          description = "Haskell package names required by hostenv-provider-service.";
        };

        package = lib.mkOption {
          type = lib.types.package;
          default = serviceBin;
          defaultText = lib.literalExpression ''
            hostenv-provider-service.override {
              sourceRoot = config.services.hostenv-provider.source;
              haskellDeps = config.services.hostenv-provider.haskellDeps;
            }
          '';
          description = "Package providing the hostenv-provider-service executable.";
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

        webhookHost = lib.mkOption {
          type = lib.types.str;
          default = config.environments.${config.hostenv.environmentName}.canonicalHost;
          description = "Hostname that serves provider webhooks and the administration interface.";
        };

        uiBasePath = lib.mkOption {
          type = lib.types.str;
          default = "/ui";
          description = "URL path for the administration interface.";
        };

        uiHost = lib.mkOption {
          type = lib.types.str;
          default = cfg.webhookHost;
          description = "Hostname used for GitLab sign-in redirects.";
        };

        uiScheme = lib.mkOption {
          type = lib.types.str;
          default = "https";
          description = "URL scheme used for GitLab sign-in redirects.";
        };

        dbUri = lib.mkOption {
          type = lib.types.str;
          default = defaultDbUri;
          description = "PostgreSQL connection string used by the provider service.";
        };

        gitlabOAuthSecretsFile = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = "${config.hostenv.stateDir}/hostenv-provider/gitlab-oauth";
          description = "Path to a private file containing the GitLab client_id and client_secret. Set to null to disable GitLab sign-in.";
        };

        gitlabHosts = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ "gitlab.com" ];
          description = "GitLab hosts from which users may sign in.";
        };

        gitCredentialsFile = lib.mkOption {
          type = lib.types.str;
          default = "${config.hostenv.stateDir}/hostenv-provider/git-credentials";
          description = "Path outside the provider checkout for the generated Git credential store.";
        };

        gitConfigFile = lib.mkOption {
          type = lib.types.str;
          default = "${config.hostenv.stateDir}/hostenv-provider/gitconfig";
          description = "Path to the Git configuration file used by the provider service.";
        };

        flakeRoot = lib.mkOption {
          type = lib.types.str;
          default = ".";
          description = "Subdirectory within the Git clone that contains flake.nix.";
        };
      };

      config = lib.mkIf cfg.enable {
        assertions = lib.optional (cfg.repository != null) {
          assertion = cfg.initialAdmin != null
            && cfg.gitlabOAuthSecretsFile != null
            && builtins.elem cfg.initialAdmin.issuer (map (host: "https://${host}") cfg.gitlabHosts);
          message = "To connect services.hostenv-provider.repository, configure GitLab sign-in and set initialAdmin to a user on one of services.hostenv-provider.gitlabHosts.";
        };

        services.postgresql = lib.mkIf usesLocalPostgresql {
          enable = lib.mkDefault true;
          user = lib.mkDefault config.hostenv.userName;
          ensureDatabases = [ databaseName ];
        };

        services.nginx.enable = lib.mkDefault true;
        services.nginx.virtualHosts = {
          "${cfg.webhookHost}" = {
            locations = lib.mkMerge [
              {
                "~ ^/webhook/" = {
                  recommendedProxySettings = true;
                  proxyPass = proxySocket;
                };
              }
              {
                "${cfg.uiBasePath}" = {
                  recommendedProxySettings = true;
                  proxyPass = proxySocket;
                };
              }
            ];
            serverName = lib.mkDefault cfg.webhookHost;
          };
        };

        systemd.services.hostenv-provider = {
          description = "Hostenv provider service";
          wantedBy = [ "default.target" ];
          after = [ "network.target" ] ++ databaseUnits;
          requires = databaseUnits;
          restartIfChanged = false;
          unitConfig."X-SwitchMethod" = "keep-old";
          path = servicePath;
          serviceConfig = {
            ExecStart = "${command} --config ${configFile}";
            WorkingDirectory = if cfg.repository == null then cfg.dataDir else "/";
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
            ExecStart = "${command} --worker --config ${configFile}";
            WorkingDirectory = if cfg.repository == null then cfg.dataDir else "/";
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
            loginPath = if cfg.uiBasePath == "/" then "/login" else "${lib.removeSuffix "/" cfg.uiBasePath}/login";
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
        profile = [ cfg.package ];
      };
    }
  ;
}
