{ lib, stdenv, stdenvNoCC, fetchurl, unzip, autoPatchelfHook, makeWrapper, cacert }:
let
  version = "0.0.21";
  releases = {
    x86_64-linux = {
      arch = "amd64";
      sha256 = "fa53182b766aeaceb652d86aee291c48daf7b90b5d73586dba370f4c1801325e";
    };
    aarch64-linux = {
      arch = "arm64";
      sha256 = "164b757ee0c0389508e6e17e129b0080f7733d8b3108e0bd1d7fe31e01016f97";
    };
  };
  release = releases.${stdenvNoCC.hostPlatform.system}
    or (throw "OpenAI tunnel runtime is packaged for x86_64-linux and aarch64-linux only.");
in
stdenvNoCC.mkDerivation {
  pname = "openai-tunnel-client";
  inherit version;
  src = fetchurl {
    url = "https://github.com/openai/tunnel-client/releases/download/v${version}/tunnel-client-runtime-v${version}-linux-${release.arch}.zip";
    inherit (release) sha256;
  };
  nativeBuildInputs = [ unzip autoPatchelfHook makeWrapper ];
  buildInputs = [ stdenv.cc.cc.lib ];
  sourceRoot = ".";
  dontBuild = true;
  dontStrip = true;
  unpackPhase = ''
    runHook preUnpack
    unzip -q "$src"
    runHook postUnpack
  '';
  installPhase = ''
    runHook preInstall
    install -Dm755 tunnel-client-runtime "$out/bin/tunnel-client-runtime"
    mkdir -p "$out/share/doc/openai-tunnel-client"
    for notice in LICENSE NOTICE *-licenses.txt *.spdx.json; do
      if [ -f "$notice" ]; then
        cp "$notice" "$out/share/doc/openai-tunnel-client/"
      fi
    done
    wrapProgram "$out/bin/tunnel-client-runtime" \
      --set-default SSL_CERT_FILE ${cacert}/etc/ssl/certs/ca-bundle.crt
    runHook postInstall
  '';
  meta = {
    description = "Slim runtime for outbound OpenAI Secure MCP Tunnels";
    homepage = "https://github.com/openai/tunnel-client";
    license = lib.licenses.asl20;
    platforms = builtins.attrNames releases;
    mainProgram = "tunnel-client-runtime";
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
}
