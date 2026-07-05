{
  flake.modules.nixos.crossplatformBuilder = {
    config = {
      boot.binfmt.emulatedSystems = [
        "wasm32-wasi"
        "x86_64-windows"
        "aarch64-linux"
      ];
      nix.settings.extra-sandbox-paths = [ "/run/binfmt" ];
      systemd.services.nix-daemon = {
        after = [ "systemd-binfmt.service" ];
        requires = [ "systemd-binfmt.service" ];
      };
    };
  };
}
