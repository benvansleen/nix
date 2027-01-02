{
  inputs,
  self,
  lib,
  k3sRegistry,
  ...
}:

let
  base = "/var/lib/opencode/direct";
  publicKeys =
    node:
    let
      raw = (import ./_lib/keys.nix).${node} or { };
      # Strip optional OpenSSH comments before comparing identities.
      keys =
        lib.genAttrs
          [
            "controller"
            "worker"
            "workerNix"
            "host"
          ]
          (
            name:
            let
              # SSH algorithm and curve names, then a 97-byte uncompressed point.
              match =
                builtins.match
                  "(ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhB[A-P][A-Za-z0-9+/]{127}[AQgw]==)([ \t][^\r\n]*)?"
                  (raw.${name} or "");
            in
            if match == null then "" else builtins.head match
          );
      values = builtins.attrValues keys;
    in
    assert lib.assertMsg (!(builtins.elem "" values) && lib.allUnique values)
      "Enroll four distinct ${node} ECDSA P-384 public keys in modules/kubernetes/opencode/_lib/keys.nix";
    keys;
  secretPrefix = node: "kata_${lib.replaceStrings [ "-" ] [ "_" ] node}_";
  account = self.constants.users.ben;
  paths = {
    inherit (account) home;
    root = "${account.home}/.config/nix";
    nvim = "${account.home}/.config/nvim";
    code = "${account.home}/Code";
    workerHome = "${base}/home";
  };
  workspaces = lib.filterAttrs (_: host: host.config.modules.k3s.opencode.enable) k3sRegistry.hosts;
  nodes = builtins.attrNames workspaces;
  # One revision per architecture. Each node selects its own public files;
  # only its namespace's Secret supplies private keys.
  sshFiles =
    role:
    lib.mergeAttrsList (
      map (
        node:
        let
          files = import ./_lib/ssh.nix {
            inherit node;
            keys = publicKeys node;
          };
        in
        lib.mapAttrs' (name: text: lib.nameValuePair "${node}/${name}" text) files.${role}
      ) nodes
    );
  worker = self.lib.mkNixContainer {
    name = "worker";
    runtime = {
      # The secret-proxy CA certificate is public; baking it into the
      # image lets worker shells trust the MITM listener by default.
      # Rotating the CA requires recommitting secret-proxy-ca.crt and
      # redeploying the worker (or overriding SSL_CERT_FILE per shell).
      configFiles = (sshFiles "worker") // {
        # Match Ben's Home Manager identity without mounting host Git credentials.
        gitconfig = lib.generators.toGitINI {
          user = {
            inherit (account) name;
            inherit (inputs.secrets.personal-info) email;
          };
        };
        "secret-proxy/ca.crt" = builtins.readFile ./secret-proxy-ca.crt;
      };
      account = account // {
        home = paths.workerHome;
      };
      certificates = true;
      timezones = true;
      fhs =
        p:
        with p;
        let
          controller = p.local.opencode-controller;
        in
        [
          acl
          attr
          bashInteractive
          coreutils
          curl
          fd
          findutils
          getent
          gh
          git
          (writeShellScriptBin "opencode-git" ''
            exec ${controller}/bin/opencode-git "$@"
          '')
          (writeShellScriptBin "opencode-discover" ''
            exec ${controller}/bin/opencode-discover "$@"
          '')
          (writeShellScriptBin "opencode-pty" ''
            exec ${controller}/bin/opencode-pty "$@"
          '')
          gmp
          gnugrep
          gnused
          hostname
          (writeShellScriptBin "host-diagnostics" /* sh */ ''
            read -r NODE_IP < /tmp/identity/node
            [[ $NODE_IP =~ ^[0-9.]+$ ]] || exit 1
            exec ${openssh}/bin/ssh -T -F /entrypoint/config/"$WORKSPACE_NODE"/ssh_config \
              "kata-nix@$NODE_IP" host-diagnostics
          '')
          jq
          kubectl
          nix
          openssh
          openssl
          procps
          socat
          ripgrep
          util-linux
          zlib
          direnv
          (writeShellScriptBin "opencode-shell" /* sh */ ''
            export XDG_DATA_HOME="$HOME/.local/share"
            export GIT_CONFIG_SYSTEM="''${GIT_CONFIG_SYSTEM:-/entrypoint/config/gitconfig}"
            # Brokered credentials by default (secret-proxy in opencode);
            # cluster-internal traffic bypasses the proxy via NO_PROXY.
            # Share a read-only bundle across simultaneous SSH sessions.
            if [[ -z ''${SSL_CERT_FILE:-} || $SSL_CERT_FILE == /entrypoint/ca-bundle.crt ]]; then
              export SSL_CERT_FILE=${
                runCommand "worker-ca-bundle.crt" { } ''
                  cat ${cacert}/etc/ssl/certs/ca-bundle.crt ${./secret-proxy-ca.crt} > "$out"
                ''
              }
            fi
            export GIT_SSL_CAINFO="''${GIT_SSL_CAINFO:-$SSL_CERT_FILE}"
            export CURL_CA_BUNDLE="''${CURL_CA_BUNDLE:-$SSL_CERT_FILE}"
            export HTTPS_PROXY="''${HTTPS_PROXY:-http://secret-proxy.opencode.svc.cluster.local:8081}"
            export https_proxy="''${https_proxy:-$HTTPS_PROXY}"
            export NO_PROXY="''${NO_PROXY:+$NO_PROXY,}localhost,127.0.0.1,.svc.cluster.local,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,100.64.0.0/10"
            export no_proxy="''${no_proxy:-$NO_PROXY}"
            # gh refuses to run unauthenticated. This placeholder is not a
            # credential: the proxy strips client Authorization headers and
            # injects the real token for configured routes.
            export GH_TOKEN="''${GH_TOKEN:-secret-proxy-brokered}"
            export DIRENV_CONFIG=${writeTextDir "direnvrc" ''
              source ${nix-direnv}/share/nix-direnv/direnvrc
              ${builtins.readFile ./scripts/direnvrc.sh}
            ''}
            ${builtins.readFile ./scripts/shell.sh}
          '')
        ];
    };
    executable = "worker";
    package =
      p:
      p.writeShellScriptBin "worker" ''
        set -eu
        conf=/entrypoint/config/$WORKSPACE_NODE
        ${p.bash}/bin/bash ${./scripts/identity.sh} /identity /tmp/identity key nix
        exec ${p.bash}/bin/bash ${./scripts/worker.sh} "$conf" ${p.openssh}/bin/sshd
      '';
  };
  controller = self.lib.mkNixContainer {
    name = "controller";
    runtime = {
      configFiles = sshFiles "controller";
      account = account // {
        home = "/data";
      };
      certificates = true;
      fhs = p: [
        p.bashInteractive
        p.coreutils
        p.openssh
      ];
    };
    executable = "controller";
    package =
      p:
      p.writeShellScriptBin "controller" ''
        set -eu
        # A missing or misbound volume must never bootstrap an empty history.
        read -r owner < /data/.kata-controller-v1
        db=/data/opencode/opencode.db
        [[ $owner == "$WORKSPACE_NODE" && -s $db && ! -L $db && ! -L /data/opencode ]] || {
          echo "Refusing to start on an unverified controller claim" >&2
          exit 1
        }
        ${p.bash}/bin/bash ${./scripts/identity.sh} /identity /tmp/identity key
        cd /data
        export WORKER_SSH_CONFIG="/entrypoint/config/$WORKSPACE_NODE/ssh_config"
        export WORKSPACE_PATHS=${lib.escapeShellArg (builtins.toJSON paths)}
        export PLAYWRIGHT_BRIDGE=${import ./_lib/playwright-bridge.nix { pkgs = p; }}
        export PREVIEW_CLI=${p.local.preview-publisher}/bin/preview-publisher
        export WORKSPACE_GUIDE=${./guide.md}
        export TAILNET_DOMAIN=${lib.escapeShellArg self.constants.tailscale-domain}
        exec ${lib.getExe p.local.opencode-controller}
      '';
  };
  application =
    node:
    let
      namespace = "opencode-${node}";
      workerSubject = {
        kind = "ServiceAccount";
        name = "worker";
        inherit namespace;
      };
      binding = kind: name: {
        roleRef = {
          apiGroup = "rbac.authorization.k8s.io";
          inherit kind name;
        };
        subjects = [ workerSubject ];
      };
    in
    {
      workloadControllers = lib.listToAttrs (
        map
          (w: {
            name = "${namespace}/${w.name}";
            value.containers = [ w.name ];
          })
          [
            controller
            worker
          ]
      );
      applications = {
        opencode.resources = {
          clusterRoleBindings."${namespace}-reader" = binding "ClusterRole" "opencode-reader";
          roles."${namespace}-browser".rules = [
            {
              apiGroups = [ "apps" ];
              resources = [ "deployments/scale" ];
              resourceNames = [ "opencode-browser-${node}" ];
              verbs = [
                "get"
                "update"
                "patch"
              ];
            }
            {
              apiGroups = [ "apps" ];
              resources = [ "deployments" ];
              resourceNames = [ "opencode-browser-${node}" ];
              verbs = [
                "get"
                "list"
                "watch"
              ];
            }
          ];
          roleBindings."${namespace}-browser" = {
            roleRef = {
              apiGroup = "rbac.authorization.k8s.io";
              kind = "Role";
              name = "${namespace}-browser";
            };
            subjects = [
              {
                kind = "ServiceAccount";
                name = "controller";
                inherit namespace;
              }
            ];
          };
          networkPolicies.opencode-browser.spec.ingress = [
            {
              from = [
                {
                  namespaceSelector.matchLabels."kubernetes.io/metadata.name" = namespace;
                  podSelector.matchLabels.app = "controller";
                }
              ];
              ports = [
                {
                  protocol = "TCP";
                  port = 8931;
                }
              ];
            }
          ];
        };
        opencode-dev.resources = {
          roleBindings.${namespace} = binding "Role" "opencode";
          networkPolicies.sandbox.spec.ingress = [
            {
              from = [
                {
                  namespaceSelector.matchLabels."kubernetes.io/metadata.name" = namespace;
                  podSelector.matchLabels.app = "worker";
                }
              ];
            }
          ];
        };
        ${namespace} = {
          inherit namespace;
          createNamespace = true;
          resources = import ./_lib/resources.nix {
            apiAddress = self.constants.tailscale-dns-ip;
            host = "${node}.opencode.vansleen.dev";
            inherit
              paths
              node
              worker
              controller
              lib
              ;
          };
        };
      };
    };
