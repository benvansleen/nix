{ inputs, ... }:

{
  flake-file.inputs.treefmt-nix.url = "gh:numtide/treefmt-nix";

  imports = [
    inputs.treefmt-nix.flakeModule
  ];

  perSystem =
    { lib, pkgs, ... }:
    {
      treefmt = {
        projectRootFile = "flake.nix";
        settings = {
          global.excludes = [
            ".tack/*"
            "{.envrc,**/.envrc}"
            "*.el"
            "*.sops*"
            "*.png"
          ];

          formatter.lisette = {
            # `lis format` takes one path; loop so treefmt batching works.
            command = lib.getExe (
              pkgs.writeShellScriptBin "lis-format" ''
                set -euo pipefail
                for file in "$@"; do
                  ${lib.getExe pkgs.lisette} format "$file"
                done
              ''
            );
            includes = [ "*.lis" ];
          };
        };

        programs = {
          nixfmt.enable = true;
          statix.enable = true;
          beautysh.enable = true;
          shellcheck.enable = true;
          yamlfmt.enable = true;
          oxfmt.enable = true;
        };

        # List of formatters available at https://github.com/numtide/treefmt-nix?tab=readme-ov-file#supported-programs
      };
    };
}
