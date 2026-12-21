{ ... }:
let
  mkTackProvider =
    {
      self,
      tackDir,
      modules,
    }:
    let
      allPins = import tackDir;
      inherit (allPins.nixpkgs) lib;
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
      names = builtins.attrNames declarations;
      projectNames = builtins.filter (name: groupFor name == "projects") names;
      environmentGroup = "hostenv-environments";
      environmentPinName = name: "env-${name}";
      # Match the provider roots in Hostenv.Provider.Sources. Following a
      # shared pin from a project does not grant the server configuration
      # access to it, even if the project has already downloaded it.
      closure =
        roots:
        let
          entry = key: { inherit key; };
        in
        map (item: item.key) (
          builtins.genericClosure {
            startSet = map entry roots;
            operator =
              { key }:
              let
                follows = (pinSettings key).follows or { };
                targets = if builtins.isString follows then [ follows ] else builtins.attrValues follows;
              in
              map (target: entry (builtins.head (lib.splitString "/" target))) targets;
          }
        );
      projectPin =
        name:
        builtins.elem (groupFor name) [
          "projects"
          environmentGroup
        ];
      projectPins = closure (builtins.filter projectPin names);
      infrastructure = [
        "hostenv"
        "nixpkgs"
        "flake-parts"
        "deploy-rs"
        "sops-nix"
      ];
      providerRoot =
        name:
        groupFor name == "provider"
        || (!projectPin name && (!(builtins.elem name projectPins) || builtins.elem name infrastructure));
      providerPins = closure (builtins.filter providerRoot names);
      # Override at the resolver boundary so that aliases and transitive
      # inputs cannot reopen a restricted pin through another input.
      pins = allPins {
        overrides = lib.genAttrs (lib.subtractLists providerPins names) (
          name:
          let
            source = builtins.head (lib.splitString "?" ((pinSettings name).url or name));
            fix =
              if projectPin name then
                "Declare a separate provider pin in .tack/pins.toml and use it in the server configuration."
              else
                "Move its existing declaration to [inputs.provider.${name}] in .tack/pins.toml.";
          in
          throw "Missing provider declaration for ${name} (${source}). ${fix} Review the change and approve provider access."
        );
      };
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
          meta = allPins._meta.${name};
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
          projectInputs = lib.getAttrs projectNames allPins;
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
            envInputs = lib.mapAttrs (name: _: allPins.${environmentPinName name}) plan.environments;
          in
          assert lib.assertMsg
            (
              (plan._tackLock or null) == builtins.hashFile "sha256" (tackDir + "/pins.lock.json")
              && (plan._tackManifest or null) == builtins.hashFile "sha256" (tackDir + "/pins.toml")
            )
            "The Tack pins differ from the accepted deployment plan. Review the pins and run hostenv deploy --publish-only before deploying.";
          config.flake.lib.provider.deployOutputs (
            config.flake.lib.provider.nodeSettings plan
            // {
              environmentInputs = envInputs;
              inherit (pins) nixpkgs deploy-rs;
              systems = lib.unique (config.systems ++ builtins.attrValues deployment.nodeSystems);
              inherit localSystem;
            }
          );
      }
    );

in
{
  flake.lib.provider = { inherit mkTackProvider; };
}
