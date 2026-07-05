{
  flake.modules.homeManager.gnome-xterm-compat =
    {
      config,
      pkgs,
      lib,
      ...
    }:
    {
      options.modules.gnome-xterm-compat = with lib; {
        terminal = mkOption {
          type = with types; nullOr package;
          description = "terminal emulator to link to `xterm`";
          default = null;
        };
      };

      config =
        let
          cfg = config.modules.gnome-xterm-compat;
        in
        lib.mkIf (cfg.terminal != null) {
          home.packages = [
            (pkgs.writeShellScriptBin "xterm" ''
              ${lib.getExe cfg.terminal} "$@"
            '')
          ];
        };
    };
}
