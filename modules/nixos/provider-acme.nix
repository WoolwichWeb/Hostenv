# Defer ACME registration and certificate requests during a system switch.
# A failed request during activation can cause deploy-rs to roll back the system.

{ config, ... }:
let
  packagesFor = config.flake.lib.hostenv.packagesFor;
in
{
  flake.modules.nixos.provider-acme =
    { config, lib, pkgs, ... }:
    let
      certs = config.security.acme.certs;
      names = builtins.attrNames certs;
      orderName = name: "acme-order-renew-${name}";
      orderUnit = name: "${orderName name}.service";
      orderService = name: config.systemd.services.${orderName name};
      accountUnitsFor = name: lib.filter
        (unit: lib.hasPrefix "acme-account-" unit && lib.hasSuffix ".service" unit)
        (orderService name).requires;
      accountUnits = lib.unique (lib.concatMap accountUnitsFor names);
      hostEntry = cert: host: {
        ${lib.toLower (lib.removeSuffix "." host)} = [ (orderUnit cert) ];
      };
      certificateHosts = lib.concatMap
        (name: map (hostEntry name) ([ certs.${name}.domain ] ++ certs.${name}.extraDomainNames))
        names;
      nginxHosts = lib.concatLists (lib.mapAttrsToList
        (name: vhost:
          let
            serverName = if vhost.serverName == null then name else vhost.serverName;
            cert = if vhost.useACMEHost == null then serverName else vhost.useACMEHost;
          in
          lib.optionals ((vhost.enableACME || vhost.useACMEHost != null) && builtins.hasAttr cert certs)
            (map (hostEntry cert) ([ serverName ] ++ vhost.serverAliases)))
        config.services.nginx.virtualHosts);
      manifest = pkgs.writeText "acme-manifest.json" (builtins.toJSON {
        version = 1;
        inherit accountUnits;
        units = map orderUnit names;
        unitsByHost = lib.zipAttrsWith (_: values: lib.unique (lib.concatLists values))
          (certificateHosts ++ nginxHosts);
      });
      runtime = (packagesFor pkgs).hostenv-runtime;
      acmeRuntimeDir = "${config.provider.plan.runtimeRoot}/acme";
      acmeRuntimeRule = "d ${acmeRuntimeDir} 0700 root root -";
      # On the first deployment the installed generation may have no ACME
      # tmpfiles rule yet. Bootstrap through systemd-tmpfiles before locking.
      # Later generations also install the same rule for boot and reactivation.
      runtimeTmpfiles = pkgs.writeText "hostenv-acme-tmpfiles.conf" ''
        d ${config.provider.plan.runtimeRoot} 0755 root root -
        ${acmeRuntimeRule}
      '';
      helper = pkgs.writeShellScriptBin "hostenv-acme-deploy" ''
        set -e
        if [ "''${1:-}" = run ] && [ "''${DRY_ACTIVATE:-}" != 1 ] && [ "''${BOOT:-}" != 1 ]; then
          ${config.systemd.package}/bin/systemd-tmpfiles --create ${runtimeTmpfiles}
        fi
        exec ${runtime}/bin/hostenv-system acme \
          --manifest ${manifest} --lock-file ${lib.escapeShellArg "${acmeRuntimeDir}/activation.lock"} \
          --systemctl ${config.systemd.package}/bin/systemctl "$@"
      '';
    in
    {
      # systemd starts the account service before checking the order's
      # ExecCondition. Check the activation lock on both services. Extend
      # existing services so their names can come from the order dependencies.
      imports = [{
        options.systemd.services = lib.mkOption {
          type = lib.types.attrsOf (lib.types.submodule ({ name, ... }: {
            config = lib.mkIf (lib.hasPrefix "acme-account-" name && lib.elem "${name}.service" accountUnits) {
              # Registration may contact the CA before any order can start.
              wants = [ "network-online.target" ];
              after = [ "network.target" "network-online.target" "nss-lookup.target" ];
              serviceConfig.ExecCondition = lib.mkBefore [
                "+${helper}/bin/hostenv-acme-deploy condition"
              ];
            };
          }));
        };
      }];

      system.build.hostenvAcmeDeployment = helper;
      environment.systemPackages = [ helper ];
      environment.etc."hostenv/acme-manifest.json".source = manifest;

      # ACME locking is shared across system activation and independent
      # certificate-order units, so a per-service RuntimeDirectory is unsuitable.
      systemd.tmpfiles.rules = [ acmeRuntimeRule ];

      # Certificate setup still runs during activation so nginx has certificate
      # files to load. The checks run as root because application users
      # must not control the lock.
      systemd.services = lib.mapAttrs'
        (name: _:
          lib.nameValuePair (orderName name) {
            serviceConfig.ExecCondition = lib.mkBefore [
              "+${helper}/bin/hostenv-acme-deploy condition ${orderUnit name}"
            ];
          })
        certs;

      assertions = lib.concatMap (name: [
        {
          # Certificate names appear in ExecCondition arguments and the
          # manifest read by hostenv-system. Match its accepted characters;
          # in particular, '%' has special meaning to systemd.
          assertion = builtins.match "[A-Za-z0-9_.:@-]+" name != null;
          message = "Hostenv ACME certificate names must contain only letters, numbers, dots, underscores, colons, @ or hyphens. Use a simple certificate name and set its domain separately.";
        }
        {
          # Check the ACME unit layout expected by Hostenv. If nixpkgs
          # changes it, certificate orders must not bypass ExecCondition.
          assertion =
            (config.systemd.timers."acme-renew-${name}".timerConfig.Unit or null) == orderUnit name
            && ((orderService name).script or "") != "";
          message = "Hostenv does not recognise the ACME order service for '${name}'. Check the nixpkgs ACME integration before deploying.";
        }
        {
          assertion = accountUnitsFor name != [ ];
          message = "The ACME order for '${name}' has no account service. Update the provider's nixpkgs input and regenerate the plan. See docs/provider-reference.md#dns-and-https-during-deployment.";
        }
      ]) names;
    };

  flake.lib.provider.guardAcmeActivation = pkgs: helper: activation:
    let
      guarded = pkgs.writeShellScript "hostenv-system-activate" ''
        # Keep the target fixed if another deployment changes the system profile
        # while this activation waits for a certificate order to finish.
        export PROFILE=${activation}
        exec ${helper}/bin/hostenv-acme-deploy run -- ${activation}/deploy-rs-activate "$@"
      '';
    in
    activation.overrideAttrs (old: {
      # Wrap the original entry point rather than copying deploy-rs's system
      # activation script. Its boot, test and dry-activation modes stay intact.
      postBuild = (old.postBuild or "") + ''
        rm "$out/deploy-rs-activate"
        ln -s ${guarded} "$out/deploy-rs-activate"
      '';
    });
}
