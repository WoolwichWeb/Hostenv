{ ... }:
let
  mkTackProvider =
    {
      self,
      tackDir,
      modules,
    }:
    let
      pins = import tackDir;
      inherit (pins.nixpkgs) lib;
      manifest = builtins.fromTOML (builtins.readFile (tackDir + "/pins.toml"));
      declarations = lib.foldlAttrs (
        acc: name: pin:
        if pin ? url || pin ? follows then
          acc // { ${name} = pin; }
        else
          acc // lib.mapAttrs (_: value: value // { group = name; }) pin
      ) { } (manifest.inputs or { });
      groupFor = name: declarations.${name}.group or null;
      groupDefaults =
        name:
        let
          group = groupFor name;
        in
        if group == null then { } else (manifest.groups or { }).${group} or { };
      projectNames = builtins.filter (name: groupFor name == "projects") (
        builtins.attrNames declarations
      );
      environmentGroup = "hostenv-environments";
      environmentPinName = name: "env-${name}";
      inputSet = {
        inherit self;
      }
      // lib.getAttrs (builtins.attrNames (
        lib.filterAttrs (_: pin: (pin.group or null) != environmentGroup) declarations
      )) pins;

      pinSettings = name: groupDefaults name // declarations.${name};
      pinDirectory = name: (pinSettings name).dir or ".";
      projectSources = lib.genAttrs projectNames (
        name:
        let
          meta = pins._meta.${name};
          settings = pinSettings name;
          inherit (meta) type;
        in
        {
          inherit type;
          dir = pinDirectory name;
        }
        // (
          if type == "git" then
            { inherit (meta) url; }
          else if
            builtins.elem type [
              "github"
              "gitlab"
              "sourcehut"
            ]
          then
            { inherit (meta) owner repo; } // lib.optionalAttrs (meta ? host) { inherit (meta) host; }
          else
            throw "Tack project '${name}' must point to a Git repository."
        )
        // lib.optionalAttrs (settings.submodules or false) { submodules = true; }
      );
      environmentPin =
        env:
        let
          name = environmentPinName env.hostenv.userName;
          project = env.providerInput;
          settings = pinSettings project;
          repo = removeAttrs env.repo [
            "dir"
            "submodules"
          ];
        in
        lib.nameValuePair name (
          removeAttrs settings [
            "frozen"
            "tag"
            "tags_from"
          ]
          // {
            url = builtins.flakeRefToString repo;
            group = environmentGroup;
          }
        );
    in
    pins.flake-parts.lib.mkFlake { inputs = inputSet; } (
      { config, ... }:
      let
        cfg = config.provider;
      in
      {
        imports = [ pins.hostenv.flakeModules.provider ] ++ modules;
        provider.pinSource = {
          backend = "tack";
          projectSource =
            name:
            projectSources.${name} or (throw ''
              No repository source for '${name}' was found in the Tack project pins.

              Check that '${name}' is under inputs.projects in .tack/pins.toml.
              From the provider repository root, run 'tack update -- ${name}'.
            '');
        };
        perSystem =
          { system, pkgs, ... }:
          {
            _module.args.pkgs = lib.mkDefault pins.nixpkgs.legacyPackages.${system};
            provider.planPaths = {
              flake = lib.mkForce (
                pkgs.writeText "flake.nix" ''
                  {
                    outputs =
                      { self }:
                      let
                        provider = (import ../flake.nix).outputs {
                          self = self // {
                            outPath = ../.;
                          };
                        };
                      in
                      provider.lib.provider.tackDeploy (builtins.fromJSON (builtins.readFile ./plan.json));
                  }
                ''
              );
            };
          };
        flake.lib.provider.tackPinDeclarations = lib.genAttrs config.systems (
          system:
          let
            envs = config.allSystems.${system}.provider.plannedEnvironments;
            overrides = cfg.generatedFlake;
          in
          assert lib.assertMsg
            (
              overrides.inputs == { }
              && overrides.envInputs.follows == null
              && builtins.all (env: overrides.envInputs.extra env == { }) envs
            )
            ''
              Tack planning cannot apply provider.generatedFlake overrides.
              Move shared inputs and project-wide settings to .tack/pins.toml.
              Keep using the native provider if you need an override for one environment.
              See docs/provider-service-reference.md#move-generated-flake-input-overrides.
            '';
          builtins.listToAttrs (map environmentPin envs)
        );
        flake.lib.provider.tackProjects = lib.genAttrs projectNames (name: {
          inherit (declarations.${name}) url;
          dir = pinDirectory name;
          source = projectSources.${name};
        });
        flake.lib.provider.tackDeploy =
          plan:
          let
            localSystem = builtins.head config.systems;
            deployment = plan.deploymentSettings;
            cloudflare = plan.cloudflare;
            parent = config.flake // {
              inherit (self) outPath;
              inputs = inputSet;
            };
            envInputs = lib.mapAttrs (name: _: pins.${environmentPinName name}) plan.environments;
            # The previous generator also exposed Cloudflare's token file to node modules.
            cfInputs =
              lib.optionalAttrs
                (cloudflare.enable && cloudflare.apiTokenFile != null && cloudflare.zoneId != null)
                (lib.mapAttrs' (name: _: lib.nameValuePair "${name}-cf" cloudflare.apiTokenFile) plan.environments);
          in
          assert lib.assertMsg
            (
              (plan._tackLock or null) == builtins.hashFile "sha256" (tackDir + "/pins.lock.json")
              && (plan._tackManifest or null) == builtins.hashFile "sha256" (tackDir + "/pins.toml")
            )
            "The Tack pins differ from the accepted deployment plan. Review the pins and run hostenv-provider plan before deploying.";
          config.flake.lib.provider.deployOutputs (
            deployment
            // {
              config = removeAttrs plan [
                "_description"
                "deploymentSettings"
                "_tackLock"
                "_tackManifest"
              ];
              inputs = inputSet // envInputs // cfInputs // { inherit parent; };
              inherit (pins) nixpkgs deploy-rs;
              systems = lib.unique (config.systems ++ builtins.attrValues deployment.nodeSystems);
              inherit localSystem;
              secretsPath = self.outPath + "/${deployment.secretsFile}";
              nodesPath = self.outPath + "/nodes";
              nodeModules = map (path: self.outPath + "/${path}") deployment.nodeModules;
            }
          );
      }
    );

in
{
  flake.lib.provider = { inherit mkTackProvider; };
}
