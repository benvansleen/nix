"""Batch controller, ownership and readiness checks across all workloads."""

import json
import time
from collections.abc import Mapping

from .domain import Entry, Participants, Plan, Policy
from .kubernetes import PREFIX, Cluster, Resource
from .transitions import checks


def complete(
    controller: Resource,
    policy: Policy,
    nodes: set[str],
    pods: list[Resource],
    labels: dict[str, str],
) -> bool:
    status = controller.get("status", {})
    if status.get("observedGeneration", 0) < controller["metadata"]["generation"]:
        return False
    selector = controller["spec"]["template"]["spec"].get("nodeSelector", {})
    if not labels.items() <= selector.items():
        return False
    active = [p for p in pods if not p["metadata"].get("deletionTimestamp")]
    if policy.daemon:
        if {p["spec"].get("nodeName") for p in active} != nodes:
            return False
        if status.get("updatedNumberScheduled", 0) < len(nodes):
            return False
        count = len(nodes)
    else:
        count = policy.replicas
        if any(
            status.get(k, 0) != count
            for k in (
                "updatedReplicas",
                "replicas",
                "availableReplicas",
                "readyReplicas",
            )
        ):
            return False
    return len(active) == count and all(
        p["spec"].get("nodeName") in nodes
        and labels.items() <= p["spec"].get("nodeSelector", {}).items()
        and any(
            c["type"] == "Ready" and c["status"] == "True"
            for c in p.get("status", {}).get("conditions", [])
        )
        for p in active
    )


def labels(entries: Mapping[str, Entry]) -> dict[str, str]:
    return {PREFIX + name + "-" + e.rev: "true" for name, e in entries.items()}


def owner(obj: Resource) -> str | None:
    return next(
        (
            o["uid"]
            for o in obj["metadata"].get("ownerReferences", [])
            if o.get("controller")
        ),
        None,
    )


def candidate_pods(
    obj: Resource,
    pods: list[Resource],
    sets: list[Resource],
    nodes: set[str],
    daemon: bool,
) -> list[Resource]:
    uid = obj["metadata"]["uid"]
    if daemon:
        return [
            p for p in pods if owner(p) == uid and p["spec"].get("nodeName") in nodes
        ]
    annotation = "deployment.kubernetes.io/revision"
    revision = obj["metadata"].get("annotations", {}).get(annotation)
    active: set[str] = set()
    for rs in sets:
        if owner(rs) != uid:
            continue
        if (
            revision
            and rs["metadata"].get("annotations", {}).get(annotation) == revision
        ):
            active.add(rs["metadata"]["uid"])
        elif rs["spec"].get("replicas", 0) or rs.get("status", {}).get("replicas", 0):
            return []
    return [p for p in pods if owner(p) in active]


def diagnostics(obj: Resource, pods: list[Resource], wanted: int) -> str:
    status = obj.get("status", {})
    counts = ", ".join(
        f"{k}={status[k]}"
        for k in (
            "updatedReplicas",
            "readyReplicas",
            "availableReplicas",
            "updatedNumberScheduled",
            "numberReady",
        )
        if k in status
    )
    lines = [f"desired={wanted}, {counts or 'no rollout status'}"]
    for pod in pods:
        for c in pod.get("status", {}).get("containerStatuses", []):
            if c.get("ready"):
                continue
            waiting = c.get("state", {}).get("waiting", {})
            last = c.get("lastState", {}).get("terminated", {})
            lines.append(
                f"{pod['metadata']['name']}/{c['name']}: {waiting.get('reason', 'not ready')}, last exit {last.get('exitCode', 'unknown')}"
            )
    return "\n  ".join(lines)


def daemon_candidates(
    obj: Resource, pods: list[Resource], revisions: list[Resource]
) -> list[Resource]:
    # A config-only update can reuse the same Nix entrypoint labels.
    template = obj["spec"]["template"]
    hashes: set[str] = set()
    for revision in revisions:
        if owner(revision) != obj["metadata"]["uid"]:
            continue
        recorded = dict(revision["data"]["spec"]["template"])
        recorded.pop("$patch", None)
        if recorded == template:
            hashes.add(revision["metadata"]["labels"]["controller-revision-hash"])
    return [
        p
        for p in pods
        if p["metadata"].get("labels", {}).get("controller-revision-hash") in hashes
    ]


def verify(cluster: Cluster, plan: Plan, roles: Participants) -> None:
    remaining = checks(plan, roles)
    start = time.monotonic()
    while remaining:
        # One kubectl invocation per round, shared by all controller deadlines.
        kinds = "deployments,replicasets,pods,nodes"
        if any(plan.policy[k].daemon for k in remaining):
            kinds += ",daemonsets,controllerrevisions"
        items: list[Resource] = json.loads(cluster.k("get", kinds, "-A", "-o", "json"))[
            "items"
        ]
        published = {
            o["metadata"]["name"]: o["metadata"]["labels"]
            for o in items
            if o["kind"] == "Node"
        }
        for key, targets in list(remaining.items()):
            policy = plan.policy[key]
            ns, name = key.split("/", 1)
            daemon = bool(policy.daemon)
            kind = "DaemonSet" if daemon else "Deployment"
            objects = [o for o in items if o["metadata"].get("namespace") == ns]
            obj = next(
                (
                    o
                    for o in objects
                    if o["kind"] == kind and o["metadata"]["name"] == name
                ),
                None,
            )
            limit = policy.verificationTimeoutSeconds
            if obj is None:
                if time.monotonic() - start >= limit:
                    raise TimeoutError(f"{key}: controller missing after {limit}s")
                continue
            candidates = candidate_pods(
                obj,
                [o for o in objects if o["kind"] == "Pod"],
                [o for o in objects if o["kind"] == "ReplicaSet"],
                targets,
                daemon,
            )
            if daemon:
                candidates = daemon_candidates(
                    obj,
                    candidates,
                    [o for o in objects if o["kind"] == "ControllerRevision"],
                )
            entries = plan.runtime[next(iter(targets))].entries
            expected = labels({n: entries[n] for n in policy.containers})
            wanted = len(targets) if daemon else policy.replicas
            if time.monotonic() - start >= limit:
                raise TimeoutError(
                    f"{key}: incomplete after {limit}s; {diagnostics(obj, candidates, wanted)}"
                )
            if complete(obj, policy, targets, candidates, expected) and all(
                expected.items() <= published.get(node, {}).items() for node in targets
            ):
                print(f"  {key}: {wanted}/{wanted} ready")
                del remaining[key]
        if remaining:
            time.sleep(1)
