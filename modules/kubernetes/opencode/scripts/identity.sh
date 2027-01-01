#!/usr/bin/env bash
# Pin one kubelet projection generation while copying private keys.
set -eu
src=$(realpath -e "$1/..data")
dest=$2
shift 2
install -d -m 0700 "$dest"
for name in "$@"; do
  install -m 0600 "$src/$name" "$dest/$name"
done
