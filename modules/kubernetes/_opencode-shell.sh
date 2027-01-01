# shellcheck shell=bash
set -euo pipefail
unset LD_LIBRARY_PATH
export SHELL=/bin/bash

# direnv 2.38 reports 0 for allowed, 1 for pending and 2 for blocked.
# Check before exec: retrying on a nonzero exit could run a command twice.
rc=$(direnv status --json | jq -c '.state.foundRC')
case $(jq -r '.allowed // "none"' <<<"$rc") in
  0)
    # Load via export so direnv's chatter stays separate from the command's
    # own stderr: discard it on a successful load, replay it only when the
    # load itself fails (and then do not run the command).
    shell=$SHELL
    err=$(mktemp)
    if out=$(direnv export bash 2>"$err"); then
      rm -f "$err"
      eval "$out"
      exec "$shell" "$@"
    else
      status=$?
      cat "$err" >&2
      rm -f "$err"
      exit "$status"
    fi
    ;;
  none) ;;
  1) printf 'Base shell: %s needs approval. Review it and ask Ben before using direnv allow.\n' "$(jq '.path' <<<"$rc")" >&2 ;;
  *) printf 'Base shell: %s is blocked. Respect the denial.\n' "$(jq '.path' <<<"$rc")" >&2 ;;
esac
exec "$SHELL" "$@"
