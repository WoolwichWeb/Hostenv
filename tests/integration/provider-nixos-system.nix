{
  pkgs,
  makeHostenv,
  inputs,
}:
let
  lib = pkgs.lib;
  asserts = import ../support/assert.nix { inherit pkgs lib; };

  system = pkgs.stdenv.hostPlatform.system;
  foreignSystem = if system == "x86_64-linux" then "aarch64-linux" else "x86_64-linux";
  projectInputName = "acme__demo";
  aliasHostName = "alias.hostenv.test";
  nodeName = "node-a";
  deployUser = "shipper";
  environmentPublicKey = "ssh-ed25519 environment-test";
  trustedSigningKey = "hostenv-provider-test-1:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
  providerCacheUrl = "https://cache.hosting.test";
  providerCachePublicKey = "cache.hosting.test-1:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=";
  systemsInput = pkgs.writeText "systems.nix" ''[ "${system}" ]'';

  nodesPath = pkgs.runCommand "nodes-stub" { } ''
    mkdir -p "$out/${nodeName}"
    cat > "$out/${nodeName}/configuration.nix" <<'EOF'
    { ... }: {
      system.stateVersion = "24.11";
      networking.hostName = "node-a";
      boot.loader.grub.enable = false;
      sops.validateSopsFiles = false;
      fileSystems."/" = {
        device = "/dev/vda";
        fsType = "ext4";
      };
    }
    EOF
  '';

  nodeSystems = {
    "${nodeName}" = system;
  };

  projectSkeletonDir = pkgs.runCommand "hostenv-nixos-system-project-skeleton" { } ''
    mkdir -p "$out"
    cat > "$out/hostenv.nix" <<'EOF'
    { ... }: {
      defaultEnvironment = "main";
      hostenv = {
        organisation = "acme";
        project = "demo";
        hostenvHostname = "hosting.test";
        root = "/src/demo";
      };
      environments.main = {
        enable = true;
        type = "production";
      };
    }
    EOF
  '';

  projectSkeletonEval = makeHostenv [ (projectSkeletonDir + /hostenv.nix) ] "main";
  envName = projectSkeletonEval.config.environments.main.hostenv.userName;
  hostName = projectSkeletonEval.config.environments.main.hostenv.hostname;

  projectDir = pkgs.runCommand "hostenv-nixos-system-project" { } ''
    mkdir -p "$out"
    cat > "$out/hostenv.nix" <<'EOF'
    { ... }: {
      defaultEnvironment = "main";
      hostenv = {
        organisation = "acme";
        project = "demo";
        hostenvHostname = "hosting.test";
        root = "/src/demo";
      };
      environments.main = {
        enable = true;
        type = "production";
        requiredSecretFiles = [ "laravel_env" ];
        users.operator = {
          email = "ops@example.test";
          publicKeys = [ "${environmentPublicKey}" ];
        };
        virtualHosts."${hostName}" = {
          enableLetsEncrypt = false;
        };
        virtualHosts."alias.hostenv.test" = {
          enableLetsEncrypt = true;
        };
        virtualHosts."4-example.test".enableLetsEncrypt = true;
      };
      environments.testing = {
        enable = true;
        type = "testing";
        virtualHosts = { };
      };
    }
    EOF
  '';

  projectEval = makeHostenv [ (projectDir + /hostenv.nix) ] "main";
  testingUser = projectEval.config.environments.testing.hostenv.userName;

  secretsFile = "secrets/secrets.yaml";
  secretsPath = pkgs.writeText "secrets.yaml" ''
    access_tokens: ""
    cache_auth_password: "dummy"
    ${envName}:
      backups_secret: "dummy"
    acme_demo:
      backups_env: "dummy"
      backups_secret: "dummy"
    acme:
      laravel_env: |
        APP_KEY=base64:provider-test-key
        MAIL_PASSWORD=external-service-password
  '';

  missingRequiredSecretPath = pkgs.writeText "secrets-missing-required.yaml" ''
    access_tokens: ""
    cache_auth_password: "dummy"
    ${envName}:
      backups_secret: "dummy"
    acme_demo:
      backups_env: "dummy"
  '';

  sopsSecretKeys = {
    ${envName} = [ "backups_secret" ];
    acme_demo = [ "backups_env" "backups_secret" ];
    acme = [ "laravel_env" ];
  };
  missingRequiredSecretKeys = builtins.removeAttrs sopsSecretKeys [ "acme" ];

  statePath = pkgs.writers.writeJSON "state.json" { };
  lockPath = pkgs.writers.writeJSON "flake.lock" {
    nodes.${projectInputName} = {
      original = {
        type = "git";
        url = "https://example.invalid/acme/demo.git";
        ref = "main";
      };
      locked = {
        ref = "main";
        rev = "0000000000000000000000000000000000000000";
        narHash = "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
      };
    };
  };

  mkHostenvStub =
    system:
    let
      outPath = ../../modules;
    in
    {
      inherit outPath;
      lib.hostenv.makeHostenv.${system} = makeHostenv;
      __toString = self: toString outPath;
    };

  projectInput = {
    outPath = projectDir;
    __toString = self: toString projectDir;
    lib.hostenv.makeHostenv.${system} = makeHostenv;
    lib.hostenv.${system} = {
      environments = projectEval.config.environments;
      defaultEnvironment = projectEval.config.defaultEnvironment;
    };
  };

  planInputs = {
    hostenv = mkHostenvStub system;
    ${projectInputName} = projectInput;
  };

  envInput = {
    packages.${system}.main = pkgs.hello;
  };
  badPackage = pkgs.runCommand "hostenv-provider-deliberate-hash-mismatch" {
    outputHash = lib.fakeHash;
    outputHashAlgo = "sha256";
  } ''
    echo 'deliberately different from the fixed hash' > "$out"
  '';

  providerFlake = inputs.flake-parts.lib.mkFlake { inherit inputs; } {
    systems = [ system ];
    imports =
      let
        modules = inputs.import-tree ../../modules;
        moduleList = if builtins.isList modules then modules else [ modules ];
      in
      [ inputs.devshell.flakeModule ] ++ moduleList;
    provider.enable = true;
    project.enable = false;
    provider = {
      hostenvHostname = "hosting.test";
      deployPublicKeys = [ "ssh-ed25519 test" ];
      deployUser = deployUser;
      nixSigning.trustedPublicKeys = [ trustedSigningKey ];
      nodeFor = {
        default = nodeName;
      };
      nodeSystems = nodeSystems;
    };
  };

  pkgsBySystem = lib.genAttrs [ system ] (_: pkgs);
  inputsForSystem = inputs // {
    "${envName}" = envInput;
    "${testingUser}".packages.${system}.testing = badPackage;
    parent = providerFlake;
  };

  generatedPlan =
    lib.importJSON
      (providerFlake.lib.provider.plan {
        inputs = planInputs;
        system = system;
        inherit lib pkgs;
        hostenvHostname = "hosting.test";
        letsEncrypt = {
          enable = true;
          adminEmail = "ops@example.test";
          acceptTerms = true;
        };
        deployPublicKeys = [ "ssh-ed25519 test" ];
        deployUser = deployUser;
        nixSigning.trustedPublicKeys = [ trustedSigningKey ];
        nodeFor = {
          default = nodeName;
          production = nodeName;
        };
        statePath = statePath;
        pinSource = import ../../modules/entrypoints/provider/_flake-lock.nix { inherit lib lockPath; };
        nodeSystems = nodeSystems;
        secretsFile = "secrets/secrets.yaml";
      }).plan;

  config = lib.recursiveUpdate generatedPlan {
    nodes.${nodeName}.provider.cache = {
      enable = true;
      url = providerCacheUrl;
      publicKey = providerCachePublicKey;
    };
  };

  configMismatch = config // {
    environments = config.environments // {
      "${envName}" = (
        config.environments.${envName}
        // {
          hostenv = (config.environments.${envName}.hostenv // { userName = "wrong-user"; });
        }
      );
    };
  };
  configDeployReserved = lib.recursiveUpdate config {
    nodes.${nodeName}.provider.deploy = {
      enable = true;
      providerApiBaseUrl = "https://hosting.test";
      nodeAuthTokenFile = "/run/secrets/hostenv/provider_node_token";
      nodeName = nodeName;
    };
  };
  configServiceResolutionReserved = lib.recursiveUpdate config {
    nodes.${nodeName}.provider.serviceResolution = {
      organisation = "acme";
      project = "demo";
      environmentName = "main";
    };
  };
  configCacheMissing = config // {
    nodes = config.nodes // {
      ${nodeName} = config.nodes.${nodeName} // {
        provider = config.nodes.${nodeName}.provider // {
          cache = {
            enable = true;
          };
        };
      };
    };
  };
  configPreRendered = lib.recursiveUpdate config {
    nodes.${nodeName}.services.nginx.virtualHosts.${aliasHostName} = {
      extraConfig = "add_header X-Node-Only yes;";
    };
  };

  nixosSystem = providerFlake.lib.provider.nixosSystem;
  deployOutputsFor = deploymentInputs: providerFlake.lib.provider.deployOutputs {
    inherit
      nodeSystems
      nodesPath
      secretsFile
      secretsPath
      sopsSecretKeys
      ;
    config = generatedPlan;
    inputs = deploymentInputs;
    nixpkgs = inputs.nixpkgs;
    deploy-rs = inputs.deploy-rs;
    systems = systemsInput;
    localSystem = system;
    nodeRemoteBuild.${nodeName} = true;
    nodeSshPorts.${nodeName} = 2222;
    nodeSshOpts.${nodeName} = [ "-o" "BatchMode=yes" ];
  };
  deployOutputs = deployOutputsFor inputsForSystem;
  throwingOutputs = deployOutputsFor (inputsForSystem // {
    "${testingUser}".packages.${system}.testing = throw "synthetic application evaluation failure";
  });
  nodePackage = deployOutputs.packages.${system}."node-${nodeName}";
  healthyEnvironmentPackage = deployOutputs.packages.${system}."env-${envName}";
  failingEnvironmentPackage = deployOutputs.packages.${system}."env-${testingUser}";
  checkFailingEnvironmentBuild = pkgs.writeShellScriptBin "provider-nixos-system-independent-build" ''
    drv=${builtins.unsafeDiscardOutputDependency failingEnvironmentPackage.drvPath}
    if output=$(nix-store --realise "$drv" 2>&1); then
      printf '%s\n' "$output" "The generated environment package unexpectedly built successfully." >&2
      exit 1
    fi
    printf '%s\n' "$output"
    if ! grep -Fq "hash mismatch in fixed-output derivation '${builtins.unsafeDiscardStringContext badPackage.drvPath}'" <<< "$output"; then
      echo "Expected a fixed-output hash mismatch while building $drv." >&2
      exit 1
    fi
  '';
  throwingProfile = throwingOutputs.deploy.nodes.${nodeName}.profiles.${testingUser}.path;
  systemIndependent =
    throwingOutputs.packages.${system}."node-${nodeName}".drvPath == nodePackage.drvPath
    && !(builtins.tryEval throwingProfile.drvPath).success;
  deployProfiles = deployOutputs.deploy.nodes.${nodeName}.profiles;
  systemEval = nixosSystem {
    inherit
      config
      nodeSystems
      nodesPath
      secretsFile
      secretsPath
      sopsSecretKeys
      ;
    node = nodeName;
    inputs = inputsForSystem;
    nixpkgs = inputs.nixpkgs;
    pkgs = pkgsBySystem;
    # Secret routing must not depend on the system doing the evaluation.
    localSystem = foreignSystem;
  };

  # VM scenarios can take the production module stack and extend it without
  # duplicating the SOPS, plan, node or environment-user module assembly.
  assembledArgs = providerFlake.lib.provider.nixosSystemArgs {
    inherit config nodeSystems nodesPath secretsFile secretsPath sopsSecretKeys;
    node = nodeName;
    inputs = inputsForSystem;
    pkgs = pkgsBySystem;
  };
  extendedSystemEval = inputs.nixpkgs.lib.nixosSystem (assembledArgs // {
    modules = assembledArgs.modules ++ [
      { networking.hostName = lib.mkForce "test-extended-node"; }
    ];
  });
  assemblyExtensionOk =
    assembledArgs.system == system
    && assembledArgs.specialArgs.system == system
    && extendedSystemEval.config.networking.hostName == "test-extended-node"
    && extendedSystemEval.config.users.users.${envName}.uid == config.environments.${envName}.uid
    && extendedSystemEval.config.sops.secrets."${envName}/laravel_env".key == "acme/laravel_env"
    && extendedSystemEval.config.provider.plan.environments.${envName}.requiredSecretFiles == [ "laravel_env" ];

  systemMismatch = builtins.tryEval (nixosSystem {
    config = configMismatch;
    inherit
      nodeSystems
      nodesPath
      secretsFile
      secretsPath
      sopsSecretKeys
      ;
    node = nodeName;
    inputs = inputsForSystem;
    nixpkgs = inputs.nixpkgs;
    pkgs = pkgsBySystem;
    localSystem = system;
  });
  systemDeployReserved = nixosSystem {
    config = configDeployReserved;
    inherit
      nodeSystems
      nodesPath
      secretsFile
      secretsPath
      sopsSecretKeys
      ;
    node = nodeName;
    inputs = inputsForSystem;
    nixpkgs = inputs.nixpkgs;
    pkgs = pkgsBySystem;
    localSystem = system;
  };
  systemServiceResolutionReserved = nixosSystem {
    config = configServiceResolutionReserved;
    inherit
      nodeSystems
      nodesPath
      secretsFile
      secretsPath
      sopsSecretKeys
      ;
    node = nodeName;
    inputs = inputsForSystem;
    nixpkgs = inputs.nixpkgs;
    pkgs = pkgsBySystem;
    localSystem = system;
  };
  systemCacheMissing = nixosSystem {
    config = configCacheMissing;
    inherit
      nodeSystems
      nodesPath
      secretsFile
      secretsPath
      sopsSecretKeys
      ;
    node = nodeName;
    inputs = inputsForSystem;
    nixpkgs = inputs.nixpkgs;
    pkgs = pkgsBySystem;
    localSystem = system;
  };
  systemPreRendered = nixosSystem {
    config = configPreRendered;
    inherit
      nodeSystems
      nodesPath
      secretsFile
      secretsPath
      sopsSecretKeys
      ;
    node = nodeName;
    inputs = inputsForSystem;
    nixpkgs = inputs.nixpkgs;
    pkgs = pkgsBySystem;
    localSystem = system;
  };
  missingRequiredSecretEval = builtins.tryEval (
    (nixosSystem {
      config = config;
      inherit nodeSystems nodesPath secretsFile;
      secretsPath = missingRequiredSecretPath;
      sopsSecretKeys = missingRequiredSecretKeys;
      node = nodeName;
      inputs = inputsForSystem;
      nixpkgs = inputs.nixpkgs;
      pkgs = pkgsBySystem;
      localSystem = system;
    }).config.sops.secrets."${envName}/laravel_env".key
  );

  nginxOk = systemEval.config.services.nginx.enable == true;
  accountServiceOk =
    let
      cfg = systemEval.config;
      services = cfg.systemd.services;
      order = cert: services."acme-order-renew-${cert}";
      accounts = cert: lib.filter (lib.hasPrefix "acme-account-") (order cert).requires;
      shared = accounts aliasHostName;
      guarded = service: lib.any (lib.hasInfix "/hostenv-acme-deploy condition")
        (service.serviceConfig.ExecCondition or [ ]);
      registrationReady = unit:
        let service = services.${lib.removeSuffix ".service" unit};
        in guarded service
          && lib.elem "network-online.target" service.wants
          && lib.all (target: lib.elem target service.after)
            [ "network.target" "network-online.target" "nss-lookup.target" ];
    in
    !(cfg.security.acme.certs ? "00-hostenv-account")
    && !(builtins.hasAttr "${nodeName}.hosting.test" cfg.services.nginx.virtualHosts)
    && builtins.length shared == 1
    && shared == accounts "4-example.test"
    && lib.all registrationReady shared
    && lib.all (cert: guarded (order cert)) [ aliasHostName "4-example.test" ];
  vhostOk = builtins.hasAttr hostName systemEval.config.services.nginx.virtualHosts;
  primaryVhost = systemEval.config.services.nginx.virtualHosts.${hostName} or { };
  aliasVhost = systemEval.config.services.nginx.virtualHosts.${aliasHostName} or { };
  vhostTlsOk =
    (primaryVhost.enableACME or null) == false
    && (primaryVhost.forceSSL or null) == false
    && (aliasVhost.enableACME or null) == true
    && (aliasVhost.forceSSL or null) == true;
  vhostBoundaryOk =
    !(primaryVhost ? enableLetsEncrypt)
    && !(aliasVhost ? enableLetsEncrypt)
    && !(primaryVhost ? allowIndexing)
    && !(aliasVhost ? allowIndexing)
    && !(primaryVhost ? security)
    && !(aliasVhost ? security)
    && !(primaryVhost ? hsts)
    && !(aliasVhost ? hsts);
  preRenderedAliasVhost =
    systemPreRendered.config.services.nginx.virtualHosts.${aliasHostName} or { };
  preRenderedNginxSkippedOk =
    lib.strings.hasInfix "add_header X-Node-Only yes;" (preRenderedAliasVhost.extraConfig or "")
    && !(lib.strings.hasInfix "Strict-Transport-Security" (preRenderedAliasVhost.extraConfig or ""));
  deployKeysOk = lib.elem "ssh-ed25519 test" (
    systemEval.config.users.users.${deployUser}.openssh.authorizedKeys.keys or [ ]
  );
  environmentAccountOk =
    let
      cfg = systemEval.config;
      user = cfg.users.users.${envName};
      uid = toString user.uid;
      sliceName = "user-acme-${builtins.head (lib.splitString "-" envName)}";
      slice = cfg.systemd.services."user@${uid}".serviceConfig.Slice;
    in
    user.uid == config.environments.${envName}.uid
    && user.group == envName
    && cfg.users.groups.${envName}.gid == user.uid
    && lib.unique user.openssh.authorizedKeys.keys == [ environmentPublicKey ]
    && user.linger
    && slice == "${sliceName}-${uid}.slice"
    && cfg.systemd.slices.${sliceName}.sliceConfig.CPUQuota == "300%"
    && cfg.systemd.slices.${sliceName}.sliceConfig.MemoryMax == "24G"
    && lib.elem "d /run/hostenv/user/${envName}  2700 ${envName} users -" cfg.systemd.tmpfiles.rules
    && user.packages == [ ]
    && cfg.users.users.${testingUser}.packages == [ ]
    && lib.elem deployUser cfg.nix.settings.trusted-users
    && !(lib.elem envName cfg.nix.settings.trusted-users)
    && !(lib.elem testingUser cfg.nix.settings.trusted-users);
  trustedPublicKeysOk = lib.elem trustedSigningKey (
    systemEval.config.nix.settings.trusted-public-keys or [ ]
  );
  cacheSubstituters = systemEval.config.nix.settings.substituters or [ ];
  providerCacheSubstitutersOk =
    cacheSubstituters != [ ]
    && builtins.head cacheSubstituters == providerCacheUrl
    && builtins.any (
      substituter: substituter == "https://cache.nixos.org/" || substituter == "https://cache.nixos.org"
    ) cacheSubstituters;
  accessTokensSecret = systemEval.config.sops.secrets.access_tokens or null;
  privateRepoAuthOk =
    accessTokensSecret != null
    && (accessTokensSecret.group or null) == (systemEval.config.users.groups.keys.name or "keys")
    && (accessTokensSecret.mode or null) == "0440"
    && lib.strings.hasInfix "!include ${accessTokensSecret.path}" (
      systemEval.config.nix.extraOptions or ""
    );
  secretsOk =
    builtins.hasAttr "${envName}/backups_secret" systemEval.config.sops.secrets
    && builtins.hasAttr "${envName}/backups_env" systemEval.config.sops.secrets
    && builtins.hasAttr "${envName}/laravel_env" systemEval.config.sops.secrets
    && !(builtins.hasAttr "deploy/backups_secret" systemEval.config.sops.secrets)
    && !(builtins.hasAttr "deploy/backups_env" systemEval.config.sops.secrets)
    && systemEval.config.sops.secrets."${envName}/backups_secret".key == "${envName}/backups_secret"
    && systemEval.config.sops.secrets."${envName}/backups_env".key == "acme_demo/backups_env"
    && systemEval.config.sops.secrets."${envName}/laravel_env".key == "acme/laravel_env"
    && systemEval.config.sops.secrets."${envName}/laravel_env".owner == envName
    && systemEval.config.sops.secrets."${envName}/laravel_env".group == envName
    &&
      systemEval.config.sops.secrets."${envName}/laravel_env".path
      == "/run/secrets/${envName}/laravel_env";
  secretRestartUnitName = "hostenv-required-secrets-${envName}";
  secretRestartService = systemEval.config.systemd.services.${secretRestartUnitName} or null;
  requiredSecretRestartsUserServicesOk =
    systemEval.config.sops.secrets."${envName}/laravel_env".restartUnits
    == [ "${secretRestartUnitName}.service" ]
    && (systemEval.config.sops.secrets."${envName}/backups_secret".restartUnits or [ ]) == [ ]
    && (systemEval.config.sops.secrets."${envName}/backups_env".restartUnits or [ ]) == [ ]
    && secretRestartService != null
    && secretRestartService.serviceConfig.User == envName
    && secretRestartService.serviceConfig.Type == "oneshot"
    && secretRestartService.serviceConfig.RemainAfterExit == true
    && lib.elem "user@${toString systemEval.config.users.users.${envName}.uid}.service"
      secretRestartService.after
    && lib.strings.hasInfix "/run/secrets/${envName}/" secretRestartService.script
    && lib.strings.hasInfix "systemctl --user restart" secretRestartService.script;
  requiredSecretsInPlanOk =
    generatedPlan.environments.${envName}.requiredSecretFiles == [ "laravel_env" ];
  wheelGroupExists = systemEval.config.users.groups ? wheel;
  wheelPasswordless =
    let
      rules = systemEval.config.security.sudo.extraRules or [ ];
      hasWheelGroup = rule: builtins.any (g: g == "wheel") (rule.groups or [ ]);
      cmdHasNopasswd = cmd: builtins.any (opt: opt == "NOPASSWD") (cmd.options or [ ]);
      ruleHasNopasswd = rule: builtins.any cmdHasNopasswd (rule.commands or [ ]);
      wheelNeedsPassword = systemEval.config.security.sudo.wheelNeedsPassword or true;
    in
    (!wheelNeedsPassword) || builtins.any (rule: hasWheelGroup rule && ruleHasNopasswd rule) rules;
  sessionVars = systemEval.config.environment.sessionVariables or { };
  xdgVarsOk =
    (sessionVars.XDG_CACHE_HOME or null) == "$HOME/.cache"
    && (sessionVars.XDG_CONFIG_HOME or null) == "$HOME/.config"
    && (sessionVars.XDG_DATA_HOME or null) == "$HOME/.local/share"
    && (sessionVars.XDG_STATE_HOME or null) == "$HOME/.local/state";
  deployProfilesOk =
    let node = deployOutputs.deploy.nodes.${nodeName}; in
    node.remoteBuild
    && node.sshOpts == [ "-p" "2222" "-o" "BatchMode=yes" ]
    && deployOutputs.apps.${system}.deploy-rs.program == inputs.deploy-rs.apps.${system}.deploy-rs.program
    && deployProfiles.system.sshUser == deployUser
    && deployProfiles.system.user == "root"
    && lib.all (name:
      deployProfiles.${name}.sshUser == deployUser && deployProfiles.${name}.user == name
    ) [ envName testingUser ];
  firewallPorts = systemEval.config.networking.firewall.allowedTCPPorts or [ ];
  firewallPortsOk = lib.all (port: lib.elem port firewallPorts) [
    22
    80
    443
  ];
  hasAssertionMessage =
    messageNeedle: systemConfig:
    builtins.any (
      assertion: assertion.assertion == false && lib.strings.hasInfix messageNeedle assertion.message
    ) (systemConfig.config.assertions or [ ]);
  reservedProviderDeployOk = hasAssertionMessage "provider.deploy is not supported yet" systemDeployReserved;
  reservedServiceResolutionOk = hasAssertionMessage "provider.serviceResolution is not supported yet" systemServiceResolutionReserved;
  missingCacheSettingsOk =
    hasAssertionMessage "provider.cache.url must be configured when provider.cache.enable is true" systemCacheMissing
    && hasAssertionMessage "provider.cache.publicKey must be configured when provider.cache.enable is true" systemCacheMissing;
  failedSystemChecks = builtins.attrNames (lib.filterAttrs (_: ok: !ok) {
    inherit
      nginxOk accountServiceOk vhostOk vhostTlsOk vhostBoundaryOk preRenderedNginxSkippedOk
      deployKeysOk trustedPublicKeysOk secretsOk requiredSecretRestartsUserServicesOk
      requiredSecretsInPlanOk environmentAccountOk deployProfilesOk firewallPortsOk;
    rejectsMissingRequiredSecret = !missingRequiredSecretEval.success;
    rejectsMismatchedEnvironmentUser = !systemMismatch.success;
  });
