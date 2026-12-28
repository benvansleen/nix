{ inputs, ... }:

{
  flake-file.inputs = {
    nvim = {
      url = "gh:benvansleen/nvim";
      # url = "path:/home/ben/.config/nvim";
    };
    fennel-ls-docset = {
      url = "https://git.sr.ht/~micampe/fennel-ls-nvim-docs/blob/main/nvim.lua";
      flake = false;
      tackType = "fixed";
      unpack = "file";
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
