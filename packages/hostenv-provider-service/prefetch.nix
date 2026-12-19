{ pkgs }:
let
  # Nix passes the Authorization header to every redirect on the same
  # host. A redirect can point at a different GitLab project. Limit
  # this change to the private archive download. Evaluation, builds and
  # local CLI users continue to use the original Nix package.
  store = pkgs.nix.libs.nix-store.overrideAttrs (old: {
    postPatch = (old.postPatch or "") + ''
      substituteInPlace filetransfer.cc --replace-fail 'CURLOPT_MAXREDIRS, 10' 'CURLOPT_MAXREDIRS, 0L'
    '';
  });
in
pkgs.runCommand "hostenv-prefetch" { nativeBuildInputs = [ pkgs.patchelf ]; } ''
  install -Dm755 ${pkgs.nix}/bin/nix "$out/libexec/nix"
  lib=libnixstore.so.${pkgs.nix.version}
  patchelf --replace-needed "$lib" "${store}/lib/$lib" "$out/libexec/nix"
  patchelf --print-needed "$out/libexec/nix" | grep -Fx "${store}/lib/$lib"
  mkdir "$out/bin"
  ln -s "$out/libexec/nix" "$out/bin/hostenv-prefetch"
''
