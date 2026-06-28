_:

let
  gatewayApiSrc = fetchTree {
    type = "github";
    owner = "kubernetes-sigs";
    repo = "gateway-api";
    rev = "40be951cebe5cb3f0365fe6951403de4ff8b9f33";
    narHash = "sha256-97pdd6dDZw2/9WmhCcanD+t2r8JTKcfIDmS6H0EjynI=";
  };

  crdFiles = [
    "config/crd/standard/gateway.networking.k8s.io_gatewayclasses.yaml"
    "config/crd/standard/gateway.networking.k8s.io_gateways.yaml"
    "config/crd/standard/gateway.networking.k8s.io_grpcroutes.yaml"
    "config/crd/standard/gateway.networking.k8s.io_httproutes.yaml"
    "config/crd/standard/gateway.networking.k8s.io_referencegrants.yaml"
  ];
in
{
  flake.modules.kubernetes.gateway-api =
    { config, lib, ... }:
    {
      options.modules.gateway-api = with lib; {
        enable = mkEnableOption "Gateway API CRDs";
      };

      config = lib.mkIf config.modules.gateway-api.enable {
        applications.gateway-api = {
          namespace = "kube-system";
          yamls = map (file: builtins.readFile "${gatewayApiSrc}/${file}") crdFiles;
        };
      };
    };
}
