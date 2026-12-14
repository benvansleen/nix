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
            && builtins.hasAttr name (host.config.modules.k3s.packages or { })
          ) self.nixosConfigurations;
          nodes = map (host: host.config.networking.hostName) (builtins.attrValues targets);
          packages = lib.mapAttrs (_: host: host.config.modules.k3s.packages.${name}) targets;
          command = pkg: if executable == null then lib.getExe pkg else lib.getExe' pkg executable;
          multi = builtins.length nodes > 1;
          revision = builtins.substring 0 16 (
            builtins.hashString "sha256" (builtins.toJSON (lib.mapAttrs (_: command) packages))
          );
          directory = "k3s-nix/${name}-${revision}";
          pathsFor =
            pkgs: pkg:
            let
              closure = pkgs.closureInfo { rootPaths = [ pkg ]; };
            in
            lib.splitString "\n" (lib.removeSuffix "\n" (builtins.readFile "${closure}/store-paths"));
          # Hosts sharing a package also share its closure. Keep first-seen
          # order stable because the manifest numbers mounts by position.
          roots = lib.unique (builtins.attrValues packages);
          allPaths = pkgs: lib.unique (lib.concatMap (pathsFor pkgs) roots);
          # A pod has identical mount destinations on every architecture. Resolve
          # native inputs on the host and leave foreign store paths empty.
          projection =
            pkgs: pkg:
            let
              key = path: builtins.unsafeDiscardStringContext (builtins.baseNameOf path);
              native = lib.genAttrs (map key (pathsFor pkgs pkg)) (_: true);
              empty = pkgs.runCommand "empty-store-path" { } "mkdir $out";
            in
            pkgs.linkFarm "k3s-${name}" (
              [
                {
                  name = "entrypoint";
                  path = command pkg;
                }
              ]
              ++ map (path: {
                name = key path;
                path = if builtins.hasAttr (key path) native then path else empty;
              }) (allPaths pkgs)
            );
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
          # Registration must not depend on discovery: each host reads the other
          # hosts' registrations when building the multi-architecture projection.
          nixosModule =
            { config, pkgs, ... }:
            let
              pkg = config.modules.k3s.packages.${name};
              closure = pkgs.closureInfo { rootPaths = [ pkg ]; };
              check = pkgs.runCommand "check-k3s-${name}" { } ''
                entry=${lib.escapeShellArg (command pkg)}
                if [[ ! -f "$entry" || ! -x "$entry" ]]; then
                  echo "${name}: missing or non-executable entrypoint: $entry" >&2
                  exit 1
                fi
                while IFS= read -r path; do
                  if [[ ! -d "$path" ]]; then
                    echo "${name}: hostPath requires a directory: $path" >&2
                    exit 1
                  fi
                done < ${closure}/store-paths
                touch "$out"
              '';
            in
            {
              modules.k3s.packages.${name} = package pkgs;
              system.checks = lib.mkIf config.services.k3s.enable [ check ];
              system.extraDependencies = lib.mkIf (config.services.k3s.enable && !multi) [ pkg ];
              environment.etc."k3s-nix/${name}" = lib.mkIf (config.services.k3s.enable && multi) {
                target = directory;
                source = projection pkgs pkg;
              };
            };
          podSpec =
            pkgs:
            assert lib.assertMsg (nodes != [ ]) "No enabled k3s node imports the nixosModule for ${name}";
            let
              images = lib.unique (map sandbox (builtins.attrValues targets));
              entrypoint = "/etc/${directory}/entrypoint";
              mounts =
                lib.imap0 (i: path: {
                  name = "nix-${name}-${toString i}";
                  inherit path;
                  source = if multi then "/etc/${directory}/${builtins.baseNameOf path}" else path;
                  type = "Directory";
                }) (allPaths pkgs)
                ++ lib.optional multi {
                  name = "nix-${name}-entry";
                  path = entrypoint;
                  source = entrypoint;
                  type = "File";
                };
            in
            (
              if !multi then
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
              volumes = builtins.listToAttrs (
                map (
                  m:
                  lib.nameValuePair m.name {
                    hostPath = {
                      path = m.source;
                      inherit (m) type;
                    };
                  }
                ) mounts
              );
              containers.${name} = {
                # Reuse the k3s sandbox image; the command comes entirely from the host.
                image =
                  if builtins.length images == 1 then
                    builtins.head images
                  else
                    throw "Mismatched k3s sandbox images for ${name}";
                imagePullPolicy = "IfNotPresent";
                command = [
                  (if multi then entrypoint else command (builtins.head (builtins.attrValues packages)))
                ];
                volumeMounts = builtins.listToAttrs (
                  map (
                    m:
                    lib.nameValuePair (builtins.unsafeDiscardStringContext m.path) {
                      inherit (m) name;
                      readOnly = true;
                    }
                  ) mounts
                );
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
