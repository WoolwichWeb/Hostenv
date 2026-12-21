{
  description = "Hostenv provider with Tack";

  outputs =
    { self }:
    let
      pins = import ./.tack;
    in
    pins.hostenv.lib.provider.mkTackProvider {
      inherit self;
      tackDir = ./.tack;
      modules = [
        {
          systems = [
            "x86_64-linux"
            "aarch64-linux"
          ];
          provider = {
            # Once the provider service is ready, choose "service" to deploy through it.
            # deployment.publisher = "local";
            hostenvHostname = "hosting.example.com";
            deployPublicKeys = [ "ssh-ed25519 AAAA..." ];
            nodeSystems.node-a = "x86_64-linux";
            nodeFor.default = "node-a";
            letsEncrypt.adminEmail = "admin@hosting.example.com";
            letsEncrypt.acceptTerms = true;
          };
        }
      ];
    };
}
