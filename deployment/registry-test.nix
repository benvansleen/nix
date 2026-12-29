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
  registry = import ./registry.nix {
    inherit lib;
    self.nixosConfigurations = two // {
      pi = host "aarch64-linux" { name = "pi"; };
    };
  };
  web =
    (registry.mkNixContainer {
      name = "web";
      package = _: throw "rendering must not build the workload";
    }).podSpec.containers.web;
in
assert registry.image == "localhost/nix-workload:v2";
assert web.image == registry.image;
assert web.imagePullPolicy == "Never";
assert web.command == [ "/entrypoint/run" ];
assert revision one == revision two;
assert revision one != revision { laptop = changed; };
assert revision one != revision (two // { pi = host "aarch64-linux" { name = "pi"; }; });
assert !(builtins.tryEval (revision (one // { laptop = changed; }))).success;
true
