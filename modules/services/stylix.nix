{ inputs, ... }:
{

  # Pin base16 separately: newer base16 revisions locked by stylix require
  # `nixpkgs` in `outputs` without declaring it as an input (it arrives only
  # via flake.lock follows). The stock tack resolver passes declared inputs
  # only, so evaluating those revisions fails with "called without required
  # argument 'nixpkgs'". The pinned older base16 works as-is; drop this pin
  # and the follows override once tack passes lock-only follows inputs.
  flake-file.inputs = {
    base16 = {
      url = "gh:SenchoPens/base16.nix";
      frozen = true;
    };
    # Via the GitHub mirror: gitlab.gnome.org returns HTTP 406 here for
    # both archive-API and git-protocol fetches. The revision is derived
    # from stylix's own lock so it tracks stylix bumps automatically; the
    # mirror carries identical commits (same narHash).
    gnome-shell = {
      url =
        let
          stylixLock = with builtins; fromJSON (readFile "${inputs.stylix.outPath}/flake.lock");
        in
        "git+https://github.com/GNOME/gnome-shell.git?rev=${stylixLock.nodes.gnome-shell.locked.rev}";
      tackType = "fetch";
    };
    stylix = {
      url = "gh:nix-community/stylix";
      inputs = {
        base16.follows = "base16";
        gnome-shell.follows = "gnome-shell";
      };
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
