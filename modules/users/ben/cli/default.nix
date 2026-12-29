{ self, ... }:

{
  flake.modules.homeManager.ben-cli =
    { osConfig, lib, ... }:
    {
      imports =
        with self.modules.homeManager;
        [
          atuin
          bottom
          comma
          k9s
          tmux
          zoxide
          zsh

          ben-git
          ben-ssh
          ben-starship
          ben-television
          ben-zsh
        ]
        ++ lib.optionals osConfig.machine.desktop [
          direnv
          nushell
          opencode
        ];

      config.programs.readline = {
        enable = true;
        bindings = { };
        extraConfig = ''
          set editing-mode vi
          set keymap vi-command
          set bell-style none
          $if mode=vi
            set keymap vi-command
            "gg": beginning-of-history
            "G": end-of-history
            set keymap vi-insert
            "jj": vi-movement-mode
            "\C-h": backward-kill-word
            "\C-k": previous-history
            "\C-j": next-history
            "\C-l": clear-screen
          $endif
        '';
      };
    };
}
