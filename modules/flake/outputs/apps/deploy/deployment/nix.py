"""Pin clean builds to a commit; Nix snapshots the tracked working tree for tests."""

import re
import subprocess as sp
from collections.abc import Generator
from contextlib import contextmanager
from pathlib import Path
from typing import IO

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


@contextmanager
def nix_command(rom: bool, *args: str) -> Generator[tuple[list[str], IO[bytes] | None]]:
    # Keep Nix as our direct child for cancellation, exit status and stdout.
    # ROM reads only its progress stream and drains it before the next phase.
    if not rom:
        yield ["nix", *args], None
        return
    with sp.Popen(["rom"], stdin=sp.PIPE, stdout=2, start_new_session=True) as display:
        assert display.stdin is not None
        try:
            yield ["nix", "--log-format", "internal-json", *args], display.stdin
        finally:
            display.stdin.close()
            try:
                display.wait(timeout=5)
            except sp.TimeoutExpired:
                display.kill()


def build(target: str, rom: bool) -> str:
    with nix_command(
        rom, "build", "--no-link", "--print-out-paths", "--no-update-lock-file", target
    ) as (argv, progress):
        return sp.run(
            argv,
            stdout=sp.PIPE,
            stderr=progress,
            text=True,
            check=True,
            timeout=3600,
        ).stdout.strip()


def snapshot(rev: str | None, rom: bool) -> tuple[Plan, str]:
    ref = "."
    if rev is not None:
        if not re.fullmatch("[0-9a-f]{40}", rev):
            raise ValueError("expected a clean Git revision")
        ref = f"git+{Path.cwd().as_uri()}?rev={rev}"
    out = build(ref + "#k3s-plan", rom)
    built = msgspec.json.decode(Path(out).read_bytes(), type=Snapshot)
    if rev is not None and built.git != rev:
        raise RuntimeError(f"built {built.git}, expected {rev}")
    return built.plan, built.git
