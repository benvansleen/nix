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
    [[ "$1" == -f ]] || exit 5
    input=$2
    shift 2
    echo "$*" >> calls
    if [[ "$input" == - ]]; then
      cat >> streams
    else
      [[ "$*" == '--server-side --force-conflicts --concurrency=4' ]] || exit 5
      files=("$input"/*.yaml)
      [[ "''${#files[@]}" == 2 ]] || exit 5
      for f in "''${files[@]}"; do
        grep -q 'apps.nixidy.dev/crds: k3s' "$f"
        cat "$f" >> streams
      done
    fi
    if [[ -n "''${K3S_DIFF_WORK:-}" ]]; then
      case "$*" in
        --server-side*) phase=crds ;;
        *'/namespaces='*) phase=namespaces ;;
        *) phase=manifests ;;
      esac
      touch "$K3S_DIFF_WORK/$phase.started"
      for i in {1..100}; do
        started=("$K3S_DIFF_WORK"/*.started)
        [[ "''${#started[@]}" == 3 ]] && break
        sleep 0.02
      done
      [[ "''${#started[@]}" == 3 ]] || exit 5
      echo "$phase"
    fi
    case "$*" in
      --server-side*) exit "$CRD_STATUS" ;;
      *'/namespaces='*) exit "$NS_STATUS" ;;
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
  check_pruning() {
    grep -Fx -- '--prune --selector apps.nixidy.dev/namespaces=k3s --prune-allowlist core/v1/Namespace' calls
    local expected='--prune --selector apps.nixidy.dev/manifests=k3s'
    for kind in core/v1/{ConfigMap,PersistentVolumeClaim,Pod,ReplicationController,Secret,Service,ServiceAccount} \
      batch/v1/{Job,CronJob} networking.k8s.io/v1/Ingress \
      apps/v1/{DaemonSet,Deployment,ReplicaSet,StatefulSet} core/v1/{Namespace,PersistentVolume} \
      rbac.authorization.k8s.io/v1/{Role,RoleBinding,ClusterRole,ClusterRoleBinding} \
      networking.k8s.io/v1/NetworkPolicy \
      gateway.networking.k8s.io/v1/HTTPRoute; do
      expected+=" --prune-allowlist $kind"
    done
    grep -Fx -- "$expected" calls
  }
  check() {
    rm -f calls streams
    rc=0
    CRD_STATUS=$1 NS_STATUS=$2 ${preview} "test cluster" >output 2>timing || rc=$?
    cat timing >&2
    test "$rc" = "$3" || exit 1
  }
  check 0 0 0
  grep -F 'Comparing crds (2 resources)' timing
  for class in namespaces manifests; do
    grep -F "Comparing $class (1 resource)" timing
    grep -F "$class: " timing
  done
  grep -F 'Comparing total:' timing
  check 1 0 1
  test "$(cat output)" = $'crds\nnamespaces\nmanifests'
  test "$(grep -c 'apps.nixidy.dev/application: dns' streams)" = 4
  grep -Fx -- '--server-side --force-conflicts --concurrency=4' calls
  check_pruning
  check 1 2 2
  check 2 1 2
  rm -f calls
  CRD_STATUS=0 NS_STATUS=0 ${apply} 2>timing
  grep -Fx -- '--server-side --force-conflicts' calls
  check_pruning
  grep -F 'Applying total:' timing
  test "$(wc -l < calls)" = 3
  rm -f calls
  if CRD_STATUS=1 NS_STATUS=0 ${apply}; then exit 1; fi
  test "$(wc -l < calls)" = 1
  touch "$out"
''
