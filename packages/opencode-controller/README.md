# OpenCode controller and Kata workspace

Each enrolled node uses the NixOS workload registry, Nixidy and
the k3s deploy tool. Two single-replica `Recreate` Deployments run in
`opencode-<node>` with the `kata-qemu` runtime. The controller opens SSH channels over a shared
connection to `worker:2222`. The worker uses `unix:///tmp/identity/nix.sock`.
For each connection, socat starts an SSH client to the Pod's node IP on
port 2223. The worker creates result and profile symlinks as `ben`, and
the host daemon registers indirect GC roots. Keep the paths identical
on both sides. The mounted SSH store would require the restricted host
account to write into the worker home and repositories. A socket-activated
sshd runs as `kata-nix`. Its restricted shell serves the read-only
`host-diagnostics` snapshot or, after checking daemon trust, `nix-daemon
--stdio`. Worker startup also checks the Unix socket URL and requires
`trusted: false` before starting sshd.

The worker can change **all** of `~/Code`, `~/.config/nix` and `~/.config/nvim`, including
Git hooks and files a host editor or shell might execute. Review these
trees for credentials before activation. Both Pods have DNS and public
HTTPS egress. Each has its own rotating, Pod-bound Kubernetes identity
with a requested lifetime of one hour. Any worker process can read its
token, inspect the cluster, query Prometheus and manage the shared
`opencode-dev` sandbox, including exec and disposable Secrets. Treat
all sandbox contents as shared. The desktop and laptop share private
previews and their cleanup policy.

The controller runs the packaged Playwright MCP bridge. It can scale
only its node's browser in `opencode`. It can also read sandbox Services
and list, create and delete Ingresses in `opencode-public`. The worker
does not have those Ingress or browser scaling grants. Never mount the
controller's identity, API password or state in a worker.

`preview.ts` asks OpenCode for a mandatory, unsavable permission for
each public preview. Only Allow once permits creation within five minutes.
The controller invokes the [preview-publisher CLI](../../packages/preview-publisher/README.md)
locally. There is no permission proxy. The shared read-only Kata relay
serves HTTP through Tailscale Funnel (`tag:opencode-funnel`). The limit
is three Ingresses across both nodes. A grant covers live app changes
until the requested expiry or Service age of 24 hours, whichever comes
first. Replacing or modifying the Service invalidates it. Deletion starts
immediately on revocation; cached routes can serve for up to eight seconds.
The tool waits out that lease. The relay enforces expiry independently
of controller availability; controllers clean up Ingresses every 30 seconds.

`package.nix` compiles the TypeScript sources with the pinned Go-based
`tsc` and packages the controller from the locked Node dependencies.
`server.ts` starts OpenCode, `workspace.ts` binds sessions and permission
inventories to the node, and `ssh.ts` implements the process spawner.
`listener.ts` uses the upstream routes, authentication and ticket handlers
with local execution disabled. The pinned server launcher lacks an option
for these service overrides. `policy.ts` checks the tool inventory before
opening the listener. Review that list when updating OpenCode.

Authenticated directory requests share the session workspace. The phone
picker starts at the configured host home. File access (including absolute
attachment uploads) is limited by the worker user's Unix permissions.
Sessions can start in any accessible directory on the enrolled worker.
Launching from the host home keeps that sparse directory as the session
working directory; the shell's `$HOME` remains the persistent worker home.
Moves require a canonical destination on the same worker; select the real
path for a symlink. Preview approval applies across the entire workspace.

The worker runs the upstream Git plugin for repository metadata, status
and diffs. `discover.ts` collects project-root `opencode.json[c]` and
`.opencode` files at location startup. `project.ts` imports declarative
agent and command fields and embeds Markdown skill bodies. Reload the
location to pick up changes. Repository permissions, provider settings,
shell substitutions, MCP launchers and executable plugins are excluded.
Keep the general controller-side project scanner disabled.

Standalone terminals use the pinned `OPENCODE_NODE_PTY_PATH` backend
hook. `terminal.ts` verifies that the SSH backend is active before
enabling the upstream PTY layer. Only `pty-worker.ts` opens a native
terminal. Input and resize messages travel over SSH stdin, and terminal
output returns over stdout. The reported PID belongs to the SSH client.
SSH server TTY allocation stays disabled.

The controller opens
`/data/opencode/opencode.db` with `XDG_DATA_HOME=/data`. `/data`
is the `state` subdirectory of `controller-data` in this node's
namespace. The worker home stays at `/var/lib/opencode/direct/home` so Nix
GC roots resolve on the host. The workspace ID is derived from
the node name. Keep both stable when changing hostnames. Each node needs
its own provider login and device pairing.

