{ inputs, ... }:

{
  flake-file.inputs.nvim = {
    url = "github:benvansleen/nvim";
    # url = "path:/home/ben/.config/nvim";
    inputs = {
      nixpkgs.follows = "nixpkgs";
      flake-parts.follows = "flake-parts";
      git-hooks.follows = "git-hooks";
      treefmt-nix.follows = "treefmt-nix";
    };
  };

  flake.modules.homeManager.ben-nvim =
    {
      config,
      osConfig,
      ...
    }:
    {
      imports = [
        (inputs.nvim.homeModules.default or inputs.nvim.homeModules.nvim)
      ];

      config = {
        wrappers.neovim = {
          enable = osConfig.machine.desktop;
          settings = { };
        };

        home.file = {
          ".local/share/fennel-ls/docsets/nvim.lua".source = builtins.fetchurl {
            url = "https://git.sr.ht/~micampe/fennel-ls-nvim-docs/blob/main/nvim.lua";
            sha256 = "0k7qksd0h0yq4548jigh5ivp7hfyh3w8cj3gi5ycv6y0kw5r9dbh";
          };
        };

        persist.directories = with config.xdg; [
          "${configHome}/nvim"
          "${dataHome}/nvim"
          "${stateHome}/nvim"
        ];
      };
    };
}
