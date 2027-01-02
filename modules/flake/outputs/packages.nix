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
    {
      inputs',
      pkgs,
      lib,
      ...
    }:
    {
      pkgsDirectory = ../../../packages;
      # Extend plain nixpkgs so by-name package files see overlay-provided helpers (e.g. buildLisetteModule).
      _module.args.pkgs = lib.mkForce (
        inputs'.nixpkgs.legacyPackages.extend (lib.composeManyExtensions self.perSystemPkgsOverlays)
      );
      # Names the perSystem overlays add to pkgs, derived rather than listed:
      # reapply each overlay to the already-extended pkgs and collect the
      # attribute names. packages below projects exactly the derivations
      # among them, so overlay packages (e.g. `.#lisette`) are reachable as
      # flake packages without a hand-maintained list.
      packages =
        with lib;
        pipe self.perSystemPkgsOverlays [
          (concatMap (overlay: builtins.attrNames (overlay pkgs pkgs)))
          unique
          # Drop emacs-overlay's deprecated camelCase aliases (e.g. emacsGit)
          # before evaluating values: they duplicate the dashed canonical
          # names and emit rename traces whenever forced.
          (builtins.filter (name: builtins.match "emacs[A-Z].*" name == null))
          (names: genAttrs names (name: pkgs.${name} or null))
          (filterAttrs (_: isDerivation))
        ];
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
