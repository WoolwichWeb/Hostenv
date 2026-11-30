{ config, ... }:
let
  packagesFor = config.flake.lib.hostenv.packagesFor;
in
{
  flake.modules.hostenv.openai-mcp-tunnel = { config, pkgs, lib, ... }:
    let
      cfg = config.services.openai-mcp-tunnel;
      secretFile = "/run/secrets/${config.hostenv.userName}/openai_tunnel_api_key";
      absolute = path: lib.hasPrefix "/" path;
      command = pkgs.writeShellScript "hostenv-mcp-command" ''
        exec ${lib.escapeShellArgs cfg.command}
      '';
      profile = (pkgs.formats.json { }).generate "hostenv-openai-mcp-tunnel.json" {
        config_version = 1;
        control_plane = {
          tunnel_id = cfg.tunnelId;
          api_key = "file:${secretFile}";
          max_inflight_requests = cfg.maxConcurrentRequests;
        };
        mcp = {
          commands = [ { channel = "main"; command = toString command; } ];
          max_concurrent_requests = cfg.maxConcurrentRequests;
          stdio_failure_policy = "exit";
        };
        health.unix_socket = "env:HOSTENV_MCP_TUNNEL_HEALTH_SOCKET";
        admin_ui.open_browser = false;
        log = { level = cfg.logLevel; format = "json"; };
      };
      start = pkgs.writeShellScript "hostenv-openai-mcp-tunnel-start" ''
        set -eu
        umask 077
        secret_file=${lib.escapeShellArg secretFile}
        if [ ! -r "$secret_file" ] || [ ! -s "$secret_file" ]; then
          echo "Cannot start OpenAI Secure MCP Tunnel: $secret_file is missing, unreadable or empty." >&2
          echo 'Ask your hosting provider to check the openai_tunnel_api_key secret.' >&2
          exit 1
        fi
        ${pkgs.coreutils}/bin/install -d -m 0700 ${lib.escapeShellArg cfg.stateDir}
        cd ${lib.escapeShellArg cfg.stateDir}
        : "''${RUNTIME_DIRECTORY:?systemd must provide RUNTIME_DIRECTORY}"
        export HOSTENV_MCP_TUNNEL_HEALTH_SOCKET="$RUNTIME_DIRECTORY/health.sock"
        exec ${lib.getExe cfg.package} run --config ${profile}
      '';
    in
    {
      options.services.openai-mcp-tunnel = {
        enable = lib.mkEnableOption "OpenAI Secure MCP Tunnel";
        package = lib.mkOption {
          type = lib.types.package;
          default = (packagesFor pkgs).openai-tunnel-client;
          defaultText = lib.literalExpression "(packagesFor pkgs).openai-tunnel-client";
          description = "The OpenAI tunnel client package to use.";
        };
        tunnelId = lib.mkOption {
          type = lib.types.str;
          default = "";
          example = "tunnel_0123456789abcdef0123456789abcdef";
          description = ''
            ID of the tunnel you created in your OpenAI workspace.
            Use a separate tunnel for each enabled environment.
          '';
        };
        command = lib.mkOption {
          type = lib.types.listOf lib.types.singleLineStr;
          default = [ ];
          example = lib.literalExpression ''
            [ "''${myMcpServer}/bin/my-mcp-server" "--stdio" ]
          '';
          description = ''
            Command to start your MCP server over standard input and output.
            List the absolute path to the executable followed by its arguments.

            In the example, `myMcpServer` is your MCP server package. Adjust
            the arguments to suit your server.
          '';
        };
        stateDir = lib.mkOption {
          type = lib.types.str;
          default = "${config.hostenv.stateDir}/openai-mcp-tunnel";
          defaultText = lib.literalExpression ''config.hostenv.stateDir + "/openai-mcp-tunnel"'';
          description = ''
            Absolute path to the persistent working directory of the tunnel
            client and MCP server. Hostenv creates it if needed.
          '';
        };
        environment = lib.mkOption {
          type = lib.types.attrsOf lib.types.str;
          default = { };
          example = {
            LOG_LEVEL = "info";
          };
          description = ''
            Additional environment variables for the tunnel client and your
            MCP server.

            Do not include credentials, as these values are stored in the
            Nix store. Use `environmentFiles` for secrets.
          '';
        };
        environmentFiles = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          description = ''
            Absolute paths to files containing environment variables in systemd
            `EnvironmentFile` format. Keep credential files outside the Nix store.

            For files supplied by your hosting provider, list their secret names
            in `environments.<name>.requiredSecretFiles`.
          '';
        };
        maxConcurrentRequests = lib.mkOption {
          type = lib.types.ints.positive;
          default = 1;
          description = "Maximum number of concurrent requests.";
        };
        logLevel = lib.mkOption {
          type = lib.types.enum [ "debug" "info" "warn" ];
          default = "info";
          description = "Log level of the tunnel client. Debug logs may contain sensitive data.";
        };
        configFile = lib.mkOption {
          type = lib.types.path;
          readOnly = true;
          internal = true;
          default = profile;
          description = "Generated tunnel client configuration file.";
        };
      };
      config = lib.mkIf cfg.enable {
        assertions = [
          { assertion = pkgs.stdenv.hostPlatform.isLinux;
            message = "OpenAI MCP tunnels require Linux systemd user services."; }
          { assertion = builtins.match "tunnel_([a-z0-9]{4}_)?[a-z0-9]{32}" cfg.tunnelId != null;
            message = "services.openai-mcp-tunnel.tunnelId must be a complete existing tunnel ID."; }
          { assertion = cfg.command != [ ] && absolute (builtins.head cfg.command);
            message = "services.openai-mcp-tunnel.command needs an absolute executable."; }
          { assertion = absolute cfg.stateDir && cfg.stateDir != "/";
            message = "services.openai-mcp-tunnel.stateDir must be an absolute path other than /."; }
          { assertion = builtins.all absolute cfg.environmentFiles;
            message = "services.openai-mcp-tunnel.environmentFiles must contain absolute paths."; }
          { assertion = builtins.all (name: builtins.match "[A-Za-z_][A-Za-z0-9_]*" name != null) (builtins.attrNames cfg.environment);
            message = "OpenAI MCP tunnel environment variable names must be valid shell identifiers."; }
        ];
        environments.${config.hostenv.environmentName}.requiredSecretFiles = [ "openai_tunnel_api_key" ];
        systemd.services.openai-mcp-tunnel = {
          description = "OpenAI Secure MCP Tunnel";
          wantedBy = [ "default.target" ];
          path = config.packages;
          environment = cfg.environment;
          serviceConfig = {
            Type = "simple";
            ExecStart = toString start;
            EnvironmentFile = cfg.environmentFiles;
            RuntimeDirectory = "openai-mcp-tunnel";
            RuntimeDirectoryMode = "0700";
            RuntimeDirectoryPreserve = "no";
            UMask = "0077";
            NoNewPrivileges = true;
            KillMode = "control-group";
            Restart = "on-failure";
            RestartSec = "5s";
            TimeoutStopSec = "30s";
          };
        };
        # No private network namespace: the tunnel and its MCP child need egress.
      };
    };
}
