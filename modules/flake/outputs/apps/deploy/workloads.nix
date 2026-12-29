{ lib, ... }:

{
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
