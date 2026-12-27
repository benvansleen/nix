{ inputs, self, ... }:

{
  flake-file.inputs = {
    nvim = {
      url = "github:benvansleen/nvim";
      # url = "path:/home/ben/.config/nvim";
      inputs = {
        nixpkgs.follows = "nixpkgs";
        flake-parts.follows = "flake-parts";
        git-hooks.follows = "git-hooks";
        treefmt-nix.follows = "treefmt-nix";
      };
    };
    fennel-ls-docset = {
      url = "https://git.sr.ht/~micampe/fennel-ls-nvim-docs/blob/main/nvim.lua";
      flake = false;
    };
  };

  flake.modules.homeManager.ben-nvim =
    {
      config,
      osConfig,
      pkgs,
      ...
    }:
    {
      imports = [
        (inputs.nvim.homeModules.default or inputs.nvim.homeModules.nvim)
      ];

      config =
        let
          flake-outputs = "(builtins.getFlake ${self.outPath}).outputs.nixosConfigurations.${osConfig.machine.name}";
        in
        {
          wrappers.neovim = {
            enable = osConfig.machine.desktop;
            settings = {
              nixdNixpkgsPath = "import ${pkgs.path} { }";
              nixdNixosPath = "${flake-outputs}.options";
              nixdHomeManagerPath = "${flake-outputs}.options.home-manager.users.type.getSubOptions [ ]";
            };
          };

          home.file = {
            ".local/share/fennel-ls/docsets/nvim.lua".source = inputs.fennel-ls-docset;
          };

          persist.directories = with config.xdg; [
            "${configHome}/nvim"
            "${dataHome}/nvim"
            "${stateHome}/nvim"
          ];
        };
    };
}
