_:

let
  gatewayApiSrc = fetchTree {
    type = "github";
    owner = "kubernetes-sigs";
    repo = "gateway-api";
    rev = "e7677b70ae75d14a4448fba94870e7deea6cf0ad";
    narHash = "sha256-mWMvJG6esOqDBSbhExvt7L3ZTiQUOfeRBohew/m67A0=";
  };

  crdFiles = [
    "config/crd/experimental/gateway.networking.k8s.io_backendtlspolicies.yaml"
    "config/crd/experimental/gateway.networking.k8s.io_gatewayclasses.yaml"
    "config/crd/experimental/gateway.networking.k8s.io_gateways.yaml"
    "config/crd/experimental/gateway.networking.k8s.io_grpcroutes.yaml"
    "config/crd/experimental/gateway.networking.k8s.io_httproutes.yaml"
    "config/crd/experimental/gateway.networking.k8s.io_referencegrants.yaml"
    "config/crd/experimental/gateway.networking.k8s.io_tcproutes.yaml"
    "config/crd/experimental/gateway.networking.k8s.io_tlsroutes.yaml"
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
        nixidy.applicationImports = [ ../../generated/gateway-api.nix ];

        applications.gateway-api = {
          namespace = "kube-system";
          yamls = map (file: builtins.readFile "${gatewayApiSrc}/${file}") crdFiles;
        };
      };
    };
}
