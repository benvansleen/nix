{ self, lib, ... }:

{
  flake.modules.kubernetes.k3s =
    { lib, ... }:
    {
      imports = with self.modules.kubernetes; [
        ../../deployment/workloads.nix
        cert-manager
        descheduler
        gateway
        local-storage
        longhorn
        monitoring
        nginx
        opencode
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
        opencode = {
          enable = true;
          homeDir = self.constants.users.ben.home;
        };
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
      # Traefik documents its supported Gateway API release in the packaged chart.
      # Fail on ambiguous or missing versions rather than guessing during an update.
      gatewayApiSource =
        pkgs: chart:
        let
          matches = builtins.split "gateway-api/releases/download/(v[0-9]+[.][0-9]+[.][0-9]+)/standard-install[.]yaml" (
            builtins.readFile "${chart}/README.md"
          );
          versions = lib.unique (map builtins.head (builtins.filter builtins.isList matches));
          rev = builtins.head versions;
        in
        assert lib.assertMsg (
          builtins.length versions == 1
        ) "Expected one Gateway API release in ${chart.name}/README.md";
        pkgs.fetchFromGitHub {
          owner = "kubernetes-sigs";
          repo = "gateway-api";
          inherit rev;
          # Prevent a cached fixed-output path from masking a revision change.
          name = "gateway-api-${rev}";
          hash = "sha256-gZ4vp7BgHaej34AYy70wVYA5Ha/P5/3sn2BR0Kv6LoU=";
        };

      inherit (import ../../deployment/registry.nix { inherit self lib; }) mkNixContainer;

      performanceFavoredPodSpec = labels: {
        affinity = preferPerformanceNodes;
        tolerations = quickNodeFailureTolerations;
        topologySpreadConstraints = spreadAcrossNodes labels;
      };
    };
}
