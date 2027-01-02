{ self, ... }:

{
  flake.modules.kubernetes.gateway =
    {
      config,
      lib,
      charts,
      pkgs,
      ...
    }:
    {
      options.modules.gateway = with lib; {
        enable = mkEnableOption "k3s HTTPS gateway";
      };

      config =
        let
          cfg = config.modules.gateway;
          gatewayApi = self.lib.gatewayApiSource pkgs charts.traefik.traefik;
          # Follow upstream's experimental bundle, including the safe-upgrade policy.
          bundle = pkgs.runCommand "gateway-api-experimental.yaml" { } ''
            ${pkgs.kubectl}/bin/kubectl kustomize ${gatewayApi}/config/crd/experimental > "$out"
          '';
          domain = "vansleen.dev";
          secretName = "gateway-vansleen-dev-tls";
          minTlsVersion = "VersionTLS13";
          # Post-quantum hybrid key exchanges only, per Traefik's
          # harvest-now-decrypt-later warnings. Pure MLKEM1024 is
          # omitted: it is not enabled by default upstream.
          pqCurvePreferences = [
            "X25519MLKEM768"
            "SecP256r1MLKEM768"
            "SecP384r1MLKEM1024"
          ];
          traefikPodSpec = self.lib.performanceFavoredPodSpec { "app.kubernetes.io/name" = "traefik"; };
        in
        lib.mkIf cfg.enable {
          nixidy.applicationImports = [
            ./_generated/gateway-api.nix
            ./_generated/traefik.nix
          ]
          ++ lib.optionals config.modules.cert-manager.enable [ ./_generated/cert-manager.nix ];

          applications.gateway = {
            namespace = "gateway";
            createNamespace = true;
            yamls = [ (builtins.readFile bundle) ];

            helm.releases.traefik = {
              chart = charts.traefik.traefik;
              values = traefikPodSpec // {
                # The ScheduleAnyway topology spread in
                # performanceFavoredPodSpec is only a scoring preference —
                # both replicas landed on desktop after rollout. Require
                # anti-affinity so replicas never share a node; with one
                # node up, the second replica stays pending by design.
                affinity = traefikPodSpec.affinity // {
                  podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution = [
                    {
                      topologyKey = "kubernetes.io/hostname";
                      labelSelector.matchLabels = {
                        "app.kubernetes.io/name" = "traefik";
                      };
                    }
                  ];
                };
                # Drop (rather than reject) headers whose names alias
                # Traefik-managed headers (e.g. X_Auth_User), so
                # backends deriving variable names from header names
                # cannot be spoofed. Global default: applies to every
                # entrypoint without its own strategy (web, websecure,
                # traefik, metrics).
                global.aliasHeadersStrategy = "delete";

                deployment = {
                  # Two replicas, spread across nodes by the topology
                  # constraint in performanceFavoredPodSpec above, so one
                  # node loss does not take the gateway down with it.
                  replicas = 2;

                  # Lowered from the chart default (60s) so the stuck-pod
                  # reaper can force-delete a wedged pod sooner; the chart's
                  # surge-first rolling update (maxUnavailable 0) means the
                  # replacement is already serving before this pod drains.
                  terminationGracePeriodSeconds = 15;
                };

                # Backend TLS (Traefik -> backends): TLS 1.3 with
                # post-quantum key exchange only.
                serversTransport = {
                  minVersion = minTlsVersion;
                  curvePreferences = pqCurvePreferences;
                };
                tcpServersTransport = {
                  tls.minVersion = minTlsVersion;
                  tls.curvePreferences = pqCurvePreferences;
                };

                # Default TLSOption for CRD routers (e.g. the dashboard
                # IngressRoute). Gateway listeners ignore this in
                # Traefik >= 3.8 and need tls.options instead (below).
                tlsOptions.default = {
                  minVersion = minTlsVersion;
                  curvePreferences = pqCurvePreferences;
                };

                providers = {
                  kubernetesCRD = {
                    enabled = true;
                    # Collision-safe generated names (namespace-aware).
                    # No @kubernetescrd references exist in this repo,
                    # so the rename breaks nothing internal.
                    safeNaming = true;
                  };
                  kubernetesIngress.enabled = false;
                  kubernetesGateway.enabled = true;
                };

                gatewayClass = {
                  enabled = true;
                  name = "traefik";
                };

                gateway = {
                  enabled = true;
                  name = "public";
                  listeners = {
                    websecure = {
                      port = 8443;
                      hostname = "*.${domain}";
                      protocol = "HTTPS";
                      namespacePolicy.from = "All";
                      certificateRefs = [
                        { name = secretName; }
                      ];
                      options = {
                        "traefik.io/tls-min-version" = minTlsVersion;
                        "traefik.io/tls-curve-preferences" = lib.concatStringsSep "," pqCurvePreferences;
                      };
                    };
                    # *.${domain} does not match two-level names like
                    # desktop.opencode.${domain}.
                    websecure-opencode = {
                      port = 8443;
                      hostname = "*.opencode.${domain}";
                      protocol = "HTTPS";
                      namespacePolicy.from = "All";
                      certificateRefs = [
                        { name = secretName; }
                      ];
                      options = {
                        "traefik.io/tls-min-version" = minTlsVersion;
                        "traefik.io/tls-curve-preferences" = lib.concatStringsSep "," pqCurvePreferences;
                      };
                    };
                    # Sandbox routes from the opencode-dev namespace;
                    # confined to this hostname by the admission guard
                    # in opencode/dev.nix.
                    websecure-opencode-dev = {
                      port = 8443;
                      hostname = "*.opencode-dev.${domain}";
                      protocol = "HTTPS";
                      namespacePolicy.from = "All";
                      certificateRefs = [
                        { name = secretName; }
                      ];
                      options = {
                        "traefik.io/tls-min-version" = minTlsVersion;
                        "traefik.io/tls-curve-preferences" = lib.concatStringsSep "," pqCurvePreferences;
                      };
                    };
                  };
                };

                service = {
                  spec = {
                    type = "LoadBalancer";
                    loadBalancerClass = "tailscale";
                  };

                  # Route through the HA ProxyGroup (see
                  # tailscale-operator.nix) instead of a single operator
                  # proxy pod; hostname names the shared Tailscale Service.
                  #
                  # MIGRATION (one-time, before first apply of this change):
                  # the live Service is a standalone L3 ingress that the
                  # operator will not migrate in place — its standalone
                  # reconciler ignores Services carrying this annotation and
                  # never cleans up the old StatefulSet, device, or
                  # finalizer. Delete the Service first while it is still
                  # unannotated so the standalone cleanup runs, then apply:
                  #   kubectl -n gateway delete service traefik
                  # Recreation gets a new svc:gateway VIP (MagicDNS name
                  # unchanged); verify status.loadBalancer.ingress changed
                  # before calling the migration done.
                  annotations = {
                    "tailscale.com/hostname" = "gateway";
                    "tailscale.com/proxy-group" = "gateway";
                  };
                };

                metrics.prometheus = {
                  addEntryPointsLabels = true;
                  addRoutersLabels = true;
                  addServicesLabels = true;
                  service.enabled = true;
                };

                ports = {
                  web.expose.default = false;

                  # OpenCode clients long-poll (/wait, ~25s) and hold SSE
                  # streams (15s heartbeats) that iOS parks while the phone
                  # is locked. Idle timeout must stay disabled: the HTTP/2
                  # read-idle timer fires even while heartbeats flow (the
                  # client sends no frames between polls), so a finite
                  # value kills live streams. Parked-connection recycling
                  # is handled by keepAliveMaxTime below instead.
                  websecure = {
                    transport = {
                      respondingTimeouts = {
                        # Bound request uploads on the shared entrypoint.
                        # Long-lived SSE responses only need unbounded writes.
                        readTimeout = "60s";
                        writeTimeout = 0;
                        idleTimeout = 0;
                      };
                      # Recycle connections periodically (Connection: close on
                      # the next request after 5m) so a resurrected connection
                      # cannot wedge indefinitely. Gateway listeners cannot
                      # restrict ALPN to HTTP/1.1 in Traefik 3.8, so bounded
                      # connection lifetime is the available equivalent.
                      keepAliveMaxTime = 300;
                    };

                    # Reject encoded NULs in request paths (never legitimate;
                    # other encoded characters stay allowed for path-bearing
                    # APIs). Any denial also silences the startup warning.
                    http.encodedCharacters.allowEncodedNullCharacter = false;
                  };
                };
              };
            };

            resources = {
              certificates.gateway-vansleen-dev.spec = lib.mkIf config.modules.cert-manager.enable {
                inherit secretName;
                dnsNames = [
                  "*.${domain}"
                  "*.opencode.${domain}"
                  "*.opencode-dev.${domain}"
                ];
                issuerRef = {
                  name = "letsencrypt-cloudflare";
                  kind = "ClusterIssuer";
                };
              };
              ingressRoutes.traefik-dashboard.spec = {
                entryPoints = [ "websecure" ];
                routes = [
                  {
                    match = "Host(`traefik.${domain}`)";
                    services = [
                      {
                        name = "api@internal";
                        kind = "TraefikService";
                      }
                    ];
                  }
                ];
                tls.secretName = secretName;
              };
            };
          };
        };
    };
}
