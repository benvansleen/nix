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
    (import ../_registry.nix {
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
  registry = import ../_registry.nix {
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
  nonroot =
    (registry.mkNixContainer {
      name = "web";
      package = _: throw "rendering must not build the workload";
      runtime.account = {
        uid = 10553;
        gid = 10553;
        name = "web";
        group = "web";
        home = "/data";
      };
    }).podSpec.containers.web;
in
assert
  nonroot.securityContext == {
    runAsUser = 10553;
    runAsGroup = 10553;
    runAsNonRoot = true;
    allowPrivilegeEscalation = false;
    readOnlyRootFilesystem = true;
    capabilities.drop = [ "ALL" ];
  };
assert registry.image == "localhost/nix-workload:v3";
assert web.image == registry.image;
assert web.securityContext.runAsNonRoot;
assert !web.securityContext.allowPrivilegeEscalation;
assert web.imagePullPolicy == "Never";
assert web.command == [ "/entrypoint/run" ];
assert revision one == revision two;
assert revision one != revision { laptop = changed; };
assert revision one != revision (two // { pi = host "aarch64-linux" { name = "pi"; }; });
assert !(builtins.tryEval (revision (one // { laptop = changed; }))).success;
true
