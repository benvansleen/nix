{ node, keys }:
let
  dir = "/entrypoint/config/${node}";
  client = ''
    UserKnownHostsFile ${dir}/known_hosts
    GlobalKnownHostsFile /dev/null
    IdentitiesOnly yes
    StrictHostKeyChecking yes
    BatchMode yes
    ConnectTimeout 5
  '';
in
{
  controller = {
    known_hosts = "worker ${keys.worker}\n";
    ssh_config = client + ''
      Host worker
        User ben
        Port 2222
        HostKeyAlias worker
        IdentityFile /tmp/identity/key
        ControlMaster auto
        ControlPath /tmp/identity/control
        ControlPersist 60
        ServerAliveInterval 10
        ServerAliveCountMax 2
    '';
  };
  worker = {
    authorized_keys = "${keys.controller}\n";
    known_hosts = "builder ${keys.host}\n";
    ssh_config = client + ''
      Port 2223
      HostKeyAlias builder
      IdentityFile /tmp/identity/nix
    '';
    sshd_config = ''
      Port 2222
      HostKey /tmp/identity/key
      AuthorizedKeysFile ${dir}/authorized_keys
      AllowUsers ben
      AuthenticationMethods publickey
      PasswordAuthentication no
      KbdInteractiveAuthentication no
      DisableForwarding yes
      PermitTTY no
      PermitUserRC no
      PidFile none
      MaxSessions 64
      SetEnv PATH=/usr/bin:/bin SSL_CERT_FILE=/entrypoint/ca-bundle.crt CHOKIDAR_USEPOLLING=true CHOKIDAR_INTERVAL=500 NIX_REMOTE=unix:///tmp/identity/nix.sock "NIX_CONFIG=experimental-features = nix-command flakes" WORKSPACE_NODE=${node} PROMETHEUS_URL=http://prometheus.monitoring.svc.cluster.local:9090 OPENCODE_DEV_NAMESPACE=opencode-dev KUBERNETES_SERVICE_HOST=10.43.0.1 KUBERNETES_SERVICE_PORT=443 KUBECONFIG=/dev/null
    '';
  };
}
