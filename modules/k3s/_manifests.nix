{
  inputs,
  lib,
  pkgs,
  env,
  kubectl,
  preview ? false,
}:
let
  emitter = import "${inputs.nixidy}/modules/build/apply.nix" {
    inherit lib;
    pkgs = pkgs // {
      inherit kubectl;
    };
  };
  inherit (env.config) nixidy;
  emitted = emitter.mkApply {
    inherit (nixidy) env;
    inherit (env.config.build) layout;
    inherit (env) environmentPackage;
    applyAppNames = lib.remove nixidy.appOfApps.name nixidy.publicApps;
  };
  # kubectl 1.37's default prune set minus deprecated core/v1/Endpoints.
  # Keep removed kinds eligible even when no objects of that kind remain.
  # EndpointSlices are controller-managed and were never in the default set.
  pruneKinds = [
    "core/v1/ConfigMap"
    "core/v1/PersistentVolumeClaim"
    "core/v1/Pod"
    "core/v1/ReplicationController"
    "core/v1/Secret"
    "core/v1/Service"
    "core/v1/ServiceAccount"
    "batch/v1/Job"
    "batch/v1/CronJob"
    "networking.k8s.io/v1/Ingress"
    "apps/v1/DaemonSet"
    "apps/v1/Deployment"
    "apps/v1/ReplicaSet"
    "apps/v1/StatefulSet"
    "core/v1/Namespace"
    "core/v1/PersistentVolume"
    "rbac.authorization.k8s.io/v1/Role"
    "rbac.authorization.k8s.io/v1/RoleBinding"
    "rbac.authorization.k8s.io/v1/ClusterRole"
    "rbac.authorization.k8s.io/v1/ClusterRoleBinding"
    "networking.k8s.io/v1/NetworkPolicy"
    "gateway.networking.k8s.io/v1/HTTPRoute"
  ];
  selector = ''--prune --selector "${emitter.labelPrefix}/manifests=${nixidy.env}"'';
  flags = lib.concatMapStringsSep " " (kind: "--prune-allowlist ${kind}") pruneKinds;
  # Only the manifests pass uses implicit defaults. Preserve nixidy's
  # namespace-only pass and the unpruned server-side CRD pass.
  script =
    assert lib.assertMsg (
      lib.count (line: lib.hasSuffix selector (lib.trim line)) (lib.splitString "\n" emitted.applyScript)
      == 1
    ) "Unexpected nixidy manifest prune flags; review the explicit allowlist";
    builtins.replaceStrings [ selector ] [ "${selector} ${flags}" ] emitted.applyScript;
  verb = if preview then "Comparing" else "Applying";
  classes = [
    "crds"
    "namespaces"
    "manifests"
  ];
  header = class: "echo \"Applying ${class}\"\n";
  timed =
    class:
    let
      files = lib.filter (f: f.class == class) emitted.applyFiles;
      count = lib.length (lib.concatMap (f: f.source.rendered) files);
    in
    # Bash time covers the whole renderer | kubectl pipeline, including prune.
    ''
      echo "${verb} ${class} (${toString count} resource${lib.optionalString (count != 1) "s"})" >&2
      TIMEFORMAT='  ${class}: %3Rs'
    ''
    + "time ";
  # Split only the read-only preview at the pinned emitter's phase headers.
  # Keep each original pipeline intact, especially the two prune selectors.
  parts = builtins.split "echo \"Applying (crds|namespaces|manifests)\"\n" script;
  # builtins.split drops string context; retain the renderer, adapter and
  # environment as dependencies of the generated preview.
  parallel = lib.addContextFrom script /* sh */ ''
    set -eo pipefail
    ${lib.concatImapStringsSep "\n" (i: class: ''
      phase_${class}() {
        ${timed class}${builtins.elemAt parts (2 * i)}
      }
    '') classes}
    # Give each pipeline a process group for cancellation, including kubectl.
    set -m
    declare -A workers
    cancel() {
      for pid in "''${workers[@]}"; do
        kill -TERM -- "-$pid" 2>/dev/null || :
      done
      wait
    }
    trap cancel EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    echo "Comparing crds, namespaces, and manifests in parallel" >&2
    for phase in ${lib.concatStringsSep " " classes}; do
      "phase_$phase" >"$K3S_DIFF_WORK/$phase.out" 2>"$K3S_DIFF_WORK/$phase.err" &
      workers[$phase]=$!
    done
    rc=0
    for phase in ${lib.concatStringsSep " " classes}; do
      wait "''${workers[$phase]}" || rc=2
      unset 'workers[$phase]'
      cat "$K3S_DIFF_WORK/$phase.err" >&2
      cat "$K3S_DIFF_WORK/$phase.out"
    done
    exit "$rc"
  '';
  stream = pkgs.writeShellScript "nixidy-stream" (
    if preview then
      parallel
    else
      builtins.replaceStrings (map header classes) (map timed classes) script
  );
in
assert lib.assertMsg (
  !preview || lib.all (f: f.rules == [ ]) emitted.applyFiles
) "deploy diff cannot safely preview nixidy post-process commands";
assert lib.assertMsg (lib.all (
  class: lib.hasInfix (header class) emitted.applyScript
) classes) "Unexpected nixidy phase headers; review deployment timings";
assert lib.assertMsg (
  !preview || lib.filter builtins.isList parts == map (c: [ c ]) classes
) "Unexpected nixidy phase order; review parallel preview";
pkgs.writeShellScript "k3s-manifests" ''
  set -eo pipefail
  TIMEFORMAT='${verb} total: %3Rs'
  time ${stream}
''
