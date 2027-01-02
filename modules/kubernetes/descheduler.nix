{ self, ... }:
let
  reaper = self.lib.mkNixContainer {
    name = "stuck-pod-reaper";
    package =
      pkgs:
      pkgs.writeShellApplication {
        name = "stuck-pod-reaper";
        runtimeInputs = [
          pkgs.kubectl
          pkgs.coreutils
        ];
        text = stuckPodReaperScript;
      };
  };
  stuckPodReaperScript = /* bash */ ''
    # Must exceed the longest termination grace period in the cluster
    # (tailscale proxy pods: 30s, set by the operator; traefik: 15s, see
    # gateway.nix) so a pod draining on a live-but-not-ready node
    # finishes instead of being force-deleted mid-drain at grace 0.
    min_age_seconds="''${MIN_AGE_SECONDS:-45}"
    # kubectl's --request-timeout interferes with in-cluster config discovery.
    kube() {
      timeout 15s kubectl "$@"
    }
    scan() {
      # $node belongs to kubectl's Go template.
      # shellcheck disable=SC2016
      kube get nodes \
        -o go-template='{{range .items}}{{$node := .metadata.name}}{{range .status.conditions}}{{if and (eq .type "Ready") (ne .status "True")}}{{$node}}{{"\n"}}{{end}}{{end}}{{end}}' |
        while read -r node; do
          kube get pods -A --field-selector="spec.nodeName=$node" \
            -o go-template='{{range .items}}{{if .metadata.deletionTimestamp}}{{.metadata.namespace}} {{.metadata.name}} {{.metadata.deletionTimestamp}}{{"\n"}}{{end}}{{end}}' |
            while read -r namespace pod timestamp; do
              deleted=$(date -u -d "$timestamp" +%s) || continue
              (( EPOCHSECONDS - deleted >= min_age_seconds )) || continue
              # Never interpret a failed API request as proof that a node is down.
              ready=$(kube get node "$node" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}') || continue
              [[ "$ready" == False || "$ready" == Unknown ]] || continue
              kube delete pod -n "$namespace" "$pod" \
                --grace-period=0 --force --wait=false --dry-run="''${DRY_RUN:-none}"
            done
        done
    }

    trap 'exit 0' TERM INT
    while true; do
      scan || echo "Reaper scan failed; retrying in 20 seconds" >&2
      sleep 20 &
      wait "$!"
    done
  '';
in
{
  flake.modules.nixos."k3s/server".imports = [ reaper.nixosModule ];
  flake.modules.kubernetes.descheduler =
    {
      lib,
      config,
      charts,
      ...
    }:
    {
      options.modules.descheduler = with lib; {
        enable = mkEnableOption "descheduler";
      };

      config =
        let
          cfg = config.modules.descheduler;
          namespace = "descheduler";
        in
        lib.mkIf cfg.enable {
          workloadControllers."${namespace}/stuck-pod-reaper".containers = [ reaper.name ];
          applications.descheduler = {
            inherit namespace;
            createNamespace = true;

            helm.releases.descheduler = {
              chart = charts.kubernetes-sigs.descheduler;
              values = {
                kind = "Deployment";
                deschedulingInterval = "5m";
                priorityClassName = "";
                deschedulerPolicy.profiles = [
                  {
                    name = "default";
                    pluginConfig = [
                      {
                        name = "DefaultEvictor";
                        args = {
                          evictSystemCriticalPods = false;
                          podProtections.defaultDisabled = [ "PodsWithLocalStorage" ];
                        };
                      }
                      {
                        name = "RemovePodsViolatingNodeAffinity";
                        args.nodeAffinityType = [ "preferredDuringSchedulingIgnoredDuringExecution" ];
                      }
                      { name = "RemovePodsViolatingTopologySpreadConstraint"; }
                    ];
                    plugins = {
                      balance.enabled = [ "RemovePodsViolatingTopologySpreadConstraint" ];
                      deschedule.enabled = [ "RemovePodsViolatingNodeAffinity" ];
                    };
                  }
                ];
                resources = {
                  requests = {
                    cpu = "50m";
                    memory = "64Mi";
                  };
                  limits = {
                    cpu = "200m";
                    memory = "128Mi";
                  };
                };
              };
            };

            resources = {
              serviceAccounts.stuck-pod-reaper = { };

              clusterRoles.stuck-pod-reaper.rules = [
                {
                  apiGroups = [ "" ];
                  resources = [ "pods" ];
                  verbs = [
                    "get"
                    "list"
                    "delete"
                  ];
                }
                {
                  apiGroups = [ "" ];
                  resources = [ "nodes" ];
                  verbs = [
                    "get"
                    "list"
                  ];
                }
              ];

              clusterRoleBindings.stuck-pod-reaper = {
                roleRef = {
                  apiGroup = "rbac.authorization.k8s.io";
                  kind = "ClusterRole";
                  name = "stuck-pod-reaper";
                };
                subjects = [
                  {
                    kind = "ServiceAccount";
                    name = "stuck-pod-reaper";
                    inherit namespace;
                  }
                ];
              };

              deployments.stuck-pod-reaper.spec = {
                replicas = 1;
                strategy.type = "Recreate";
                selector.matchLabels.app = "stuck-pod-reaper";
                template = {
                  metadata.labels.app = "stuck-pod-reaper";
                  spec = lib.mkMerge [
                    reaper.podSpec
                    {
                      serviceAccountName = "stuck-pod-reaper";
                      volumes.tmp.emptyDir = { };
                      containers.stuck-pod-reaper = {
                        volumeMounts."/tmp".name = "tmp";
                        env.HOME.value = "/tmp";
                        env.MIN_AGE_SECONDS.value = "45";
                        resources = {
                          requests = {
                            cpu = "10m";
                            memory = "32Mi";
                          };
                          limits = {
                            cpu = "100m";
                            memory = "128Mi";
                          };
                        };
                      };
                    }
                  ];
                };
              };
            };
          };
        };
    };

}
