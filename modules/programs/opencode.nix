{
  flake = {
    modules.homeManager.opencode =
      { config, ... }:
      {
        config = {
          programs.opencode = {
            enable = true;
            mutableSettings = true;
            settings = {
              autoupdate = false;
              instructions = [ "${../kubernetes/opencode/guide.md}" ];
              plugins = [
                {
                  package = "opencode-mobile-notifications@0.1.2";
                  # Keep automatic summaries off; agents can send explicit updates.
                  options = {
                    generate = false;
                    tool = true;
                  };
                }
              ];
            };
            cli.theme.name = "system";
          };
          persist.directories = with config.xdg; [
            "${configHome}/opencode"
            ## TODO: cut below; should now be handled by jail-persist
            "${stateHome}/opencode"
            "${dataHome}/opencode"
            "${cacheHome}/opencode"
          ];
        };
      };

    jailedPackages.opencode = {
      home = "opencode";
      resetBase = true;
      permissions =
        { combinators, pkgs }:
        with combinators;
        let
          config-dir = noescape "~/.config/opencode";
          state-dir = noescape "~/.local/state/opencode";
          locks-dir = noescape "~/.local/state/opencode/locks";
        in
        [
          (readonly "/nix/store")
          network
          no-new-session
          (rw-bind config-dir config-dir)
          # Ensure the locks subdir exists host-side for the
          # writable pass-through below (TUI instance locks).
          (add-runtime "mkdir -p ~/.local/state/opencode/locks")
          # Fail closed if a CLI invocation attempts to start a local service.
          (readonly state-dir)
          (try-rw-bind locks-dir locks-dir)
          mount-cwd
          wayland-try
          (fwd-path { extraPkgs = [ pkgs.wl-clipboard ]; })
          fwd-devshell-env
          (try-fwd-env "OPENCODE_CONFIG")
          (try-fwd-env "OPENCODE_CLI_CONFIG_CONTENT")
          (try-fwd-env "OPENCODE_PASSWORD")
          (try-fwd-env "OPENCODE_SERVER_PASSWORD")
          (try-readonly "/run/current-system/sw")
        ];
    };
  };
}
