{
  inputs,
  lib,
  withSystem,
  ...
}:

let
  # Based on rancher/local-path-provisioner v0.0.39 deploy/local-path-storage.yaml.
  namespace = "local-path-storage";
  disposableRoot = "/var/lib/k3s-nix/disposable";
  nodePaths = path: [
    {
      node = "DEFAULT_PATH_FOR_NON_LISTED_NODES";
      paths = [ path ];
    }
  ];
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
  version = inputs._meta.local-path-provisioner.version;
  systems = [
    "x86_64-linux"
    "aarch64-linux"
  ];
  native =
    system:
    withSystem system (
      { pkgs, self', ... }: {
        provisioner =
          tag:
          pkgs.dockerTools.buildImage {
            inherit tag;
            name = "localhost/${pname}";
            copyToRoot = pkgs.buildEnv {
              name = "image-root";
              paths = [ self'.packages.local-path-provisioner ];
              pathsToLink = [ "/bin" ];
            };
            extraCommands = /* sh */ ''
              mkdir -p etc/ssl/certs
              cp ${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt etc/ssl/certs/ca-certificates.crt
            '';
          };
        helper =
          tag:
          pkgs.dockerTools.buildImage {
            inherit tag;
            name = "localhost/busybox";
            copyToRoot = pkgs.buildEnv {
              name = "image-root";
              paths = [ pkgs.busybox ];
              pathsToLink = [ "/bin" ];
            };
            config.Cmd = [ "/bin/sh" ];
          };
      }
    );
  # Hash fixed-tag recipes to avoid a circular dependency on the final tag.
  # Both native builds share a manifest; neither pulls in the other's closure.
  recipes = lib.genAttrs systems native;
  tags = lib.mapAttrs (
    key: _:
    let
      paths = map (system: (recipes.${system}.${key} "seed").drvPath) systems;
    in
    builtins.hashString "sha256" (builtins.unsafeDiscardStringContext (builtins.toJSON paths))
  ) recipes.x86_64-linux;
  images = system: lib.mapAttrs (key: build: build tags.${key}) recipes.${system};
  references = lib.mapAttrs (_: image: "${image.imageName}:${image.imageTag}") (
    images "x86_64-linux"
  );
in
{
  flake-file.inputs.local-path-provisioner = {
    url = "gh:rancher/local-path-provisioner";
    flake = false;
    tag = "v{version}";
  };

  flake = {
    modules.kubernetes.local-storage = _: {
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
          storageClasses.local-disposable = {
            metadata.annotations.defaultVolumeType = "local";
            provisioner = "rancher.io/local-path";
            reclaimPolicy = "Delete";
            volumeBindingMode = "WaitForFirstConsumer";
            # Refuse provisioning until the controller has loaded the new map.
            parameters.nodePath = disposableRoot;
          };
          configMaps.local-path-config.data = {
            "config.json" = builtins.toJSON {
              nodePathMap = [ ];
              storageClassConfigs = {
                local-persistent.nodePathMap = nodePaths "/var/lib/k3s-nix/storage";
                local-disposable.nodePathMap = nodePaths disposableRoot;
              };
            };
            setup = /* sh */ ''
              #!/bin/sh
              set -eu
              mkdir -p -m 0750 "$VOL_DIR"
            '';
            # The helper mounts the volume's parent. Never remove retained
            # volumes, even if an operator changes a PV's reclaim policy.
            teardown = /* sh */ ''
              #!/bin/sh
              set -eu
              case "$VOL_DIR" in
                ${disposableRoot}/pvc-*_?*_?*) ;;
                *) echo "Refusing to delete a non-disposable volume" >&2; exit 1 ;;
              esac
              test "''${VOL_DIR%/*}" = "${disposableRoot}"
              rm -rf -- "$VOL_DIR"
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
                    image = references.helper;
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
                  image = references.provisioner;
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

    modules.nixos.k3s-local-storage = { pkgs, ... }: {
      services.k3s.images = lib.attrValues (images pkgs.stdenv.hostPlatform.system);
    };
  };

  perSystem = { pkgs, ... }: {
    packages.local-path-provisioner = pkgs.buildGoModule {
      inherit pname version;
      src = inputs.local-path-provisioner;
      postPatch = /* sh */ ''
        # pinned nixpkgs ships go 1.27.4; upstream go.mod requires 1.27.5
        grep -Fxq 'go 1.27.5' go.mod
        substituteInPlace go.mod --replace-fail 'go 1.27.5' 'go 1.27.4'
      '';
      vendorHash = null;
      meta.mainProgram = pname;
    };
  };
}
