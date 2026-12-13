{ inputs, ... }:
{
  flake-file.inputs.stylix = {
    url = "github:nix-community/stylix";
    inputs = {
      flake-parts.follows = "flake-parts";
      nixpkgs.follows = "nixpkgs";
      systems.follows = "systems";
    };
  };

  flake.modules.nixos.stylix =
    {
      config,
      pkgs,
      lib,
      ...
    }:
    {
      imports = [ inputs.stylix.nixosModules.stylix ];

      config = lib.mkIf config.machine.desktop {
        stylix = {
          enable = true;
          autoEnable = true;
          # Stylix main still targets 26.11 during the unstable release transition.
          enableReleaseChecks = !(config.stylix.release == "26.11" && config.system.nixos.release == "27.05");
          homeManagerIntegration.autoImport = false;
          image = ../users/ben/wallpapers/pensacola-beach-dimmed.png;
          polarity = "dark";
          base16Scheme = "${pkgs.base16-schemes}/share/themes/gruvbox-material-dark-hard.yaml";
          fonts = with pkgs; {
            serif = {
              package = iosevka;
              name = "Iosevka Etoile";
            };
            sansSerif = {
              package = nerd-fonts.fira-code;
              name = "Fira Code";
            };
            monospace = {
              package = nerd-fonts.victor-mono;
              name = "Victor Mono";
            };
          };
        };
      };
    };

  flake.modules.homeManager.stylix = {
    stylix.targets = {
      river.enable = false;
      opencode.enable = false;
    };
    imports = [
      (inputs.stylix.homeModules.stylix or inputs.stylix.homeModules.default
        or inputs.stylix.homeManagerModules.stylix or inputs.stylix.homeManagerModules.default
      )
    ];
  };
}
