{ ... }:
let
  # Based on rancher/local-path-provisioner v0.0.39 deploy/local-path-storage.yaml.
  namespace = "local-path-storage";
  account = "local-path-provisioner-service-account";
  subjects = [
    {
      kind = "ServiceAccount";
      name = account;
      inherit namespace;
    }
  ];
  binding = kind: {
    inherit subjects;
    roleRef = {
      inherit kind;
      apiGroup = "rbac.authorization.k8s.io";
      name = "local-path-provisioner";
    };
  };
  read = [
    "get"
    "list"
    "watch"
  ];
  manage = read ++ [
    "create"
    "patch"
    "update"
    "delete"
  ];
  labels.app = "local-path-provisioner";
  probe = path: {
    httpGet = {
      inherit path;
      port = 8080;
    };
    periodSeconds = 5;
  };
in
{
  flake.modules.kubernetes.local-storage = {
    applications.local-storage = {
      inherit namespace;
      createNamespace = true;
      resources = {
        serviceAccounts.${account} = { };
        roles.local-path-provisioner.rules = [
          {
            apiGroups = [ "" ];
            resources = [ "pods" ];
            verbs = manage;
          }
        ];
        roleBindings.local-path-provisioner = binding "Role";
        clusterRoles.local-path-provisioner.rules = [
          {
            apiGroups = [ "" ];
            resources = [
              "nodes"
              "persistentvolumeclaims"
              "configmaps"
              "pods"
              "pods/log"
            ];
            verbs = read;
          }
          {
            apiGroups = [ "" ];
            resources = [ "persistentvolumes" ];
            verbs = manage;
          }
          {
            apiGroups = [ "" ];
            resources = [ "events" ];
            verbs = [
              "create"
              "patch"
            ];
          }
          {
            apiGroups = [ "storage.k8s.io" ];
            resources = [ "storageclasses" ];
            verbs = read;
          }
        ];
        clusterRoleBindings.local-path-provisioner = binding "ClusterRole";
        storageClasses.local-persistent = {
          metadata.annotations = {
            defaultVolumeType = "local";
            "storageclass.kubernetes.io/is-default-class" = "false";
          };
          provisioner = "rancher.io/local-path";
          reclaimPolicy = "Retain";
          volumeBindingMode = "WaitForFirstConsumer";
        };
        configMaps.local-path-config.data = {
          "config.json" = builtins.toJSON {
            nodePathMap = [
              {
                node = "DEFAULT_PATH_FOR_NON_LISTED_NODES";
                # Already persisted on every node. Outside deployment GC roots.
                paths = [ "/var/lib/k3s-nix/storage" ];
              }
            ];
          };
          setup = ''
            #!/bin/sh
            set -eu
            mkdir -p -m 0750 "$VOL_DIR"
          '';
          # Retained data requires explicit administrative disposal.
          teardown = ''
            #!/bin/sh
            echo "Automatic volume deletion is disabled" >&2
            exit 1
          '';
          "helperPod.yaml" = builtins.toJSON {
            apiVersion = "v1";
            kind = "Pod";
            metadata.name = "helper-pod";
            spec = {
              automountServiceAccountToken = false;
              containers = [
                {
                  name = "helper-pod";
                  image = "docker.io/library/busybox:1.37.0";
                  imagePullPolicy = "IfNotPresent";
                }
              ];
            };
          };
        };
        deployments.local-path-provisioner.spec = {
          replicas = 1;
          strategy.type = "Recreate";
          selector.matchLabels = labels;
          template = {
            metadata = { inherit labels; };
            spec = {
              serviceAccountName = account;
              volumes.config.configMap.name = "local-path-config";
              containers.provisioner = {
                image = "docker.io/rancher/local-path-provisioner:v0.0.39";
                command = [
                  "local-path-provisioner"
                  "start"
                  "--config"
                  "/etc/config/config.json"
                ];
                env = {
                  POD_NAMESPACE.valueFrom.fieldRef.fieldPath = "metadata.namespace";
                  CONFIG_MOUNT_PATH.value = "/etc/config/";
                  HEALTH_PORT.value = "8080";
                };
                volumeMounts."/etc/config".name = "config";
                startupProbe = probe "/health" // {
                  failureThreshold = 12;
                };
                livenessProbe = probe "/health";
                readinessProbe = probe "/ready";
              };
            };
          };
        };
      };
    };
  };
}
