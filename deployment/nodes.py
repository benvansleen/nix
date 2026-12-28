import json
import os
import re
import subprocess as sp
import sys
import tempfile
import time
from collections.abc import Mapping
from concurrent.futures import ThreadPoolExecutor
from typing import Any

from .domain import DeploymentId, Entry, History, Participants, Plan, Policy, Role
from .kubernetes import NS, PREFIX, Cluster, Resource, run
from .nix import snapshot
from .orchestration import checks


def eligible(
    items: list[Resource], roles: Mapping[Role, str], server: str = "server"
) -> Participants:
    ready = {
        n["metadata"]["name"]
        for n in items
        if any(
            c["type"] == "Ready" and c["status"] == "True"
            for c in n.get("status", {}).get("conditions", [])
        )
    }
    registered = {n["metadata"]["name"] for n in items}
    participants: list[Role] = []
    for role, node in roles.items():
        if node in ready:
            participants.append(role)
        else:
            print(
                node,
                "offline" if node in registered else "unregistered",
                file=sys.stderr,
            )
    if server not in participants:
        raise RuntimeError("server unavailable")
    return tuple(participants)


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
    selector = controller["spec"]["template"]["spec"]["nodeSelector"]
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
        count = policy.replicas if policy.replicas is not None else 1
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


