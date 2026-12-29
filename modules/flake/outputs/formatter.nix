{ inputs, ... }:

{
  flake-file.inputs.treefmt-nix.url = "gh:numtide/treefmt-nix";

  imports = [
    inputs.treefmt-nix.flakeModule
  ];

  perSystem.treefmt = {
    projectRootFile = "flake.nix";
    settings.global.excludes = [
      ".tack/*"
      "**/.envrc"
      "*.el"
      "*.sops*"
      "*.png"
    ];

    programs = {
      nixfmt.enable = true;
      statix.enable = true;
      beautysh.enable = true;
      shellcheck.enable = true;
      jsonfmt.enable = true;
      yamlfmt.enable = true;
    };

    # List of formatters available at https://github.com/numtide/treefmt-nix?tab=readme-ov-file#supported-programs
  };
}
