{
  inputs,
  self,
  lib,
  ...
}:

{
  flake-file.inputs = {
    emacs-overlay.url = "gh:nix-community/emacs-overlay";
    opencode.url = "gh:anomalyco/opencode";
  };

  flake.overlaid = {
    nixpkgs = {
      overlays = [
        inputs.emacs-overlay.overlay
        inputs.opencode.overlays.default
        self.overlays.lib
        self.overlays.local
        self.overlays.default
        self.overlays.jailed
      ];

      config.allowUnfreePredicate =
        pkg:
        builtins.elem (lib.getName pkg) [
          "copilot-language-server"
          "replace" # 5/17/26: required by `neovim.hosts.neovide`
          "keymapp"
          "zsh-abbr"
        ];
    };
  };

  flake.overlays = {
    default = final: _prev: {
      stable = import inputs.nixpkgs-stable {
        inherit (final.stdenv.hostPlatform) system;
        inherit (final) config;
      };

      inherit (final.local) nushell;
    };
  };
}
