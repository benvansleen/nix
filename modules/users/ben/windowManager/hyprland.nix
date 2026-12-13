{
  flake.modules.homeManager.ben-hyprland =
    {
      config,
      osConfig,
      pkgs,
      lib,
      ...
    }:

    let
      inherit (config.modules.windowManager) terminal;
      plugin-isEnabled =
        plugin: lib.elem pkgs.hyprlandPlugins."${plugin}" config.wayland.windowManager.hyprland.plugins;

      omnisearch =
        if config.programs.centerpiece.enable then
          "${pkgs.centerpiece}/bin/centerpiece"
        else
          "${lib.getExe pkgs.wofi} --show drun";

      guiEditor = config.wrappers.neovim.hosts.neovide.package;
    in
    {
      wayland.windowManager.hyprland.extraConfig = lib.mkIf osConfig.machine.desktop (
        /* lua */ ''
          hl.env("HYPRCURSOR_THEME", "${config.home.pointerCursor.name}")
          hl.env("HYPRCURSOR_SIZE", "${toString config.home.pointerCursor.size}")
          hl.env("XDG_CURRENT_DESKTOP", "Hyprland")
          hl.env("XDG_SESSION_TYPE", "wayland")
          hl.env("GDK_BACKEND", "wayland")
          hl.env("QT_QPA_PLATFORM", "wayland")

          hl.on("hyprland.start", function()
            for _, kind in ipairs({ "text", "image" }) do
              hl.exec_cmd("${pkgs.wl-clipboard}/bin/wl-paste --type " .. kind .. " --watch ${pkgs.cliphist}/bin/cliphist store")
            end
          end)

          local mod = "SUPER + "
          local shift = mod .. "SHIFT + "
          local dsp = hl.dsp
          hl.bind(mod .. "Return", dsp.exec_cmd("${lib.getExe terminal}"))
          hl.bind(mod .. "E", dsp.exec_cmd("${lib.getExe guiEditor}"))
          hl.bind(mod .. "Q", dsp.window.close())
          hl.bind(shift .. "Q", dsp.exit())
          hl.bind(mod .. "F", dsp.window.fullscreen())
          hl.bind("XF86Reload", dsp.exec_cmd("${pkgs.wlogout}/bin/wlogout"))
          hl.bind("XF86RFKill", dsp.exec_cmd("${pkgs.wlogout}/bin/wlogout"))
          hl.bind(shift .. "E", dsp.exec_cmd("${pkgs.thunar}/bin/thunar"))
          hl.bind(shift .. "SPACE", dsp.window.float({ action = "toggle" }))
          hl.bind(mod .. "D", dsp.exec_cmd("${pkgs.nwg-launchers}/bin/nwggrid -server -o 0.7 -n 3"))
          hl.bind(mod .. "P", dsp.window.pseudo())
          hl.bind(shift .. "S", dsp.exec_cmd([[${pkgs.grim}/bin/grim -g "$(${pkgs.slurp}/bin/slurp)" - | ${pkgs.swappy}/bin/swappy -f -]]))
          hl.bind(mod .. "SPACE", dsp.exec_cmd("${omnisearch}"))

          local function focusDirection(dir)
            local current = hl.get_active_workspace()
            if not current then return end

            if current.has_fullscreen then
              -- In fullscreen, move between monitors in workspace order.
              local previous = dir == "left" or dir == "up"
              for _, monitor in ipairs(hl.get_monitors()) do
                local ws = monitor.active_workspace
                if ws and ((previous and ws.id < current.id) or (not previous and ws.id > current.id)) then
                  hl.dispatch(dsp.focus({ monitor = monitor }))
                  break
                end
              end
            else
              hl.dispatch(dsp.focus({ direction = dir }))
            end
            hl.dispatch(dsp.cursor.move_to_corner({ corner = 1 }))
          end

          for key, dir in pairs({ h = "left", l = "right", k = "up", j = "down" }) do
            hl.bind(mod .. dir, dsp.focus({ direction = dir }))
            hl.bind(mod .. key, function() focusDirection(dir) end)
            hl.bind(shift .. key, dsp.window.move({ direction = dir }))
          end

          for i = 1, 10 do
            local key = tostring(i % 10)
            hl.bind(mod .. key, dsp.focus({ workspace = i }))
            hl.bind(shift .. key, dsp.window.move({ workspace = i, follow = false }))
          end
          hl.bind(mod .. "TAB", dsp.focus({ last = true }))
          hl.bind(mod .. "minus", dsp.workspace.toggle_special())
          hl.bind(shift .. "minus", function()
            local window = hl.get_active_window()
            if not window or not window.workspace then return end
            local target = window.workspace.special and "m+1" or "special"
            hl.dispatch(dsp.window.move({ workspace = target }))
          end)
          hl.bind(mod .. "bracketright", dsp.focus({ workspace = "e+1" }))
          hl.bind(mod .. "bracketleft", dsp.focus({ workspace = "e-1" }))
          hl.bind(mod .. "mouse:272", dsp.window.drag(), { mouse = true })
          hl.bind(mod .. "mouse:273", dsp.window.resize(), { mouse = true })

          hl.config({
            ecosystem = { no_update_news = true },
            input = {
              kb_layout = "us",
              kb_options = "ctrl:nocaps",
              repeat_rate = 30,
              repeat_delay = 250,
              numlock_by_default = true,

              follow_mouse = 1,
              mouse_refocus = false,

              touchpad = {
                natural_scroll = true,
                tap_and_drag = true,
              },

              sensitivity = 0, -- -1.0 - 1.0, 0 means no modification.
            },

            cursor = {
              hide_on_key_press = true,
            },

            general = {
              gaps_in = 4,
              gaps_out = 7,
              border_size = 0,
              resize_on_border = true,
              extend_border_grab_area = 15,
              hover_icon_on_border = true,

              layout = "dwindle",
            },

            decoration = {
              active_opacity = 0.9,
              inactive_opacity = 0.75,
              fullscreen_opacity = 1.0,
              dim_inactive = false,
              dim_strength = 0.1,
              dim_special = 0.4,

              rounding = 7,
              blur = {
                enabled = true,
                size = 5,
                passes = 2,
                new_optimizations = true,
                ignore_opacity = true,
                xray = false,
              },
            },

            animations = { enabled = true, },

            dwindle = {
              preserve_split = true, -- you probably want this
              force_split = 2,
            },

            misc = {
              mouse_move_enables_dpms = true,
              key_press_enables_dpms = true,
              animate_manual_resizes = true,
              animate_mouse_windowdragging = true,

              enable_swallow = false,
              swallow_regex = "^(Alacritty)$",

              disable_hyprland_logo = true,
            },
          })

          hl.curve("myBezier", { type = "bezier", points = { { 0.05, 0.9 }, { 0.1, 1.05 } } })
          hl.curve("overshot", { type = "bezier", points = { { 0.05, 0.9 }, { 0.1, 1.1 } } })
          hl.animation({ leaf = "windows", enabled = true, speed = 5, bezier = "overshot" })
          hl.animation({ leaf = "windowsOut", enabled = true, speed = 50, bezier = "overshot" })
          hl.animation({ leaf = "border", enabled = false })
          hl.animation({ leaf = "borderangle", enabled = false })
          hl.animation({ leaf = "fade", enabled = true, speed = 7, bezier = "overshot" })
          hl.animation({ leaf = "workspaces", enabled = true, speed = 6, bezier = "overshot" })
          hl.animation({ leaf = "specialWorkspace", enabled = true, speed = 6, bezier = "overshot", style = "slidevert" })
        ''
        + lib.optionalString (plugin-isEnabled "hyprexpo") /* lua */ ''
          hl.bind(mod .. "grave", dsp.exec_cmd("${pkgs.hyprland}/bin/hyprctl dispatch hyprexpo:expo toggle"))
        ''
        + lib.optionalString (osConfig.machine.name == "desktop") /* lua */ ''
          local left = "desc:LG Electronics BK550Y 009MXSK5P902"
          local right = "desc:LG Electronics BK550Y 009MXAY5P912"
          hl.monitor({ output = left, mode = "1920x1080", position = "0x0", scale = 1, transform = 1 })
          hl.monitor({ output = right, mode = "1920x1080", position = "1080x450", scale = 1 })
          for i = 1, 9 do
            hl.workspace_rule({ workspace = tostring(i), monitor = i <= 4 and left or right })
          end
        ''
      );
    };
}