in
{
  provider-nixos-system-eval =
    asserts.assertTrue "provider-nixos-system-eval" (failedSystemChecks == [ ])
      "Failed provider system checks: ${lib.concatStringsSep ", " failedSystemChecks}";
  provider-nixos-system-independent-build =
    assert systemIndependent;
    pkgs.runCommand "provider-nixos-system-independent-build" { } ''
      test -x ${nodePackage}/bin/switch-to-configuration

      etc=${nodePackage}/etc
      for file in set-environment pam/environment environment.d/50-systemd-path.conf; do
        if grep -F -e ${lib.escapeShellArg envName} -e ${lib.escapeShellArg testingUser} "$etc/$file"; then
          echo "Session initialisation contains a Hostenv account name in $etc/$file" >&2
          exit 1
        fi
      done

      export USER=${lib.escapeShellArg envName}
      export HOME="$TMPDIR/home"
      modernProfile="$HOME/.local/state/nix/profiles/$USER"
      mkdir -p "$(dirname "$modernProfile")"
      ln -s ${healthyEnvironmentPackage} "$modernProfile"

      (
        source "$etc/set-environment"
        test "$(command -v hello)" = "$modernProfile/bin/hello"
        hello
      )

      ln -s ${healthyEnvironmentPackage} "$HOME/.local/state/nix/profile"
      (
        source "$etc/set-environment"
        test "$(command -v hello)" = "$HOME/.local/state/nix/profile/bin/hello"
      )
      mkdir "$out"
      ln -s ${checkFailingEnvironmentBuild}/bin "$out/bin"
    '';
  provider-nixos-system-assembly =
    asserts.assertTrue "provider-nixos-system-assembly" assemblyExtensionOk
      "shared provider NixOS assembly must be reusable with additional test modules";
  provider-nixos-system-required-secret-restart-script =
    pkgs.writeShellScript "provider-required-secret-restart" secretRestartService.script;
  provider-nixos-system-wheel-sudo = asserts.assertTrue "provider-nixos-system-wheel-sudo" (
    wheelGroupExists && wheelPasswordless
  ) "provider nixosSystem should keep wheel group and passwordless sudo";
  provider-nixos-system-session-vars =
    asserts.assertTrue "provider-nixos-system-session-vars" xdgVarsOk
      "provider nixosSystem should set XDG session variables";
  provider-nixos-system-private-repo-auth =
    asserts.assertTrue "provider-nixos-system-private-repo-auth" privateRepoAuthOk
      "provider nixosSystem should keep the access token include for private flake fetches";
  provider-nixos-system-provider-cache-substituters =
    asserts.assertTrue "provider-nixos-system-provider-cache-substituters" providerCacheSubstitutersOk
      "provider cache should be first substituter without dropping default substituters";
  provider-nixos-system-reserved-provider-service-options =
    # Temporary: remove these reserved-option assertions when provider-service
    # deploy/secret wiring is implemented and the options become real node
    # configuration instead of rejected placeholders.
    asserts.assertTrue "provider-nixos-system-reserved-provider-service-options" (
      reservedProviderDeployOk && reservedServiceResolutionOk
    ) "provider-common should reject reserved provider-service options while keeping node cache usable";
  provider-nixos-system-cache-missing-settings =
    asserts.assertTrue "provider-nixos-system-cache-missing-settings" missingCacheSettingsOk
      "provider cache should report guarded validation messages when enabled without required settings";
}
