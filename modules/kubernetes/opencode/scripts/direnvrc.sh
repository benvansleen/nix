# shellcheck shell=bash
# Resolve from the .envrc directory, including when invoked in a subdirectory.
direnv_layout_dir() {
  local key
  key=$(printf '%s' "$PWD" | sha256sum)
  printf '%s/nix-direnv/%s\n' "$XDG_DATA_HOME" "${key%% *}"
}
nix_direnv_disallow_fallback
