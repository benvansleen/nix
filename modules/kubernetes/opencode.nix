{ self, lib, ... }:

let
  namespace = "opencode";
  # Identity of the account whose files the server operates on,
  # declared once in modules/flake/constants.nix.
  user = self.constants.users.ben;
  userUid = user.uid;
  userGid = user.gid;
  # pkgs.opencode is the jailed wrapper (see overlays.jailed); the pod must
  # run the unjailed binary directly.
  server = self.lib.mkNixContainer {
    name = "opencode";
    # The entrypoint populates FHS paths before dropping privileges.
    writableRoot = true;
    package =
      pkgs:
      let
        # FHS root for the server and everything it spawns (shell tool,
        # opencode-pty, downloaded helpers): upstream binaries expect
        # system loader/lib paths (/lib64/ld-linux-*.so.*) that the
        # pause image lacks. /nix must stay read-only (hostPath mount),
        # hence the shadowing ro-bind in extraBwrapArgs.
        fhs = pkgs.buildFHSEnv {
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
            # The pause image has no passwd/group or CA certs (FHS
            # skips its own ssl/ expecting the host's); the entrypoint
            # generates the former under /data/fhs-etc at runtime.
            "--ro-bind"
            "/data/fhs-etc/passwd"
            "/etc/passwd"
            "--ro-bind"
            "/data/fhs-etc/group"
            "/etc/group"
            "--ro-bind"
            "${pkgs.cacert}/etc/ssl/certs"
            "/etc/ssl/certs"
          ];
        };
      in
      pkgs.writeShellApplication {
        name = "opencode-server";
        runtimeInputs = with pkgs; [
          bash
          coreutils
          util-linux
        ];
        text = /* sh */ ''
          uid=${toString userUid}
          # Primary gid from the user config, not $HOME's group: only
          # the creator's gid is mapped in the FHS user namespace, and
          # this makes created files land with the user's primary
          # group on the host.
          gid=${toString userGid}

          # Root phase: normalize /data ownership for the unprivileged 
          # server. kubelet creates the hostPath root-owned and does not
          # apply fsGroup to hostPath volumes
          chown -R "$uid:$gid" /data
          mkdir -p /tmp
          chmod 1777 /tmp/

          # The pause image has no passwd/group; generate them for the
          # FHS binds (see extraBwrapArgs).
          mkdir -p /data/fhs-etc
          printf '%s\n' \
            'root:x:0:0:root:/root:/bin/sh' \
            "${user.name}:x:$uid:$gid:${user.description}:$HOME:/bin/sh" \
            > /data/fhs-etc/passwd
          printf '%s\n' \
            'root:x:0:' \
            "${user.group}:x:$gid:${user.name}" \
            "${user.name}:x:$uid:${user.name}" \
            > /data/fhs-etc/group
          # --service: register in $HOME's state dir (visible on the
          # host through the home mount) and take the password from the
          # host service config; clients discover us from there.
          # Drop to the home owner before FHS (its user namespace maps
          # the creator's uid/gid); caps clear on the uid change.
          exec setpriv --reuid="$uid" --regid="$gid" --clear-groups \
            ${fhs}/bin/opencode-fhs serve --service --hostname 0.0.0.0 --port 4096
        '';
      };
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
                pods = lib.listToAttrs (
                  map (
                    node:
                    lib.nameValuePair "bind-${node}" (import ../../deployment/bind-local.nix node [ (dataClaim node) ])
                  ) nodes
                );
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
                            dnsPolicy = "ClusterFirstWithHostNet";
                            nodeSelector."kubernetes.io/hostname" = node;
                            automountServiceAccountToken = false;
                            containers.opencode = {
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
                              # Root solely for the entrypoint setup
                              # phase (chown + fhs); setpriv drops to
                              # the home owner before exec'ing fhs
                              securityContext = {
                                runAsUser = 0;
                                allowPrivilegeEscalation = false;
                                capabilities = {
                                  add = [
                                    "CHOWN"
                                    "DAC_OVERRIDE"
                                    "SETUID"
                                    "SETGID"
                                  ];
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
                            };
                            volumes = {
                              home.hostPath = {
                                path = cfg.homeDir;
                                type = "Directory";
                              };
                              data.hostPath = {
                                path = "/var/lib/opencode";
                                type = "DirectoryOrCreate";
                              };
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
