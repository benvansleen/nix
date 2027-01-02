{ inputs, ... }:
let
  namespace = "tailscale";
  secretName = "tailscale-operator-oidc";
  inherit (inputs.secrets.tailscale-operator) client_id audience;
in
{
  flake.modules.kubernetes.tailscale-operator =
    {
      config,
      lib,
      charts,
      ...
    }:
    {
      options.modules.tailscale-operator = with lib; {
        enable = mkEnableOption "tailscale-operator";
      };

      config =
        let
          cfg = config.modules.tailscale-operator;
          # Match the 30s node-failure tolerations used for other workloads
          # (see quickNodeFailureTolerations in k3s.nix). The operator sets
          # no tolerations (chart default []), so the
          # DefaultTolerationSeconds admission plugin stamps its 300s
          # default on its pods — that delay, plus the single proxy
          # StatefulSet ordinal, is what kept the gateway down for minutes
          # after a node died. Explicit 30s tolerations override it.
          quickFailureTolerations = [
            {
              key = "node.kubernetes.io/not-ready";
              operator = "Exists";
              effect = "NoExecute";
              tolerationSeconds = 30;
            }
            {
              key = "node.kubernetes.io/unreachable";
              operator = "Exists";
              effect = "NoExecute";
              tolerationSeconds = 30;
            }
          ];
        in
        lib.mkIf cfg.enable {
          nixidy.applicationImports = [ ./_generated/tailscale-operator.nix ];

          applications.tailscale-operator = {
            inherit namespace;
            createNamespace = true;

            helm.releases.tailscale-operator = {
              chart = charts.tailscale.tailscale-operator;
              values = {
                oauth = {
                  clientId = client_id;
                  inherit audience;
                };
                operatorConfig.tolerations = quickFailureTolerations;
              };
            };

            resources = {
              # The Tailnet controller reads these same identifiers from a Secret.
              secrets.${secretName} = {
                type = "Opaque";
                stringData = { inherit client_id audience; };
              };
              tailnets.default = {
                metadata.name = "default";
                spec.credentials = { inherit secretName; };
              };

              # HA ingress proxies for LoadBalancer Services that opt in via
              # the tailscale.com/proxy-group annotation (see gateway.nix).
              # 2 replicas behind one Tailscale Service: losing a node keeps
              # the surviving replica serving instead of waiting for a
              # StatefulSet ordinal on the dead node to be force-deleted.
              # The ProxyClass stamps a stable label on the proxy pods so
              # the topology spread constraint can select them.
              proxyClasses.gateway-ha.spec.statefulSet.pod = {
                labels."app.kubernetes.io/name" = "gateway-proxy";
                tolerations = quickFailureTolerations;
                topologySpreadConstraints = [
                  {
                    maxSkew = 1;
                    topologyKey = "kubernetes.io/hostname";
                    whenUnsatisfiable = "ScheduleAnyway";
                    labelSelector.matchLabels."app.kubernetes.io/name" = "gateway-proxy";
                  }
                ];
              };

              proxyGroups.gateway-ha = {
                metadata.name = "gateway-ha";
                spec = {
                  type = "ingress";
                  replicas = 2;
                  proxyClass = "gateway-ha";
                };
              };
            };
          };
        };
    };
}
