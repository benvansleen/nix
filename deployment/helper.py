"""Root-only local endpoint. No caller-supplied filesystem destinations or commands."""

import json
import os
import re
import subprocess as sp
import sys
from pathlib import Path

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


def valid(rel: Path, expected: str | None = None) -> bool:
    pin = ROOT / "workloads" / rel
    public = PUBLIC / rel
    if not pin.is_symlink() or not public.is_symlink():
        return False
    target = os.readlink(pin)
    if (
        not re.fullmatch(STORE, target)
        or os.readlink(public) != target
        or (expected and target != expected)
    ):
        return False
    try:
        closure(target)
        return os.access(public / "run", os.X_OK)
    except (FileNotFoundError, sp.CalledProcessError):
        return False


def stage(ident: str, bundle: str, entries: dict[str, str], apply: str | None) -> None:
    link(ROOT / "deployments" / ident, bundle)
    if apply:
        link(ROOT / "apply" / ident, apply)
    for rel, target in entries.items():
        link(ROOT / "workloads" / rel, target)
    registered = closure(bundle)
    expected = set((Path(bundle) / "store-paths").read_text().splitlines())
    if not set(entries.values()) <= expected <= registered:
        raise RuntimeError("incomplete bundle")
    if apply:
        closure(apply)
    for rel, target in entries.items():
        link(PUBLIC / rel, target)
        if not valid(Path(rel), target):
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
    req = json.load(sys.stdin)
    action = req["action"]
    if action == "identity" and server:
        sp.run(
            [
                "kubectl",
                "get",
                "namespace",
                "kube-system",
                "-o",
                "jsonpath={.metadata.uid}",
            ],
            check=True,
        )
    elif action == "check":
        sp.run(["systemctl", "is-active", "--quiet", "k3s.service"], check=True)
        image = checked(r"[a-z0-9][a-zA-Z0-9./:_-]+", req["image"])
        sp.run(
            [
                "crictl",
                "--runtime-endpoint",
                "unix:///run/k3s/containerd/containerd.sock",
                "inspecti",
                image,
            ],
            stdout=sp.DEVNULL,
            check=True,
        )
    elif action == "audit":
        print(
            json.dumps(
                [
                    name
                    for name, target in req["entries"].items()
                    if valid(
                        Path(checked(NAME + "/" + REV, name)), checked(STORE, target)
                    )
                ]
            )
        )
    elif action == "present":
        paths = [checked(STORE, p) for p in req["paths"]]
        print("yes" if all(Path(p).exists() for p in paths) else "no")
    elif action == "stage":
        apply = checked(STORE, req["apply"]) if server else None
        entries = {
            checked(NAME + "/" + REV, k): checked(STORE, v)
            for k, v in req["entries"].items()
        }
        stage(checked(ID, req["id"]), checked(STORE, req["bundle"]), entries, apply)
    elif action == "apply" and server:
        path = checked(STORE, req["apply"])
        if os.readlink(
            ROOT / "apply" / checked(ID, req["id"])
        ) != path or not path.endswith("-k3s-apply"):
            raise ValueError("apply package is not pinned for this deployment")
        os.execv(path, [path])
    elif action == "prune":
        ids = {checked(ID, i) for i in req["ids"]}
        if not ids:
            raise ValueError("refusing cleanup without history")
        prune(ids, {checked(NAME + "/" + REV, k) for k in req["keep"]})
    else:
        raise ValueError("unsupported operation on this node")


if __name__ == "__main__":
    main()
