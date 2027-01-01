#!/usr/bin/env bash
# Expand project variables only inside the test shells.
# shellcheck disable=SC2016
# Run with bash, jq, direnv and coreutils on PATH and nix-direnv's direnvrc as $1.
set -euo pipefail
src=$(realpath "$(dirname "$0")/../../kubernetes")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp"/{config,home,plain,b,"project a/sub"}
cat "$1" "$src/_opencode-direnvrc.sh" >"$tmp/config/direnvrc"

run() (
  cd "$tmp/$1"
  env -i PATH="$PATH" HOME="$tmp/home" DIRENV_CONFIG="$tmp/config" \
    XDG_DATA_HOME="$tmp/data" bash "$src/_opencode-shell.sh" -c "$2"
)

for project in "project a" b; do
  echo 'export PROBE="$(direnv_layout_dir)"' >"$tmp/$project/.envrc"
  run "$project" 'test -z "${PROBE-}"' 2>"$tmp/warning"
  grep -q 'needs approval' "$tmp/warning"
  run "$project" 'direnv allow "$PWD/.envrc"'
done
a=$(run "project a/sub" 'echo "$PROBE"')
[[ $a == "$tmp/data/nix-direnv/"* ]]
[[ $a == "$(run 'project a' 'echo "$PROBE"')" ]]
[[ $a != "$(run b 'echo "$PROBE"')" ]]
run plain 'test -z "${PROBE-}"'
status=0
run b 'echo once >>count; exit 7' || status=$?
test "$status" = 7
[[ $(cat "$tmp/b/count") == once ]]
run b 'direnv block'
run b 'test -z "${PROBE-}"' 2>"$tmp/warning"
grep -q 'blocked' "$tmp/warning"
echo 'touch unexpected' >>"$tmp/project a/.envrc"
run 'project a' 'test -z "${PROBE-}"'
[[ ! -e "$tmp/project a/unexpected" ]]
