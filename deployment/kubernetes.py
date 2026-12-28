import json
import subprocess as sp
import threading
import time
import uuid
from collections.abc import Generator
from contextlib import contextmanager
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from .codec import decode, encode
from .domain import History, State

type Resource = dict[str, Any]


HISTORY = "deployment-history"
LOCK = "deployment-lock"
PREFIX = "workloads.vansleen.dev/"
NS = "kube-system"


def run(*args: str, data: str | None = None, timeout: int = 90) -> str:
    return sp.run(
        args,
        check=True,
        text=True,
        input=data,
        stdout=sp.PIPE,
        timeout=timeout,
        # Terminal SIGINT must not kill a concurrent Lease renewal or checkpoint.
        start_new_session=args[0] == "kubectl",
    ).stdout.strip()


def now() -> str:
    return (
        datetime.now(timezone.utc)
        .isoformat(timespec="microseconds")
        .replace("+00:00", "Z")
    )


class Cluster:
    def __init__(self, config: Path | None, context: str) -> None:
        self.args = [
            "kubectl",
            *(["--kubeconfig", str(config)] if config else []),
            "--context",
            context,
            "--request-timeout=10s",
        ]
        self.lost = threading.Event()
        self.rv: str | None = None
        self.state: History = State(None)

    def guard(self) -> None:
        if self.lost.is_set():
            raise RuntimeError("Lease lost; check remote operations before resume")

    def k(self, *args: str, data: str | None = None) -> str:
        self.guard()
        return run(*self.args, *args, data=data, timeout=20)

    def get(self, resource: str) -> Resource | None:
        raw = self.k("-n", NS, "get", resource, "--ignore-not-found", "-o", "json")
        return json.loads(raw) if raw else None

    def put(self, obj: Resource) -> Resource:
        action = "replace" if "resourceVersion" in obj["metadata"] else "create"
        return json.loads(self.k(action, "-f", "-", "-o", "json", data=json.dumps(obj)))

    def load(self) -> History:
        cm = self.get("configmap/" + HISTORY)
        self.rv = cm["metadata"]["resourceVersion"] if cm is not None else None
        self.state = decode(cm["data"]["state"]) if cm is not None else State(None)
        return self.state

    def save(self, state: History) -> None:
        meta = {"name": HISTORY, "namespace": NS}
        if self.rv is not None:
            meta["resourceVersion"] = self.rv
        result = self.put(
            {
                "apiVersion": "v1",
                "kind": "ConfigMap",
                "metadata": meta,
                "data": {"state": encode(state)},
            }
        )
        self.rv = result["metadata"]["resourceVersion"]
        self.state = state

    @contextmanager
    def lease(self, recovery: bool = False) -> Generator[None]:
        lock: Resource = self.get("lease/" + LOCK) or {
            "apiVersion": "coordination.k8s.io/v1",
            "kind": "Lease",
            "metadata": {"name": LOCK, "namespace": NS},
            "spec": {},
        }
        spec = lock["spec"]
        if spec.get("holderIdentity"):
            age = (
                time.time()
                - datetime.fromisoformat(
                    spec["renewTime"].replace("Z", "+00:00")
                ).timestamp()
            )
            if age < spec["leaseDurationSeconds"] or not recovery:
                pending = self.load().pending
                raise RuntimeError(
                    f"Lease held by {spec['holderIdentity']}, phase {type(pending).__name__}; "
                    "check holder stopped before explicit recovery"
                )
        spec.update(
            holderIdentity=str(uuid.uuid4()), renewTime=now(), leaseDurationSeconds=60
        )
        lock = self.put(lock)
        stop = threading.Event()

        def renew() -> None:
            nonlocal lock
            while not stop.wait(12):
                try:
                    lock["spec"]["renewTime"] = now()
                    lock = self.put(lock)
                except Exception:  # noqa: BLE001 - any renewal failure must stop the writer
                    self.lost.set()
                    return

        thread = threading.Thread(target=renew, daemon=True)
        thread.start()
        try:
            yield
        finally:
            stop.set()
            thread.join()
            if not self.lost.is_set():
                lock["spec"]["holderIdentity"] = ""
                self.put(lock)
