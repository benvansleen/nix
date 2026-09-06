{ moduleWithSystem, ... }:

{
  flake.modules.nixos.crossplatformBuilder = moduleWithSystem (
    { system, ... }:
    _: {
      config = {
        boot.binfmt.emulatedSystems = builtins.filter (emulated: emulated != system) [
          "aarch64-linux"
          "x86_64-linux"
        ];
        nix.settings.extra-sandbox-paths = [ "/run/binfmt" ];
        systemd.services.nix-daemon = {
          after = [ "systemd-binfmt.service" ];
          requires = [ "systemd-binfmt.service" ];
        };
      };
    }
  );
}
