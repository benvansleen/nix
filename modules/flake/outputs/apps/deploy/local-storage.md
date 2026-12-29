# Moving off Longhorn

Read this from the review branch before checking out the stages. **Do not
deploy the tip first.** Use a separate host terminal outside OpenCode. Start
from `90d37ef` with a clean tree. For each stage check out the indicated
commit, run `nix run .#deploy -- diff` (1 means differences, 2 is failure),
review all changes including unrelated drift, then `nix run .#deploy -- switch`
and `nix run .#deploy -- status`. No cluster reset or server flag change.
Keep the runtime/image work separate. Read this runbook from the branch tip
throughout: intermediate commits may lack it or contain obsolete instructions.

```sh
git show HEAD:modules/flake/outputs/apps/deploy/local-storage.md
git worktree add --detach ~/k3s-rollout 90d37ef
cd ~/k3s-rollout
```

For **each workload stage** below, use `git switch --detach <commit>`, then
preview before stopping writers. Switch only after completing that stage's
preparations. Record `nix run .#deploy -- generations` after successful switches.
Avoid `deploy test` during migration: it also applies and prunes live resources.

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
The provisioner creates `storage` under `/var/lib/k3s-nix`, outside workload
GC. On desktop and laptop, `findmnt -T /var/lib/k3s-nix` must show the
impermanence-backed mount before provisioning. Verify it again after reboot.
Check `noexec` compatibility with downloaded OpenCode tools. The Pi uses
persistent ext4. Local paths have no replication or enforced capacity quotas. Add them to
application-consistent backups; do not assume an existing job covers them.

Test in a disposable namespace: create a `local-persistent` RWO claim,
expect Pending before the first consumer, then mount it in a BusyBox pod
with `runAsUser: 1000`, `runAsGroup: 100`, `fsGroup: 10554` at pod level.
Write a marker, recreate the pod, and check the marker and node after reboot.
Inspect the PV's `spec.local.path` and node affinity. Delete the test pod and
claim and verify the PV becomes Released and data survives. Account for this
retained directory and PV during manual cleanup. Stop on any mismatch.

## 2. Move monitoring and pre-bind claims (`f9557be`)

Prometheus loses local history on pod replacement. Check `/-/ready`, targets,
and Grafana queries. The old claim remains bound for rollback. Retention is
at most roughly 48 hours or 3 GB of blocks; WAL and head also consume space.

This switch creates five local PVCs and three temporary read-only consumers.
Check for pre-existing claims of the same names **before** switching. Existing
writers still use host paths. After the switch, check the consumers separately:

```sh
kubectl -n opencode wait --for=condition=Ready pod/bind-desktop pod/bind-laptop --timeout=180s
kubectl -n dns wait --for=condition=Ready pod/bind-dns --timeout=180s
kubectl get pvc -A -o wide
kubectl get pv -o custom-columns='CLAIM:.spec.claimRef.name,PV:.metadata.name,PATH:.spec.local.path,NODE:.spec.nodeAffinity.required.nodeSelectorTerms[*].matchExpressions[*].values'
```

Check every claim is Bound to a **new**, empty local directory on the correct
node with Retain. Record PV names, UIDs, paths and affinity. Leave binding pods
in place during copying; nixidy prunes them at cutover. Future hosts get claims
from the OpenCode node list and bind on first application use.

## 3. Copy and switch OpenCode (`3364657`)

Stop clients. Save the current DaemonSet definitions outside the Git tree:

```sh
kubectl -n opencode get ds opencode-desktop opencode-laptop -o yaml > ~/opencode-before-migration.yaml
kubectl -n opencode delete ds opencode-desktop opencode-laptop --cascade=foreground --wait
kubectl -n opencode get pods -o wide
```

Verify no processes are using the sources. On each corresponding node copy
`/var/lib/opencode` into `opencode-<node>-data` using the procedure below.
Switch immediately afterwards. Verify both servers, existing sessions and
home access. The home directory stays on the host. Check both OpenCode bind
pods are gone and the same PVCs and PVs are still bound.

## 4. Copy and switch DNS (`548036c`)

Prepare the build, registry images, independent DNS resolution and access by
IP first. Schedule a DNS/DHCP outage.

```sh
kubectl -n dns scale deployment/pihole --replicas=0
kubectl -n dns get pods -o wide
```

Wait for Pi-hole pods to disappear; `bind-dns` should remain. On the Pi copy:

| Source | Claim |
| --- | --- |
| `/etc/pihole` | `pihole-etc` |
| `/etc/dnsmasq.d` | `dnsmasq` |
| `/var/lib/unbound` | `unbound-state` |

