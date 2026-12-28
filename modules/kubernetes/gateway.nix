{ self, ... }:

{
  flake.modules.kubernetes.gateway =
    {
      config,
      lib,
      charts,
      pkgs,
      ...
    }:
    {
      options.modules.gateway = with lib; {
        enable = mkEnableOption "k3s HTTPS gateway";
      };

      config =
        let
          cfg = config.modules.gateway;
          gatewayApi = self.lib.gatewayApiSource pkgs charts.traefik.traefik;
          # Follow upstream's experimental bundle, including the safe-upgrade policy.
          bundle = pkgs.runCommand "gateway-api-experimental.yaml" { } ''
            ${pkgs.kubectl}/bin/kubectl kustomize ${gatewayApi}/config/crd/experimental > "$out"
          '';
          domain = "vansleen.dev";
          secretName = "gateway-vansleen-dev-tls";
        in
        lib.mkIf cfg.enable {
          nixidy.applicationImports = [
            ./_generated/gateway-api.nix
            ./_generated/traefik.nix
          ]
          ++ lib.optionals config.modules.cert-manager.enable [ ./_generated/cert-manager.nix ];

          applications.gateway = {
            namespace = "gateway";
            createNamespace = true;
            yamls = [ (builtins.readFile bundle) ];

            helm.releases.traefik = {
              chart = charts.traefik.traefik;
              values = (self.lib.performanceFavoredPodSpec { "app.kubernetes.io/name" = "traefik"; }) // {
                providers = {
                  kubernetesCRD.enabled = true;
                  kubernetesIngress.enabled = false;
                  kubernetesGateway.enabled = true;
                };

                gatewayClass = {
                  enabled = true;
                  name = "traefik";
                };

                gateway = {
                  enabled = true;
                  name = "public";
                  listeners = {
                    websecure = {
                      port = 8443;
                      hostname = "*.${domain}";
                      protocol = "HTTPS";
                      namespacePolicy.from = "All";
                      certificateRefs = [
                        { name = secretName; }
                      ];
                    };
                    # *.${domain} does not match two-level names like
                    # desktop.opencode.${domain}.
                    websecure-opencode = {
                      port = 8443;
                      hostname = "*.opencode.${domain}";
                      protocol = "HTTPS";
                      namespacePolicy.from = "All";
                      certificateRefs = [
                        { name = secretName; }
                      ];
                    };
                  };
                };

                service = {
                  spec = {
                    type = "LoadBalancer";
                    loadBalancerClass = "tailscale";
                  };

                  annotations."tailscale.com/hostname" = "gateway";
                };

                metrics.prometheus = {
                  addEntryPointsLabels = true;
                  addRoutersLabels = true;
                  addServicesLabels = true;
                  service.enabled = true;
                };

                ports.web.expose.default = false;
              };
            };

            resources = {
              certificates.gateway-vansleen-dev.spec = lib.mkIf config.modules.cert-manager.enable {
                inherit secretName;
                dnsNames = [
                  "*.${domain}"
                  "*.opencode.${domain}"
                ];
                issuerRef = {
                  name = "letsencrypt-cloudflare";
                  kind = "ClusterIssuer";
                };
              };
              ingressRoutes.traefik-dashboard.spec = {
                entryPoints = [ "websecure" ];
                routes = [
                  {
                    match = "Host(`traefik.${domain}`)";
                    services = [
                      {
                        name = "api@internal";
                        kind = "TraefikService";
                      }
                    ];
                  }
                ];
                tls.secretName = secretName;
              };
            };
          };
        };
    };
}
