{ pkgs, makeHostenv }:
let
  inherit (pkgs) lib;
  fake = pkgs.writeShellScriptBin "tunnel-client-runtime" "exit 0";
  child = pkgs.writeScript "fixture-mcp-child" ''
    #!${pkgs.python3}/bin/python3
    import json, sys
    print(json.dumps(sys.argv[1:]))
  '';
  base = {
    hostenv = { organisation = "test"; project = "tunnel"; hostenvHostname = "hosting.test"; root = ./.; };
    environments.main.enable = true;
  };
  evaluate = extra: (makeHostenv [ base { services.openai-mcp-tunnel.package = fake; } extra ] "main").config;
  disabled = (makeHostenv [ base ] "main").config;
  enabledConfig = {
    services.openai-mcp-tunnel = {
      enable = true;
      tunnelId = "tunnel_0123456789abcdef0123456789abcdef";
      command = [ (toString child) "two words" "$literal;not-a-command" "quote'and\\slash" ];
    };
  };
  enabled = evaluate enabledConfig;
  defaultEnabled = (makeHostenv [ base enabledConfig ] "main").config;
  custom = evaluate {
    services.openai-mcp-tunnel = {
      enable = true;
      tunnelId = "tunnel_0123456789abcdef0123456789abcdef";
      command = [ (toString child) ];
      stateDir = "/tmp/custom tunnel state";
    };
  };
  invalid = evaluate {
    services.openai-mcp-tunnel = {
      enable = true; tunnelId = "invalid"; command = [ "relative-program" ];
      stateDir = "/";
    };
  };
  unit = enabled.systemd.services.openai-mcp-tunnel;
  profile = enabled.services.openai-mcp-tunnel.configFile;
  customUnit = custom.systemd.services.openai-mcp-tunnel;
  secretFile = "/run/secrets/${enabled.hostenv.userName}/openai_tunnel_api_key";
in
lib.optionalAttrs (builtins.elem pkgs.stdenv.hostPlatform.system [ "x86_64-linux" "aarch64-linux" ]) {
  openai-mcp-tunnel =
    assert !(disabled.systemd.services ? openai-mcp-tunnel);
    assert builtins.all (x: x.assertion) enabled.assertions;
    assert builtins.length (builtins.filter (x: !x.assertion) invalid.assertions) >= 3;
    assert unit.wantedBy == [ "default.target" ];
    assert unit.serviceConfig.RuntimeDirectoryMode == "0700";
    assert unit.serviceConfig.KillMode == "control-group";
    assert unit.serviceConfig.NoNewPrivileges;
    assert !(unit.serviceConfig ? User);
    assert !(unit.hostenv.network.isolated or false);
    assert builtins.elem "openai_tunnel_api_key" enabled.environments.main.requiredSecretFiles;
    assert !(builtins.elem "openai_tunnel_api_key" disabled.environments.main.requiredSecretFiles);
    assert builtins.elem "openai_tunnel_api_key" custom.environments.main.requiredSecretFiles;
    assert builtins.all (x: x.assertion) custom.assertions;
    pkgs.runCommand "openai-mcp-tunnel-contracts" {
      nativeBuildInputs = [ pkgs.python3 pkgs.bash ];
    } ''
      bash -n ${unit.serviceConfig.ExecStart}
      bash -n ${customUnit.serviceConfig.ExecStart}
      grep -Fx -- ${lib.escapeShellArg "${pkgs.coreutils}/bin/install -d -m 0700 ${lib.escapeShellArg enabled.services.openai-mcp-tunnel.stateDir}"} ${unit.serviceConfig.ExecStart}
      grep -Fx -- ${lib.escapeShellArg "cd ${lib.escapeShellArg enabled.services.openai-mcp-tunnel.stateDir}"} ${unit.serviceConfig.ExecStart}
      grep -Fx -- ${lib.escapeShellArg "${pkgs.coreutils}/bin/install -d -m 0700 ${lib.escapeShellArg custom.services.openai-mcp-tunnel.stateDir}"} ${customUnit.serviceConfig.ExecStart}
      grep -Fx -- ${lib.escapeShellArg "cd ${lib.escapeShellArg custom.services.openai-mcp-tunnel.stateDir}"} ${customUnit.serviceConfig.ExecStart}
      python3 - <<'PY'
      import json, subprocess
      with open('${profile}') as f:
          p = json.load(f)
      assert p['control_plane']['api_key'] == 'file:${secretFile}'
      assert p['mcp']['stdio_failure_policy'] == 'exit'
      assert p['mcp']['max_concurrent_requests'] == 1
      assert p['health'] == {'unix_socket': 'env:HOSTENV_MCP_TUNNEL_HEALTH_SOCKET'}
      assert 'server_urls' not in p['mcp']
      binding = p['mcp']['commands'][0]
      assert binding['channel'] == 'main'
      subprocess.run(['bash', '-n', binding['command']], check=True)
      result = subprocess.run([binding['command']], check=True, capture_output=True, text=True)
      assert json.loads(result.stdout) == ['two words', '$literal;not-a-command', "quote'and\\slash"]
      PY
      touch "$out"
    '';

  # Build and exercise the service's default package without overriding it.
  openai-tunnel-client-smoke = pkgs.runCommand "openai-tunnel-client-smoke" { } ''
    ${lib.getExe defaultEnabled.services.openai-mcp-tunnel.package} run --help > help.txt
    test -s help.txt
    touch "$out"
  '';
}
