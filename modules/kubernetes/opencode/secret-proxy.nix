{
  self,
  lib,
  k3sRegistry,
  ...
}:

let
  namespace = "opencode";
  labels.app = "secret-proxy";
  name = "secret-proxy-secrets";
  # Only intercepted HTTPS requests matching a configured CONNECT host
  # receive credentials; upstream and secret are fixed here. Secret values live
  # in the proxy-only Kubernetes Secret (SOPS on the k3s server), never
  # in these routes.
  routes = [
    {
      Name = "github";
      Host = "api.github.com";
      Path = "/";
      PathPrefix = true;
      Method = "*";
      Secret = "github-token";
      Prefix = "Bearer ";
    }
  ];
  proxyConfig = {
    "config.json" = builtins.toJSON { Routes = routes; };
    "ca.crt" = builtins.readFile ./secret-proxy-ca.crt;
  };
  proxy = self.lib.mkNixContainer {
    name = labels.app;
    runtime = {
      certificates = true;
      account = {
        name = "proxy";
        group = "proxy";
        uid = 65534;
        gid = 65534;
        home = "/tmp";
      };
    };
    package = pkgs: pkgs.local.secret-proxy;
  };
  tcp = port: {
    inherit port;
    protocol = "TCP";
  };
in
{
  flake.modules = {
    nixos.k3s-opencode =
      { config, pkgs, ... }:
      {
        config = lib.mkIf config.modules.k3s.opencode.enable (proxy.nixosModule { inherit pkgs; });
      };

    nixos."k3s/server" =
      { config, lib, ... }:
      {
        config = lib.mkIf (config.services.k3s.enable && config.services.k3s.role == "server") {
          sops.secrets = {
            secret_proxy_ca_key = { };
            secret_proxy_github_token = { };
          };
          modules.k3s.secrets = [
            {
              inherit namespace;
              inherit name;
              # Only key material and provider tokens are SOPS secrets.
              # The CA certificate is public: it lives in git
              # (secret-proxy-ca.crt) and reaches the proxy via ConfigMap.
              dataFromSops = {
                "ca.key" = config.sops.secrets.secret_proxy_ca_key.path;
                "github-token" = config.sops.secrets.secret_proxy_github_token.path;
              };
            }
          ];
        };
      };

    kubernetes.secret-proxy =
      { config, ... }:
      let
        inherit (config.modules.opencode) nodes;
        # Kata is only scheduled where every registered node supports it.
        useKata =
          config.modules.kata.enable
          && lib.all (
            node:
            builtins.elem "katacontainers.io/kata-runtime=true"
              k3sRegistry.hosts.${node}.config.modules.k3s.nodeLabels
          ) nodes;
        kataNamespaces = map (node: "opencode-kata-${node}") nodes;
      in
      {
        config = lib.mkIf config.modules.opencode.enable {
          workloadControllers."${namespace}/${proxy.name}".containers = [ proxy.name ];
          applications.opencode.resources = {
            configMaps.secret-proxy-config.data = proxyConfig;
            deployments.${proxy.name}.spec = {
              replicas = 1;
              strategy.type = "Recreate";
              selector.matchLabels = labels;
              template = {
                metadata.labels = labels;
                # The proxy reads routes and its signing certificate at startup.
                metadata.annotations."opencode.vansleen.dev/proxy-config" = builtins.hashString "sha256" (
                  builtins.toJSON proxyConfig
                );
                spec = lib.mkMerge [
                  proxy.podSpec
                  (lib.mkIf useKata { runtimeClassName = "kata-qemu"; })
                  {
                    automountServiceAccountToken = false;
                    enableServiceLinks = false;
                    securityContext = {
                      fsGroup = 65534;
                      seccompProfile.type = "RuntimeDefault";
                    };
                    volumes = {
                      config.configMap = {
                        name = "secret-proxy-config";
                        defaultMode = 292; # 0444: routes carry no secret values.
                      };
                      secrets.secret = {
                        secretName = name;
                        defaultMode = 288; # 0440: pod group (fsGroup) may read.
                      };
                    };
                    containers.${proxy.name} = {
                      env = {
                        SECRET_PROXY_CONFIG.value = "/config/config.json";
                        SECRET_PROXY_SECRETS.value = "/secrets";
                        SECRET_PROXY_CA_CERT.value = "/config/ca.crt";
                        SECRET_PROXY_CA_KEY.value = "/secrets/ca.key";
                        BROKER_ADDR.value = ":8080";
                        MITM_ADDR.value = ":8081";
                      };
                      volumeMounts = {
                        "/config" = {
                          name = "config";
                          readOnly = true;
                        };
                        "/secrets" = {
                          name = "secrets";
                          readOnly = true;
                        };
                      };
                      ports.broker.containerPort = 8080;
                      ports.mitm.containerPort = 8081;
                      readinessProbe.httpGet = {
                        path = "/healthz";
                        port = "broker";
                      };
                      livenessProbe.httpGet = {
                        path = "/healthz";
                        port = "broker";
                      };
                      resources = {
                        requests = {
                          cpu = "25m";
                          memory = "32Mi";
                        };
                        limits = {
                          cpu = "500m";
                          memory = "256Mi";
                        };
                      };
                    };
                  }
                ];
              };
            };
            services.${proxy.name}.spec = {
              selector = labels;
              ports.broker = {
                port = 8080;
                targetPort = "broker";
              };
              ports.mitm = {
                port = 8081;
                targetPort = "mitm";
              };
            };
            networkPolicies.${proxy.name}.spec = {
              podSelector.matchLabels = labels;
              policyTypes = [
                "Ingress"
                "Egress"
              ];
              ingress = [
                {
                  from = [
                    {
                      namespaceSelector.matchExpressions = [
                        {
                          key = "kubernetes.io/metadata.name";
                          operator = "In";
                          values = kataNamespaces;
                        }
                      ];
                      podSelector.matchLabels.app = "worker";
                    }
                  ];
                  ports = [
                    (tcp 8080)
                    (tcp 8081)
                  ];
                }
              ];
              egress = import ./_lib/egress.nix;
            };
          };
        };
      };
  };
}
