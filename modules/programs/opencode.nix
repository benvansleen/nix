{
  flake.modules.homeManager.opencode =
    { config, ... }:
    {
      config = {
        programs.opencode = {
          enable = true;
          mutableSettings = true;
          settings = {
            autoupdate = false;
          };
          cli.theme.name = "system";
        };
        persist.directories = with config.xdg; [
          "${configHome}/opencode"
          "${stateHome}/opencode"
          "${dataHome}/opencode"
          "${cacheHome}/opencode"
        ];
      };
    };
}
