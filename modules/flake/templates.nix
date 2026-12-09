{ inputs, lib, ... }:
{
  config = lib.mkIf (!(inputs ? hostenv)) {
    flake.templates =
      let
        projectTemplate = {
          path = ../../template/project;
          description = "Hostenv project template";
          welcomeText = ''
            ## Thank you for using Hostenv

            What's next:

             - Configure your project in `.hostenv/hostenv.nix`.
             - Check the project README.md for more instructions:
               https://gitlab.com/woolwichweb/hostenv/-/blob/main/README.md?ref_type=heads
          '';
        };
      in
    {
      default = projectTemplate;
      project = projectTemplate;
      provider = {
        path = ../../template/provider;
        description = "Hostenv provider template";
        welcomeText = ''
          ## Hostenv provider flake

          Follow the provider quickstart to configure your servers and deploy your first project.

          https://gitlab.com/woolwichweb/hostenv/-/blob/main/docs/provider-quickstart.md
        '';
      };
      provider-tack = {
        path = ../../template/provider-tack;
        description = "Hostenv provider template with Tack";
        welcomeText = "See README.md to initialise Tack, lock the provider's inputs and generate a deployment plan.";
      };
    };
  };
}