## 1. Enroll a node

In `modules/hosts/<node>/default.nix`, enable the workspace on a k3s host
with Kata enabled:

```nix
config.modules.k3s.opencode.enable = true;
```

The controller serves `https://<node>.opencode.vansleen.dev`. The
`local-persistent` claim must contain the node's provisioned `state/`
directory. Startup checks that the first line of `state/.kata-controller-v1`
matches the node and that `state/opencode/opencode.db` is nonempty.
An empty claim fails closed. Restore the complete state from a verified
backup before starting a replacement. Keep the claim bound: `Retain`
alone does not reattach the storage or protect against disk failure.

Kubernetes maintains the volume binding on each live `controller-data`
claim. Before a namespace change, record the bound PV name, stop the
old writers and rebind the retained PV to the
new claim from an admin terminal. Verify `Bound`, the original PV name,
node affinity and claim UID before applying the workload plan. A regular
apply can prune the old claim; it cannot transfer a binding between
namespaces.

Generate a fresh set for each node. Work outside the shared trees in a private
temporary directory. Keep the password in your password manager. Never put
plaintext keys, decrypted YAML or command output containing them in Git or chat.

```bash
umask 077
keys=$(mktemp -d "$XDG_RUNTIME_DIR/kata-keys.XXXXXXXX")
cd "$keys"
for name in controller-key worker-key worker-nix-key host-key; do
  ssh-keygen -q -t ecdsa -b 384 -N '' -f "$name"
done
openssl rand -hex 32 > controller-password
```

In `modules/kubernetes/opencode/_lib/keys.nix`, add an attribute set named after
the node. Paste one `.pub` line per attribute. Trailing comments are stripped.
All four keys must be distinct and unique across nodes.

| Nix attribute | Public key           | Used by               |
| ------------- | -------------------- | --------------------- |
| `controller`  | `controller-key.pub` | Worker sshd           |
| `worker`      | `worker-key.pub`     | Controller SSH client |
| `workerNix`   | `worker-nix-key.pub` | Host Nix sshd         |
| `host`        | `host-key.pub`       | Worker Nix client     |

Add the five entries below to the private secrets repository's encrypted
`default.yaml`. Every recipient of that file can decrypt all five values.
Replace `<node>` with the hostname, changing hyphens to underscores.
Preserve the final newline of each
OpenSSH private key (YAML literal `|`). Use a single line for the password.

| `default.yaml` key                | Input file            | Installed on         |
| --------------------------------- | --------------------- | -------------------- |
| `kata_<node>_controller_key`      | `controller-key`      | Pi                   |
| `kata_<node>_controller_password` | `controller-password` | Pi and enrolled node |
| `kata_<node>_worker_key`          | `worker-key`          | Pi                   |
| `kata_<node>_worker_nix_key`      | `worker-nix-key`      | Pi                   |
| `kata_<node>_host_key`            | `host-key`            | Enrolled host        |

Verify decryption and recipients, remove the temporary plaintext files,
commit `default.yaml` and update the pinned `secrets` input. A local
submodule checkout alone does not update `.tack/pins.lock.json`. Re-evaluate
`nixosConfigurations.{pi,desktop,laptop}.config.system.build.toplevel.drvPath`
and `k3sDeployment.spec` before activation.

## 2. Activate the Pi first

Activate the Pi configuration, restart `k3s-kubernetes-secrets.service`
on the Pi and check the generated objects by name from a trusted admin
terminal. For example, when enrolling laptop:

```bash
node=laptop
ns=opencode-$node
kubectl -n "$ns" get secret "kata-$node-controller" "kata-$node-worker" -o name
```

The Pi creates the namespace and Secrets; the deploy plan lists both as
external dependencies. Nixidy adds namespace labels during deployment.

## 3. Activate the node and deploy workloads

Activate the node. Check `systemctl status kata-nix.socket` and the config
path in `systemctl cat kata-nix@.service`. Validate it with
`sudo -u kata-nix sshd -T -f /nix/store/…-kata-nix-sshd` using the actual
sshd binary and path from `ExecStart`. SOPS installs the private key at
`/var/lib/opencode/direct/host/key` as `kata-nix`, mode `0600`.
NixOS installs the worker's Nix public key at `/etc/kata-nix/authorized_keys`.
Tmpfiles provisions the worker home.
The socket restricts sources to the Pod CIDR; a host loopback connection
to that socket is deliberately excluded. Verify the restricted login shell from
the worker. Do not relax the socket policy to test it.

