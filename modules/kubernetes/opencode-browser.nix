{
  self,
  lib,
  k3sRegistry,
  ...
}:

let
  namespace = "opencode";
  service = "playwright";
  port = 8931;
  address = "${service}.${namespace}.svc.cluster.local:${toString port}";
  browserArgs = [
    "--browser"
    "firefox"
    "--headless"
    "--isolated"
  ];
  labels.app = "opencode-browser";
  peer.podSelector.matchLabels = labels;
  browser = self.lib.mkNixContainer {
    name = labels.app;
    runtime = {
      certificates = true;
      account = {
        name = "browser";
        group = "browser";
        uid = 65534;
        gid = 65534;
        home = "/tmp";
      };
    };
    package =
      pkgs:
      pkgs.writeShellScriptBin "opencode-browser" ''
        export FONTCONFIG_FILE=${pkgs.makeFontsConf { fontDirectories = [ pkgs.dejavu_fonts ]; }}
        exec ${lib.getExe pkgs.playwright-mcp} "$@"
      '';
    executable = "opencode-browser";
  };
in
{
  flake.modules = {
    nixos.k3s-opencode = { config, pkgs, ... }: {
      config = lib.mkIf config.modules.k3s.opencode.enable (browser.nixosModule { inherit pkgs; });
    };

    kubernetes.opencode-browser =
      { config, ... }:
      let
        inherit (config.modules.opencode) nodes;
        name = node: "${browser.name}-${node}";
        # A node-local browser cannot move to another node to satisfy the
        # RuntimeClass selector. Match the label declared for its own host.
        useKata =
          node:
          config.modules.kata.enable
          &&
            builtins.elem "katacontainers.io/kata-runtime=true"
              k3sRegistry.hosts.${node}.config.modules.k3s.nodeLabels;
      in
      {
        config = lib.mkIf config.modules.opencode.enable {
          workloadControllers = lib.genAttrs (map (node: "${namespace}/${name node}") nodes) (_: {
            containers = [ browser.name ];
          });
          applications.opencode.resources = {
            deployments = lib.listToAttrs (
              map (
                node:
                let
                  selector = labels // {
                    "opencode.vansleen.dev/node" = node;
                  };
                in
                lib.nameValuePair (name node) {
                  spec = {
                    replicas = 0;
                    strategy.type = "Recreate";
                    selector.matchLabels = selector;
                    template = {
                      metadata.labels = selector;
                      spec = lib.mkMerge [
                        (lib.removeAttrs browser.podSpec [ "affinity" ])
                        (lib.mkIf (useKata node) { runtimeClassName = "kata-qemu"; })
                        {
                          nodeSelector."kubernetes.io/hostname" = node;
                          automountServiceAccountToken = false;
                          enableServiceLinks = false;
                          securityContext = {
                            fsGroup = 65534;
                            seccompProfile.type = "RuntimeDefault";
                          };
                          volumes = {
                            tmp.emptyDir.sizeLimit = "1Gi";
                            shm.emptyDir = {
                              medium = "Memory";
                              sizeLimit = "512Mi";
                            };
                          };
                          containers.${browser.name} = {
                            args = browserArgs ++ [
                              "--host"
                              "0.0.0.0"
                              "--allowed-hosts"
                              address
                              "--idle-timeout"
                              "600000"
                              "--port"
                              (toString port)
                              "--output-dir"
                              "/tmp/artifacts"
                            ];
                            workingDir = "/tmp";
                            env.HOME.value = "/tmp";
                            volumeMounts = {
                              "/tmp".name = "tmp";
                              "/dev/shm".name = "shm";
                            };
                            ports.http.containerPort = port;
                            readinessProbe.tcpSocket.port = "http";
                            livenessProbe.tcpSocket.port = "http";
                            resources = {
                              requests = {
                                cpu = "100m";
                                memory = "256Mi";
                              };
                              limits = {
                                cpu = "2";
                                memory = "2Gi";
                                ephemeral-storage = "2Gi";
                              };
                            };
                          };
                        }
                      ];
                    };
                  };
                }
              ) nodes
            );
            # RBAC can restrict the target but not the requested replica count.
            validatingAdmissionPolicies.opencode-browser-scale.spec = {
              failurePolicy = "Fail";
              matchConstraints = {
                namespaceSelector.matchLabels."kubernetes.io/metadata.name" = namespace;
                resourceRules = [
                  {
                    apiGroups = [ "apps" ];
                    apiVersions = [ "v1" ];
                    operations = [ "UPDATE" ];
                    resources = [ "deployments/scale" ];
                    resourceNames = map name nodes;
                  }
                ];
              };
              validations = [
                {
                  # ScaleSpec omits replicas when its value is zero.
                  expression = "!has(object.spec.replicas) || object.spec.replicas in [0, 1]";
                  message = "Each OpenCode browser accepts zero or one replica";
                }
              ];
            };
            validatingAdmissionPolicyBindings.opencode-browser-scale.spec = {
              policyName = "opencode-browser-scale";
              validationActions = [ "Deny" ];
            };
            services.${service}.spec = {
              selector = labels;
              # Never route an existing MCP session to the other node.
              internalTrafficPolicy = "Local";
              ports.http = {
                inherit port;
                targetPort = "http";
              };
            };
            networkPolicies.${browser.name}.spec = {
              podSelector.matchLabels = labels;
              policyTypes = [
                "Ingress"
                "Egress"
              ];
              egress = (import ./_opencode-egress.nix) ++ [
                { to = [ { namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "opencode-dev"; } ]; }
              ];
            };
          };
          applications.opencode-dev.resources.networkPolicies.sandbox.spec.ingress = [
            {
              from = [
                (peer // { namespaceSelector.matchLabels."kubernetes.io/metadata.name" = namespace; })
              ];
            }
          ];
        };
      };
  };
}