in
{
  flake.modules = {
    nixos = {
      k3s-opencode = { config, pkgs, ... }: {
        config = lib.mkIf config.modules.k3s.opencode.enable (
          lib.mkMerge [
            (
              let
                node = config.networking.hostName;
                password = "${secretPrefix node}controller_password";
                client = pkgs.opencode.jailed;
              in
              {
                # Only the local user's jailed client receives this node's password.
                # Do not put it in argv, shell history or either shared checkout.
                sops.secrets.${password} = {
                  owner = account.name;
                  mode = "0400";
                };
                # Never inject the node password into a caller-selected server or subcommand.
                home-manager.users.${account.name}.programs.opencode.package =
                  (pkgs.writeShellScriptBin "opencode" ''
                    set -eu
                    if (( $# )); then
                      exec ${client}/bin/opencode "$@"
                    fi
                    password=$(<${lib.escapeShellArg config.sops.secrets.${password}.path})
                    [[ ''${#password} -ge 32 ]] || exit 1
                    export OPENCODE_PASSWORD="$password"
                    exec ${client}/bin/opencode --server https://${node}.opencode.vansleen.dev
                  '')
                  // {
                    inherit (client) meta passthru version;
                  };
              }
            )
            (import ./_lib/host.nix {
              inherit pkgs;
              inherit (config) persist;
              keys = publicKeys config.networking.hostName;
              prefix = secretPrefix config.networking.hostName;
            })
            (worker.nixosModule { inherit pkgs; })
            (controller.nixosModule { inherit pkgs; })
          ]
        );
      };

      "k3s/server" =
        { config, ... }:
        let
          pipelines = map (
            node:
            import ./_lib/pipeline.nix {
              inherit config node lib;
              prefix = secretPrefix node;
            }
          ) nodes;
        in
        {
          config = lib.mkIf (config.services.k3s.enable && config.services.k3s.role == "server") {
            sops.secrets = lib.mkMerge (map (p: p.sops.secrets) pipelines);
            modules.k3s.secrets = lib.concatMap (p: p.modules.k3s.secrets) pipelines;
          };
        };
    };

    kubernetes.k3s.config =
      let
        identities = lib.concatMap (node: builtins.attrValues (publicKeys node)) nodes;
      in
      assert lib.assertMsg (lib.allUnique identities) "OpenCode nodes must not share SSH identities";
      assert lib.assertMsg (
        lib.intersectLists nodes [
          "dev"
          "public"
        ] == [ ]
      ) "OpenCode workspace names must not overlap the sandbox or public preview namespace";
      lib.mkMerge (map application nodes);
  };
}
