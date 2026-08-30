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
              cert-manager = inputs'.nixidy.packages.generators.fromCRD {
                name = "cert-manager";
                src = pkgs.fetchFromGitHub {
                  owner = "cert-manager";
                  repo = "cert-manager";
                  rev = "v1.20.2";
                  hash = "sha256-JbQcRPPgjlvcOxnYID3zJq5CAqigI7HbbwHm5S+9r4E";
                };
                crdFiles = [
                  "deploy/crds/cert-manager.io_certificates.yaml"
                  "deploy/crds/cert-manager.io_clusterissuers.yaml"
                  "deploy/crds/cert-manager.io_issuers.yaml"
                ];
              };
              gateway-api = inputs'.nixidy.packages.generators.fromCRD {
                name = "gateway-api";
                src = pkgs.fetchFromGitHub {
                  owner = "kubernetes-sigs";
                  repo = "gateway-api";
                  rev = "v1.5.1";
                  hash = "sha256-mWMvJG6esOqDBSbhExvt7L3ZTiQUOfeRBohew/m67A0=";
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

        update-unbound = {
          type = "app";
          program =
            (pkgs.writeShellScript "update-unbound" /* sh */ ''
              set -eo pipefail

              image_tar=${self.packages.aarch64-linux.unbound-image}
              exporter_image_tar=${self.packages.aarch64-linux.unbound-exporter-image}
              scp "$image_tar" "pi:/tmp/unbound-image.tar.gz"
              scp "$exporter_image_tar" "pi:/tmp/unbound-exporter-image.tar.gz"
              ssh root@pi "k3s ctr images import /tmp/unbound-image.tar.gz"
              ssh root@pi "k3s ctr images import /tmp/unbound-exporter-image.tar.gz"

              ssh root@pi "k3s ctr images list | grep -i unbound"
            '').outPath;
        };
      };
    };
}
