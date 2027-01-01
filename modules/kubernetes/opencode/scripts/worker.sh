#!/usr/bin/env bash
set -euo pipefail
conf=$1
sshd=$2
[[ $NODE_IP =~ ^[0-9.]+$ ]]

# Unix store clients create result and profile links as the worker user.
# Each connection gets its own SSH channel to the daemon-only account.
socket=/tmp/identity/nix.sock
rm -f "$socket"
socat "UNIX-LISTEN:$socket,mode=0600,fork" \
  "EXEC:ssh -T -F $conf/ssh_config kata-nix@$NODE_IP nix-daemon --stdio" &
relay=$!
trap 'kill "$relay" ${server:+"$server"} 2>/dev/null || true' EXIT
trap 'exit 0' TERM INT
until [[ -S $socket ]]; do
  kill -0 "$relay"
  sleep 0.05
done
# Never advertise SSH readiness with a broken relay or a trusted daemon.
NIX_REMOTE="unix://$socket" timeout 20 nix store info --extra-experimental-features nix-command --json |
jq -se --arg url "unix://$socket" 'length == 1 and .[0].url == $url and .[0].trusted == false' >/dev/null
# sshd does not inherit the Pod IP settings into login shells.
printf '%s\n' "$NODE_IP" > /tmp/identity/node
"$sshd" -D -e -f "$conf/sshd_config" &
server=$!
# Either exit must take down the worker so kubelet replaces both processes.
wait -n
exit 1
