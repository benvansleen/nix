{ self, ... }:
{
  flake.modules.nixos.laptop = {
    imports = with self.modules.nixos; [
      base-host
      laptop-configuration
      laptop-disk
      laptop-hardware

      self.modules.nixos."borgbackup/client"
      btrfs
      clonix
      containers
      displayManager
      kata
      self.modules.nixos."k3s/agent"
      firefox
      secureboot
      zsa
    ];

    config.modules.k3s.opencode.enable = true;
    config.machine = {
      name = "laptop";
      desktop = true;
      powerful = false;
      allowUnfree = false;
    };
  };
}
