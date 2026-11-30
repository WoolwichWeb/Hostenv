{ pkgs, makeHostenv }:
let
  inherit (pkgs) lib;
  base = {
    hostenv = {
      organisation = "test";
      project = "systemd-units";
      hostenvHostname = "hosting.test";
      root = ./.;
    };
    environments.main.enable = true;
  };
  service = {
    wantedBy = [ "default.target" ];
    requiredBy = [ "fixture-required.target" ];
    upheldBy = [ "fixture-upheld.target" ];
    serviceConfig.ExecStart = "${pkgs.coreutils}/bin/true";
  };
  evaluate = services: (makeHostenv [
    base
    { systemd.services = services; }
  ] "main").config;
  single = evaluate { fixture = service; };
  multiple = evaluate {
    fixture = service;
    second = service;
  };
in
lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
  systemd-user-units =
    assert builtins.attrNames single.systemd.units == [ "fixture.service" ];
    assert builtins.attrNames multiple.systemd.units == [ "fixture.service" "second.service" ];
    pkgs.runCommand "systemd-user-units" { } ''
      check_unit() {
        local units="$1/systemd/user"
        local unit="$2.service"
        test -f "$units/$unit"
        for dependency in default.target.wants fixture-required.target.requires fixture-upheld.target.upholds; do
          test -L "$units/$dependency/$unit"
          test -f "$units/$dependency/$unit"
          test "$(readlink -f "$units/$dependency/$unit")" = "$(readlink -f "$units/$unit")"
        done
      }

      check_unit ${single.activatePackage} fixture
      check_unit ${multiple.activatePackage} fixture
      check_unit ${multiple.activatePackage} second
      touch "$out"
    '';
}
