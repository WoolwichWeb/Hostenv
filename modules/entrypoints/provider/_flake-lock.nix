{ lib, lockPath }:
let
  lock =
    if builtins.pathExists lockPath then
      lib.importJSON lockPath
    else
      throw ''
        The provider lock file ${toString lockPath} is missing.

        Run 'nix flake lock' from the provider repository root.
      '';

  inherit (lock) nodes;
  root = nodes.${lock.root or "root"} or { };
  resolve =
    ref:
    if builtins.isString ref then
      nodes.${ref}
    else
      builtins.foldl' (node: name: resolve node.inputs.${name}) root ref;

  # Keep the input names declared at the root as keys and follow their
  # references to find the repository details.
  projects = if root ? inputs then lib.mapAttrs (_: resolve) root.inputs else nodes;
in
{
  backend = "native";
  projectSource =
    name:
    projects.${name}.original or (throw ''
      No repository source for '${name}' was found in flake.lock.

      Run 'nix flake update ${name}' from the provider repository root.
    '');
  lockedEnvironmentInputs = builtins.mapAttrs (_: node: node.locked or { }) nodes;
}
