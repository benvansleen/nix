{
  inputs,
  lib,
  pkgs,
}:
let
  # Exercise the actual pinned emitter with a recording client and no API.
  client = pkgs.writeShellScriptBin "kubectl" ''
    set -eu
    [[ "$1" == --context && "$2" == "test cluster" && "$3" == diff && "$4" == -f && "$5" == - ]] || exit 5
    shift 5
    echo "$*" >> calls
    cat >> streams
    case "$*" in
      --server-side*) exit "$CRD_STATUS" ;;
      *--prune-allowlist*) exit "$NS_STATUS" ;;
      *) exit 0 ;;
    esac
  '';
  preview = import ../_diff.nix {
    inherit inputs lib;
    pkgs = pkgs // {
      kubectl = client;
    };
    env = {
      environmentPackage = pkgs.writeTextDir "example.yaml" "metadata: {name: example}";
      config = {
        nixidy = {
          env = "k3s";
          publicApps = [
            "dns"
            "argo"
          ];
          appOfApps.name = "argo";
        };
        build.layout.dns =
          map
            (class: {
              inherit class;
              path = "example.yaml";
              app = "dns";
              rules = [ ];
              source.rendered = [ ];
            })
            [
              "crds"
              "namespaces"
              "manifests"
            ];
      };
    };
  };
in
pkgs.runCommand "deployment-diff-test" { } ''
  check() {
    rm -f calls streams
    rc=0
    CRD_STATUS=$1 NS_STATUS=$2 ${preview} "test cluster" || rc=$?
    test "$rc" = "$3" || exit 1
  }
  check 0 0 0
  check 1 0 1
  test "$(grep -c 'apps.nixidy.dev/application: dns' streams)" = 3
  grep -Fx -- '--server-side --force-conflicts' calls
  grep -Fx -- '--prune --selector apps.nixidy.dev/namespaces=k3s --prune-allowlist core/v1/Namespace' calls
  grep -Fx -- '--prune --selector apps.nixidy.dev/manifests=k3s' calls
  check 1 2 2
  touch "$out"
''
