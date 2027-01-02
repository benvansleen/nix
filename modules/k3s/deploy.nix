{
  self,
  inputs,
  k3sRegistry,
  lib,
  ...
}:

let
  inherit (k3sRegistry) server hosts;
  system = hosts.${server}.pkgs.stdenv.hostPlatform.system;
  serverPkgs = hosts.${server}.pkgs;
  # Only the bulk manifest passes need more headroom. kubectl exposes
  # discovery limits but no flags for the REST clients used by pruning.
  manifestClient =
    pkgs:
    pkgs.kubectl.overrideAttrs (old: {
      postPatch = (old.postPatch or "") + ''
        substituteInPlace staging/src/k8s.io/client-go/rest/config.go \
          --replace-fail 'DefaultQPS   float32 = 5.0' 'DefaultQPS   float32 = 25.0' \
          --replace-fail 'DefaultBurst int     = 10' 'DefaultBurst int     = 40'
      '';
    });
  rendered = self.legacyPackages.${system}.nixidyEnvs.${system}.k3s;
  applyScript = import ./_manifests.nix {
    inherit inputs lib;
    pkgs = serverPkgs;
    env = rendered;
    kubectl = manifestClient serverPkgs;
  };
  env = rendered // {
    declarativePackage = serverPkgs.runCommand "k3s-declarative" { } ''
      mkdir "$out"
      ln -s ${applyScript} "$out/apply"
    '';
  };
  deployment = import ./_plan.nix {
    registry = k3sRegistry;
    inherit env lib;
    pkgs = serverPkgs;
  };
  generationsToKeep = 10;
in
{
  flake = {
    k3sDeployment = {
      inherit (deployment) spec;
      inherit (env) environmentPackage declarativePackage;
    };
  };
  perSystem =
    { pkgs, ... }:
    let
      python = pkgs.python3.withPackages (p: [ p.msgspec ]);
      source = pkgs.runCommand "deploy-source" { } /* sh */ ''
        mkdir -p "$out/deployment"
        cp ${./deploy.py} "$out/deploy.py"
        cp ${./deployment}/*.py "$out/deployment/"
      '';

      mkDeploy =
        cmd:
        pkgs.writeShellApplication {
          name = if cmd != null then "deploy-${cmd}" else "deploy";
          text = /* sh */ ''
            export PATH=${
              lib.makeBinPath (
                with pkgs;
                [
                  curl
                  git
                  openssh
                  kubectl
                  nix
                  rom
                ]
              )
            }:$PATH
            export K3S_DEPLOY_SERVER=${lib.escapeShellArg server}
            export K3S_WORKSPACE_HOME=${lib.escapeShellArg self.constants.users.ben.home}
            export K3S_DEPLOY_NODES=${lib.escapeShellArg (lib.concatStringsSep "," (builtins.attrNames hosts))}
            export K3S_DEPLOY_KEEP=${toString generationsToKeep}
            exec ${lib.getExe python} -B ${source}/deploy.py ${
              if cmd != null then lib.escapeShellArg cmd else ""
            } "$@"
          '';
        };
    in
    {
      devShells.deployment = pkgs.mkShell {
        PYTHONPATH = "${pkgs.python3Packages.msgspec}/${pkgs.python3.sitePackages}";
        packages = [
          python
          pkgs.ty
        ];
      };

      checks.deployment-diff = import ./tests/_diff-test.nix { inherit inputs lib pkgs; };

      packages = {
        deploy = (mkDeploy null).overrideAttrs (old: {
          passthru =
            (old.passthru or { })
            // (lib.genAttrs [
              "abort-pending"
              "diff"
              "generations"
              "resume"
              "rollback"
              "status"
              "switch"
              "test"
            ] mkDeploy);
        });

        k3s-diff = import ./_diff.nix {
          kubectl = manifestClient pkgs;
          inherit
            inputs
            pkgs
            env
            lib
            ;
        };
        k3s-plan = pkgs.writeText "k3s-plan.json" (
          builtins.toJSON {
            plan = deployment.spec;
            git = self.rev or self.dirtyRev or (throw "Expected a Git checkout");
          }
        );
      };
    };
}
