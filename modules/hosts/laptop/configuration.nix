{ self, ... }:

{
  flake.modules.nixos.laptop-configuration =
    {
      config,
      pkgs,
      lib,
      ...
    }:
    let
      if-using-sops = lib.mkIf (builtins.hasAttr "sops" config);
    in
    {
      config = {
        persist.root = "/persist";
        modules = {
          clonix = {
            enable = false;
            deployments = [
              rec {
                deploymentName = "backup-${config.machine.name}";
                local = {
                  dir = "/persist";
                  exclude = [
                    "/tmp"
                    # Fingerprint templates + sensor pairing key stay local.
                    "/var/lib/fprint"
                    "**/llama/models/"
                    "**/.cache/"
                    "**/.local/"
                    "**/Code/**/target/"
                  ];
                };
                targetDir = "${self.constants.backup-path}/${deploymentName}";
                remote = {
                  enable = true;
                  ipOrHostname = "pi";
                  user.name = "root";
                };
                should-propagate-file-deletion = true;
                timer = {
                  enable = true;
                  OnCalendar = "hourly";
                  Persistent = true;
                };
              }
            ];
          };
          k3s.nodeLabels = [
            "node.vansleen.dev/tier=performance"
          ];
          tailscale = {
            authKeyFile = if-using-sops config.sops.secrets.tailscale_authkey.path;
            tailscale-up-extra-args = [
              "--ssh"
              "--accept-routes"
              "--exit-node=auto:any"
            ];
          };
        };
        persist.enable = true;

        nix = {
          gc.automatic = lib.mkForce false;
          settings = {
            cores = lib.mkForce 6;
            max-jobs = "auto";
          };
        };

        networking = {
          # nftables.enable = true;
          networkmanager = {
            enable = true;
            # wifi.backend = "iwd";
          };
          # wireless.iwd.enable = true;
        };

        ## Without this, rebuilding os hangs
        systemd = {
          services.NetworkManager-wait-online.enable = false;
          network.wait-online.enable = false;
        };

        services = {
          logind.settings = {
            Login = {
              HandleLidSwitchExternalPower = lib.mkIf config.services.k3s.enable "ignore";
              ## when laptop idles, all open terminals get broadcasted a
              ## "system suspending NOW" message. This configures logind
              ## not to broadcast this message.
              WallMessage = false;
            };
          };

          openssh = {
            enable = true;
            settings = {
              PasswordAuthentication = false;
              KbdInteractiveAuthentication = false;
            };
          };

          irqbalance.enable = false;
        };

        systemd.services.scx-lavd = {
          description = "LAVD CPU scheduler";
          wantedBy = [ "multi-user.target" ];

          unitConfig.ConditionPathIsDirectory = "/sys/kernel/sched_ext";

          serviceConfig = {
            ExecStart = "${pkgs.scx.rustscheds}/bin/scx_lavd --autopilot --pinned-slice-us 500";
            Restart = "on-failure";
            RestartSec = 5;
            KillSignal = "SIGINT";
          };
        };

        # Experimental
        ## Currently get `mkcomposefs: command not found` error
        # system.etc.overlay.enable = true;

        # This value determines the NixOS release from which the default
        # settings for stateful data, like file locations and database versions
        # on your system were taken. It‘s perfectly fine and recommended to leave
        # this value at the release version of the first install of this system.
        # Before changing this value read the documentation for this option
        # (e.g. man configuration.nix or on https://nixos.org/nixos/options.html).
        system.stateVersion = "25.11"; # Did you read the comment?
      };
    };
}
