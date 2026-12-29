{
  inputs,
  lib,
  pkgs,
}:
let
  # Exercise the actual pinned emitter with a recording client and no API.
  client = pkgs.writeShellScriptBin "kubectl" ''
    set -eu
    if [[ "$1" == --context ]]; then
      [[ "$2" == "test cluster" && "$3" == diff ]] || exit 5
      shift 3
    else
      [[ "$1" == apply ]] || exit 5
      shift
    fi
    [[ "$1" == -f && "$2" == - ]] || exit 5
    shift 2
    echo "$*" >> calls
    cat >> streams
    case "$*" in
      --server-side*) exit "$CRD_STATUS" ;;
      *--prune-allowlist*) exit "$NS_STATUS" ;;
      *) exit 0 ;;
    esac
  '';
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
            source.rendered = [ { } ];
          })
          [
            "crds"
            "namespaces"
            "manifests"
          ];
    };
  };
  preview = import ../_diff.nix {
    inherit
      inputs
      lib
      pkgs
      env
      ;
    kubectl = client;
  };
  apply = import ../_manifests.nix {
    inherit
      inputs
      lib
      pkgs
      env
      ;
    kubectl = client;
  };
in
pkgs.runCommand "deployment-diff-test" { } ''
  check() {
    rm -f calls streams
    rc=0
    CRD_STATUS=$1 NS_STATUS=$2 ${preview} "test cluster" 2>timing || rc=$?
    cat timing >&2
    test "$rc" = "$3" || exit 1
  }
  check 0 0 0
  for class in crds namespaces manifests; do
    grep -F "Comparing $class (1 resource)" timing
    grep -F "$class: " timing
  done
  grep -F 'Comparing total:' timing
  check 1 0 1
  test "$(grep -c 'apps.nixidy.dev/application: dns' streams)" = 3
  grep -Fx -- '--server-side --force-conflicts' calls
  grep -Fx -- '--prune --selector apps.nixidy.dev/namespaces=k3s --prune-allowlist core/v1/Namespace' calls
  grep -Fx -- '--prune --selector apps.nixidy.dev/manifests=k3s' calls
  check 1 2 2
  rm -f calls
  CRD_STATUS=0 NS_STATUS=0 ${apply} 2>timing
  grep -F 'Applying total:' timing
  test "$(wc -l < calls)" = 3
  rm -f calls
  if CRD_STATUS=1 NS_STATUS=0 ${apply}; then exit 1; fi
  test "$(wc -l < calls)" = 1
  touch "$out"
''
