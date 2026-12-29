{ self, lib, ... }:

let
  namespace = "opencode";
  # Identity of the account whose files the server operates on,
  # declared once in modules/flake/constants.nix.
  user = self.constants.users.ben;
  # pkgs.opencode is the jailed wrapper (see overlays.jailed); the pod must
  # run the unjailed binary directly.
  server = self.lib.mkNixContainer {
    name = "opencode";
    runtime.account = user;
    # buildFHSEnv links /etc/ssl/certs from the outer v2 filesystem.
    # Supply its CA bundle through /entrypoint; binding over the link fails.
    runtime.certificates = true;
    package =
      pkgs:
      # FHS root for the server and everything it spawns (shell tool,
      # opencode-pty, downloaded helpers): upstream binaries expect
      # system loader/lib paths (/lib64/ld-linux-*.so.*) that the
      # workload image lacks. /nix must stay read-only (hostPath mount),
      # hence the shadowing ro-bind in extraBwrapArgs.
      pkgs.buildFHSEnv {
        name = "opencode-fhs";
        targetPkgs =
          pkgs: with pkgs; [
            cacert
            fd
            git
            openssh
            ripgrep
            util-linux
          ];
        runScript = "${pkgs.opencode.unjailed}/bin/opencode";
        extraBuildCommands = /* sh */ ''
          ln -s ${pkgs.opencode.unjailed}/bin/opencode $out/usr/bin/opencode
        '';
        extraBwrapArgs = [
          "--ro-bind"
          "/nix"
          "/nix"
          # Bind immutable account files inside the FHS namespace.
          "--ro-bind"
          "/entrypoint/etc/passwd"
          "/etc/passwd"
          "--ro-bind"
          "/entrypoint/etc/group"
          "/etc/group"
        ];
      };
    executable = "opencode-fhs";
  };
  # A DaemonSet pod cannot be labelled by node, so generate one DaemonSet
  # per registered host; each is pinned by nodeSelector and labelled by node.
  nodes =
    let
      hosts = builtins.attrValues (
        lib.filterAttrs (
          _: host: (host.config.services.k3s.enable or false) && host.config.modules.k3s.workloads ? opencode
        ) self.nixosConfigurations
      );
    in
    map (host: host.config.networking.hostName) hosts;
in
{
  flake.modules = {
    nixos.k3s =
      { config, pkgs, ... }:
      {
        config = lib.mkIf config.machine.desktop (server.nixosModule { inherit pkgs; });
      };

    nixos.k3s-opencode =
      { config, lib, ... }:
      {
        config = lib.mkIf config.services.k3s.enable {
          persist.directories = [ "/var/lib/opencode" ];
        };
      };

    kubernetes.opencode =
      { config, lib, ... }:
      {
        options.modules.opencode = with lib; {
          enable = mkEnableOption "OpenCode server";
          homeDir = mkOption {
            type = types.str;
            description = "Home directory on each node that the server operates on, mounted at the same path.";
          };
        };

        config =
          let
            cfg = config.modules.opencode;
            dataClaim = node: "opencode-${node}-data";
            podLabels = node: {
              app = "opencode";
              "opencode.vansleen.dev/node" = node;
            };
          in
          lib.mkIf cfg.enable {
            nixidy.applicationImports = lib.mkIf config.modules.gateway.enable [ ./_generated/traefik.nix ];

            workloadControllers = lib.listToAttrs (
              map (node: {
                name = "${namespace}/opencode-${node}";
                value = {
                  daemon = true;
                  containers = [ server.name ];
                };
              }) nodes
            );

            applications.opencode = {
              inherit namespace;
              createNamespace = true;

              resources = {
                persistentVolumeClaims = lib.genAttrs (map dataClaim nodes) (_: {
                  spec = {
                    accessModes = [ "ReadWriteOnce" ];
                    storageClassName = "local-persistent";
                    resources.requests.storage = "10Gi";
                  };
                });
                daemonSets = lib.listToAttrs (
                  map (node: {
                    name = "opencode-${node}";
                    value.spec = {
                      updateStrategy = {
                        type = "RollingUpdate";
                        rollingUpdate.maxUnavailable = 1;
                      };
                      selector.matchLabels = podLabels node;
                      template = {
                        metadata.labels = podLabels node;
                        spec = lib.mkMerge [
                          (lib.removeAttrs server.podSpec [ "affinity" ])
                          {
                            # hostNetwork so the host's own opencode client can
                            # reach the server at 127.0.0.1:4096 (the jailed
                            # client shares the host netns). The host firewall
                            # only trusts tailscale0/lo/flannel.1, which keeps
                            # 4096 off the LAN.
                            hostNetwork = true;
                            securityContext = {
                              # Keep PVC group access separate from the host's users group.
                              fsGroup = 10554;
                              fsGroupChangePolicy = "OnRootMismatch";
                            };
                            dnsPolicy = "ClusterFirstWithHostNet";
                            nodeSelector."kubernetes.io/hostname" = node;
                            automountServiceAccountToken = false;
                            containers.opencode = {
                              # Register the service under the mounted home for host clients.
                              args = [
                                "serve"
                                "--service"
                                "--hostname"
                                "0.0.0.0"
                                "--port"
                                "4096"
                              ];
                              resources = {
                                requests = {
                                  cpu = "100m";
                                  memory = "384Mi";
                                };
                                limits = {
                                  cpu = "1000m";
                                  # 4Gi: the agent legitimately runs
                                  # builds/evals in-pod; 1Gi OOM-killed
                                  # the container twice during evals.
                                  memory = "4Gi";
                                };
                              };
                              env = {
                                HOME.value = cfg.homeDir;
                                # DB, auth and logs live on the node-local
                                # volume, not in the host's data dir.
                                XDG_DATA_HOME.value = "/data";
                                SHELL.value = "/bin/sh";
                              };
                              ports.http.containerPort = 4096;
                              readinessProbe.tcpSocket.port = "http";
                              livenessProbe.tcpSocket.port = "http";
                              volumeMounts.${cfg.homeDir}.name = "home";
                              volumeMounts."/data".name = "data";
                              volumeMounts."/tmp".name = "tmp";
                            };
                            volumes = {
                              tmp.emptyDir = { };
                              home.hostPath = {
                                path = cfg.homeDir;
                                type = "Directory";
                              };
                              data.persistentVolumeClaim.claimName = dataClaim node;
                            };
                          }
                        ];
                      };
                    };
                  }) nodes
                );

                services = lib.listToAttrs (
                  map (node: {
                    name = "opencode-${node}";
                    value.spec = {
                      selector = podLabels node;
                      ports.http = {
                        port = 80;
                        targetPort = "http";
                      };
                    };
                  }) nodes
                );

                httpRoutes = lib.listToAttrs (
                  map (node: {
                    name = "opencode-${node}";
                    value.spec = lib.mkIf config.modules.gateway.enable {
                      parentRefs = [
                        {
                          name = "public";
                          namespace = "gateway";
                          sectionName = "websecure-opencode";
                        }
                      ];
                      hostnames = [ "${node}.opencode.vansleen.dev" ];
                      rules = [
                        {
                          backendRefs = [
                            {
                              name = "opencode-${node}";
                              port = 80;
                            }
                          ];
                        }
                      ];
                    };
                  }) nodes
                );
              };
            };
          };
      };
  };
}
