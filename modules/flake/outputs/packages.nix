{
  self,
  withSystem,
  inputs,
  ...
}:

{
  flake-file.inputs.pkgs-by-name.url = "gh:drupol/pkgs-by-name-for-flake-parts";

  imports = [
    inputs.pkgs-by-name.flakeModule
  ];

  perSystem =
    { inputs', lib, ... }:
    {
      pkgsDirectory = ../../../packages;
      _module.args.pkgs = lib.mkForce (
        inputs'.nixpkgs.legacyPackages.extend (lib.composeManyExtensions self.perSystemPkgsOverlays)
      );
    };

  flake.overlays.local =
    _final: prev:
    withSystem prev.stdenv.hostPlatform.system (
      { config, ... }:
      {
        local = config.packages;
      }
    );

}
