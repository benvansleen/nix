{ self, lib, ... }:

let
  registry = import ./_registry.nix { inherit self lib; };
in
{
  # Share the registry with the deployment planner without exporting host configs.
  _module.args.k3sRegistry = registry;
  flake.runtimeClosure = registry.runtimeClosure;

  perSystem = { pkgs, ... }: {
    checks = {
      deployment-registry =
        assert import ./tests/_registry-test.nix { inherit lib; };
        pkgs.runCommand "deployment-registry" { } "touch $out";
      deployment-image = import ./tests/_image-test.nix { inherit pkgs; };
      deployment-runtime = import ./tests/_runtime-test.nix { inherit pkgs; };
    };
  };

  flake.modules.kubernetes.workloads.options.workloadControllers = lib.mkOption {
    default = { };
    type =
      with lib.types;
      attrsOf (submodule {
        options = {
          containers = lib.mkOption { type = listOf str; };
          daemon = lib.mkOption {
            type = bool;
            default = false;
          };
          required = lib.mkOption {
            type = bool;
            default = false;
          };
          verificationTimeoutSeconds = lib.mkOption {
            type = ints.positive;
            default = 300;
          };
        };
      });
  };
}
