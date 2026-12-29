# Moving off Longhorn

Read this from the review branch before checking out the stages. **Do not
deploy the tip first.** Use a separate host terminal outside OpenCode. Start
from `90d37ef` with a clean tree. For each stage check out the indicated
commit, run `nix run .#deploy -- diff` (1 means differences, 2 is failure),
review all changes including unrelated drift, then `nix run .#deploy -- switch`
and `nix run .#deploy -- status`. No cluster reset or server flag change.
Keep the runtime/image work separate.

Before starting, verify the kubectl context, healthy deployment history,
available space on each node, backups of the datastore and application data,
and a restore path. Have all three nodes online. Inventory `kubectl get sc`,
`kubectl get pvc -A`, `kubectl get pv` and `kubectl -n longhorn-system get
volumes.longhorn.io`. Check for other provisioners using `rancher.io/local-path`.
Pause other deployment automation during migration.

## 1. Install alongside Longhorn (`b97a52d`)

Check `kubectl -n local-path-storage rollout status deploy/local-path-provisioner`
and `kubectl get sc local-persistent -o yaml`. Expect non-default, Retain,
WaitForFirstConsumer. The deployer does not verify third-party controllers.
Allow registry access for the controller, BusyBox helper and pause image.
The existing persisted `/var/lib/k3s-nix/storage` subtree is outside workload
GC. Local paths have no replication or enforced capacity quotas. Add them to
application-consistent backups; do not assume an existing job covers them.

Test in a disposable namespace: create a `local-persistent` RWO claim,
expect Pending before the first consumer, then mount it in a BusyBox pod
with `runAsUser: 1000`, `runAsGroup: 1000`, `fsGroup: 1000` at pod level.
Write a marker, recreate the pod, and check the marker and node after reboot.
Inspect the PV's `spec.local.path` and node affinity. Delete the test pod and
claim and verify the PV becomes Released and data survives. Account for this
retained directory and PV during manual cleanup. Stop on any mismatch.

## 2. Move monitoring and prepare claims (`6cd141f`)

Prometheus loses local history on pod replacement. Check `/-/ready`, targets,
and Grafana queries. The old claim remains bound for rollback. Retention is
at most roughly 48 hours or 3 GB of blocks; WAL and head also consume space.

Claims live outside nixidy's pruning stream. Keep the namespaces intact.
For each `(service,node)` pair (`opencode,desktop`, `opencode,laptop`,
`dns,pi`), verify actual hostname labels and controller names first. Run:

```sh
set -eu
service=opencode
node=desktop
manifest=$(mktemp)
nix-instantiate --eval --strict --json deployment/local-claims.nix \
  --argstr service "$service" --argstr node "$node" > "$manifest"
kubectl apply -f "$manifest"
rm "$manifest"
kubectl -n "$service" wait --for=condition=Ready pod/bind-"$node" --timeout=180s
kubectl -n "$service" get pvc -o wide
kubectl get pv -o custom-columns='CLAIM:.spec.claimRef.name,PV:.metadata.name,PATH:.spec.local.path,NODE:.spec.nodeAffinity.required.nodeSelectorTerms[*].matchExpressions[*].values'
kubectl -n "$service" delete pod bind-"$node" --wait
```

Check every claim is Bound to a **new**, empty local directory on the correct
node with Retain. Record the mapping. Future hosts also need claims before
activation. A missing claim blocks scheduling; never replace a lost binding
with a fresh claim until the retained volume has been investigated.

## 3. Copy and switch OpenCode (`08d098c`)

Stop clients. Save the current DaemonSet definitions and delete just the two
OpenCode DaemonSets with `--cascade=foreground --wait` so writers are gone.
Verify no processes are using the sources. On each corresponding node copy
`/var/lib/opencode` into `opencode-<node>-data` using the procedure below.
Switch immediately afterwards. Verify both servers, existing sessions and
home access. The home directory stays on the host.

## 4. Copy and switch DNS (`f716f3e`)

Prepare the build, registry images, independent DNS resolution and access by
IP first. Schedule a DNS/DHCP outage. Scale `deployment/pihole` in `dns`
to zero and wait for its pods to disappear. On the Pi copy:

| Source | Claim |
| --- | --- |
| `/etc/pihole` | `pihole-etc` |
| `/etc/dnsmasq.d` | `dnsmasq` |
| `/var/lib/unbound` | `unbound-state` |

Verify the trust anchor directory is root-owned and writable by Unbound,
and the Pi-hole database is writable by 1000:1000. Restore the desired
replica count via the switch. Verify LAN DNS, DNSSEC, DHCP leases, gravity,
and logs. Recheck after a controlled reboot before retiring old storage.

### Copy procedure and recovery

For each pair set `src` and `dst` to the exact source and verified PV path
on that host. Inspect mounts and symlinks first. As root, with writers stopped:

```sh
set -eu
case "$dst" in /var/lib/k3s-nix/storage/pvc-*) ;; *) exit 1;; esac
test -d "$src" && test -d "$dst" || exit 1
test "$(realpath "$dst")" = "$dst"
existing=$(find "$dst" -mindepth 1 -print -quit)
test -z "$existing"
rsync -aHAX --numeric-ids "$src/" "$dst/"
rsync -aHAXnci --numeric-ids "$src/" "$dst/"
```

Require no reported differences. Keep original directories and persistence
rules during recovery. If interrupted before cutover, reapply the preceding
generation to restore the controllers. After new writes, stop the new writers,
back up both copies and reconcile data before reverting to host paths.
Generation rollback only changes manifests and binaries. Do not deploy a
pre-storage generation once claims exist without reviewing namespace pruning.

## 5. Manual retirement, then `0442c68` or storage review commit `2294757`

This is a rollback boundary. Confirm every consumer including out-of-repo
workloads, detached volumes, backups and snapshots. Check pending claims with
no class before making local storage default. Explicitly decide whether to
export or discard the old Prometheus history. Resolve all Longhorn claims
and retained volumes through Longhorn before uninstalling. Retain alone
cannot protect data from an uninstall.

Freeze applies of earlier generations. Follow the installed version's
[Longhorn uninstall procedure](https://longhorn.io/docs/latest/deploy/uninstall/)
for a GitOps/manifest installation, including the deletion confirmation
setting and matching uninstall job. There is no Helm release managed by Helm.
Do not rely on nixidy pruning or force-delete the namespace. Verify the job
completed and check CRDs, webhooks, StorageClasses, mounts and remaining
resources. Stop if any Longhorn dependencies remain.

Now switch the final workload manifests. Verify exactly one default class,
all claims, and `deploy status`. Only then activate the final NixOS configs
on all nodes after confirming no other iSCSI users. Inspect the old unmanaged
`/usr/bin/iscsiadm` link and persisted Longhorn files separately; removing
declarations does not erase them. Never roll back across uninstall without
restoring Longhorn first. Use a forward fix based on the final stage.