Use the usual k3s deploy plan, diff and apply workflow. Check readiness:

```bash
kubectl -n "$ns" rollout status deployment/worker
kubectl -n "$ns" rollout status deployment/controller
kubectl -n "$ns" get httproute workspace -o yaml
host=$(kubectl -n "$ns" get httproute workspace -o jsonpath='{.spec.hostnames[0]}')
curl -sS -o /dev/null -w '%{http_code}\n' "https://$host/api/info"
```

Require current `Accepted` and `ResolvedRefs` conditions and HTTP 401.
Each Pod mounts its own Secret at `/identity` (read-only, `0444`).
Entrypoints copy private keys to `/tmp/identity` (`0700` directory,
`0600` files). Nix installs public SSH configuration under
`/entrypoint/config/<node>` as regular files on a read-only mount.
The shared workload revision contains public files for all enabled nodes.
Updating those files can roll out other nodes of the same architecture.
The controller reads `/identity/password` once on startup.

Run `opencode` on the enrolled host from a shared checkout to
start the jailed TUI against its HTTPS controller. The wrapper reads the
node's user-readable SOPS password into `OPENCODE_PASSWORD` at launch.
Invocations with arguments go directly to the jailed CLI
without injecting the controller password. Activate the enrolled host as well as the
Pi on password rotation. A process running as Ben on the host can read
the password; neither shared project mount includes `/run/secrets`.

## 4. Smoke tests and rotation

1. Add the server on iPhone as `opencode`. Check `hostname; pwd` in
   `~/.config/nix`, `~/.config/nvim` and a repository under `~/Code`.
   Sign in to your provider. With a profile that asks for shell permission,
   request a harmless `pwd` through the model. Reject it, repeat the request
   and choose Allow once. Verify only the approved command returns a path.
2. In the worker, check `nix store info --json` for `trusted: false`
   **before building** and verify the Unix socket URL. Stop on missing or
   unexpected trust. In a disposable directory under `~/Code`, build a
   fixture with `--profile "$HOME/fixture"` and the default `result` link.
   On the host, verify `nix-store --query --roots <output>` includes both
   `result` and the generation under `/var/lib/opencode/direct/home`.
   Test the approved one-line
   `export KATA_PROBE=approved` direnv fixture only in a disposable repository.
3. During a maintenance window delete only the worker Pod, wait for its
   replacement and reuse the original session. Repeat the Nix check and
   verify the profile. Replace the controller separately. Check session
   history and host socket activation.
4. Rotate `kata_<node>_controller_password` in `default.yaml`, update the pin, activate
   the enrolled host and Pi and restart the pipeline. Run
   `kubectl -n "$ns" rollout restart deployment/controller`.
   Confirm the old password fails and update
   the phone. For SSH rotation update both the encrypted private key and
   its matching public key in Nix. Deploy the public keys and restart any
   private-key consumer that did not roll out. Recheck trust and pinned keys.

## Development checks

Run the deployment checks for both nodes. They inspect the Kata Pod
templates, mount isolation, ingress policies, route status and anonymous
401, and use SubjectAccessReview to check the two service accounts.
Controller readiness requires the tool inventory check to pass.

From a session on each node, check `host-diagnostics | jq`, Prometheus
`up`, read-only cluster inspection and sandbox cleanup. Create a disposable
Kata Pod and Service and check a private HTTPRoute. Use Playwright to
navigate to the Service, then close the browser and power it off. Confirm
the jailed TUI and phone see the same session. Test public publication
only with explicit authorization and disposable content: reject first,
then request a new approval, verify the anonymous URL, revoke and verify
traffic stops. Remove the private route before the test resources.

## Local transport test

Run from the repository root as a non-root user with
`NIX_REMOTE=unix:///tmp/identity/nix.sock`. The test verifies untrusted
access, generates disposable loopback keys and substitutes temporary paths
for the worker's actual repositories. It exercises authentication, pairing,
WebSocket tickets, tool policy, remote execution, restart, SSH cancellation
and the restricted Nix login shell. The test uses Linux Landlock to block
symlink creation on the SSH server side. It checks result and profile
links under the worker home, host GC roots, `nix develop` and `nix print-dev-env`
without loading `.envrc`. It does not read Kubernetes Secrets or exercise
SOPS decryption.

```bash
runner=$(nix build --no-link --print-out-paths -f packages/opencode-controller/tests)
"$runner"
```
