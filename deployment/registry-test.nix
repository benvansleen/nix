{ lib }:
let
  host = arch: path: {
    config = {
      networking.hostName = path.name;
      services.k3s.enable = true;
      modules.k3s.workloads.web = {
        package.outPath = "/nix/store/${arch}-web";
        entrypoint = "/nix/store/${arch}-web/bin/web";
        entrypointDrv.outPath = path.entry or "/nix/store/${arch}-entry";
      };
    };
    pkgs.stdenv.hostPlatform.system = arch;
  };
  revision =
    nodes:
    (import ./registry.nix {
      inherit lib;
      self.nixosConfigurations = nodes;
    }).revision
      "web";
  one = {
    desktop = host "x86_64-linux" { name = "desktop"; };
  };
  two = one // {
    laptop = host "x86_64-linux" { name = "laptop"; };
  };
  changed = host "x86_64-linux" {
    name = "laptop";
    entry = "/nix/store/new-entry";
  };
in
assert revision one == revision two;
assert revision one != revision { laptop = changed; };
assert revision one != revision (two // { pi = host "aarch64-linux" { name = "pi"; }; });
assert !(builtins.tryEval (revision (one // { laptop = changed; }))).success;
true
