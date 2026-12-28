{
  inputs,
  self,
  ...
}:

let
  user = self.constants.users.ben;
in
{
  flake.modules.homeManager.${user.name} =
    {
      osConfig,
      pkgs,
      lib,
      ...
    }:
    {
      imports = with self.modules.homeManager; [
        ben-cli
        ben-programs
        ben-stylix
        ben-windowManager

        containers
        impermanence
        firefox
        ollamaCopilot
      ];

      config =
        let
          dirs = {
            root = user.home;
            config = ".config";
            data = ".local/share";
            state = ".local/state";
            cache = ".cache";
          };
        in
        {
          persist.directories = [
            "${dirs.config}/nix"
            "Code"
            "Documents"
            "Downloads"
            "Pictures"
          ]
          ++ lib.optionals osConfig.services.hardware.openrgb.enable [
            "${dirs.config}/OpenRGB"
          ];

          modules = {
            ollama-copilot = {
              num-tokens = 30;
              model = "hf.co/unsloth/Qwen3-30B-A3B-Instruct-2507-GGUF:Q4_K_XL";
              system = "respond only by completing the code. What you write after <MID> will be directly inserted between <PRE> and <SUF>.";
            };
          };

          home = {
            username = user.name;
            homeDirectory = user.home;
            packages = with pkgs; [
              bandwhich
              rom
            ];

            file.".ssh/config".text = ''
              IdentityFile ${dirs.root}/.ssh/master
              UpdateHostKeys no
            '';
          };

          xdg = {
            enable = true;
            configHome = "${dirs.root}/${dirs.config}";
            dataHome = "${dirs.root}/${dirs.data}";
            stateHome = "${dirs.root}/${dirs.state}";
          };

          programs.git.settings.user = {
            inherit (inputs.secrets.personal-info) email;
            inherit (user) name;
          };

          sops = inputs.secrets.${user.name} "${dirs.root}/.ssh/master" // {
            secrets.github_copilot.path = "${dirs.config}/github-copilot/apps.json";
          };

          home.stateVersion = "24.11";
        };
    };

  flake.modules.nixos.${user.name} =
    {
      config,
      pkgs,
      ...
    }:
    {
      imports = with self.modules.nixos; [
        sops-user
      ];

      home-manager.users.${user.name}.imports = [
        self.modules.homeManager.${user.name}
      ];

      modules = {
        k3s.users = [ user.name ];
        sops-user.username = user.name;
      };

      programs = {
        hyprland = {
          enable = config.machine.desktop;
          withUWSM = true;
          xwayland.enable = true;
        };
        zsh.enable = true;
      };

      assertions = [
        {
          assertion = config.users.groups.users.gid == self.constants.users.ben.gid;
          message = "constants.users.ben.gid must match the users group gid";
        }
      ];

      users.users.${user.name} = {
        isNormalUser = true;
        inherit (user) home uid description;
        shell = if config.machine.desktop then pkgs.nushell else pkgs.zsh;

        extraGroups = [
          user.group
          "wheel"
          "video"
          "audio"
          "network"
          "networkmanager"
        ];

        packages = [ ];
        openssh.authorizedKeys.keys = [
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJ7RtJEcXSq6pCTh9/XdFhJkYhrRwQfUeZcCzdg0o4WP benvansleen@gmail.com"
        ];
      };
    };
}
