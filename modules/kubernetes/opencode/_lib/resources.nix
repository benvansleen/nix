{
  base,
  apiAddress,
  node,
  host,
  worker,
  controller,
  lib,
}:
let
  # Reserve the original local volumes across the namespace change. Never
  # let the provisioner replace an enrolled node's history with an empty PV.
  retained = {
    desktop = "pvc-df12a97b-8df7-4da4-8a20-8a13585462e5";
    laptop = "pvc-1444c717-0bd2-431d-be0f-f33d44221232";
  };
  deployment = w: role: paths: env: port: {
    spec = {
      replicas = 1;
      strategy.type = "Recreate";
      selector.matchLabels.app = role;
      template = {
        metadata.labels.app = role;
        spec = lib.mkMerge [
          w.podSpec
          (lib.mkIf (role == "controller") {
            securityContext = {
              fsGroup = 10554;
              fsGroupChangePolicy = "OnRootMismatch";
            };
            volumes.state.persistentVolumeClaim.claimName = "controller-data";
            containers.${w.name} = {
              env.XDG_DATA_HOME.value = "/data";
              volumeMounts."/data" = {
                name = "state";
                subPath = "state";
              };
            };
          })
          {
            serviceAccountName = role;
            volumes.api.projected.sources = [
              {
                serviceAccountToken = {
                  path = "token";
                  expirationSeconds = 3600;
                };
              }
              {
                configMap = {
                  name = "kube-root-ca.crt";
                  items = [
                    {
                      key = "ca.crt";
                      path = "ca.crt";
                    }
                  ];
                };
              }
              {
                downwardAPI.items = [
                  {
                    path = "namespace";
                    fieldRef.fieldPath = "metadata.namespace";
                  }
                ];
              }
            ];
            containers.${w.name}.volumeMounts."/var/run/secrets/kubernetes.io/serviceaccount" = {
              name = "api";
              readOnly = true;
            };
          }
          {
            runtimeClassName = "kata-qemu";
            nodeSelector."kubernetes.io/hostname" = node;
            automountServiceAccountToken = false;
            enableServiceLinks = false;
            securityContext.seccompProfile.type = "RuntimeDefault";
            volumes = {
              tmp.emptyDir = { };
              identity.secret = {
                secretName = "kata-${node}-${role}";
                defaultMode = 292; # 0444: kubelet owns the projected files.
              };
            }
            // lib.mapAttrs (_: path: {
              hostPath = {
                inherit path;
                type = "Directory";
              };
            }) paths;
            containers.${w.name} = {
              env = env // {
                WORKSPACE_NODE.value = node;
              };
              volumeMounts = {
                "/tmp".name = "tmp";
                "/identity" = {
                  name = "identity";
                  readOnly = true;
                };
              }
              // lib.mapAttrs' (name: path: lib.nameValuePair path { inherit name; }) paths;
              resources = {
                requests = {
                  cpu = "100m";
                  memory = "384Mi";
                };
                limits = {
                  cpu = "4";
                  memory = if role == "worker" then "6Gi" else "2Gi";
                  ephemeral-storage = "4Gi";
                };
              };
              readinessProbe.tcpSocket.port = port;
            };
          }
        ];
      };
    };
  };
  service = app: port: {
    spec = {
      selector = { inherit app; };
      ports.tcp = {
        inherit port;
        targetPort = port;
      };
    };
  };
  policy = app: ingress: egress: {
    spec = {
      podSelector.matchLabels = { inherit app; };
      policyTypes = [
        "Ingress"
        "Egress"
      ];
      inherit ingress egress;
    };
  };
  ports = port: [
    {
      protocol = "TCP";
      inherit port;
    }
  ];
  egress = import ./egress.nix;
  api = [
    {
      to = [ { ipBlock.cidr = "10.43.0.1/32"; } ];
      ports = ports 443;
    }
    {
      to = [ { ipBlock.cidr = "${apiAddress}/32"; } ];
      ports = ports 6443;
    }
  ];
  https = [
    (builtins.head egress)
    {
      inherit (builtins.elemAt egress 1) to;
      ports = ports 443;
    }
  ];
in
{
  persistentVolumeClaims.controller-data.spec = {
    volumeName = lib.mkIf (builtins.hasAttr node retained) retained.${node};
    accessModes = [ "ReadWriteOnce" ];
    storageClassName = "local-persistent";
    resources.requests.storage = "10Gi";
  };
  serviceAccounts.worker.automountServiceAccountToken = false;
  serviceAccounts.controller.automountServiceAccountToken = false;
  deployments.${worker.name} = deployment worker "worker" {
    home = "${base}/home";
    code = "/home/ben/Code";
    config = "/home/ben/.config/nix";
  } { NODE_IP.valueFrom.fieldRef.fieldPath = "status.hostIP"; } 2222;
  deployments.${controller.name} = deployment controller "controller" { } {
    HOME.value = "/data";
    WORKSPACE_HOST.value = host;
    POD_IP.valueFrom.fieldRef.fieldPath = "status.podIP";
    PASSWORD_FILE.value = "/identity/password";
  } 4096;
  services.worker = service "worker" 2222;
  services.controller = service "controller" 4096;
  networkPolicies.worker =
    policy "worker"
      [
        {
          from = [ { podSelector.matchLabels.app = "controller"; } ];
          ports = ports 2222;
        }
      ]
      (
        https
        ++ api
        ++ [
          { to = [ { namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "opencode-dev"; } ]; }
          {
            to = [ { ipBlock.cidr = "100.64.0.0/10"; } ];
            ports = ports 2223;
          }
          {
            to = [
              {
                namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "monitoring";
                podSelector.matchLabels.app = "prometheus";
              }
            ];
            ports = ports 9090;
          }
          {
            # Worker-only metadata and HTTPS CONNECT listeners in opencode.
            to = [
              {
                namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "opencode";
                podSelector.matchLabels.app = "secret-proxy";
              }
            ];
            ports = (ports 8080) ++ (ports 8081);
          }
        ]
      );
  networkPolicies.controller =
    policy "controller"
      [
        {
          from = [
            {
              namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "gateway";
              podSelector.matchLabels."app.kubernetes.io/name" = "traefik";
            }
          ];
          ports = ports 4096;
        }
      ]
      (
        https
        ++ api
        ++ [
          {
            to = [
              {
                namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "opencode";
                podSelector.matchLabels = {
                  app = "opencode-browser";
                  "opencode.vansleen.dev/node" = node;
                };
              }
            ];
            ports = ports 8931;
          }
          {
            to = [ { podSelector.matchLabels.app = "worker"; } ];
            ports = ports 2222;
          }
        ]
      );
  httpRoutes.workspace.spec = {
    parentRefs = [
      {
        name = "public";
        namespace = "gateway";
        sectionName = "websecure-opencode";
      }
    ];
    hostnames = [ host ];
    rules = [
      {
        backendRefs = [
          {
            name = "controller";
            port = 4096;
          }
        ];
      }
    ];
  };
}
