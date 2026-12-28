{
  inputs,
  config,
  lib,
  ...
}:

{
  systems = lib.mkDefault lib.systems.flakeExposed;

  flake-file.inputs = {
    nixpkgs.url = "flakehub:determinatesystems/nixpkgs-weekly/0.1";
    nixpkgs-stable.url = "gh:nixos/nixpkgs/nixos-26.05";
    flake-file.url = "gh:denful/flake-file";
    flake-parts.url = "gh:hercules-ci/flake-parts";
    home-manager.url = "gh:nix-community/home-manager";
    import-tree.url = "gh:denful/import-tree";

  };

  imports = with inputs; [
    flake-file.flakeModules.tack
    flake-parts.flakeModules.modules
  ];

  flake-file.tack = {
    allFollow = {
      crane = "crane";
      flake-parts = "flake-parts";
      flake-utils = "flake-utils";
      git-hooks = [
        "git-hooks"
        "pre-commit"
        "pre-commit-hooks"
      ];
      home-manager = "home-manager";
      nixpkgs = [
        "nixpkgs"
        "nixpkgs-lib"
      ];
      nixpkgs-stable = "nixpkgs-stable";
      nix-kube-generators = "nix-kube-generators";
      systems = "default";
      treefmt-nix = "treefmt-nix";
    };
    omitInputs = [ "flake-compat" ];
    shorturls = {
      flakehub = "https://flakehub.com/f/{path}";
      gh = "github:{path}";
      gh-private = "git+ssh://git@github.com/{path}";
      sourcehut = "git+https://git.sr.ht/~{path}";
    };

    ## do not automatically update inputs on write-lock
    package =
      pkgs:
      pkgs.writeShellApplication {
        name = "tack";
        text = /* sh */ ''
          if [ "''${1:-}" = update ]; then
            echo "warning: tack update stubbed; pins.toml regenerated, lock untouched" >&2
            exit 0
          fi
          exec ${pkgs.tack}/bin/tack "$@"
        '';
      };
  };

  perSystem =
    { pkgs, ... }:
    {
      packages.write-lock = config.flake-file.apps.write-lock pkgs;
      checks.check-tack = config.flake-file.check-tack pkgs;
    };
}
