{ self, ... }:

{
  flake.modules.kubernetes.k3s =
    { lib, ... }:
    {
      imports = with self.modules.kubernetes; [
        cert-manager
        descheduler
        gateway
        longhorn
        monitoring
        nginx
        pihole
        searx
        tailscale-operator
      ];

      nixidy = {
        target = {
          rootPath = "./manifests/k3s";
          repository = "";
          branch = "";
        };
        defaults.helm.transformer = map (
          lib.kube.removeLabels [
            "app.kubernetes.io/version"
            "helm.sh/chart"
          ]
        );
      };

      modules = {
        cert-manager.enable = true;
        descheduler.enable = true;
        gateway.enable = true;
        longhorn.enable = true;
        monitoring.enable = true;
        monitoring.grafana.dashboards = {
          node-exporter-full = {
            id = 1860;
            revision = 46;
            hash = "sha256-5Y3cXcU11MkB+U2pZIvD49Wue2946Y4YW86LKJlhzqM=";
          };
          traefik = {
            id = 17347;
            revision = 9;
            hash = "sha256-75wQgoN+rIQO4LENbAxTWDHSgKpGsNaaUAPgATekFyc=";
          };
          unbound = {
            id = 9604;
            revision = 2;
            hash = "sha256-rDwPBgOPBpjVwWLm0S0+T7wpAvm1Y8KSr6EQAaWafnw=";
          };
        };
        nginx.enable = false;
        pihole.enable = true;
        searx.enable = true;
        tailscale-operator.enable = true;
      };
    };

  flake.lib =
    let
      quickNodeFailureTolerations = [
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

      spreadAcrossNodes = labels: [
        {
          maxSkew = 1;
          topologyKey = "kubernetes.io/hostname";
          whenUnsatisfiable = "ScheduleAnyway";
          labelSelector.matchLabels = labels;
        }
      ];

      preferPerformanceNodes = {
        nodeAffinity.preferredDuringSchedulingIgnoredDuringExecution = [
          {
            weight = 100;
            preference.matchExpressions = [
              {
                key = "node.vansleen.dev/tier";
                operator = "In";
                values = [ "performance" ];
              }
            ];
          }
        ];
      };

    in
    {
      performanceFavoredPodSpec = labels: {
        affinity = preferPerformanceNodes;
        tolerations = quickNodeFailureTolerations;
        topologySpreadConstraints = spreadAcrossNodes labels;
      };
    };
}
