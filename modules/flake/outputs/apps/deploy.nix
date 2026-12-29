{
  self,
  inputs,
  lib,
  ...
}:
let
  registry = import ../../../../deployment/registry.nix { inherit self lib; };
  inherit (registry) server hosts;
  system = hosts.${server}.pkgs.stdenv.hostPlatform.system;
  env = self.legacyPackages.${system}.nixidyEnvs.${system}.k3s;
  deployment = import ../../../../deployment/plan.nix {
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
      source = pkgs.runCommand "deploy-source" { } ''
        mkdir -p "$out/deployment"
        cp ${../../../../deploy.py} "$out/deploy.py"
        cp ${../../../../deployment}/*.py "$out/deployment/"
      '';
    in
    {
      devShells.deployment = pkgs.mkShell {
        PYTHONPATH = "${pkgs.python3Packages.msgspec}/${pkgs.python3.sitePackages}";
        packages = [
          python
          pkgs.ty
        ];
      };
      checks.deployment-registry =
        assert import ../../../../deployment/registry-test.nix { inherit lib; };
        pkgs.runCommand "deployment-registry" { } "touch $out";
      checks.deployment-diff = import ../../../../deployment/diff-test.nix { inherit inputs lib pkgs; };
      checks.deployment-image = import ../../../../deployment/image-test.nix { inherit pkgs; };
      checks.deployment-runtime = import ../../../../deployment/runtime-test.nix { inherit pkgs; };
      packages.k3s-diff = import ../../../../deployment/diff.nix {
        inherit
          inputs
          pkgs
          env
          lib
          ;
      };
      packages.k3s-plan = pkgs.writeText "k3s-plan.json" (
        builtins.toJSON {
          plan = deployment.spec;
          git = self.rev or self.dirtyRev or (throw "Expected a Git checkout");
        }
      );
      apps.deploy = {
        type = "app";
        meta.description = "Stage, apply and verify the k3s workload environment";
        program = toString (
          pkgs.writeShellScript "deploy" ''
            export PATH=${
              lib.makeBinPath [
                pkgs.git
                pkgs.openssh
                pkgs.kubectl
                pkgs.nix
                pkgs.rom
              ]
            }:$PATH
            export K3S_DEPLOY_SERVER=${lib.escapeShellArg server}
            export K3S_DEPLOY_NODES=${lib.escapeShellArg (lib.concatStringsSep "," (builtins.attrNames hosts))}
            export K3S_DEPLOY_KEEP=${toString generationsToKeep}
            exec ${python}/bin/python3 -B ${source}/deploy.py "$@"
          ''
        );
      };
    };
}
