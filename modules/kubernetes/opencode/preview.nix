{
  self,
  lib,
  k3sRegistry,
  ...
}:
let
  publisher = "preview-publisher";
  relay = "preview-relay";
  public = "opencode-public";
  controllers =
    map
      (node: {
        kind = "ServiceAccount";
        namespace = "opencode-kata-${node}";
        name = "controller";
      })
      (
        builtins.attrNames (
          lib.filterAttrs (_: host: host.config.modules.k3s.opencode.enable) k3sRegistry.hosts
        )
      );
  workload = self.lib.mkNixContainer {
    name = relay;
    executable = "preview-publisher";
    package = import ./_lib/preview-package.nix;
  };
  reader = {
    kind = "ServiceAccount";
    namespace = public;
    name = relay;
  };
  bind = name: identities: {
    roleRef = {
      apiGroup = "rbac.authorization.k8s.io";
      kind = "Role";
      inherit name;
    };
    # Nixidy keys list entries by name. Each workspace has a distinct
    # ServiceAccount named "controller", so key these by namespace instead.
    subjects = lib.listToAttrs (map (s: lib.nameValuePair s.namespace s) identities);
  };
  peer = ns: labels: {
    namespaceSelector.matchLabels."kubernetes.io/metadata.name" = ns;
    podSelector.matchLabels = labels;
  };
  tcp = port: {
    inherit port;
    protocol = "TCP";
  };
  api = [
    {
      to = [ { ipBlock.cidr = "10.43.0.1/32"; } ];
      ports = [ (tcp 443) ];
    }
    {
      to = [ { ipBlock.cidr = "${self.constants.tailscale-dns-ip}/32"; } ];
      ports = [ (tcp 6443) ];
    }
  ];
  component = name: {
    serviceAccounts.${name} = { };
    deployments.${name}.spec = {
      replicas = 1;
      strategy.type = "Recreate";
      selector.matchLabels.app = name;
      template = {
        metadata.labels.app = name;
        spec = lib.mkMerge [
          workload.podSpec
          {
            serviceAccountName = name;
            runtimeClassName = "kata-qemu";
            enableServiceLinks = false;
            securityContext = {
              runAsUser = 65534;
              runAsGroup = 65534;
              seccompProfile.type = "RuntimeDefault";
            };
            containers.${relay} = {
              env.TAILNET_DOMAIN.value = self.constants.tailscale-domain;
              ports.http.containerPort = 8080;
              readinessProbe.tcpSocket.port = "http";
              resources = {
                requests = {
                  cpu = "10m";
                  memory = "16Mi";
                };
                limits = {
                  cpu = "250m";
                  memory = "96Mi";
                };
              };
            };
          }
        ];
      };
    };
    services.${name}.spec = {
      selector.app = name;
      ports.http = {
        port = 80;
        targetPort = "http";
      };
    };
  };
  ingressRole = verbs: {
    rules = [
      {
        apiGroups = [ "networking.k8s.io" ];
        resources = [ "ingresses" ];
        inherit verbs;
      }
    ];
  };
in
{
  flake.modules.nixos.k3s-opencode = { config, pkgs, ... }: {
    config = lib.mkIf config.modules.k3s.opencode.enable (workload.nixosModule { inherit pkgs; });
  };
  flake.modules.kubernetes.opencode-preview = _: {
    config = lib.mkIf (controllers != [ ]) {
      workloadControllers."${public}/${relay}".containers = [ relay ];
      applications = {
        ${public} = {
          namespace = public;
          createNamespace = true;
          resources = lib.mkMerge [
            (component relay)
            {
              resourceQuotas.funnels.spec.hard."count/ingresses.networking.k8s.io" = "3";
              roles.${publisher} = ingressRole [
                "list"
                "create"
                "delete"
              ];
              roles.${relay} = ingressRole [ "list" ];
              roleBindings.${publisher} = bind publisher controllers;
              roleBindings.${relay} = bind relay [ reader ];
              networkPolicies.${relay}.spec = {
                podSelector.matchLabels.app = relay;
                policyTypes = [
                  "Ingress"
                  "Egress"
                ];
                ingress = [
                  {
                    from = [
                      (peer "tailscale" {
                        "tailscale.com/managed" = "true";
                        "tailscale.com/parent-resource-ns" = public;
                        "tailscale.com/parent-resource-type" = "ingress";
                      })
                    ];
                    ports = [ (tcp 8080) ];
                  }
                ];
                egress = api ++ [
                  { to = [ { namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "opencode-dev"; } ]; }
                ];
              };
            }
          ];
        };
        opencode-dev.resources = {
          roles.preview-target.rules = [
            {
              apiGroups = [ "" ];
              resources = [ "services" ];
              verbs = [ "get" ];
            }
          ];
          roleBindings.preview-target = bind "preview-target" (controllers ++ [ reader ]);
          networkPolicies.sandbox.spec.ingress = [
            { from = [ (peer public { app = relay; }) ]; }
          ];
        };
      };
    };
  };
}
