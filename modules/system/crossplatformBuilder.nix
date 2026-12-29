{ moduleWithSystem, ... }:

{
  flake.modules.nixos.crossplatformBuilder = moduleWithSystem (
    { system, ... }:
    _: {
      config = {
        boot.binfmt = {
          emulatedSystems = builtins.filter (emulated: emulated != system) [
            "aarch64-linux"
            "x86_64-linux"
          ];
          # Static emulator + fixBinary (F): kernel preloads qemu at
          # registration, so builders don't depend on the /run/binfmt
          # symlink being present/resolvable inside the Nix sandbox.
          preferStaticEmulators = true;
        };
        nix.settings.extra-sandbox-paths = [ "/run/binfmt" ];
        systemd.services.nix-daemon = {
          after = [ "systemd-binfmt.service" ];
          requires = [ "systemd-binfmt.service" ];
        };
      };
    }
  );
}
