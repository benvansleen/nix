"""Pin clean builds to a commit; Nix snapshots the tracked working tree for tests."""

import re
from pathlib import Path

import msgspec

from .domain import Plan
from .kubernetes import run


class Snapshot(msgspec.Struct, frozen=True):
    plan: Plan
    git: str


def preflight(mode: str) -> str | None:
    if (
        Path(run("git", "rev-parse", "--show-toplevel")).resolve()
        != Path.cwd().resolve()
    ):
        raise ValueError("run from the flake root")
    extra = run("git", "ls-files", "-o", "--exclude-standard")
    if extra:
        raise ValueError(f"stage untracked files with git add:\n{extra}")
    if run("git", "status", "--porcelain", "--untracked-files=all"):
        if mode == "switch":
            raise ValueError("switch requires a clean Git checkout")
        return None
    return run("git", "rev-parse", "HEAD")


def snapshot(rev: str | None) -> tuple[Plan, str]:
    ref = "."
    if rev is not None:
        if not re.fullmatch("[0-9a-f]{40}", rev):
            raise ValueError("expected a clean Git revision")
        ref = f"git+{Path.cwd().as_uri()}?rev={rev}"
    out = run(
        "nix",
        "build",
        "--no-link",
        "--print-out-paths",
        "--no-update-lock-file",
        ref + "#k3s-plan",
        timeout=3600,
    )
    built = msgspec.json.decode(Path(out).read_bytes(), type=Snapshot)
    if rev is not None and built.git != rev:
        raise RuntimeError(f"built {built.git}, expected {rev}")
    return built.plan, built.git
