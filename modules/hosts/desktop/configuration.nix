{ self, ... }:

{
  flake.modules.nixos.desktop-configuration =
    { config, lib, ... }:
    let
      if-using-sops = lib.mkIf (builtins.hasAttr "sops" config);
    in
    {
      modules = {
        clonix = {
          enable = lib.mkForce false; # TODO: temporarily disable while restoring data post-repartition
          deployments = [
            rec {
              deploymentName = "backup-${config.machine.name}";
              local = {
                dir = "/persist";
                exclude = [
                  "/tmp"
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
        tailscale = {
          authKeyFile = if-using-sops config.sops.secrets.tailscale_authkey.path;
          tailscale-up-extra-args = [
            "--ssh"
            "--accept-routes"
            "--exit-node=auto:any"
          ];
        };
        k3s.nodeLabels = [
          "node.vansleen.dev/tier=performance"
        ];
      };
      persist.enable = true;

      nix = {
        gc.automatic = lib.mkForce false;
        settings = {
          # Share the 24 hardware threads across concurrent builds.
          cores = 6;
          max-jobs = 4;
          max-substitution-jobs = 24;
        };
      };

      networking = {
        nftables.enable = true;
        networkmanager = {
          enable = true;
        };
      };

      ## Without this, rebuilding os hangs
      systemd = {
        services.NetworkManager-wait-online.enable = false;
        network.wait-online.enable = false;
      };

      services = {
        openssh = {
          enable = true;
          settings = {
            PasswordAuthentication = false;
            KbdInteractiveAuthentication = false;
          };
        };
        scx-loader = {
          enable = true;
          config = {
            default_sched = "scx_lavd";
            scheds.scx_lavd.auto_mode = [
              "--autopilot"
              "--pinned-slice-us"
              "500"
            ];
          };
        };
        irqbalance.enable = true;
      };
      # Active AMD P-State uses EPP for dynamic scaling, including boost.
      powerManagement.cpuFreqGovernor = "powersave";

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
}
