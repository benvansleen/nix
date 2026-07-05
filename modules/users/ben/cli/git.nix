{
  moduleWithSystem,
  self,
  ...
}:

{
  flake.modules.homeManager.ben-git = moduleWithSystem (
    { ... }:
    {
      imports = with self.modules.homeManager; [
        gh
        git
      ];

      config = {
      };
    }
  );
}
