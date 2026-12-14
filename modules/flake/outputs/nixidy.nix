{ inputs, self, ... }:

{
  flake-file.inputs = {
    nixidy = {
      url = "github:arnarg/nixidy";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nixhelm = {
      url = "github:farcaller/nixhelm";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  perSystem =
    {
      inputs',
      pkgs,
      lib,
      system,
      ...
    }:
    {
      packages.nixidy = inputs'.nixidy.packages.default;

      legacyPackages = {
        nixidyEnvs.${system} = inputs.nixidy.lib.mkEnvs {
          inherit pkgs;
          charts = inputs.nixhelm.chartsDerivations.${system};
          envs = {
            k3s.modules = [ self.modules.kubernetes.k3s ];
          };
        };
      };

      apps = {
        generate =
          let
            dir = "modules/kubernetes/_generated";
            generators = {
              tailscale-operator = inputs'.nixidy.packages.generators.fromChartCRD {
                name = "tailscale";
                chart = inputs.nixhelm.chartsDerivations.${system}.tailscale.tailscale-operator;
              };
              cert-manager = inputs'.nixidy.packages.generators.fromChartCRD {
                name = "cert-manager";
                chart = inputs.nixhelm.chartsDerivations.${system}.jetstack.cert-manager;
                values.crds.enabled = true;
                kindFilter = [
                  "Certificate"
                  "ClusterIssuer"
                  "Issuer"
                ];
              };
              gateway-api = inputs'.nixidy.packages.generators.fromCRD {
                name = "gateway-api";
                src = self.lib.gatewayApiSource pkgs inputs.nixhelm.chartsDerivations.${system}.traefik.traefik;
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
              };
              traefik = inputs'.nixidy.packages.generators.fromChartCRD {
                name = "traefik";
                chart = inputs.nixhelm.chartsDerivations.${system}.traefik.traefik;
              };
            };
          in
          {
            type = "app";
            program =
              (pkgs.writeShellScript "generate-crds" /* sh */ ''
                set -eo pipefail

                mkdir -p ${dir}
                ${lib.concatStringsSep "\n" (
                  lib.mapAttrsToList (name: generator: /* sh */ ''
                    cat ${generator} > ${dir}/${name}.nix
                  '') generators
                )}
              '').outPath;
          };
      };
    };
}
