{ self, ... }:

{
  flake.modules.homeManager.ben-windowManager =
    {
      osConfig,
      pkgs,
      lib,
      ...
    }:
    {
      imports = with self.modules.homeManager; [
        ben-hyprland
        centerpiece
        windowManager
      ];

      config = lib.mkIf osConfig.machine.desktop {
        modules.windowManager.terminal = pkgs.ghostty;
      };
    };
}