Verify the trust anchor directory is root-owned and writable by Unbound,
and the Pi-hole database is writable by 1000:1000. Restore the desired
replica count via the switch. Verify LAN DNS, DNSSEC, DHCP leases, gravity,
and logs. Verify `bind-dns` is gone. Recheck after a controlled reboot before
retiring old storage.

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
### Rolling back across claim creation

PVCs are normal nixidy resources. Removing an OpenCode host from the registry,
removing an application, or rolling back before `f9557be` can prune its claims.
Review `deploy diff` and compare the actual PVC inventory before any rollback.
`Retain` preserves a Released PV and its files, not its claim or automatic
rebinding. A new claim with the old name has a different UID and can receive
empty storage. Stop writers and suspend deploys before recovery.

To recover a Released PV, verify the old claim is gone, back up its data and
inspect the recorded path, capacity, class and node affinity. Reserve the PV
for the intended namespace/name by replacing its stale `spec.claimRef` with
that namespace and name (no old UID or resourceVersion). Recreate the matching
claim with `spec.volumeName` set to the retained PV before starting workloads.
Verify Bound, original PV identity and file contents before resuming. If an
empty replacement already bound, preserve any new writes before releasing it.
Never clear claimRef on a Bound volume. This is exceptional recovery only.

## 5. Release old metrics storage (`1e8dc88`)

Before switching, inspect the **actual** PV, whose policy may differ from the
current class. Export history if needed. Stop unless deletion is acceptable
or the PV is verified Retain.

```sh
pv=$(kubectl -n monitoring get pvc prometheus-data-longhorn -o jsonpath='{.spec.volumeName}')
kubectl get pv "$pv" -o wide
```

Expect only `monitoring/prometheus-data-longhorn` to be pruned. After switching,
verify that claim is gone, inspect its PV and confirm all five local bindings.
Do not reapply an older plan that would recreate the old metrics claim.

## 6. Manual retirement, then `58ede83`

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

## 7. Image provisioning and non-root activation

Use `01e703d` for NixOS activation on every node, combining host cleanup
and image provisioning. Check the service and standalone `crictl` image
inventory as described in [README.md](README.md) locally on all three.
Then run `git switch --detach aeb4643`. Follow the architecture
checks, group permission checks and workload rollout in [README.md](README.md).
Skip the intermediate launcher commits. Expect another DNS interruption.

## 8. Native storage images

Start here if v3 is already running and Longhorn is retired. Return to the
clean candidate revision in your rollout checkout. Record the stable generation
and keep the previous NixOS generations and image archives for rollback.
Both the controller and BusyBox helper use `Never`. Their tags hash the
image derivations for both architectures, so a change on either architecture
can require reprovisioning **every** node.

1. Persistently switch each node's NixOS configuration
   to this same revision using your normal host rollout. Leave manifests
   alone until all three nodes have imported both native images.
2. On each node, from the same checkout, read the expected references from
   the rendered Deployment and helper ConfigMap and check them in Bash.
   Stop on a failed check. Import is asynchronous; see the [image
   troubleshooting steps](README.md#provisioning-the-workload-image).

```bash
set -eo pipefail
systemctl status k3s-images.service --no-pager
manifests="$(nix build --no-link --print-out-paths .#k3sDeployment.environmentPackage)"
cri="$(nix build --no-link --print-out-paths nixpkgs#cri-tools)/bin/crictl"
for name in local-path-provisioner busybox; do
  ref="$(grep -RhoE "localhost/$name:[0-9a-f]{64}" "$manifests" | sort -u)"
  [[ "$ref" != *$'\n'* ]] || { echo "Ambiguous references for $name" >&2; exit 1; }
  sudo "$cri" --config /dev/null \
    --runtime-endpoint unix:///run/k3s/containerd/containerd.sock inspecti "$ref" >/dev/null
  echo "Found $ref"
done
```

3. Outside OpenCode, check `nix run .#deploy.status`, review
   `nix run .#deploy.diff` (exit 1 means changes, 2 means failure), then
   run `nix run .#deploy.switch`. Check `nix run .#deploy.status` and
   `kubectl -n local-path-storage rollout status deploy/local-path-provisioner`.
   Confirm the Deployment and `local-path-config` helper template reference
   the expected tags. The deployer's workload checks do not cover these images.
4. Repeat the disposable PVC test in step 1 using the **new helper reference**
   as the consumer image with `imagePullPolicy: Never` and `/bin/sh`.
   Use a node selector for each target hostname in turn, with a fresh claim
   per node. Existing bound claims never exercise provisioning. Verify all
   application claims remain Bound and account for the Released test PVs.

If provisioning fails, stop creating claims, inspect pod events and controller
logs, and restore the previous image references before rolling back to the
recorded generation. The original registry images may require network access.
Do not delete application claims or roll back across Longhorn removal.
