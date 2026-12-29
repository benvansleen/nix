{
  self,
  inputs,
  lib,
  ...
}:

let
  registry = import ./_registry.nix { inherit self lib; };
  inherit (registry) server hosts;
  system = hosts.${server}.pkgs.stdenv.hostPlatform.system;
  env = self.legacyPackages.${system}.nixidyEnvs.${system}.k3s;
  deployment = import ./_plan.nix {
    inherit registry env lib;
    pkgs = hosts.${server}.pkgs;
  };
  generationsToKeep = 10;
in
{
  flake = {
    inherit (registry) runtimeClosure;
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
                  git
                  openssh
                  kubectl
                  nix
                  rom
                ]
              )
            }:$PATH
            export K3S_DEPLOY_SERVER=${lib.escapeShellArg server}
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

      checks = {
        deployment-registry =
          assert import ./tests/_registry-test.nix { inherit lib; };
          pkgs.runCommand "deployment-registry" { } "touch $out";
        deployment-diff = import ./tests/_diff-test.nix { inherit inputs lib pkgs; };
        deployment-image = import ./tests/_image-test.nix { inherit pkgs; };
        deployment-runtime = import ./tests/_runtime-test.nix { inherit pkgs; };
      };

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
