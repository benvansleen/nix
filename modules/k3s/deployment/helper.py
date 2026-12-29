"""Root-only local endpoint. No caller-supplied filesystem destinations or commands."""

import fcntl
import json
import os
import re
import subprocess as sp
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any

ROOT = Path("/nix/var/nix/gcroots/k3s")
DATA = Path("/var/lib/k3s-nix")
PUBLIC = DATA / "workloads"
STORE = r"/nix/store/[0-9a-z]{32}-[a-zA-Z0-9+._?=-]+"
NAME = r"[a-z0-9][a-z0-9-]{0,45}"
REV = r"[a-f0-9]{16}"
ID = r"[a-f0-9]{64}"


def checked(pattern: str, value: str) -> str:
    if not re.fullmatch(pattern, value):
        raise ValueError(f"invalid argument: {value!r}")
    return value


def link(path: Path, target: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    try:
        path.symlink_to(target)
    except FileExistsError:
        if not path.is_symlink() or os.readlink(path) != target:
            raise RuntimeError(f"immutable link conflict: {path}")


def closure(*paths: str) -> set[str]:
    registered = set(
        sp.check_output(["nix-store", "-qR", *paths], text=True).splitlines()
    )
    if not set(paths) <= registered or not all(Path(p).exists() for p in registered):
        raise FileNotFoundError("incomplete Nix closure")
    return registered


def valid(
    rel: Path, expected: str | None = None, registered: set[str] | None = None
) -> bool:
    pin = ROOT / "workloads" / rel
    public = PUBLIC / rel
    if not pin.is_symlink() or not public.is_symlink():
        return False
    target = os.readlink(pin)
    if (
        not re.fullmatch(STORE, target)
        or os.readlink(public) != target
        or (expected is not None and target != expected)
    ):
        return False
    try:
        if registered is None or target not in registered:
            closure(target)
        return os.access(public / "run", os.X_OK)
    except (FileNotFoundError, sp.CalledProcessError):
        return False


def stage(ident: str, bundle: str, entries: dict[str, str], apply: str | None) -> None:
    link(ROOT / "deployments" / ident, bundle)
    if apply is not None:
        link(ROOT / "apply" / ident, apply)
    for rel, target in entries.items():
        link(ROOT / "workloads" / rel, target)
    registered = closure(bundle)
    expected = set((Path(bundle) / "store-paths").read_text().splitlines())
    if not set(entries.values()) <= expected <= registered:
        raise RuntimeError("incomplete bundle")
    if apply is not None:
        closure(apply)
    for rel, target in entries.items():
        link(PUBLIC / rel, target)
        if not valid(Path(rel), target, registered):
            raise RuntimeError(f"invalid entrypoint {rel}")


def prune(ids: set[str], keep: set[str]) -> None:
    for directory in [PUBLIC, ROOT / "workloads"]:
        for p in directory.glob("*/*"):
            if p.is_symlink() and str(p.relative_to(directory)) not in keep:
                p.unlink()
    for directory in [ROOT / "deployments", ROOT / "apply"]:
        for p in directory.glob("*"):
            if p.is_symlink() and p.name not in ids:
                p.unlink()


@dataclass(frozen=True)
class Bundle:
    bundle: str
    entries: dict[str, str]
    apply: str | None

    @property
    def paths(self) -> tuple[str, ...]:
        return (self.bundle, self.apply) if self.apply is not None else (self.bundle,)


@dataclass(frozen=True)
class Desired:
    deployments: dict[str, Bundle]
    mounted: tuple[str, ...] = ()
    cleanup: bool = False

    @property
    def entries(self) -> dict[str, str]:
        result: dict[str, str] = {}
        for b in self.deployments.values():
            for key, path in b.entries.items():
                if result.setdefault(key, path) != path:
                    raise ValueError(f"conflicting revision {key}")
        return result

    def validate(self, server: bool) -> None:
        for ident, b in self.deployments.items():
            checked(ID, ident)
            if (b.apply is not None) != server:
                raise ValueError("wrong node role")
            for path in b.paths:
                checked(STORE, path)
        for rel, target in self.entries.items():
            checked(NAME + "/" + REV, rel)
            checked(STORE, target)
        for rel in self.mounted:
            checked(NAME + "/" + REV, rel)
        if self.cleanup and not self.deployments:
            raise ValueError("refusing cleanup without history")


def inspect(desired: Desired) -> dict[str, list[str]]:
    entries = desired.entries
    paths = {p for b in desired.deployments.values() for p in b.paths}
    published = {
        str(p.relative_to(PUBLIC)) for p in PUBLIC.glob("*/*") if p.is_symlink()
    }
    return {
        "missing": sorted(p for p in paths if not Path(p).exists()),
        "valid": sorted(k for k in published if valid(Path(k), entries.get(k))),
    }


def reconcile(desired: Desired, required: str | None) -> list[str]:
    verified: set[str] = set()
    if required is not None and required not in desired.deployments:
        raise ValueError("missing candidate")
    for ident, b in desired.deployments.items():
        if ident != required and any(not Path(p).exists() for p in b.paths):
            continue
        try:
            stage(ident, b.bundle, b.entries, b.apply)
        except (FileNotFoundError, sp.CalledProcessError) as exc:
            if ident == required:
                raise
            print(f"Retained bundle {ident[:12]} unavailable: {exc}", file=sys.stderr)
            continue
        verified.update(b.entries)
    if desired.cleanup:
        prune(set(desired.deployments), set(desired.entries).union(desired.mounted))
    return sorted(verified)


def request(req: dict[str, Any], server: bool) -> Desired:
    raw = req["desired"]
    desired = Desired(
        {k: Bundle(**v) for k, v in raw["deployments"].items()},
        tuple(raw["mounted"]),
        raw["cleanup"],
    )
    desired.validate(server)
    return desired


def handle(req: dict[str, Any], server: bool) -> str:
    """The complete socket API. Never execute a supplied store program here."""
    action = req["action"]
    if action == "inspect" and server and req.get("identity"):
        return sp.check_output(
            [
                "kubectl",
                "get",
                "namespace",
                "kube-system",
                "-o",
                "jsonpath={.metadata.uid}",
            ],
            text=True,
        )
    if action not in ("inspect", "reconcile"):
        raise ValueError("unsupported operation on this node")
    desired = request(req, server)
    if action == "reconcile":
        # Serialize socket instances and the transitional sudo transport.
        fd = os.open(DATA, os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            return json.dumps(reconcile(desired, req.get("required")))
        finally:
            os.close(fd)
    if req.get("image"):
        sp.run(["systemctl", "is-active", "--quiet", "k3s.service"], check=True)
        image = checked(r"[a-z0-9][a-zA-Z0-9./:_-]+", req["image"])
        config = Path("/etc/crictl.yaml")
        sp.run(
            [
                "crictl",
                "--config",
                str(config) if config.exists() else os.devnull,
                "--runtime-endpoint",
                "unix:///run/k3s/containerd/containerd.sock",
                "inspecti",
                image,
            ],
            stdout=sp.DEVNULL,
            check=True,
        )
    return json.dumps(inspect(desired))


def serve(server: bool) -> None:
    # One EOF-delimited request per systemd instance. A truncated reply
    # must never be mistaken for a successful empty reconciliation.
    raw = sys.stdin.buffer.read(4_194_305)
    if len(raw) > 4_194_304:
        raise ValueError("request exceeds 4 MiB")
    print(json.dumps(handle(json.loads(raw), server)))


def main() -> None:
    os.umask(0o022)
    if (
        os.geteuid() != 0
        or not DATA.is_dir()
        or DATA.is_symlink()
        or DATA.stat().st_uid != 0
        or DATA.stat().st_mode & 0o022
    ):
        raise RuntimeError(
            "need root and root-owned /var/lib/k3s-nix; switch node prerequisites"
        )
    server = sys.argv[1] == "server"
    if sys.argv[2:] == ["socket"]:
        serve(server)
        return
    if len(sys.argv) != 2:
        raise ValueError("invalid transport")
    req = json.load(sys.stdin)
    if req["action"] == "apply" and server:
        path = checked(STORE, req["apply"])
        if os.readlink(
            ROOT / "apply" / checked(ID, req["id"])
        ) != path or not path.endswith("-k3s-apply"):
            raise ValueError("apply package is not pinned for this deployment")
        os.execv(path, [path])
    else:
        print(handle(req, server))


if __name__ == "__main__":
    main()
