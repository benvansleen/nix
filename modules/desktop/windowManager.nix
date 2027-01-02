{ inputs, self, ... }:

{
  flake-file.inputs.hyprbar.url = "gh:benvansleen/hyprbar";

  flake.modules.homeManager.windowManager =
    {
      config,
      osConfig,
      pkgs,
      lib,
      ...
    }:
    {
      imports = [
        (inputs.hyprbar.homeManagerModules.default or inputs.hyprbar.homeManagerModules.hyprbar)
        self.modules.homeManager.gnome-xterm-compat
      ];

      options.modules.windowManager.terminal = lib.mkPackageOption pkgs "alacritty" { };

      config = lib.mkIf osConfig.machine.desktop {
        modules.gnome-xterm-compat.terminal = config.modules.windowManager.terminal;

        home.pointerCursor = {
          enable = true;
          gtk.enable = true;
          x11.enable = true;
          package = pkgs.phinger-cursors;
          name = "phinger-cursors-light";
          size = 16;
        };

        home.packages = with pkgs; [
          wl-clipboard
          cliphist
        ];

        programs = {
          hyprlock = {
            enable = true;
            settings = {
              general = {
                hide_cursor = true;
                grace = 3;
                ignore_empty_input = true;
              };

              background = {
                monitor = "";
                blur_passes = 3;
              };

              input-field = {
                monitor = "";
                shadow_passes = 3;
                outline_thickness = 2;
                hide_input = false;
                rounding = -1;
              };
            };
          };
        };

        hyprbar.enable = true;
        # UWSM exports the Wayland environment before reaching this target.
        systemd.user.services.hyprbar = lib.mkIf config.hyprbar.enable {
          Install.WantedBy = lib.mkForce [ "graphical-session.target" ];
          Unit = {
            After = [ "graphical-session.target" ];
            PartOf = [ "graphical-session.target" ];
          };
          # A compositor restart (e.g. start-hyprland safe-mode relaunch)
          # kills the AstalHyprland socket; without a restart the service
          # stays dead because graphical-session.target never re-fires.
          # hyprland.start (ben-hyprland) also (re)starts it explicitly.
          Service = {
            Restart = "on-failure";
            RestartSec = "2s";
          };
        };

        wayland.windowManager.hyprland = {
          enable = true;
          # NixOS installs the compositor and portal.
          package = null;
          portalPackage = null;
          systemd.enable = false; # UWSM manages the session.
          configType = "lua";
        };

        services = {
          hyprpaper.settings.splash = false;
          hypridle = {
            enable = true;
            settings = {
              general = {
                lock_cmd = "pidof hyprlock || ${lib.getExe pkgs.hyprlock}";
                before_sleep_cmd = "loginctl lock-session";
                after_sleep_cmd = ''${pkgs.hyprland}/bin/hyprctl dispatch 'hl.dsp.dpms({ action = "on" })' '';
                ignore_dbus_inhibit = false;
                ignore_systemd_inhibit = false;
              };

              listener = [
                {
                  timeout = 5 * 60; # 5 minutes
                  on-timeout = "loginctl lock-session";
                }
                {
                  timeout = 10 * 60; # 10 minutes
                  on-timeout = ''${pkgs.hyprland}/bin/hyprctl dispatch 'hl.dsp.dpms({ action = "off" })' '';
                }
                {
                  timeout = 30 * 60; # 30 minutes
                  on-timeout =
                    if osConfig.machine.name == "laptop" then
                      "${pkgs.systemd}/bin/systemd-ac-power || systemctl suspend"
                    else
                      "systemctl suspend";
                }
              ];
            };
          };

          gammastep = {
            enable = true;
            provider = "manual";
            latitude = 38.8816;
            longitude = -77.0910;
            settings = {
              general = {
                temp-day = lib.mkForce 6000;
                temp-night = lib.mkForce 3000;
                fade = 1;
                gamma = 0.8;
                adjustment-method = "wayland";
              };
            };
          };
        };
      };
    };
}
