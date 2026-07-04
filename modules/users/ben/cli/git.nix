{
  moduleWithSystem,
  self,
  lib,
  ...
}:

{
  flake.modules.homeManager.ben-git = moduleWithSystem (
    { system, ... }:
    {
      imports = with self.modules.homeManager; [
        gh
        git
      ];

      config = {
        home.packages = lib.mkIf (system != "x86_64-linux") [
          self.packages.${system}.ghui
        ];
      };
    }
  );
}
