{ self, ... }:

let
  namespace = "monitoring";
  prometheus = self.lib.mkNixContainer {
    name = "prometheus";
    package = pkgs: pkgs.prometheus;
    executable = "prometheus";
  };
  grafana = self.lib.mkNixContainer {
    name = "grafana";
    package =
      pkgs:
      let
        plugins = pkgs.linkFarm "grafana-plugins" {
          prometheus = pkgs.grafanaPlugins.prometheus;
        };
      in
      pkgs.writeShellApplication {
        name = "grafana-server";
        text = ''
          export SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
          export GF_PATHS_PLUGINS=${plugins}
          exec ${pkgs.grafana}/bin/grafana server \
            --homepath=${pkgs.grafana}/share/grafana \
            --config=/etc/grafana/grafana.ini
        '';
      };
  };
  prometheusLabels = {
    app = "prometheus";
  };
  grafanaLabels = {
    app = "grafana";
  };
in
{
  flake.modules.nixos.k3s.imports = [
    prometheus.nixosModule
    grafana.nixosModule
  ];

  flake.modules.kubernetes.monitoring =
    {
      config,
      lib,
      ...
    }:
    {
      options.modules.monitoring = with lib; {
        enable = mkEnableOption "Grafana and Prometheus";
        grafana.dashboards = mkOption {
          type = types.attrsOf (
            types.submodule {
              options = {
                id = mkOption { type = types.ints.positive; };
                revision = mkOption { type = types.ints.positive; };
                hash = mkOption { type = types.str; };
              };
            }
          );
          default = { };
          description = "Pinned Grafana.com dashboards using the Prometheus datasource.";
        };
        nodeExporterPort = mkOption {
          type = types.port;
          default = 9002;
          description = "Port used by host-level Prometheus node exporters.";
        };
      };

      config =
        let
          cfg = config.modules.monitoring;
          dashboardFiles = lib.mapAttrs' (
            name: dashboard:
            let
              source = builtins.fetchurl {
                url = "https://grafana.com/api/dashboards/${toString dashboard.id}/revisions/${toString dashboard.revision}/download";
                sha256 = dashboard.hash;
              };
              json = builtins.fromJSON (builtins.readFile source);
              # kubectl apply stores an escaped copy in a 256 KiB annotation.
              # Drop editor-only metadata, including queries inside collapsed rows.
              compactPanel =
                panel:
                panel
                // lib.optionalAttrs (panel ? targets) {
                  targets = map (target: removeAttrs target [ "editorMode" ]) panel.targets;
                }
                // lib.optionalAttrs (panel ? panels) {
                  panels = map compactPanel panel.panels;
                };
              compact =
                removeAttrs json [
                  "__inputs"
                  "__requires"
                ]
                // {
                  panels = map compactPanel json.panels;
                };
              # File provisioning skips Grafana's interactive datasource import.
              inputs = builtins.filter (input: input.pluginId or null == "prometheus") (json.__inputs or [ ]);
              content = builtins.replaceStrings (map (input: "\${${input.name}}") inputs) (map (
                _: "Prometheus"
              ) inputs) (builtins.toJSON compact);
            in
            lib.nameValuePair "${name}.json" content
          ) cfg.grafana.dashboards;
        in
        lib.mkIf cfg.enable {
          nixidy.applicationImports = lib.mkIf config.modules.gateway.enable [ ./_generated/traefik.nix ];

          workloadControllers = {
            "${namespace}/grafana".containers = [ grafana.name ];
            "${namespace}/prometheus".containers = [ prometheus.name ];
          };
          applications.monitoring = {
            inherit namespace;
            createNamespace = true;

            resources = {
              serviceAccounts.prometheus = { };

              clusterRoles.prometheus.rules = [
                {
                  apiGroups = [ "" ];
                  resources = [ "nodes" ];
                  verbs = [
                    "get"
                    "list"
                    "watch"
                  ];
                }
              ];

              clusterRoleBindings.prometheus = {
                roleRef = {
                  apiGroup = "rbac.authorization.k8s.io";
                  kind = "ClusterRole";
                  name = "prometheus";
                };
                subjects = [
                  {
                    kind = "ServiceAccount";
                    name = "prometheus";
                    inherit namespace;
                  }
                ];
              };

              configMaps = {
                prometheus.data."prometheus.yml" = /* yaml */ ''
                  global:
                    scrape_interval: 15s

                  scrape_configs:
                    - job_name: prometheus
                      static_configs:
                        - targets:
                            - localhost:9090

                    - job_name: node-exporter
                      kubernetes_sd_configs:
                        - role: node
                      relabel_configs:
                        - source_labels: [__meta_kubernetes_node_address_InternalIP]
                          regex: (.+)
                          target_label: __address__
                          replacement: $1:${toString cfg.nodeExporterPort}
                        - source_labels: [__meta_kubernetes_node_name]
                          target_label: instance
                        - action: labelmap
                          regex: __meta_kubernetes_node_label_(.+)

                    - job_name: traefik
                      static_configs:
                        - targets:
                            - traefik-metrics.gateway.svc.cluster.local:9100

                    - job_name: unbound
                      static_configs:
                        - targets:
                            - pihole-unbound-metrics.dns.svc.cluster.local:9167
                '';
                grafana-dashboard-provider.data."dashboards.yml" = /* yaml */ ''
                  apiVersion: 1
                  providers:
                    - name: public
                      type: file
                      updateIntervalSeconds: 30
                      options:
                        path: /etc/grafana/dashboards
                '';
                grafana-datasources.data."datasources.yml" = /* yaml */ ''
                  apiVersion: 1

                  datasources:
                    - name: Prometheus
                      uid: Prometheus
                      type: prometheus
                      access: proxy
                      url: http://prometheus:9090
                      isDefault: true
                '';
                grafana-config = {
                  metadata.name = "grafana-config";
                  data."grafana.ini" = /* ini */ ''
                    [auth]
                    disable_login_form = true
                    disable_signout_menu = true

                    [auth.anonymous]
                    enabled = true
                    org_role = Admin
                  '';
                };
              }
              // lib.mapAttrs' (
                name: _:
                lib.nameValuePair "grafana-dashboard-${name}" {
                  data."${name}.json" = dashboardFiles."${name}.json";
                }
              ) cfg.grafana.dashboards;

              deployments.prometheus.spec = {
                replicas = 1;
                strategy.type = "Recreate";
                selector.matchLabels = prometheusLabels;
                template = {
                  metadata.labels = prometheusLabels;
                  spec = lib.mkMerge [
                    prometheus.podSpec
                    {
                      serviceAccountName = "prometheus";
                      securityContext = {
                        fsGroup = 65534;
                        fsGroupChangePolicy = "OnRootMismatch";
                      };
                      containers.prometheus = {
                        resources.requests = {
                          cpu = "100m";
                          memory = "256Mi";
                        };
                        securityContext = {
                          runAsUser = 65534;
                          runAsGroup = 65534;
                        };
                        readinessProbe.httpGet = {
                          path = "/-/ready";
                          port = "http";
                        };
                        args = [
                          "--config.file=/etc/prometheus/prometheus.yml"
                          "--storage.tsdb.path=/prometheus"
                          "--storage.tsdb.retention.time=48h"
                          "--storage.tsdb.retention.size=3GB"
                          "--web.enable-lifecycle"
                        ];
                        ports.http.containerPort = 9090;
                        volumeMounts = {
                          "/etc/prometheus/prometheus.yml" = {
                            name = "config";
                            subPath = "prometheus.yml";
                          };
                          "/prometheus".name = "data";
                        };
                      };
                      volumes = {
                        config.configMap.name = "prometheus";
                        data.emptyDir.sizeLimit = "5Gi";
                      };
                    }
                  ];
                };
              };

              deployments.grafana.spec = {
                replicas = 1;
                strategy.type = "Recreate";
                selector.matchLabels = grafanaLabels;
                template = {
                  metadata.labels = grafanaLabels;
                  spec = lib.mkMerge [
                    (self.lib.performanceFavoredPodSpec grafanaLabels)
                    grafana.podSpec
                    {
                      automountServiceAccountToken = false;
                      securityContext = {
                        fsGroup = 472;
                        fsGroupChangePolicy = "OnRootMismatch";
                      };
                      containers.grafana = {
                        resources.requests = {
                          cpu = "50m";
                          memory = "256Mi";
                        };
                        securityContext = {
                          runAsUser = 472;
                          runAsGroup = 472;
                        };
                        env = {
                          HOME.value = "/var/lib/grafana";
                          GF_PATHS_DATA.value = "/var/lib/grafana";
                          GF_PATHS_LOGS.value = "/var/lib/grafana/logs";
                          GF_PLUGINS_PREINSTALL_DISABLED.value = "true";
                          GF_PLUGIN_CANVAS_AS_EXTERNAL.value = "false";
                          GF_PATHS_PROVISIONING.value = "/etc/grafana/provisioning";
                        };
                        readinessProbe.httpGet = {
                          path = "/api/health";
                          port = "http";
                        };
                        ports.http.containerPort = 3000;
                        volumeMounts = {
                          "/etc/grafana/provisioning/datasources".name = "datasources";
                          "/etc/grafana/provisioning/dashboards".name = "dashboard-provider";
                          "/etc/grafana/provisioning/plugins".name = "plugin-config";
                          "/etc/grafana/provisioning/alerting".name = "alerting-config";
                          "/etc/grafana/dashboards".name = "dashboards";
                          "/etc/grafana/grafana.ini" = {
                            name = "grafana-config";
                            subPath = "grafana.ini";
                          };
                          "/var/lib/grafana".name = "data";
                          "/tmp".name = "tmp";
                        };
                      };
                      volumes = {
                        datasources.configMap.name = "grafana-datasources";
                        dashboard-provider.configMap.name = "grafana-dashboard-provider";
                        plugin-config.emptyDir = { };
                        alerting-config.emptyDir = { };
                        dashboards.projected.sources = lib.mapAttrsToList (name: _: {
                          configMap.name = "grafana-dashboard-${name}";
                        }) cfg.grafana.dashboards;
                        grafana-config.configMap.name = "grafana-config";
                        data.emptyDir = { };
                        tmp.emptyDir = { };
                      };
                    }
                  ];
                };
              };

              # Keep the previous claim bound through the migration window.
              persistentVolumeClaims = {
                prometheus-data-longhorn = {
                  metadata.name = "prometheus-data-longhorn";
                  spec = {
                    accessModes = [ "ReadWriteOnce" ];
                    storageClassName = "longhorn";
                    resources.requests.storage = "10Gi";
                  };
                };
              };

              services.prometheus.spec = {
                selector = prometheusLabels;
                ports.http = {
                  port = 9090;
                  targetPort = "http";
                };
              };

              services.grafana.spec = {
                selector = grafanaLabels;
                ports.http = {
                  port = 3000;
                  targetPort = "http";
                };
              };

              httpRoutes.prometheus.spec = lib.mkIf config.modules.gateway.enable {
                parentRefs = [
                  {
                    name = "public";
                    namespace = "gateway";
                    sectionName = "websecure";
                  }
                ];
                hostnames = [
                  "prometheus.vansleen.dev"
                ];
                rules = [
                  {
                    backendRefs = [
                      {
                        name = "prometheus";
                        port = 9090;
                      }
                    ];
                  }
                ];
              };

              httpRoutes.grafana.spec = lib.mkIf config.modules.gateway.enable {
                parentRefs = [
                  {
                    name = "public";
                    namespace = "gateway";
                    sectionName = "websecure";
                  }
                ];
                hostnames = [
                  "grafana.vansleen.dev"
                ];
                rules = [
                  {
                    backendRefs = [
                      {
                        name = "grafana";
                        port = 3000;
                      }
                    ];
                  }
                ];
              };
            };
          };
        };
    };
}
