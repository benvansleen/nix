{ self, ... }:

let
  namespace = "dns";
  secret-name = "pihole-webpassword";
  # Dedicated Pi-hole uid/gid in the system range, next to unbound's
  # 10553. Deliberately not 1000: that is ben's uid on the host
  # (constants.users.ben), and Pi-hole's persisted files must not be
  # ben-owned.
  piholeUid = 10555;
  piholeGid = 10555;
  dhcp = true;
  pihole = self.lib.mkNixContainer {
    name = "pihole";
    runtime = {
      user = piholeUid;
      group = piholeGid;
      setupAccount = {
        name = "pihole";
        group = "pihole";
        description = "Pi-hole";
        home = "/etc/pihole";
      };
      # sys_nice lets FTL keep FTLCONF_misc_nice=-20 as an unprivileged
      # user; Pi-hole is this LAN's essential DNS/DHCP service.
      # net_admin is required by dnsmasq's startup capability check
      # for DHCP, even though packet-socket creation and membership
      # succeed without it.
      ambientCapabilities = [
        "net_bind_service"
        "net_raw"
        "net_admin"
        "sys_nice"
      ];
      shell = true;
      certificates = true;
      timezones = true;
    };
    package = pkgs: pkgs.pihole-ftl;
    runtime.setup =
      pkgs:
      let
        webroot = pkgs.runCommand "pihole-webroot" { } ''
          mkdir -p "$out/admin"
          cp -r ${pkgs.pihole-web}/share/. "$out/admin/"
        '';
        tools = pkgs.lib.makeBinPath [
          pkgs.bash
          pkgs.coreutils
          pkgs.pihole
          pkgs.pihole-ftl
          pkgs.util-linux
        ];
      in
      /* sh */ ''
        export PATH=${tools}:"''${PATH:-/bin}"
        export FTLCONF_webserver_paths_webroot=${webroot}
        export FTLCONF_webserver_paths_webhome=/admin/
        # The container starts as root (see the podSpec): this
        # runtime seeds no ambient capabilities for non-root
        # processes, so the launcher's setpriv drop+ambient raise
        # needs a root start. This setup shell is transient; every
        # long-lived process from here on drops to piholeUid.
        setpriv --reuid=${toString piholeUid} --regid=${toString piholeGid} --clear-groups mkdir -p /var/log/pihole /run/pihole
        if [ ! -s /etc/pihole/gravity.db ]; then
          setpriv --reuid=${toString piholeUid} --regid=${toString piholeGid} --clear-groups pihole updateGravity
        fi
        setpriv --reuid=${toString piholeUid} --regid=${toString piholeGid} --clear-groups bash -c 'cat > /etc/pihole/versions' <<'EOF'
        CORE_VERSION=v${pkgs.pihole.version}
        WEB_VERSION=v${pkgs.pihole-web.version}
        FTL_VERSION=v${pkgs.pihole-ftl.version}
        EOF
        # Busybox crond silently ignores jobs when run unprivileged,
        # so poll once a minute for the two scheduled jobs instead.
        setpriv --reuid=${toString piholeUid} --regid=${toString piholeGid} --clear-groups bash -c '
          while true; do
            sleep $((60 - $(date +%s) % 60))
            case "$(date +%H:%M)" in
              03:45)
                if [ "$(date +%u)" = 7 ]; then
                  pihole updateGravity >>/var/log/pihole/pihole_updateGravity.log 2>&1
                fi
                ;;
              00:00)
                pihole flush once quiet >>/var/log/pihole/pihole_flush.log 2>&1
                ;;
            esac
          done
        ' &
      '';
  };
  unboundAccount = {
    name = "unbound";
    group = "unbound";
    uid = 10553;
    gid = 10553;
    home = "/var/lib/unbound";
  };
  unbound = self.lib.mkNixContainer {
    name = "unbound";
    runtime = {
      account = unboundAccount;
      certificates = true;
    };
    package =
      pkgs:
      pkgs.writeShellApplication {
        name = "unbound-entrypoint";
        runtimeInputs = [
          pkgs.coreutils
          pkgs.unbound
        ];
        text = /* sh */ ''
          if [ ! -s /var/lib/unbound/root.key ]; then
            install -m 0644 ${pkgs.dns-root-data}/root.key /var/lib/unbound/root.key
          fi
          unbound-anchor -a /var/lib/unbound/root.key || true
          exec unbound -d -c /etc/unbound/unbound.conf
        '';
      };
  };
  exporter = self.lib.mkNixContainer {
    name = "unbound-exporter";
    package = pkgs: pkgs.prometheus-unbound-exporter;
  };
  /*
    Pi-hole is the only DHCP authority for this LAN, but only for IPv4.

    Keep IPv6 disabled on the router unless/until IPv6 router advertisements
    and DNS are managed deliberately. If the router still advertises IPv6 while
    Pi-hole owns IPv4 DHCP, phones can wake from sleep with stale or inconsistent
    IPv6 routing/DNS state: they stay associated to Wi-Fi, but traffic appears
    broken until reconnecting forces fresh network state.
  */
  recursive = false; # must be false when pi traffic is routed via mullvad tailscale exit-node
