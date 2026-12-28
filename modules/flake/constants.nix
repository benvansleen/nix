{ inputs, ... }:

{
  flake.constants = {
    inherit (inputs.secrets.personal-info) email tailscale-domain tailscale-dns-ip;
    backup-machine = "pi";
    backup-path = "/mnt/storage";
    privilege-escalation = "sudo";
    users = {
      # Identity of the primary user account; single source of truth for
      # the NixOS user definition and cluster workloads that run as
      # this user (e.g. the OpenCode pod's runAsUser/passwd seeding).
      ben = {
        name = "ben";
        uid = 1000;
        gid = 100;
        group = "users";
        description = "Ben Van Sleen";
        home = "/home/ben";
      };
    };
  };
}
