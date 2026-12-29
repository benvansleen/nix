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
          jailed-service = noescape "~/.local/share/jail.nix/home/opencode/.config/opencode/service-prod.json";
          host-service = noescape "~/.config/opencode/service-prod.json";
        in
        [
          (readonly "/nix/store")
          network
          no-new-session
          # Shared config: bind the real ~/.config/opencode (not a jail-home
          # copy) so HM generations and runtime edits stay in sync between
          # jailed and unjailed runs. The single-file shadow on top swaps in
          # the jail home's service-prod.json: the jailed background service
          # must not use the default port 13420 — the host's unjailed service
          # holds it on the shared netns. Seeded once from the host file with
          # port=13421; if the jail home is ever wiped, reseed by running
          # `opencode service set port 13421` inside the jail (bind is strict:
          # launch fails loudly if the seed file is missing).
          (rw-bind config-dir config-dir)
          (rw-bind jailed-service host-service)
          # Ensure the locks subdir exists host-side for the
          # writable pass-through below (TUI instance locks).
          (add-runtime "mkdir -p ~/.local/state/opencode/locks")
          # Share the host state dir read-only so jailed clients
          # discover the DaemonSet server (serve --service in the pod
          # registers there through the home mount; registration wins
          # over the shadow config above). Directory bind, not
          # single-file: registrations are rename-replaced on every
          # restart. Read-only is load-bearing: a fallback local
          # service must write its registration on startup, so with
          # the pod down this makes it fail loudly instead of
          # silently stranding sessions in the jail DB. Only the
          # locks subdir stays writable, for TUI instance locks.
          (try-readonly state-dir)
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
