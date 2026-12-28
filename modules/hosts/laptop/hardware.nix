{ inputs, ... }:

{
  flake-file.inputs = {
    nixos-hardware.url = "gh:nixos/nixos-hardware";
    libfprint = {
      url = "gh:vojtapl/libfprint";
      flake = false;
    };
  };

  flake.modules.nixos.laptop-hardware =
    { pkgs, ... }:
    {
      imports = with inputs.nixos-hardware.nixosModules; [
        common-pc
        common-pc-ssd
      ];

      config = {
        # Nouveau faults in gp102_acr_wpr_patch on Linux 6.18.65.
        # All display connectors on this laptop are driven by i915.
        boot.blacklistedKernelModules = [ "nouveau" ];

        hardware.graphics = {
          enable = true;
          extraPackages = with pkgs; [
            intel-media-driver # Better for Broadwell+ (including your 8th gen)
            libva-vdpau-driver
            libvdpau-va-gl
          ];
        };
        powerManagement.powertop.enable = true;
        services = {
          upower.enable = true;

          thermald.enable = true;

          ## disable default power management in favor of `auto-cpufreq`
          power-profiles-daemon.enable = false;
          auto-cpufreq = {
            enable = true;
            settings = {
              battery = {
                governor = "powersave";
                turbo = "never";
                energy_performance_preference = "power";
                energy_perf_bias = "power";
              };
              charger = {
                governor = "performance";
                turbo = "auto";
                energy_performance_preference = "performance";
                energy_perf_bias = "performance";
              };
            };
          };
        };

        ## Fingerprint reader: Synaptics Tudor match-in-sensor (06cb:00c9).
        ## Upstream libfprint has no driver for it, so use vojtapl's
        ## `synatlsmoc` driver fork, plus the fprintd patch that persists
        ## the sensor's TLS pairing key in /var/lib/fprint/0-persistent/.
        ## Without the patch fprintd forgets the key on every restart/reboot
        ## and deletes the enrolled fingers as unknown to the device.
        ## https://github.com/vojtapl/synaTudorMiS
        nixpkgs.overlays = [
          (final: prev: {
            libfprint = prev.libfprint.overrideAttrs (_: {
              src = inputs.libfprint;
            });
            fprintd = (prev.fprintd.override { inherit (final) libfprint; }).overrideAttrs (old: {
              patches = old.patches ++ [
                (final.fetchpatch {
                  url = "https://raw.githubusercontent.com/vojtapl/synaTudorMiS/ad8c0a2a316c32a35ca9edb2bb4960bf302006d8/libfprint/fprintd-load-store-persistent-data-from-device.patch";
                  hash = "sha256-lqLtaW3j4N8mzeeLCYBDrAmWiF/r8UBe/MNGB0F7zd0=";
                })
              ];
            });
          })
        ];

        services.fprintd = {
          enable = true;
          # Opt in per-service below, rather than adding pam_fprintd to
          # every PAM service (incl. background polkit/sudo prompts).
          enablePam = false;
        };

        security.pam.services = {
          # SDDM's PAM service substacks `login`, so this also covers
          # graphical login (and tty login).
          login.fprintAuth = true;
          hyprlock = {
            fprintAuth = true;
            rules.auth.fprintd.settings.timeout = -1;
          };
          sudo.fprintAuth = true;
          polkit-1.fprintAuth = true;
        };

        # Enrolled templates and the pairing key must survive the
        # impermanent rootfs.
        persist.directories = [
          {
            directory = "/var/lib/fprint";
            user = "root";
            group = "root";
            mode = "0700";
          }
        ];
      };

    };
}