in
{
  flake.modules.nixos.k3s-pihole =
    {
      config,
      lib,
      ...
    }:
    {
      imports = [
        pihole.nixosModule
        exporter.nixosModule
        unbound.nixosModule
      ];
      options.modules.k3s-pihole = with lib; {
        enable = mkEnableOption "k3s pihole prerequisites and secrets";
      };

      config =
        let
          cfg = config.modules.k3s-pihole;
        in
        lib.mkIf cfg.enable {
          # Pi-hole runs in a hostNetwork pod on the k3s server so LAN clients can
          # keep using the Pi's port 53 directly.
          modules.tailscale.tailscale-up-extra-args = [
            "--accept-dns=true"
            # use exit node for internet traffic, but preserve direct local LAN access to enable serving as
            # local DHCP & DNS
            "--exit-node-allow-lan-access"
          ];
          services.resolved.enable = false;

          networking = {
            interfaces.end0.ipv4.addresses = [
              {
                address = "192.168.1.2";
                prefixLength = 24;
              }
            ];
            defaultGateway = "192.168.1.1";

            firewall = {
              allowedTCPPorts = lib.mkForce [ 53 ];
              allowedUDPPorts = lib.mkForce (
                [
                  53 # dns
                ]
                ++ lib.optionals dhcp [ 67 ]
              );
            };
          };

          system.activationScripts.mk-pihole-persist-dirs.text = /* sh */ ''
            mkdir -p /etc/pihole
            mkdir -p /etc/dnsmasq.d
          '';
          modules.k3s.secrets = [
            {
              inherit namespace;
              name = secret-name;
              dataFromSops = {
                FTLCONF_webserver_api_password = config.sops.secrets.pihole_webpassword.path;
                PIHOLE_PASSWORD = config.sops.secrets.pihole_webpassword.path;
              };
            }
          ];
        };
    };

  flake.modules.kubernetes.pihole =
    {
      config,
      lib,
      ...
    }:
    {
      options.modules.pihole = with lib; {
        enable = mkEnableOption "pihole";
      };

      config =
        let
          cfg = config.modules.pihole;
          claims = [
            "pihole-etc"
            "dnsmasq"
            "unbound-state"
          ];
          unbound-config = /* yaml */ ''
            server:
              username: ""
              chroot: ""
              pidfile: ""
              port: 15335
              interface: 127.0.0.1
              access-control: 127.0.0.0/8 allow

              num-threads: 2
              incoming-num-tcp: 50
              outgoing-num-tcp: 50

              module-config: "validator iterator"
              auto-trust-anchor-file: /var/lib/unbound/root.key
              harden-glue: yes
              harden-dnssec-stripped: yes
              harden-below-nxdomain: yes
              trust-anchor-signaling: yes
              aggressive-nsec: yes
              domain-insecure: "${self.constants.tailscale-domain}"
              so-sndbuf: 0
              infra-host-ttl: 60
              infra-keep-probing: yes
              private-address: 10.0.0.0/8
              private-address: 172.16.0.0/12
              private-address: 192.168.0.0/16
              private-address: 169.254.0.0/16
              private-address: fd00::/8
              private-address: fe80::/10

              qname-minimisation: yes
              edns-buffer-size: 1232
              prefetch: yes
              prefetch-key: yes
              hide-identity: yes
              hide-version: yes
              harden-large-queries: yes
              harden-referral-path: yes
              harden-algo-downgrade: yes
              tls-cert-bundle: /entrypoint/ca-bundle.crt

              # useful when debugging
              verbosity: 1
              use-syslog: no
              logfile: ""
              log-time-ascii: yes
              log-queries: yes
              log-replies: yes
              log-servfail: yes
              extended-statistics: yes

            remote-control:
              control-enable: yes
              control-interface: 127.0.0.1
              control-port: 15336
              control-use-cert: no

            forward-zone:
              name: "${self.constants.tailscale-domain}"
              forward-addr: 100.100.100.100

            ${lib.optionalString (!recursive) /* yaml */ ''
              forward-zone:
                name: "."
                forward-tls-upstream: yes
                forward-first: no
                forward-addr: 1.1.1.1@853#cloudflare-dns.com
                forward-addr: 8.8.8.8@853#dns.google
                forward-addr: 194.242.2.3@853#dns.mullvad.net
            ''}
          '';
        in
        lib.mkIf cfg.enable {
          nixidy.applicationImports = lib.mkIf config.modules.gateway.enable [ ./_generated/traefik.nix ];

          workloadControllers."${namespace}/pihole" = {
            containers = [
              pihole.name
              exporter.name
              unbound.name
            ];
            required = true;
          };
          applications.pihole = {
            inherit namespace;
            createNamespace = true;

            resources = {
              persistentVolumeClaims = lib.genAttrs claims (_: {
                spec = {
                  accessModes = [ "ReadWriteOnce" ];
                  storageClassName = "local-persistent";
                  resources.requests.storage = "1Gi";
                };
              });
              configMaps.unbound-conf.data."unbound.conf" = unbound-config;

              httpRoutes.pihole.spec = lib.mkIf config.modules.gateway.enable {
                parentRefs = [
                  {
                    name = "public";
                    namespace = "gateway";
                    sectionName = "websecure";
                  }
                ];
                hostnames = [ "pihole.vansleen.dev" ];
                rules = [
                  {
                    name = "root-admin-rewrite";
                    matches = [
                      {
                        path = {
                          type = "Exact";
                          value = "/";
                        };
                      }
                    ];
                    filters = [
                      {
                        type = "URLRewrite";
                        urlRewrite.path = {
                          type = "ReplaceFullPath";
                          replaceFullPath = "/admin/";
                        };
                      }
                    ];
                    backendRefs = [
                      {
                        name = "pihole-web";
                        port = 80;
                      }
                    ];
                  }
                  {
                    name = "catch-all";
                    backendRefs = [
                      {
                        name = "pihole-web";
                        port = 80;
                      }
                    ];
                  }
                ];
              };

              deployments.pihole.spec = {
                replicas = 1;
                strategy.type = "Recreate";
                selector.matchLabels.app = "pihole";
                template = {
                  metadata = {
                    labels.app = "pihole";
                    annotations."checksum/unbound-config" = builtins.hashString "sha256" unbound-config;
                  };
                  spec = lib.mkMerge [
                    pihole.podSpec
                    exporter.podSpec
                    unbound.podSpec
                    {
                      hostNetwork = true;
                      # fsGroup applies to all supported volumes in this
                      # pod. It is Pi-hole's gid: its PVCs and the
                      # /var/log, /run and /tmp emptyDirs are group-owned
                      # by it. Unbound keeps working on its volume via
                      # the supplemental fsGroup membership kubelet
                      # grants every container in the pod. Always (not
                      # OnRootMismatch): the PVCs were created under
                      # uid 1000/fsGroup 10553 and kubelet skips
                      # re-grouping an already-mounted volume under
                      # OnRootMismatch, leaving Pi-hole (10555) with
                      # no write access. Always re-groups and re-modes
                      # (0664) on every start, so no manual chown
                      # migration is needed; rolling back to the old
                      # spec re-groups to 10553 the same way.
                      securityContext = {
                        fsGroup = piholeGid;
                        fsGroupChangePolicy = "Always";
                      };
                      automountServiceAccountToken = false;
                      dnsPolicy = "Default";
                      containers = {
                        pihole = {
                          args = [ "no-daemon" ];
                          resources.requests = {
                            cpu = "50m";
                            memory = "96Mi";
                          };
                          # Root start required on this stack: k3s's
                          # containerd seeds no ambient capabilities
                          # for non-root processes (CapAmb stays
                          # empty), so the launcher's setpriv
                          # drop+ambient raise for FTL needs a root
                          # start. FTL and the cron supervisor drop
                          # to piholeUid immediately; only this setup
                          # shell is transiently root. With
                          # allowPrivilegeEscalation=false
                          # (no_new_privs) that launcher is the only
                          # privilege path: no setuid/file-cap regain
                          # is possible afterwards, and ambient caps
                          # survive exec under no_new_privs.
                          securityContext = {
                            runAsUser = 0;
                            runAsGroup = 0;
                            allowPrivilegeEscalation = false;
                            seccompProfile.type = "RuntimeDefault";
                            # SETUID/SETGID: launcher drop only. The
                            # rest are FTL's ambient set (see runtime).
                            capabilities.add = [
                              "SETUID"
                              "SETGID"
                              "NET_BIND_SERVICE"
                              "NET_RAW"
                              "NET_ADMIN"
                              # Lets unprivileged FTL keep misc_nice=-20.
                              "SYS_NICE"
                            ];
                          };
                          readinessProbe.tcpSocket.port = "dns-tcp";
                          env = {
                            TZ.value = "America/New_York";
                            FTLCONF_dns_interface.value = "end0";
                            FTLCONF_database_MAXDBDAYS.value = "14";
                            FTLCONF_dhcp_active.value = lib.mkIf dhcp "true";
                            FTLCONF_dhcp_start.value = "192.168.1.10";
                            FTLCONF_dhcp_end.value = "192.168.1.150";
                            FTLCONF_dhcp_router.value = "192.168.1.1";
                            FTLCONF_dhcp_netmask.value = "255.255.255.0";
                            FTLCONF_dhcp_leaseTime.value = "24h";
                            FTLCONF_dhcp_multiDNS.value = "false";
                            FTLCONF_dhcp_logging.value = "true";
                            FTLCONF_dns_upstreams.value = "127.0.0.1#15335";
                            FTLCONF_dns_dnssec.value = "false"; # handled by unbound
                            FTLCONF_dns_listeningMode.value = "all";
                            FTLCONF_files_log_ftl.value = "/var/log/pihole/FTL.log";
                            FTLCONF_files_log_dnsmasq.value = "/var/log/pihole/pihole.log";
                            FTLCONF_files_log_webserver.value = "/var/log/pihole/webserver.log";
                            FTLCONF_misc_nice.value = "-20";
                            FTLCONF_webserver_port.value = "18080";
                            FTLCONF_webserver_session_timeout.value = "${toString (14 * 24 * 60 * 60)}";
                          };
                          envFrom = [
                            { secretRef.name = secret-name; }
                          ];
                          ports = {
                            dns-tcp = {
                              containerPort = 53;
                              protocol = "TCP";
                            };
                            dns-udp = {
                              containerPort = 53;
                              protocol = "UDP";
                            };
                            dhcp-udp = lib.mkIf dhcp {
                              containerPort = 67;
                              protocol = "UDP";
                            };
                            http.containerPort = 18080;
                          };
                          volumeMounts = {
                            "/etc/pihole".name = "pihole-etc";
                            "/etc/dnsmasq.d".name = "dnsmasq";
                            "/var/log".name = "pihole-log";
                            "/run".name = "pihole-run";
                            "/tmp".name = "pihole-tmp";
                          };
                        };
                        unbound = {
                          resources.requests = {
                            cpu = "25m";
                            memory = "48Mi";
                          };
                          securityContext.seccompProfile.type = "RuntimeDefault";

                          ports.unbound.containerPort = 15335;
                          volumeMounts = {
                            "/etc/unbound/unbound.conf" = {
                              name = "unbound-conf";
                              subPath = "unbound.conf";
                            };
                            "/var/lib/unbound".name = "unbound-state";
                          };
                        };
                        unbound-exporter = {
                          securityContext.seccompProfile.type = "RuntimeDefault";
                          resources.requests = {
                            cpu = "10m";
                            memory = "32Mi";
                          };
                          args = [
                            "-unbound.ca="
                            "-unbound.cert="
                            "-unbound.host=tcp://127.0.0.1:15336"
                            "-unbound.key="
                            "-web.listen-address=:9167"
                          ];
                          ports.metrics.containerPort = 9167;
                        };
                      };
                      volumes =
                        lib.genAttrs claims (name: {
                          persistentVolumeClaim.claimName = name;
                        })
                        // {
                          unbound-conf.configMap.name = "unbound-conf";
                          pihole-log.emptyDir = { };
                          pihole-run.emptyDir = { };
                          pihole-tmp.emptyDir = { };
                        };
                    }
                  ];
                };
              };

              services.pihole-unbound-metrics.spec = {
                selector.app = "pihole";
                ports.metrics = {
                  port = 9167;
                  targetPort = "metrics";
                };
              };

              services.pihole-web.spec = {
                selector.app = "pihole";
                ports.http = {
                  port = 80;
                  targetPort = "http";
                };
              };
            };
          };
        };
    };
}
