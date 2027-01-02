{
  inputs,
  self,
  lib,
  ...
}:

let
  # Single source of truth for overlay application order. Hosts (via
  # `overlaid`) get every overlay; perSystem pkgs (see
  # modules/flake/outputs/packages.nix) excludes `local` and `default`:
  # `local` aliases config.packages, which pkgs-by-name evaluates from
  # perSystem pkgs — applying it there recurses infinitely, and
  # `default` inherits from `final.local`.
  excludeFromPerSystem = overlay: {
    __functor =
      _self: final: prev:
      overlay final prev;
    forPerSystem = false;
  };
  overlayEntries = [
    inputs.emacs-overlay.overlay
    inputs.opencode.overlays.default
    self.overlays.lib
    self.overlays.lisette
    (excludeFromPerSystem self.overlays.local)
    (excludeFromPerSystem self.overlays.default)
    self.overlays.jailed
  ];
in
{
  flake-file.inputs = {
    emacs-overlay.url = "gh:nix-community/emacs-overlay";
    opencode = {
      url = "gh:anomalyco/opencode";
      tag = "v{version}";
    };
  };

  flake = {
    nixosPkgsOverlays = overlayEntries;
    perSystemPkgsOverlays = builtins.filter (entry: entry.forPerSystem or true) overlayEntries;

    overlaid = {
      nixpkgs = {
        overlays = self.nixosPkgsOverlays;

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

    overlays = {
      default = final: prev: {
        stable = import inputs.nixpkgs-stable {
          inherit (final.stdenv.hostPlatform) system;
          inherit (final) config;
        };

        inherit (final.local) nushell;

        # 1/2/2027: Drop once the pinned nixpkgs carries a Hyprland release with
        # upstream PR #16927 (post-0.57.2 main only; see patch header).
        hyprland = prev.hyprland.overrideAttrs (old: {
          patches = (old.patches or [ ]) ++ [ ./hyprland-propRefresher-modeless.patch ];
        });
      };
    };
  };
}
