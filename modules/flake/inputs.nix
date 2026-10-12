{ inputs, ... }:

{
  flake-file.nixConfig = {
    extra-substituters = [
      "https://nix-community.cachix.org"
    ];
    extra-trusted-public-keys = [
      "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
    ];
  };

  flake-file.inputs = {
    nixpkgs.url = "https://flakehub.com/f/determinatesystems/nixpkgs-weekly/0.1";
    nixpkgs-stable.url = "github:nixos/nixpkgs/nixos-26.05";
    flake-file.url = "github:vic/flake-file";
    systems.url = "github:nix-systems/default";
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    flake-compat = {
      url = "github:nixos/flake-compat";
      flake = false;
    };
    gitignore = {
      url = "github:hercules-ci/gitignore";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  imports = [
    inputs.flake-file.flakeModules.dendritic
  ];
}