class Production(Cluster):
    def __init__(self) -> None:
        super().__init__(None, run("kubectl", "config", "current-context"))
        self.server = os.environ["K3S_DEPLOY_SERVER"]
        self.nodes = {n: n for n in os.environ["K3S_DEPLOY_NODES"].split(",")}
        if self.server not in self.nodes or any(
            not re.fullmatch("[a-z0-9][a-z0-9.-]*", n) for n in self.nodes
        ):
            raise ValueError("invalid node inventory")
        self.k("get", "--raw=/readyz")
        uid = self.k("get", "namespace", NS, "-o", "jsonpath={.metadata.uid}")
        if not uid or uid != self.remote(self.server, "identity"):
            raise RuntimeError(
                "kubectl context does not match the configured k3s server"
            )
        self.version = str(json.loads(self.k("get", "--raw=/version"))["gitVersion"])

    def guarded(self, argv: list[str], data: str = "", timeout: int = 120) -> str:
        self.guard()
        with (
            tempfile.TemporaryFile(mode="w+") as request,
            tempfile.TemporaryFile(mode="w+") as response,
        ):
            request.write(data)
            request.seek(0)
            with sp.Popen(argv, stdin=request, stdout=response) as proc:
                deadline = time.monotonic() + timeout
                try:
                    while proc.poll() is None:
                        self.guard()
                        if time.monotonic() >= deadline:
                            raise TimeoutError(
                                f"check remote process before recovery: {argv}"
                            )
                        self.lost.wait(0.2)
                    if proc.returncode:
                        raise sp.CalledProcessError(proc.returncode, argv)
                finally:
                    if proc.poll() is None:
                        proc.kill()
            response.seek(0)
            return response.read().strip()

    def remote(self, node: str, action: str, **fields: Any) -> str:
        if node not in self.nodes:
            raise ValueError(f"{node}: outside current inventory")
        return self.guarded(
            [
                "ssh",
                "-oBatchMode=yes",
                "-oConnectTimeout=10",
                f"ben@{node}",
                "sudo",
                "-n",
                "/run/current-system/sw/bin/k3s-nix",
            ],
            json.dumps(dict(action=action, **fields)),
            900 if action == "apply" else 120,
        )

    def participants(self) -> Participants:
        return eligible(
            json.loads(self.k("get", "nodes", "-o", "json"))["items"],
            self.nodes,
            self.server,
        )

    def audit(self, node: str) -> set[str]:
        entries = {
            f"{name}/{e.rev}": e.path
            for rec in self.state.records.values()
            if node in rec.runtime
            for name, e in rec.runtime[node].entries.items()
        }
        existing = json.loads(self.k("get", "node", node, "-o", "json"))["metadata"][
            "labels"
        ]
        good: set[str] = set(json.loads(self.remote(node, "audit", entries=entries)))
        for rel in entries.keys() - good:
            key = PREFIX + rel.replace("/", "-")
            if key in existing:
                self.k("label", "node", node, key + "-")
        return good

    def restore(self, ident: DeploymentId) -> None:
        state = self.state
        sources = (
            *state.generations,
            *state.history,
            *((state.pending.attempt.operation,) if state.pending else ()),
        )
        rev = next(
            (
                s.git
                for s in sources
                if s.id == ident and re.fullmatch("[a-f0-9]{40}", s.git)
            ),
            None,
        )
        if not rev:
            raise FileNotFoundError(
                f"{ident}: dirty artifacts unavailable; deploy a new revision"
            )
        if snapshot(rev)[0].id != ident:
            raise RuntimeError(f"{rev}: rebuilt artifacts differ from {ident}")

    def deliver(self, node: str, ident: DeploymentId, plan: Plan) -> None:
        runtime = plan.runtime[node]
        entries = {f"{k}/{e.rev}": e.path for k, e in runtime.entries.items()}
        paths = [runtime.bundle]
        if node == self.server:
            paths.append(plan.apply)
        present = self.remote(node, "present", paths=paths) == "yes"
        for attempt in range(2):
            try:
                # Reuse already-rooted remote bundles even from a fresh deployer.
                if attempt or not present:
                    if sp.run(
                        ["nix", "path-info", *paths], capture_output=True
                    ).returncode:
                        self.restore(ident)
                    self.guarded(
                        ["nix", "copy", "--to", f"ssh://ben@{node}", *paths],
                        timeout=1800,
                    )
                self.remote(
                    node,
                    "stage",
                    id=ident,
                    bundle=runtime.bundle,
                    entries=entries,
                    apply=plan.apply,
                )
                break
            except sp.CalledProcessError:
                if attempt:
                    raise
        if entries:
            self.k(
                "label",
                "node",
                node,
                "--overwrite",
                *(key + "=true" for key in labels(runtime.entries)),
            )

    def stage(self, role: Role, ident: DeploymentId, plan: Plan) -> None:
        if plan.server != self.server:
            raise RuntimeError("recorded server differs from configured server")
        if role == self.server:
            if plan.k3sVersion.split(".")[:2] != self.version.split(".")[:2]:
                print(
                    f"warning: recorded {plan.k3sVersion}, running {self.version}",
                    file=sys.stderr,
                )
            for ref in plan.externalSecrets:
                ns, name = ref.split("/", 1)
                if not self.k(
                    "-n", ns, "get", "secret", name, "--ignore-not-found", "-o", "name"
                ):
                    raise RuntimeError(
                        f"missing Secret {ref}; switch server OS prerequisites"
                    )
        self.remote(role, "check", image=plan.image)
        self.audit(role)
        self.deliver(role, ident, plan)

    def gate(self, plan: Plan, roles: Participants) -> None:
        for role in roles:
            published = json.loads(self.k("get", "node", role, "-o", "json"))[
                "metadata"
            ]["labels"]
            if not labels(plan.runtime[role].entries).items() <= published.items():
                raise RuntimeError(f"{role}: missing revision label before apply")

    def apply(self, plan: Plan) -> None:
        print(self.remote(self.server, "apply", id=plan.id, apply=plan.apply))

    def reconcile(self, state: History, roles: Participants) -> None:
        if not state.records:
            return
        pods = json.loads(self.k("get", "pods", "-A", "-o", "json"))["items"]
        for node in roles:
            self.audit(node)
            keep: set[str] = set()
            for ident, plan in state.records.items():
                if node not in plan.runtime:
                    continue
                keep.update(
                    f"{n}/{e.rev}" for n, e in plan.runtime[node].entries.items()
                )
                try:
                    self.deliver(node, ident, plan)
                except (OSError, sp.SubprocessError, RuntimeError) as exc:
                    self.guard()
                    print(
                        f"{node}: catch-up of {ident} deferred: {exc}", file=sys.stderr
                    )
            for pod in pods:
                if pod["spec"].get("nodeName") != node:
                    continue
                for vol in pod["spec"].get("volumes", []):
                    path = vol.get("hostPath", {}).get("path", "")
                    prefix = "/var/lib/k3s-nix/workloads/"
                    if path.startswith(prefix):
                        keep.add(path.removeprefix(prefix))
            wanted = {PREFIX + k.replace("/", "-") for k in keep}
            existing = json.loads(self.k("get", "node", node, "-o", "json"))[
                "metadata"
            ]["labels"]
            for key in existing:
                if key.startswith(PREFIX) and key not in wanted:
                    self.k("label", "node", node, key + "-")
            self.remote(node, "prune", ids=list(state.records), keep=sorted(keep))

    def verify(self, plan: Plan, roles: Participants) -> None:
        remaining = checks(plan, roles)
        start = time.monotonic()

        def ready(key: str, targets: set[str]) -> bool:
            policy = plan.policy[key]
            ns, name = key.split("/", 1)
            daemon = bool(policy.daemon)
            kind = "daemonset" if daemon else "deployment"
            obj = json.loads(self.k("-n", ns, "get", kind, name, "-o", "json"))
            pods = json.loads(self.k("-n", ns, "get", "pods", "-o", "json"))["items"]
            sets: list[Resource] = (
                []
                if daemon
                else json.loads(self.k("-n", ns, "get", "rs", "-o", "json"))["items"]
            )
            candidates = candidate_pods(obj, pods, sets, targets, daemon)
            entries = plan.runtime[next(iter(targets))].entries
            expected = labels({n: entries[n] for n in policy.containers})
            limit = policy.verificationTimeoutSeconds or 300
            if time.monotonic() - start >= limit:
                raise TimeoutError(f"{key}: rollout incomplete after {limit}s")
            if not complete(obj, policy, targets, candidates, expected):
                return False
            if daemon:
                for node in targets:
                    published = json.loads(self.k("get", "node", node, "-o", "json"))[
                        "metadata"
                    ]["labels"]
                    if not expected.items() <= published.items():
                        return False
            return True

        with ThreadPoolExecutor(max_workers=8) as pool:
            while remaining:
                futures = {
                    key: pool.submit(ready, key, targets)
                    for key, targets in remaining.items()
                }
                for key, future in futures.items():
                    if future.result():
                        del remaining[key]
                if remaining:
                    time.sleep(1)
