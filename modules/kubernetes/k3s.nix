{ self, lib, ... }:

{
  flake.modules.kubernetes.k3s =
    { lib, ... }:
    {
      imports = with self.modules.kubernetes; [
        cert-manager
        descheduler
        gateway
        longhorn
        monitoring
        nginx
        opencode
        pihole
        searx
        tailscale-operator
      ];

      nixidy = {
        target = {
          rootPath = "./manifests/k3s";
          repository = "";
          branch = "";
        };
        defaults.helm.transformer = map (
          lib.kube.removeLabels [
            "app.kubernetes.io/version"
            "helm.sh/chart"
          ]
        );
      };

      modules = {
        cert-manager.enable = true;
        descheduler.enable = true;
        gateway.enable = true;
        longhorn.enable = true;
        monitoring.enable = true;
        monitoring.grafana.dashboards = {
          node-exporter-full = {
            id = 1860;
            revision = 46;
            hash = "sha256-5Y3cXcU11MkB+U2pZIvD49Wue2946Y4YW86LKJlhzqM=";
          };
          traefik = {
            id = 17347;
            revision = 9;
            hash = "sha256-75wQgoN+rIQO4LENbAxTWDHSgKpGsNaaUAPgATekFyc=";
          };
          unbound = {
            id = 9604;
            revision = 2;
            hash = "sha256-rDwPBgOPBpjVwWLm0S0+T7wpAvm1Y8KSr6EQAaWafnw=";
          };
        };
        nginx.enable = false;
        opencode = {
          enable = true;
          homeDir = self.constants.users.ben.home;
        };
        pihole.enable = true;
        searx.enable = true;
        tailscale-operator.enable = true;
      };
    };

  flake.lib =
    let
      quickNodeFailureTolerations = [
        {
          key = "node.kubernetes.io/not-ready";
          operator = "Exists";
          effect = "NoExecute";
          tolerationSeconds = 30;
        }
        {
          key = "node.kubernetes.io/unreachable";
          operator = "Exists";
          effect = "NoExecute";
          tolerationSeconds = 30;
        }
      ];

      spreadAcrossNodes = labels: [
        {
          maxSkew = 1;
          topologyKey = "kubernetes.io/hostname";
          whenUnsatisfiable = "ScheduleAnyway";
          labelSelector.matchLabels = labels;
        }
      ];

      preferPerformanceNodes = {
        nodeAffinity.preferredDuringSchedulingIgnoredDuringExecution = [
          {
            weight = 100;
            preference.matchExpressions = [
              {
                key = "node.vansleen.dev/tier";
                operator = "In";
                values = [ "performance" ];
              }
            ];
          }
        ];
      };

    in
    {
      # Traefik documents its supported Gateway API release in the packaged chart.
      # Fail on ambiguous or missing versions rather than guessing during an update.
      gatewayApiSource =
        pkgs: chart:
        let
          matches = builtins.split "gateway-api/releases/download/(v[0-9]+[.][0-9]+[.][0-9]+)/standard-install[.]yaml" (
            builtins.readFile "${chart}/README.md"
          );
          versions = lib.unique (map builtins.head (builtins.filter builtins.isList matches));
          rev = builtins.head versions;
        in
        assert lib.assertMsg (
          builtins.length versions == 1
        ) "Expected one Gateway API release in ${chart.name}/README.md";
        pkgs.fetchFromGitHub {
          owner = "kubernetes-sigs";
          repo = "gateway-api";
          inherit rev;
          # Prevent a cached fixed-output path from masking a revision change.
          name = "gateway-api-${rev}";
          hash = "sha256-gZ4vp7BgHaej34AYy70wVYA5Ha/P5/3sn2BR0Kv6LoU=";
        };

      mkNixContainer =
        {
          name,
          package,
          executable ? null,
        }:
        let
          targets = lib.filterAttrs (
            _: host:
            (host.config.services.k3s.enable or false)
            && builtins.hasAttr name (host.config.modules.k3s.storeViews or { })
          ) self.nixosConfigurations;
          nodes = map (host: host.config.networking.hostName) (builtins.attrValues targets);
          views = lib.mapAttrs (_: host: host.config.modules.k3s.storeViews.${name}) targets;
          revision = builtins.substring 0 16 (
            builtins.hashString "sha256" (builtins.toJSON (lib.mapAttrs (_: view: view.outPath) views))
          );
          directory = "k3s-nix/${name}-${revision}";
          volume = "nix-${name}";
          # A normal store output keeps the view tied to the NixOS generation.
          # Reflink when possible; auto-optimise-store can deduplicate copies.
          storeView =
            pkgs:
            let
              pkg = package pkgs;
              entry = if executable == null then lib.getExe pkg else lib.getExe' pkg executable;
              closure = pkgs.closureInfo { rootPaths = [ pkg ]; };
            in
            pkgs.runCommandLocal "k3s-${name}-store-view" { } ''
              entry=${lib.escapeShellArg entry}
              if [[ ! -f "$entry" || ! -x "$entry" ]]; then
                echo "${name}: missing or non-executable entrypoint: $entry" >&2
                exit 1
              fi
              mkdir "$out"
              while IFS= read -r path; do
                cp -a --reflink=auto "$path" "$out/"
              done < ${closure}/store-paths
              ln -s "$entry" "$out/entrypoint"
            '';
          sandbox =
            host:
            let
              k3s = host.config.services.k3s.package;
              images = lib.splitString "\n" (builtins.readFile "${k3s.src}/scripts/airgap/image-list.txt");
            in
            lib.findSingle (lib.hasInfix "/mirrored-pause:") (throw "No pause image in ${k3s.name} image list")
              (throw "Multiple pause images in ${k3s.name} image list")
              images;
        in
        {
          # Register independently of discovery to avoid cross-host recursion.
          nixosModule = { config, pkgs, ... }: {
            modules.k3s.storeViews.${name} = storeView pkgs;
            environment.etc."k3s-nix/${name}" = lib.mkIf config.services.k3s.enable {
              target = directory;
              source = config.modules.k3s.storeViews.${name};
            };
          };
          podSpec =
            assert lib.assertMsg (nodes != [ ]) "No enabled k3s node imports the nixosModule for ${name}";
            let
              images = lib.unique (map sandbox (builtins.attrValues targets));
            in
            (
              if builtins.length nodes == 1 then
                { nodeSelector."kubernetes.io/hostname" = builtins.head nodes; }
              else
                {
                  affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution = {
                    nodeSelectorTerms = [
                      {
                        matchExpressions = [
                          {
                            key = "kubernetes.io/hostname";
                            operator = "In";
                            values = nodes;
                          }
                        ];
                      }
                    ];
                  };
                }
            )
            // {
              volumes.${volume}.hostPath = {
                path = "/etc/${directory}";
                type = "Directory";
              };
              containers.${name} = {
                # Reuse the k3s sandbox image; the command comes entirely from the host.
                image =
                  if builtins.length images == 1 then
                    builtins.head images
                  else
                    throw "Mismatched k3s sandbox images for ${name}";
                imagePullPolicy = "IfNotPresent";
                command = [ "/nix/store/entrypoint" ];
                volumeMounts."/nix/store" = {
                  name = volume;
                  readOnly = true;
                };
              };
            };
        };

      performanceFavoredPodSpec = labels: {
        affinity = preferPerformanceNodes;
        tolerations = quickNodeFailureTolerations;
        topologySpreadConstraints = spreadAcrossNodes labels;
      };
    };
}
