{
  pkgs,
  persist,
  prefix,
  keys,
  ...
}:

let
  base = "/var/lib/opencode/direct";
  user = "kata-nix";
  # sshd invokes the account shell with -c. Never evaluate those arguments.
  # Keep the account restricted even outside this socket-activated listener.
  shell = pkgs.writeShellScriptBin "kata-nix-only" /* sh */ ''
    set -euo pipefail
    if [[ $# == 2 && $1 == -c && $2 == host-diagnostics ]]; then
      exec ${pkgs.socat}/bin/socat -T 16 -u UNIX-CONNECT:/run/opencode-diagnostics/snapshot STDOUT
    fi
    export NIX_REMOTE=daemon
    ${pkgs.nix}/bin/nix store info --extra-experimental-features nix-command --json |
      ${pkgs.jq}/bin/jq -se 'length == 1 and .[0].trusted == false' >/dev/null
    exec ${pkgs.nix}/bin/nix-daemon --stdio
  '';
  config = pkgs.writeText "kata-nix-sshd" ''
    HostKey ${base}/host/key
    AuthorizedKeysFile /etc/kata-nix/authorized_keys
    AllowUsers ${user}
    AuthenticationMethods publickey
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    DisableForwarding yes
    PermitTTY no
    PermitUserRC no
    LoginGraceTime 10
  '';
in
{
  users.groups.${user} = { };
  users.users.${user} = {
    isSystemUser = true;
    group = user;
    shell = shell // {
      shellPath = "/bin/kata-nix-only";
    };
  };
  sops.secrets."${prefix}host_key" = {
    owner = user;
    mode = "0600";
    path = "${base}/host/key";
  };
  environment.etc."kata-nix/authorized_keys" = {
    text = "${keys.workerNix}\n";
    mode = "0444";
  };
  systemd = {
    tmpfiles.rules = [
      # Older installations left the persistent parent owned by ben.
      # tmpfiles refuses to traverse it to reach root-owned children.
      "d /var/lib/opencode 0755 root root -"
      "d ${base} 0711 root root -"
      "d ${base}/home 0700 ben users -"
      "d ${base}/host 0755 root root -"
    ];
    sockets.kata-nix = {
      wantedBy = [ "sockets.target" ];
      socketConfig = {
        ListenStream = "0.0.0.0:2223";
        Accept = true;
        MaxConnections = 32;
        IPAddressDeny = "any";
        IPAddressAllow = "10.42.0.0/16";
      };
    };
    services."kata-nix@" = {
      # Accept=yes creates a disposable service for each SSH connection.
      # Keep failures in the journal without retaining disconnected clients
      # as failed units across subsequent NixOS activations.
      unitConfig.CollectMode = "inactive-or-failed";
      serviceConfig = {
        User = user;
        Group = user;
        StandardInput = "socket";
        StandardOutput = "socket";
        StandardError = "journal";
        ExecStart = "${pkgs.openssh}/bin/sshd -i -e -f ${config}";
        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
        # systemd accepts TCP on our behalf. The command only needs local
        # sockets for the Nix daemon and the diagnostics snapshot.
        RestrictAddressFamilies = [ "AF_UNIX" ];
        RestrictNamespaces = true;
        RestrictSUIDSGID = true;
        PrivateDevices = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        ProtectProc = "invisible";
        ProtectSystem = "strict";
        ProtectHome = true;
        # The host key can be a symlink into the sops-nix secrets tree.
        InaccessiblePaths = [ "-${base}/home" ] ++ pkgs.lib.optional persist.enable "-${persist.root}";
        PrivateTmp = true;
      };
    };
  };
}
