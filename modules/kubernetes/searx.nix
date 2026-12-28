{ self, ... }:

let
  namespace = "searx";
  secret-name = "searxng-secret";
  hostname = "searx.vansleen.dev";
  searx = self.lib.mkNixContainer {
    name = "searx";
    package =
      pkgs:
      let
        python = pkgs.python3.withPackages (ps: [
          pkgs.searxng
          ps.gunicorn
        ]);
      in
      pkgs.writeShellApplication {
        name = "searxng-server";
        text = ''
          export SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
          exec ${python}/bin/python -m gunicorn --bind 0.0.0.0:8080 \
            --threads 4 --timeout 60 searx.webapp:app
        '';
      };
  };
in
{
  flake.modules = {
    nixos.k3s.imports = [ searx.nixosModule ];
    nixos.k3s-searx =
      { config, lib, ... }:
      {
        options.modules.k3s-searx = with lib; {
          enable = mkEnableOption "k3s SearxNG secret";
        };

        config = lib.mkIf config.modules.k3s-searx.enable {
          modules.k3s.secrets = [
            {
              inherit namespace;
              name = secret-name;
              dataFromSops.SEARXNG_SECRET = config.sops.secrets.searx_secretkey.path;
            }
          ];
        };
      };

    kubernetes.searx =
      {
        config,
        lib,
        pkgs,
        ...
      }:
      {
        options.modules.searx = with lib; {
          enable = mkEnableOption "SearxNG";
        };

        config =
          let
            podLabels = {
              app = "searx";
            };
            healthCheck = {
              path = "/healthz";
              port = "http";
            };
            settings = builtins.readFile (
              (pkgs.formats.yaml { }).generate "settings.yml" {
                use_default_settings.engines.remove = [
                  "ahmia"
                  "torch"
                ];
                server = {
                  # SearXNG reads SEARXNG_SECRET directly from the pod environment.
                  base_url = "https://${hostname}/";
                  image_proxy = true;
                };
                search.formats = [
                  "html"
                  "json"
                ];
                engines = [
                  # Brave Web cloaks result URLs (searxng/searxng#6967).
                  {
                    name = "brave";
                    disabled = true;
                  }
                  {
                    name = "bing";
                    disabled = false;
                  }
                  {
                    name = "mwmbl";
                    disabled = false;
                  }
                ];
                ui = {
                  default_locale = "en";
                  query_in_title = false;
                  center_alignment = true;
                  default_theme = "simple";
                  theme_args.simple_style = "auto";
                  hotkeys = "vim";
                };
                # SearXNG replaces the entire plugin map when overriding defaults.
                plugins =
                  lib.genAttrs
                    (map (name: "searx.plugins.${name}.SXNGPlugin") [
                      "calculator"
                      "infinite_scroll"
                      "hash_plugin"
                      "self_info"
                      "unit_converter"
                      "hostnames"
                      "time_zone"
                      "tracker_url_remover"
                    ])
                    (_: {
                      active = true;
                    })
                  // {
                    "searx.plugins.oa_doi_rewrite.SXNGPlugin".active = false;
                    "searx.plugins.tor_check.SXNGPlugin".active = false;
                  };
              }
            );
          in
          lib.mkIf config.modules.searx.enable {
            nixidy.applicationImports = lib.mkIf config.modules.gateway.enable [ ./_generated/traefik.nix ];

            workloadControllers."${namespace}/searx".containers = [ searx.name ];
            applications.searx = {
              inherit namespace;
              createNamespace = true;

              resources = {
                configMaps.searxng-settings.data."settings.yml" = settings;

                deployments.searx.spec = {
                  replicas = 2;
                  selector.matchLabels = podLabels;
                  template = {
                    metadata.labels = podLabels;
                    metadata.annotations."checksum/settings" = builtins.hashString "sha256" settings;
                    spec = lib.mkMerge [
                      (self.lib.performanceFavoredPodSpec podLabels)
                      searx.podSpec
                      {
                        automountServiceAccountToken = false;
                        securityContext = {
                          runAsUser = 977;
                          runAsGroup = 977;
                          fsGroup = 977;
                        };
                        containers.searx = {
                          resources.requests = {
                            cpu = "50m";
                            memory = "192Mi";
                          };
                          env = {
                            HOME.value = "/tmp";
                            SEARXNG_SETTINGS_PATH.value = "/etc/searxng/settings.yml";
                            SEARXNG_CACHE_PATH.value = "/tmp/cache";
                          };
                          readinessProbe.httpGet = healthCheck;
                          livenessProbe = {
                            httpGet = healthCheck;
                            initialDelaySeconds = 30;
                            periodSeconds = 30;
                            timeoutSeconds = 5;
                          };
                          envFrom = [
                            { secretRef.name = secret-name; }
                          ];
                          ports.http.containerPort = 8080;
                          volumeMounts."/tmp".name = "tmp";
                          volumeMounts."/etc/searxng/settings.yml" = {
                            name = "settings";
                            subPath = "settings.yml";
                          };
                        };
                        volumes.settings.configMap.name = "searxng-settings";
                        volumes.tmp.emptyDir = { };
                      }
                    ];
                  };
                };

                services.searx.spec = {
                  selector = podLabels;
                  ports.http = {
                    port = 80;
                    targetPort = "http";
                  };
                };

                httpRoutes.searx.spec = lib.mkIf config.modules.gateway.enable {
                  parentRefs = [
                    {
                      name = "public";
                      namespace = "gateway";
                      sectionName = "websecure";
                    }
                  ];
                  hostnames = [ hostname ];
                  rules = [
                    {
                      backendRefs = [
                        {
                          name = "searx";
                          port = 80;
                        }
                      ];
                    }
                  ];
                };
              };
            };
          };
      };
  };
}
