# Deploying the k3s environment

`workloads.nix` shares the private registry with the Kubernetes library
and deployment planner. `node.nix` provides the NixOS workload options,
images, persistence and privileged helper. `deploy.nix` packages the CLI
and builds the plan and preview. The node and client share protocol types
in `deployment/helper.py`; the node runs that file with isolated Python.

> **Storage migration:** Follow [the staged local storage runbook](local-storage.md)
> before deploying this branch to a cluster running Longhorn.
> Already on v3? [Provision the two storage images](local-storage.md#8-native-storage-images)
> before applying the new manifests.

Run from the repository root. **Do not switch nodes straight to the branch
tip during migration.** The final NixOS module removes the old store views.
Back up application data and the k3s datastore before rollout. A rollback
restores the recorded manifests and binaries, including charts and CRDs;
it cannot reverse volume writes, schema migrations or cluster resets.

When stderr is a terminal, the deployer displays Nix build and closure copy
progress with the bundled ROM monitor. Use `nix run .#deploy -- switch --no-rom`
for ordinary Nix output. Redirecting stderr also disables ROM. The outer
`nix run` builds the deployer itself before the monitor starts.

## Review without deploying

From the repository root:

```sh
nix develop .#deployment -c bash -ec '
  cd modules/k3s
  ty check
  python3 -B -m unittest discover -s tests
'
nix eval --json .#k3sDeployment.spec
nix build --no-link .#k3s-plan
```

These commands do not call the deployer. Building may use configured Nix
builders. The locked private inputs and native ARM and x86 build capacity
are needed. `runtimeClosure.<hostname>` exposes individual bundles.
The server environment and declarative packages are available under
`k3sDeployment`. Direct `nixidy apply` bypasses the lock and history.

### Compare with the live cluster

```sh
kubectl config current-context
nix run .#deploy.diff
```

This works before Phase 1. It contacts the selected Kubernetes API using
your kubeconfig, without SSH, helper identity checks, a Lease or history
writes. Confirm the context first. It previews the Git-tracked working
tree, including staged additions. Nix may use configured builders.

The preview runs nixidy's manifest streams through `kubectl diff` with
the same ownership labels, server-side CRD flags and prune selectors as
apply. It skips the app-of-apps and refuses arbitrary post-process hooks.
Interactive previews use Difftastic for side-by-side YAML highlighting.
Set `NO_COLOR=1` or redirect stdout for kubectl's plain unified diff.
An explicit `KUBECTL_EXTERNAL_DIFF` takes precedence in all modes.

Preview runs all three classes concurrently, buffering output in a private
temporary directory and printing it in CRD, namespace, manifest order.
Only the CRD preview uses four kubectl workers. Each prune pass still
processes its whole stream with a single worker. Apply remains sequential.
The preview total is wall time, so overlapping class timings do not add up.

Preview and apply print resource counts, elapsed seconds per manifest class
and the total to stderr. These timings include rendering, API calls, pruning
and any diff display, excluding Nix builds, staging and rollout verification.
Only these manifest passes use a private kubectl build with client-go defaults
of 25 requests/s and a burst of 40 per rate limiter. The first build on
each architecture can be expensive. The manifest prune allowlist in
`_manifests.nix` pins kubectl 1.37's defaults except deprecated Endpoints.
It retains Namespace and PersistentVolume coverage under the existing selector.
Neither Endpoints nor EndpointSlices are pruned. Review the list on upgrades.
If the API server shows pressure, compare against `43ea43a`
(same instrumentation with stock kubectl) using `deploy.diff`. Historical
rollbacks still use their originally pinned apply programs.

Exit codes: **0** unchanged, **1** differences, **2** preview error.
Treat diff output as sensitive. Dry runs need appropriate API permissions.
New namespaces or CRDs are never persisted, so dependent resources can
fail validation until their prerequisites exist. This is a point-in-time
preview; it doesn't stage binaries, change labels or verify rollout health.

## Migration order

1. Integrate the helper commits through **`87d1b77`** into the **currently
   deployed OS sources** first. Preserve local modules, pinned package inputs
   and the old `/etc/k3s-nix` targets. Confirm the view paths still match
   live pods. Switch this transitional generation on **every** node. It
   installs the `k3s-nix` helper, its scoped sudo rule and persistent
   `/var/lib/k3s-nix`. Keep this generation available for recovery.
   `03c736a` has the earlier protocol and is insufficient for this deployer.
   Review just the transitional OS changes with `git diff 46a2175..87d1b77`.
2. Integrate the rest of this branch for workload deployment. The OpenCode
   DaemonSets already use revision gates alongside per-node pinning. Check
   the diff for unexpected removals.
   Build and review the plan. **Leave the transitional OS running.** Run a
   clean `nix run .#deploy -- switch` to establish the first stable generation.
   There is no automatic rollback and no earlier recorded target on first
   deployment. Keep the original manifest source available for manual
   recovery if initial activation fails.
3. Verify all workloads, including any deferred nodes. Check for legacy
   mounts, including terminating pods and old controller templates:

   ```sh
   kubectl get pods,deploy,ds,rs,sts -A -o json | jq -r '
     .items[] | select(any(.. | objects | .hostPath?.path? // empty;
       startswith("/etc/k3s-nix/"))) | [.kind,.metadata.namespace,.metadata.name] | @tsv'
   ```

   Keep the views until no live pod or controller that can still create
   legacy pods needs them. Old scaled-down ReplicaSets may remain in rollout
   history. Only then switch the final OS generations. Restore the transitional
   OS before any return to legacy manifests.

## Provisioning the workload image

New plans record each node's `services.k3s.images` by `imageName:imageTag`.
Only archives marked `rollbackOnly` are excluded. Before saving a new
attempt or copying closures, the deployer checks every participating node
through the installed socket helper. If a check fails, verify connectivity,
activate the matching NixOS configuration and allow time for image import.
Retry the original command for a new attempt, or `resume` for an existing one.

`status` checks the union of current and pending requirements. Rollback and
abort use the recorded target and current plans respectively. Older plans
only record the workload image, so check storage images separately for those
generations. `diff` skips image inspection.

Complete the storage runbook through `58ede83` first. Use `01e703d` for
v3 image provisioning and `aeb4643` for initial workload activation.
Then follow [the storage image rollout](local-storage.md#8-native-storage-images).
Skip intermediate launcher commits. Keep a verified
post-Longhorn, pre-runtime deployment generation available for rollback.

For clusters already using revision entrypoints, switch the **image
provisioning** NixOS commit on every node before activating the workload
image change. The provisioning commit leaves existing manifests alone.
`services.k3s.images` supplies a native `localhost/nix-workload:v3` archive
to each k3s agent, including the server. The tag is shared across architectures.
The image contains only directories and symlinks and defaults to UID/GID 65535 unless
overridden by the pod. K3s still manages its own pod sandbox.

Boot uses normal tmpfiles setup. Live activation runs `k3s-images.service`
to reapply only the image rules and check the link against the expected
archive directory. This verifies provisioning; import by k3s is asynchronous.
Check each node locally after live activation, using standalone cri-tools:

```sh
systemctl status k3s-images.service --no-pager
sudo ls -lah /var/lib/rancher/k3s/agent/images/nixos/
sudo "$(nix build --no-link --print-out-paths nixpkgs#cri-tools)/bin/crictl" \
  --config /dev/null --runtime-endpoint unix:///run/k3s/containerd/containerd.sock \
  inspecti localhost/nix-workload:v3
```

If missing, check `/var/lib/rancher/k3s/agent/images/nixos/` and
`journalctl -u k3s -b` for import errors. Verify the image after a controlled
k3s restart if the running agent has not picked up the archive. Do not proceed
until all nodes have it, including nodes that might rejoin later.

From the activation commit, review `nix run .#deploy -- diff`, then run
`nix run .#deploy -- switch` outside OpenCode. Expect a rollout of every
Nix-native controller, including Pi-hole (Recreate). The helper checks each
participant's local CRI image inventory before apply. `Never` forbids a
registry fallback. `status` alone does not check the candidate image.

Keep published tags immutable. Both `v1` and `v2` are still
provisioned for rollback. For a future version add a new definition in `_image.nix`,
keep the old definition in the `images` list alongside the new one, provision
both, then update the reference. Retain archives while any retained plan or
live pod needs them. For rollback to pre-migration generations, ensure their
original pause image is still available too.

## Workload runtime

`mkNixContainer` runs `/entrypoint/run` with the pod's arguments. The
entrypoint derivation pins the launcher and its dependencies, so changing
the runtime changes the workload revision without rebuilding the base image.

```nix
runtime = {
  init = true; # default; false for an application that provides its own init
  shell = false;
  certificates = false;
  timezones = false;
};
```

Tini runs as PID 1, forwards signals to its direct child, reaps orphans and
returns the child's exit status. Application wrappers must `exec` their
long-running process. By default Kubernetes enforces non-root startup with
privilege escalation disabled. For a named identity use:

```nix
runtime.account = self.constants.users.ben;
```

The account provides `uid`, `gid`, `name`, `group`, `home` and optional
`description`. The launcher starts with that UID/GID. Immutable passwd and
group files resolve through v3 links to `/entrypoint/etc`. Pi-hole uses
`setupAccount` to generate these files with its final numeric IDs before
privileged setup runs.

`runtime.fhs = pkgs: [ pkgs.git pkgs.nix ];` adds the filesystem output of
`buildFHSEnv` to the revision. Include the application itself if child
processes need it on PATH. The launcher sets PATH and LD_LIBRARY_PATH for
the process tree, so native programs also see the selected libraries.
Foreign helpers may require additional libraries. No Bubblewrap launcher,
host daemon socket, or writable loader cache is needed. Prometheus omits
this facility. OpenCode uses RuntimeDefault seccomp, a writable `/tmp`
emptyDir and its existing home mount. Check service discovery, PTY, Git,
Nix evaluation and session persistence on both hosts.

Before activation verify the local PVs support kubelet `fsGroup` changes.
OpenCode uses supplementary group 10554 for data, separate from host `users`.
Unbound runs as 10553:10553 with RuntimeDefault seccomp. DNS pod group 10553
applies to **all three DNS claims**, including Pi-hole data. Check these
groups are unused on the hosts. First mount can change group ownership and
permissions recursively. Back up metadata as well as contents. After switching
check trust-anchor updates, DNSSEC, LAN DNS and DHCP. If reverting, stop writers
and verify root can write the Unbound directory and key with capabilities
dropped; restore original ownership where necessary. A rollback does not
restore filesystem metadata.

Pi-hole remains the explicit root-start exception for cron, initialization
and ambient network capabilities. Its privilege-drop interface is separate
from `account`:

```nix
runtime = {
  user = 1000;
  group = 100;
  setup = pkgs: ''
    ${pkgs.coreutils}/bin/chown 1000:100 /data
  '';
};
```

`setup` is shell text or a function from node packages to shell text. It
runs as PID 1 under the container's initial security context, with strict
shell errors. Exported variables persist. Let setup return normally; the
runtime then uses `setpriv` to clear supplementary groups and switch to
the specified UID/GID before launching Tini and the application. Both IDs
must be positive and set together. Omit both to keep the container identity.
The pod must explicitly grant the initial identity and capabilities needed
for setup. Pi-hole also declares `ambientCapabilities` to retain the network
capabilities it needs after dropping privileges. Tini does not supervise cron.

The image maps `/var/run` to `/run`. Optional symlinks resolve only when
the corresponding facility is enabled: `shell` supplies `/bin/sh` and
`/bin/bash`, `certificates` supplies the CA bundle and `SSL_CERT_FILE`,
and `timezones` supplies zoneinfo and `TZDIR`. The launcher's internal
Nix-store Bash interpreter does not require `shell = true`. Applications
still own writable volumes and any additional FHS setup.

Run `nix build --no-link .#checks.x86_64-linux.deployment-image
.#checks.x86_64-linux.deployment-runtime` and repeat for `aarch64-linux`.
The runtime check uses Tini's subreaper mode inside the build sandbox.

## Stage 1: provision the node socket

Persistently activate `84be5ba` on every server and agent.
This adds `k3s-nix.socket`, the per-connection `k3s-nix@.service` and
`k3s-nix-client`. The deployer still uses the sudo helper, including for
apply. Keep that helper and its rule until the transport migration.
No manifest switch is required for this step.

Use a **fresh login** as `ben` on each host (also refresh SSH multiplexed
connections). Check membership and run the following read-only smoke test
in Bash. The empty inspection may report existing valid revisions.

```bash
id -nG
systemctl is-active k3s-nix.socket
stat -c '%U:%G %a' /run/k3s-nix.sock /nix/var/nix/gcroots/k3s /var/lib/k3s-nix/workloads
printf '%s' '{"action":"inspect","image":"localhost/nix-workload:v3","desired":{"deployments":{},"mounted":[],"cleanup":false}}' | k3s-nix-client
```

Expect group `k3s-deploy`, `root:k3s-deploy 660` on the socket and
`root:root 755` on both directories. On the server also verify the
cluster UID against your existing context:

```bash
printf '%s' '{"action":"inspect","identity":true}' | k3s-nix-client
kubectl get namespace kube-system -o jsonpath='{.metadata.uid}{"\n"}'
```

Check `journalctl -b -u 'k3s-nix@*'` if a request fails. Socket membership
grants administrative control of workload pins and pruning. Only trusted
deployers should be members. Do not manually reconcile live state. The
socket rejects `apply` even on the server. Revert to the previous host
generation if needed; preserve all root-owned state.

## Stage 2: switch transport and retire sudo

From stage 1, verify `deploy status` has no pending operation and save
the stable generation. Pause deployments during host activation. On the
server, verify that `ben` can read `~/.kube/config` and traverse the
root-owned `/nix/var/nix/gcroots/k3s/apply` directory. Do not change
ownership of the pins. The NixOS `copy-kubeconfig` unit provisions the
server user's administrator credentials.

Activate the stage 2 NixOS revision on the server first. Verify as `ben`:

```bash
uid="$(printf '%s' '{"action":"inspect","identity":true}' | k3s-nix-client)"
printf '{"action":"check","cluster":"%s"}' "$uid" | k3s-nix-apply
```

Then activate the same revision on both agents. Verify the stage 1 socket
checks again and confirm `/run/current-system/sw/bin/k3s-nix` is gone.
Use the new checkout for `nix run .#deploy.status` and `nix run .#deploy.diff`.
No manifest change is required for this transport migration. To return to
the old deployer, restore stage 1 on **all** nodes first.

## Operations

The app expects an administrator's active kubectl context. It compares the
`kube-system` UID with the server's local API before writing anything. It
uses the local helper and local Nix store when the node name exactly matches
the deployer's hostname. Run from the host as `ben` with the default Nix
store. Other nodes require noninteractive SSH as `ben`, trusted host keys
and Nix daemon trust. `k3s-nix-client` forwards inspection and reconciliation
to the root service. The server-only `k3s-nix-apply` runs as `ben` with a
clean environment. It compares the server user kubeconfig's cluster UID
with the verified UID at startup and before each apply, and verifies the
recorded store path against the deployment pin. Trusted administrators
control the recorded program and retain Kubernetes administrator access.
Workloads can read the whole host store. Keep secrets outside it.

`nix run .#deploy --` takes one of:

| Command | Behaviour |
| --- | --- |
| `diff` | Preview live manifest changes and pruning using the current kubectl context. |
| `test` | Apply live and verify. Accept tracked edits and staged additions. Preserve stable. |
| `switch` | Require clean Git, apply and verify, promote if different from stable. |
| `generations` | List retained switches, provenance and current/stable markers. |
| `status` | Read current, stable, pending, Lease holder, node availability and missing revisions without taking the Lease or repairing state. Requires server access and SSH for remote inspections. |
| `rollback` | Restore stable. `rollback N` also selects generation N; `rollback --previous` restores the previous activation. |
| `resume` | Retry recorded work, including an interrupted abort, or reconcile committed state. |
| `abort-pending` | Reapply and verify current before clearing pending. Requires a current deployment. |

All apply modes can prune resources. Change `generationsToKeep` (default
10) in `modules/k3s/deploy.nix`. Register controllers under
`workloadControllers."namespace/controller"` in their Kubernetes module.
Use the `name` attributes of the same `mkNixContainer` values that supply
the pod specs; set `daemon = true` for DaemonSets. The plan checks the
rendered commands, mounts and selectors and reads the desired replica count.
The per-controller options are `required` and `verificationTimeoutSeconds`
(defaults false and 300). Only Pi-hole requires available capacity. Existing
HTTP/TCP readiness probes run on the candidate pods. Helm releases are
applied with the environment; rollout checks cover Nix workloads.

History uses schema 2, intended for a fresh install. Schema 1 prototype
records are incompatible. Each attempt, active deployment and switched
generation has its own plan. Changing a timeout alone keeps the same
artifact ID. Successful reactivation updates the active policy without
rewriting an existing generation; numbered rollback uses its original policy.

The root service accepts only `inspect` and `reconcile`.
Staging reconciles retained bundles plus the candidate without pruning.
After commit, the deployer protects mounts from live and terminating pods,
withdraws obsolete labels and requests cleanup. Bundle, entrypoint and
server apply roots have separate lifetimes. An unavailable historical
bundle is reported; the candidate must be available on every participant.

### Interruptions and recovery

During manifest application, including restoration by `abort-pending`, the
first Ctrl-C asks the deployer to stop after the helper finishes. Lease
renewal continues. A successful forward apply records `Verifying` before
exit; restoration stays `Aborting`. A second Ctrl-C interrupts the wait.
Other phases stop on the first Ctrl-C. An interrupted command exits with
status 130 unless an operation fails during cleanup or the deferred wait.
Ctrl-C does not roll back Kubernetes changes.

Run `nix run .#deploy -- status`. Before recovery, confirm that local and
remote helpers have stopped, especially after a forced interruption. If
pending, `resume` restages and reapplies the recorded plan or continues an
abort. `abort-pending` requires an existing current deployment. If the
commit succeeded and no operation is pending, `resume` reconciles it.
If interrupted before staging with no pending operation, rerun the command.

Inspect `kube-system/deployment-history` (ConfigMap, `data.state`) and
`kube-system/deployment-lock` (Lease) after a failure. Never remove them to
force progress. After lease expiry, verify the previous deployer and remote
commands have stopped before explicit recovery. A failed test verification
can be replaced by another test. If the first switch reports `VerificationFailed`
with no current or stable deployment, review `diff` and run `switch` from
a corrected clean commit to replace the attempt. `resume` retries the original
plan. An interrupted first apply must be resumed. With a current deployment,
use `resume`, `abort-pending` or rollback to a retained generation. If a node
was offline, reapply or use `resume` after it returns. Missing dirty
artifacts cannot be rebuilt from Git. Before reusing a hostname, remove
the old Node object so it cannot confer stale scheduling labels.
