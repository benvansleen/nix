{ inputs, moduleWithSystem, ... }:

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

  pname = "local-path-provisioner";
  imageName = "localhost/${pname}";
  imageTag = inputs._meta.local-path-provisioner.version;
in
{
  flake-file.inputs.local-path-provisioner = {
    url = "gh:rancher/local-path-provisioner";
    flake = false;
    tag = "v{version}";
  };

  flake = {
    modules.kubernetes.local-storage = { pkgs, ... }: {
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
              "storageclass.kubernetes.io/is-default-class" = "true";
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
            setup = /* sh */ ''
              #!/bin/sh
              set -eu
              mkdir -p -m 0750 "$VOL_DIR"
            '';
            # Retained data requires explicit administrative disposal.
            teardown = /* sh */ ''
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
                    image = "localhost/busybox:${pkgs.busybox.version}";
                    imagePullPolicy = "Never";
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
                  image = "${imageName}:${imageTag}";
                  imagePullPolicy = "Never";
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

    modules.nixos.k3s-local-storage = moduleWithSystem (
      { self', ... }:
      { pkgs, ... }:

      {
        services.k3s.images = [
          (pkgs.dockerTools.buildImage {
            name = imageName;
            tag = imageTag;
            copyToRoot = pkgs.buildEnv {
              name = "image-root";
              paths = [ self'.packages.local-path-provisioner ];
              pathsToLink = [ "/bin" ];
            };
            extraCommands = /* sh */ ''
              mkdir -p etc/ssl/certs usr/bin
              cp ${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt etc/ssl/certs/ca-certificates.crt
            '';
          })
          (pkgs.dockerTools.buildImage {
            name = "localhost/busybox";
            tag = pkgs.busybox.version;
            copyToRoot = pkgs.buildEnv {
              name = "image-root";
              paths = [ pkgs.busybox ];
              pathsToLink = [ "/bin" ];
            };
            config.Cmd = [ "/bin/sh" ];
          })
        ];
      }
    );
  };

  perSystem = { pkgs, ... }: {
    packages.local-path-provisioner = pkgs.buildGoModule {
      inherit pname;
      version = imageTag;
      src = inputs.local-path-provisioner;
      postPatch = /* sh */ ''
        # pinned nixpkgs ships go 1.27.4; upstream go.mod requires 1.27.5
        sed -i -E 's/^go 1\.27\.[0-9]+/go 1.27/' go.mod
      '';
      vendorHash = null;
      meta.mainProgram = pname;
    };
  };
}
