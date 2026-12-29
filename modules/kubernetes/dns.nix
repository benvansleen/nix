{ self, ... }:

let
  namespace = "dns";
  secret-name = "pihole-webpassword";
  dhcp = true;
  pihole = self.lib.mkNixContainer {
    name = "pihole";
    # The wrapper creates passwd, cron and FHS paths before dropping privileges.
    writableRoot = true;
    package =
      pkgs:
      let
        webroot = pkgs.runCommand "pihole-webroot" { } ''
          mkdir -p "$out/admin"
          cp -r ${pkgs.pihole-web}/share/. "$out/admin/"
        '';
      in
      pkgs.writeShellApplication {
        name = "pihole-server";
        runtimeInputs = with pkgs; [
          bash
          coreutils
          pkgs.pihole
          pihole-ftl
          util-linux
        ];
        text = /* sh */ ''
          export TZDIR=${pkgs.tzdata}/share/zoneinfo
          export SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
          export FTLCONF_webserver_paths_webroot=${webroot}
          export FTLCONF_webserver_paths_webhome=/admin/
          # Match the persisted database and lease ownership from the Pi-hole image.
          mkdir -p /bin /var/log/pihole /run/pihole /tmp /var/www /etc/crontabs /etc/ssl/certs
          ln -sf "$SSL_CERT_FILE" /etc/ssl/certs/ca-certificates.crt
          ln -sf ${pkgs.bash}/bin/bash /bin/sh
          ln -sf ${pkgs.bash}/bin/bash /bin/bash
          ln -sfT ${webroot} /var/www/html
          ln -sfT /run /var/run
          printf '%s\n' 'root:x:0:0:root:/root:/bin/sh' 'pihole:x:1000:1000:Pi-hole:/etc/pihole:/bin/sh' > /etc/passwd
          printf '%s\n' 'root:x:0:' 'pihole:x:1000:' > /etc/group
          chmod 1777 /tmp
          chown 1000:1000 /var/log/pihole /run/pihole /run
          if [ ! -s /etc/pihole/gravity.db ]; then
            chown 1000:1000 /etc/pihole
            setpriv --reuid=1000 --regid=1000 --clear-groups pihole updateGravity
          fi
          setpriv --reuid=1000 --regid=1000 --clear-groups bash -c 'cat > /etc/pihole/versions' <<'EOF'
          CORE_VERSION=v${pkgs.pihole.version}
          WEB_VERSION=v${pkgs.pihole-web.version}
          FTL_VERSION=v${pkgs.pihole-ftl.version}
          EOF
          cat > /etc/crontabs/pihole <<'EOF'
          45 3 * * 0 pihole updateGravity >/var/log/pihole/pihole_updateGravity.log 2>&1
          0 0 * * * pihole flush once quiet
          EOF
          ${pkgs.busybox}/bin/crond -c /etc/crontabs
          caps="+net_bind_service,+net_raw${pkgs.lib.optionalString dhcp ",+net_admin"}"
          exec setpriv --reuid=1000 --regid=1000 --clear-groups \
            --inh-caps="$caps" --ambient-caps="$caps" \
            pihole-FTL no-daemon
        '';
      };
  };
  unbound = self.lib.mkNixContainer {
    name = "unbound";
    package =
      pkgs:
      pkgs.writeShellApplication {
        name = "unbound-entrypoint";
        runtimeInputs = [
          pkgs.coreutils
          pkgs.unbound
        ];
        text = /* sh */ ''
          export SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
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
              tls-cert-bundle: ${self.nixosConfigurations.pi.pkgs.cacert}/etc/ssl/certs/ca-bundle.crt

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
              pods.bind-dns =
                import ../../deployment/bind-local.nix pihole.podSpec.nodeSelector."kubernetes.io/hostname"
                  claims;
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
                      automountServiceAccountToken = false;
                      dnsPolicy = "Default";
                      containers = {
                        pihole = {
                          resources.requests = {
                            cpu = "50m";
                            memory = "96Mi";
                          };
                          securityContext.runAsUser = 0;
                          securityContext.capabilities.add = [
                            "CHOWN"
                            "DAC_OVERRIDE"
                            "SETUID"
                            "SETGID"
                            "SETPCAP"
                            "NET_BIND_SERVICE"
                            "NET_RAW"
                          ]
                          ++ lib.optional dhcp "NET_ADMIN";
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
                          };
                        };
                        unbound = {
                          resources.requests = {
                            cpu = "25m";
                            memory = "48Mi";
                          };
                          # The persistent DNSSEC trust anchor is owned by root.
                          securityContext.runAsUser = 0;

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
                      volumes = {
                        pihole-etc.hostPath = {
                          path = "/etc/pihole";
                          type = "DirectoryOrCreate";
                        };
                        dnsmasq.hostPath = {
                          path = "/etc/dnsmasq.d";
                          type = "DirectoryOrCreate";
                        };
                        unbound-conf.configMap.name = "unbound-conf";
                        unbound-state.hostPath = {
                          path = "/var/lib/unbound";
                          type = "DirectoryOrCreate";
                        };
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
