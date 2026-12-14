{ inputs, ... }:

{
  flake-file.inputs.nixos-hardware.url = "github:nixos/nixos-hardware";

  flake.modules.nixos.pi-hardware = { pkgs, ... }: {
    imports = [
      inputs.nixos-hardware.nixosModules.raspberry-pi-4
    ];

    config = {
      nixpkgs.hostPlatform.system = "aarch64-linux";
      # don't really need pi-specific kernel modules for my usage
      boot.kernelPackages = pkgs.linuxPackages;
    };
  };
}
