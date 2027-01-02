{ inputs, ... }:

{
  flake-file.inputs.nixos-hardware.url = "gh:nixos/nixos-hardware";

  flake.modules.nixos.desktop-hardware =
    {
      config,
      pkgs,
      lib,
      ...
    }:

    {
      imports = with inputs.nixos-hardware.nixosModules; [
        common-cpu-amd
        common-cpu-amd-pstate
        common-gpu-amd
        common-pc
        common-pc-ssd
      ];

      config = {
        nix.settings.system-features = [ "gccarch-znver5" ];
        nixpkgs = {
          config.rocmSupport = true;
          hostPlatform = {
            system = "x86_64-linux";
            # gcc.arch = "znver5";
          };
        };

        hardware = {
          amdgpu = {
            initrd.enable = true;
            opencl.enable = true;
          };
          graphics = {
            enable = true;
            enable32Bit = true;
            extraPackages = with pkgs; [
              vulkan-headers
              vulkan-loader
              vulkan-validation-layers
              vulkan-extension-layer
            ];

          };
        };

        # overflow rendering to RX 7900 XT; both displays are wired to the Radeon 610M.
        home-manager.sharedModules = [
          {
            xdg.configFile."uwsm/env-hyprland.d/10-gpu".text = /* sh */ ''
              rx7900xt=/dev/dri/by-path/pci-0000:03:00.0-card
              radeon610m=/dev/dri/by-path/pci-0000:18:00.0-card

              if [ -c "$rx7900xt" ] && [ -c "$radeon610m" ]; then
                export AQ_DRM_DEVICES="$(readlink -f "$radeon610m"):$(readlink -f "$rx7900xt")"
              fi
              unset rx7900xt radeon610m
            '';
          }
        ];

        # Need to pull later checkout than latest release (0.9) for MSI
        # board support. To configure Thermalright fans, need to set
        # resizable addressable RGB zones to 8
        # https://www.reddit.com/r/OpenRGB/comments/1idmmke/thermalright_fan_rgb_not_changing/
        services.hardware.openrgb.enable = true;
        powerManagement.resumeCommands = /* sh */ ''
          ${pkgs.systemd}/bin/systemctl --no-block restart openrgb-color.service
        '';
        systemd.services.openrgb-color = {
          description = "Apply motherboard lighting at boot and after resume";
          wantedBy = [ "multi-user.target" ];
          wants = [ "openrgb.service" ];
          after = [ "openrgb.service" ];
          serviceConfig = {
            Type = "oneshot";
            TimeoutStartSec = "240s";
          };
          script = /* sh */ ''
            server="${config.services.hardware.openrgb.server.host}:${toString config.services.hardware.openrgb.server.port}"
            client=(${lib.getExe config.services.hardware.openrgb.package} --client "$server")
            board="MSI MAG X670E TOMAHAWK WIFI (MS-7E12)"

            # The SDK accepts connections before device discovery finishes.
            # Bound the wait and log the last device list on failure: a
            # client that cannot reach the server falls back to standalone
            # local detection and still exits 0, so a silent spin here
            # would mask a broken server connection as success.
            attempt=0
            until "''${client[@]}" --list-devices 2>/dev/null | ${pkgs.gnugrep}/bin/grep -Fq "$board"; do
              attempt=$((attempt + 1))
              if [ "$attempt" -ge 30 ]; then
                echo "openrgb-color: '$board' not visible via $server after $attempt attempts; last device list:" >&2
                "''${client[@]}" --list-devices >&2 || true
                exit 1
              fi
              sleep 2
            done
            exec "''${client[@]}" --device "$board" --mode static --color 080808
          '';
        };
        persist.directories = [
          "/var/lib/OpenRGB"
        ];
      };
    };
}
