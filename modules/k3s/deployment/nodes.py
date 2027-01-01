import json
import os
import re
import socket
import subprocess as sp
import sys
import tempfile
import time
from collections import Counter
from collections.abc import Mapping
from dataclasses import asdict
from typing import IO, Any

import msgspec

from .domain import DeploymentId, History, Participants, Plan, Role
from .helper import Bundle, Desired
from .kubernetes import LOCK, NS, PREFIX, Cluster, Resource, run
from .nix import nix_command, snapshot
from .opencode import verify_workspace
from .rollout import labels, verify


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


class Inspection(msgspec.Struct, frozen=True):
    missing: tuple[str, ...]
    valid: tuple[str, ...]
    tags: tuple[str, ...] | None = None


def desired_node(
    state: History,
    node: str,
    server: str,
    candidate: Plan | None = None,
    pods: list[Resource] | None = None,
) -> Desired:
    plans = dict(state.records)
    if candidate:
        plans[candidate.id] = candidate
    bundles: dict[str, Bundle] = {}
    for ident, plan in plans.items():
        if node not in plan.runtime:
            continue
        runtime = plan.runtime[node]
        bundles[ident] = Bundle(
            runtime.bundle,
            {f"{k}/{e.rev}": e.path for k, e in runtime.entries.items()},
            plan.apply if node == server else None,
        )
    prefix = "/var/lib/k3s-nix/workloads/"
    mounted = {
        path.removeprefix(prefix)
        for pod in pods or []
        if pod["spec"].get("nodeName") == node
        for vol in pod["spec"].get("volumes", [])
        if (path := vol.get("hostPath", {}).get("path", "")).startswith(prefix)
    }
    return Desired(bundles, tuple(sorted(mounted)), pods is not None)


def gate_key(rel: str) -> str:
    return PREFIX + rel.replace("/", "-")


