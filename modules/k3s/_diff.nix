{
  inputs,
  pkgs,
  env,
  lib,
  kubectl ? pkgs.kubectl,
}:

let
  # kubectl passes two directories of extensionless YAML resources.
  # Its live copies carry kubectl.kubernetes.io/last-applied-configuration,
  # whose value embeds the whole object and drowns real changes in noise.
  # Diff stripped copies; kubectl's own change detection is unaffected.
  yamlDiff = pkgs.writeShellScript "k3s-yaml-diff" ''
    set -eu
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    stripped=()
    i=0
    for src in "$@"; do
      cp -r "$src" "$work/$i"
      stripped+=("$work/$i")
      i=$((i + 1))
    done
    # find -exec ... \; does not propagate individual failures. kubectl
    # reserves exit 1 for differences, so report processing failures as 2.
    ${pkgs.findutils}/bin/find "''${stripped[@]}" -type f -print0 > "$work/files" || exit 2
    while IFS= read -r -d "" file; do
      ${lib.getExe pkgs.yq-go} -i '
        del(.metadata.annotations["kubectl.kubernetes.io/last-applied-configuration"]) |
        del(.metadata.annotations | select(length == 0))
      ' "$file" || {
        echo "Failed to strip annotations from $file" >&2
        exit 2
      }
    done < "$work/files"
    ${lib.getExe pkgs.difftastic} --override '*:yaml' --skip-unchanged \
      --display side-by-side --background dark --color always \
      --exit-code "''${stripped[@]}" || exit "$?"
    # Syntax-aware comparison can ignore byte changes. Preserve kubectl's
    # unified diff and exit status when there were no syntactic changes.
    ${pkgs.diffutils}/bin/diff -u -N "''${stripped[@]}"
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
    input=-
    if [[ "''${1:-}" == --server-side ]]; then
      # kubectl parallelizes files, not YAML documents in a single stdin
      # stream. Only CRDs use server-side apply and have no prune tracker.
      [[ "$*" == "--server-side --force-conflicts" ]] || exit 2
      input="$K3S_DIFF_WORK/resources"
      mkdir "$input"
      csplit -s -z -f "$input/crd-" -b '%06d.yaml' - '/^---$/' '{*}'
      set -- "$@" --concurrency=4
    fi
    # A difference is success for the pipeline. Propagate real errors so
    # pipefail also catches a failed renderer, even when diff returned 1.
    ${kubectl}/bin/kubectl --context "$K3S_DIFF_CONTEXT" diff -f "$input" "$@" || {
      rc=$?
      [[ "$rc" == 1 ]] || exit "$rc"
      touch "$K3S_DIFF_CHANGED"
    }
  '';
  script = import ./_manifests.nix {
    inherit
      inputs
      lib
      pkgs
      env
      ;
    kubectl = adapter;
    preview = true;
  };
in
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
    # The buffered workers no longer have a terminal for width detection.
    if size=$(stty size <&1 2>/dev/null) && [[ "''${size##* }" != 0 ]]; then
      export DFT_WIDTH="''${DFT_WIDTH:-''${size##* }}"
    fi
  fi
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  export K3S_DIFF_WORK="$work"
  export K3S_DIFF_CHANGED="$work/changed"
  ${script} || exit 2
  if [[ -f "$K3S_DIFF_CHANGED" ]]; then
    exit 1
  fi
  echo "No manifest differences."
''
