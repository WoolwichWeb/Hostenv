{ pkgs }:
let
  lib = pkgs.lib;
  asserts = import ../support/assert.nix { inherit pkgs lib; };
  templates = {
    provider = import ../../template/provider/flake.nix;
  };
  # Capture the template's configuration without evaluating a full provider
  # or fetching its example project inputs.
  templateInputs = {
    flake-parts.lib.mkFlake = _: module: module;
    hostenv.flakeModules.provider = { };
  };
  requiredInputs = [
    "hostenv"
    "nixpkgs"
    "flake-parts"
    "phps"
    "deploy-rs"
    "sops-nix"
  ];
  validNodeMappings =
    provider:
    let
      nodes = lib.unique (builtins.attrValues provider.nodeFor);
    in
    nodes != [ ]
    && lib.all (node: builtins.isString node && builtins.hasAttr node provider.nodeSystems) nodes;
  tackTemplate = builtins.scopedImport {
    import = _: { hostenv.lib.provider.mkTackProvider = args: args; };
  } ../../template/provider-tack/flake.nix;
  tackOutputs = tackTemplate.outputs { self = { }; };
  tackManifest = builtins.fromTOML (builtins.readFile ../../template/provider-tack/.tack/pins.toml);
in
lib.mapAttrs' (
  name: template:
  let
    provider = (template.outputs templateInputs).provider;
    hasDeploymentInputs = lib.all (input: builtins.hasAttr input template.inputs) requiredInputs;
  in
  {
    name = "provider-template-${name}";
    value =
      asserts.assertTrue "provider-template-${name}" (validNodeMappings provider && hasDeploymentInputs)
        "provider templates must declare a system for every selected node and all generated-flake parent inputs";
  }
) templates
// {
  provider-template-tack = asserts.assertTrue "provider-template-tack" (
    !(tackTemplate ? inputs)
    && validNodeMappings (builtins.head tackOutputs.modules).provider
    && lib.all (input: builtins.hasAttr input tackManifest.inputs.infrastructure) requiredInputs
  ) "the Tack template must supply node mappings and all deployment inputs through Tack";
}