class Production(Cluster):
    def __init__(self, *, rom: bool) -> None:
        self.rom = rom
        super().__init__(None, run("kubectl", "config", "current-context"))
        self.server = os.environ["K3S_DEPLOY_SERVER"]
        self.hostname = socket.gethostname()
        self.nodes = {n: n for n in os.environ["K3S_DEPLOY_NODES"].split(",")}
        if self.server not in self.nodes or any(
            not re.fullmatch("[a-z0-9][a-z0-9.-]*", n) for n in self.nodes
        ):
            raise ValueError("invalid node inventory")
        self.k("get", "--raw=/readyz")
        uid = self.k("get", "namespace", NS, "-o", "jsonpath={.metadata.uid}")
        if not uid or uid != self.helper(self.server, "inspect", identity=True):
            raise RuntimeError(
                "kubectl context does not match the configured k3s server"
            )
        self.cluster_uid = uid
        self.helper(self.server, "check", cluster=uid)
        self.version = str(json.loads(self.k("get", "--raw=/version"))["gitVersion"])

    def guarded(
        self,
        argv: list[str],
        data: str = "",
        timeout: int = 120,
        *,
        stderr: IO[bytes] | None = None,
    ) -> str:
        self.guard()
        with (
            tempfile.TemporaryFile(mode="w+") as request,
            tempfile.TemporaryFile(mode="w+") as response,
        ):
            request.write(data)
            request.seek(0)
            # The deployer handles terminal SIGINT and controls the child's lifetime.
            with sp.Popen(
                argv,
                stdin=request,
                stdout=response,
                stderr=stderr,
                start_new_session=True,
            ) as proc:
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

    def helper(self, node: str, action: str, **fields: Any) -> str:
        if node not in self.nodes:
            raise ValueError(f"{node}: outside current inventory")
        if action in ("apply", "check"):
            if node != self.server:
                raise ValueError("manifest application requires the server")
            argv = ["/run/current-system/sw/bin/k3s-nix-apply"]
        elif action in ("inspect", "reconcile"):
            argv = ["/run/current-system/sw/bin/k3s-nix-client"]
        else:
            raise ValueError("unknown node operation")
        if node != self.hostname:
            argv = [
                "ssh",
                "-oBatchMode=yes",
                "-oConnectTimeout=10",
                f"ben@{node}",
                *argv,
            ]
        return self.guarded(
            argv,
            json.dumps(dict(action=action, **fields)),
            900 if action == "apply" else 120,
        )

    def participants(self) -> Participants:
        return eligible(
            json.loads(self.k("get", "nodes", "-o", "json"))["items"],
            self.nodes,
            self.server,
        )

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
        if rev is None:
            raise FileNotFoundError(
                f"{ident}: dirty artifacts unavailable; deploy a new revision"
            )
        if snapshot(rev, self.rom)[0].id != ident:
            raise RuntimeError(f"{rev}: rebuilt artifacts differ from {ident}")

    def inspect(
        self,
        node: str,
        desired: Desired,
        image: str | None = None,
        *,
        inventory: bool = False,
    ) -> Inspection:
        return msgspec.json.decode(
            self.helper(
                node,
                "inspect",
                desired=asdict(desired),
                image=image,
                inventory=inventory,
            ),
            type=Inspection,
        )

    def unavailable_images(self, node: str, images: tuple[str, ...]) -> list[str]:
        if not images:
            return []
        try:
            tags = self.inspect(node, Desired({}), inventory=True).tags
        except (OSError, sp.CalledProcessError, msgspec.DecodeError) as exc:
            print(f"  {node}: image inventory failed: {exc}", file=sys.stderr)
            return list(images)
        if tags is not None:
            missing = sorted(set(images).difference(tags))
            for image in missing:
                print(f"  {node}: missing image {image}", file=sys.stderr)
            return missing
        # Older helpers ignore inventory. Require a successful inspecti per tag.
        unavailable = []
        for image in images:
            try:
                self.inspect(node, Desired({}), image)
            except (OSError, sp.CalledProcessError) as exc:
                print(f"  {node}: cannot verify {image}: {exc}", file=sys.stderr)
                unavailable.append(image)
        return unavailable

    def check_images(self, plan: Plan, roles: Participants) -> None:
        failures = []
        for node in roles:
            images = plan.required_images(node)
            unavailable = self.unavailable_images(node, images)
            print(
                f"  {node}: {len(images) - len(unavailable)}/{len(images)} images verified"
            )
            failures.extend(f"{node}: {ref}" for ref in unavailable)
        if failures:
            raise RuntimeError(
                "Missing or unverifiable images: "
                + ", ".join(failures)
                + ". Check node access and activate the matching NixOS configuration."
            )

    def sync(self, node: str, desired: Desired, candidate: Plan | None = None) -> None:
        existing = json.loads(self.k("get", "node", node, "-o", "json"))["metadata"][
            "labels"
        ]
        report = self.inspect(node, desired)
        valid = {gate_key(k) for k in report.valid}
        wanted = {gate_key(k) for k in (*desired.entries, *desired.mounted)}
        remove = {
            k
            for k in existing
            if k.startswith(PREFIX)
            and (k not in valid or (desired.cleanup and k not in wanted))
        }
        if remove:
            self.k("label", "node", node, *(k + "-" for k in sorted(remove)))
        required = candidate.id if candidate else None
        missing = set(report.missing)
        for attempt in range(2):
            transfer: set[str] = set()
            for ident, b in desired.deployments.items():
                paths = missing.intersection(b.paths)
                if not paths:
                    continue
                try:
                    if sp.run(
                        ["nix", "path-info", *sorted(paths)],
                        capture_output=True,
                        check=False,
                    ).returncode:
                        self.restore(DeploymentId(ident))
                    transfer.update(paths)
                except (OSError, sp.SubprocessError, RuntimeError) as exc:
                    self.guard()
                    if ident == required:
                        raise
                    print(
                        f"{node}: retained {ident[:12]} unavailable: {exc}",
                        file=sys.stderr,
                    )
            if transfer and node != self.hostname:
                with nix_command(
                    self.rom, "copy", "--to", f"ssh://ben@{node}", *sorted(transfer)
                ) as (argv, progress):
                    self.guarded(argv, timeout=1800, stderr=progress)
            try:
                verified = msgspec.json.decode(
                    self.helper(
                        node, "reconcile", desired=asdict(desired), required=required
                    ),
                    type=list[str],
                )
                break
            except sp.CalledProcessError:
                if attempt:
                    raise
                # GC may have raced the copy before the helper installed roots.
                missing = set(self.inspect(node, desired).missing)
        else:
            raise RuntimeError("reconciliation failed")
        add = {
            gate_key(k)
            for k in verified
            if existing.get(gate_key(k)) != "true" or gate_key(k) in remove
        }
        if add:
            self.k(
                "label",
                "node",
                node,
                "--overwrite",
                *(k + "=true" for k in sorted(add)),
            )
        print(
            f"  {node}: {len(verified)} revisions verified, {len(transfer)} store paths copied"
        )

    def stage(self, role: Role, plan: Plan) -> None:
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
        self.sync(role, desired_node(self.state, role, self.server, plan), plan)

    def gate(self, plan: Plan, roles: Participants) -> None:
        for role in roles:
            published = json.loads(self.k("get", "node", role, "-o", "json"))[
                "metadata"
            ]["labels"]
            if not labels(plan.runtime[role].entries).items() <= published.items():
                raise RuntimeError(f"{role}: missing revision label before apply")

    def apply(self, plan: Plan) -> None:
        output = self.helper(
            self.server, "apply", cluster=self.cluster_uid, id=plan.id, apply=plan.apply
        )
        counts: Counter[str] = Counter()
        for line in output.splitlines():
            action = line.rpartition(" ")[2]
            if action in {
                "created",
                "configured",
                "unchanged",
                "pruned",
                "serverside-applied",
            }:
                counts[action] += 1
            else:
                print(line)
        if counts:
            print("  " + ", ".join(f"{n} {action}" for action, n in counts.items()))

    def reconcile(self, state: History, roles: Participants) -> None:
        if not state.records:
            return
        pods = json.loads(self.k("get", "pods", "-A", "-o", "json"))["items"]
        for node in roles:
            desired = desired_node(state, node, self.server, pods=pods)
            if desired.deployments:
                self.sync(node, desired)

    def status(self) -> None:
        state = self.state
        lock = self.get("lease/" + LOCK) or {}
        print(
            "Current:",
            state.current or "none",
            state.active.git if state.active else "",
        )
        print(
            "Stable:",
            state.stable,
            state.generation(state.stable).git if state.stable is not None else "",
        )
        print("Lease holder:", lock.get("spec", {}).get("holderIdentity") or "none")
        p = state.pending
        print(
            "Pending:",
            type(p.attempt.operation).__name__ if p else "none",
            type(p).__name__ if p else "",
            p.attempt.operation.git if p else "",
        )
        nodes = json.loads(self.k("get", "nodes", "-o", "json"))["items"]
        for node in eligible(nodes, self.nodes, self.server):
            images: set[str] = set()
            for record in (state.active, p.attempt if p else None):
                if record and node in record.plan.runtime:
                    images.update(record.plan.required_images(node))
            unavailable = self.unavailable_images(node, tuple(sorted(images)))
            print(
                node,
                "Missing or unverifiable images:",
                ", ".join(unavailable) or "none",
            )
            desired = desired_node(
                state, node, self.server, p.attempt.plan if p else None
            )
            published = next(
                o["metadata"]["labels"] for o in nodes if o["metadata"]["name"] == node
            )
            try:
                report = self.inspect(node, desired)
            except (OSError, sp.SubprocessError) as exc:
                print(node, "Ready; inspection failed:", exc)
                continue
            missing = sorted(
                k
                for k in desired.entries
                if k not in report.valid or published.get(gate_key(k)) != "true"
            )
            print(
                node,
                "Ready; missing revisions:",
                ", ".join(missing) or "none",
                f"({len(report.missing)} missing store paths)",
            )

    def verify(self, plan: Plan, roles: Participants) -> None:
        verify(self, plan, roles)
        for node in roles:
            if f"opencode-kata-{node}/kata-controller" in plan.policy:
                verify_workspace(self, node)
