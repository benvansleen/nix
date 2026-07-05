{
  perSystem =
    {
      self',
      config,
      pkgs,
      lib,
      ...
    }:
    {
      devShells.default = pkgs.mkShell {
        packages = lib.flatten [
          config.pre-commit.settings.enabledPackages
          self'.packages.nixidy
        ];
        inherit (config.pre-commit) shellHook;
      };
    };
}
