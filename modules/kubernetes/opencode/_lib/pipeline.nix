{
  lib,
  config,
  node,
  prefix,
}:
let
  namespace = "opencode-kata-${node}";
  keys = [
    "controller_key"
    "controller_password"
    "worker_key"
    "worker_nix_key"
  ];
  path = key: config.sops.secrets."${prefix}${key}".path;
in
{
  sops.secrets = lib.genAttrs (map (key: "${prefix}${key}") keys) (_: { });
  modules.k3s.secrets = [
    {
      inherit namespace;
      name = "kata-${node}-controller";
      dataFromSops = {
        key = path "controller_key";
        password = path "controller_password";
      };
    }
    {
      inherit namespace;
      name = "kata-${node}-worker";
      dataFromSops = {
        key = path "worker_key";
        nix = path "worker_nix_key";
      };
    }
  ];
}
