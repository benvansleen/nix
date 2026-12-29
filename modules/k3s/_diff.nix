{
  inputs,
  pkgs,
  env,
  lib,
}:

let
  # kubectl passes two directories of extensionless YAML resources.
  yamlDiff = pkgs.writeShellScript "k3s-yaml-diff" ''
    set -eu
    ${lib.getExe pkgs.difftastic} --override '*:yaml' --skip-unchanged \
      --display side-by-side --background dark --color always \
      --exit-code "$@" || exit "$?"
    # Syntax-aware comparison can ignore byte changes. Preserve kubectl's
    # unified diff and exit status when there were no syntactic changes.
    exec ${pkgs.diffutils}/bin/diff -u -N "$@"
  '';
  # Reuse the pinned nixidy emitter with the server's rendered files and
  # local executables. Only this adapter receives the emitter's "apply" verb.
  adapter = pkgs.writeShellScriptBin "kubectl" ''
    set -eu
    if [[ "$1" != apply || "$2" != -f || "$3" != - ]]; then
      echo "Unexpected nixidy invocation; refusing preview" >&2
      exit 2
    fi
    shift 3
    # A difference is success for the pipeline. Propagate real errors so
    # pipefail also catches a failed renderer, even when diff returned 1.
    ${pkgs.kubectl}/bin/kubectl --context "$K3S_DIFF_CONTEXT" diff -f - "$@" || {
      rc=$?
      [[ "$rc" == 1 ]] || exit "$rc"
      touch "$K3S_DIFF_CHANGED"
    }
  '';
  emitter = import "${inputs.nixidy}/modules/build/apply.nix" {
    inherit lib;
    pkgs = pkgs // {
      kubectl = adapter;
    };
  };
  inherit (env.config) nixidy;
  preview = emitter.mkApply {
    inherit (nixidy) env;
    inherit (env.config.build) layout;
    inherit (env) environmentPackage;
    applyAppNames = lib.remove nixidy.appOfApps.name nixidy.publicApps;
  };
  script = pkgs.writeShellScript "preview-manifests" (
    builtins.replaceStrings [ ''echo "Applying '' ] [ ''echo "Comparing '' ] preview.applyScript
  );
in
# Arbitrary post-process commands can have side effects outside the dry run.
assert lib.assertMsg (lib.all (
  f: f.rules == [ ]
) preview.applyFiles) "deploy diff cannot safely preview nixidy post-process commands";
pkgs.writeShellScript "k3s-diff" ''
  set -eu
  export PATH=${
    lib.makeBinPath [
      pkgs.coreutils
      pkgs.diffutils
    ]
  }:$PATH
  export K3S_DIFF_CONTEXT="''${1:?missing kubectl context}"
  if [[ -t 1 && -z "''${NO_COLOR:-}" && -z "''${KUBECTL_EXTERNAL_DIFF:-}" ]]; then
    export KUBECTL_EXTERNAL_DIFF=${yamlDiff}
  fi
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  export K3S_DIFF_CHANGED="$work/changed"
  ${script} || exit 2
  if [[ -f "$K3S_DIFF_CHANGED" ]]; then
    exit 1
  fi
  echo "No manifest differences."
''
