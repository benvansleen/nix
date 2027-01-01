{ lib, self, ... }:

{
  flake.modules.nixos.k3s-opencode =
    { config, pkgs, ... }:
    {
      config = lib.mkIf (config.services.k3s.enable && config.modules.k3s.opencode.enable) {
        systemd.sockets.opencode-diagnostics = {
          wantedBy = [ "sockets.target" ];
          socketConfig = {
            ListenStream = "/run/opencode-diagnostics/snapshot";
            Accept = true;
            MaxConnections = 2;
            SocketUser = self.constants.users.ben.name;
            SocketGroup = "kata-nix";
            SocketMode = "0660";
            RemoveOnStop = true;
          };
        };
        systemd.services."opencode-diagnostics@" = {
          description = "Read-only OpenCode host snapshot";
          path = [ config.systemd.package ];
          serviceConfig = {
            ExecStart = "${pkgs.python3}/bin/python3 -I ${./scripts/host_diagnostics.py}";
            StandardInput = "null";
            StandardOutput = "socket";
            StandardError = "journal";
            RuntimeMaxSec = 15;
            DynamicUser = true;
            User = "opencode-report";
            SupplementaryGroups = [ "systemd-journal" ];
            CapabilityBoundingSet = "";
            NoNewPrivileges = true;
            PrivateNetwork = true;
            PrivateTmp = true;
            PrivateDevices = true;
            ProtectHome = true;
            ProtectSystem = "strict";
            ProtectKernelTunables = true;
            ProtectKernelModules = true;
            ProtectControlGroups = true;
            RestrictAddressFamilies = [ "AF_UNIX" ];
          };
        };
      };
    };
}
