{
  lib,
  k3sRegistry,
  ...
}:

let
  namespace = "opencode";
in
{
  flake.modules = {
    nixos.k3s-opencode = { config, ... }: {
      options.modules.k3s.opencode.enable =
        lib.mkEnableOption "node-local OpenCode controller and Kata worker";
      config = lib.mkIf config.services.k3s.enable {
        persist.directories = [ "/var/lib/opencode" ];
      };
    };
    kubernetes.opencode =
      { config, lib, ... }:
      {
        options.modules.opencode = with lib; {
          enable = mkEnableOption "OpenCode server";
          nodes = mkOption {
            type = types.listOf types.str;
            readOnly = true;
            default = builtins.attrNames (
              lib.filterAttrs (_: host: host.config.modules.k3s.opencode.enable) k3sRegistry.hosts
            );
            description = "Nodes running OpenCode workspaces.";
          };
        };

        config =
          let
            cfg = config.modules.opencode;
            readRule = group: resources: {
              apiGroups = [ group ];
              inherit resources;
              verbs = [
                "get"
                "list"
                "watch"
              ];
            };
          in
          lib.mkIf cfg.enable {
            applications.opencode = {
              inherit namespace;
              createNamespace = true;

              resources = {
                # Explicit resource names only: even GET on nodes/proxy would
                # grant access to the kubelet API.
                clusterRoles.opencode-reader.rules = [
                  (readRule "" [
                    "pods"
                    "services"
                    "endpoints"
                    "events"
                    "nodes"
                    "namespaces"
                    "persistentvolumeclaims"
                    "persistentvolumes"
                  ])
                  {
                    apiGroups = [ "" ];
                    resources = [ "pods/log" ];
                    verbs = [ "get" ];
                  }
                  (readRule "apps" [
                    "deployments"
                    "daemonsets"
                    "statefulsets"
                    "replicasets"
                  ])
                  (readRule "batch" [
                    "jobs"
                    "cronjobs"
                  ])
                  (readRule "discovery.k8s.io" [ "endpointslices" ])
                  (readRule "events.k8s.io" [ "events" ])
                  (readRule "metrics.k8s.io" [
                    "nodes"
                    "pods"
                  ])
                  (readRule "storage.k8s.io" [ "storageclasses" ])
                  (readRule "networking.k8s.io" [ "networkpolicies" ])
                  (readRule "gateway.networking.k8s.io" [
                    "gatewayclasses"
                    "gateways"
                    "httproutes"
                  ])
                  (readRule "cert-manager.io" [
                    "certificates"
                    "issuers"
                    "clusterissuers"
                  ])
                ];
                # Offline archives. Keep these bound independently of active nodes:
                # omitting a claim here allows the deployment tool to prune it.
                persistentVolumeClaims =
                  lib.genAttrs
                    [
                      "opencode-desktop-data"
                      "opencode-laptop-data"
                    ]
                    (_: {
                      spec = {
                        accessModes = [ "ReadWriteOnce" ];
                        storageClassName = "local-persistent";
                        resources.requests.storage = "10Gi";
                      };
                    });
              };
            };
          };
      };
  };
}
