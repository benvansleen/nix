"""Explicit administrative operations on the configured k3s cluster."""

import argparse
import os
import subprocess as sp
import sys
import time
from dataclasses import replace

from deployment.nix import preflight, snapshot
from deployment.nodes import Production
from deployment.orchestration import execute
from deployment.transitions import Request


def parse(argv: list[str]) -> Request:
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest="command", required=True)
    for name in ("test", "generations", "resume", "abort-pending", "status"):
        commands.add_parser(name)
    commands.add_parser("switch").add_argument(
        "--generations-to-keep",
        dest="keep",
        type=int,
        default=int(os.getenv("K3S_DEPLOY_KEEP", "10")),
    )
    rollback = commands.add_parser("rollback")
    rollback.add_argument("number", type=int, nargs="?")
    rollback.add_argument("--previous", action="store_true")
    args = parser.parse_args(argv)
    if getattr(args, "previous", False) and args.number is not None:
        parser.error("choose a number or --previous")
    if not hasattr(args, "keep"):
        args.keep = 10
    if args.keep < 1:
        parser.error("retention must be positive")
    return Request(
        args.command,
        getattr(args, "number", None),
        getattr(args, "previous", False),
        args.keep,
    )


def main() -> None:
    started = time.monotonic()
    args = parse(sys.argv[1:])
    building = args.command in ("test", "switch")
    rev = preflight(args.command) if building else None
    backend = Production()
    if args.command in ("generations", "status"):
        execute(backend, args)
    else:
        with backend.lease(args.command in ("resume", "abort-pending")):
            candidate = None
            if building:
                print(f"Building {rev or 'tracked working tree (dirty)'}", flush=True)
                plan, git = snapshot(rev)
                if plan.server != backend.server or set(plan.runtime) != set(
                    backend.nodes
                ):
                    raise RuntimeError("node configuration changed; restart deploy")
                candidate = replace(plan, k3sVersion=backend.version), git
            try:
                execute(backend, args, candidate)
            except (RuntimeError, ValueError, OSError, sp.SubprocessError):
                print("Check `deploy status` before recovery.", file=sys.stderr)
                raise
            print(f"Finished in {time.monotonic() - started:.1f}s")


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError, OSError, sp.SubprocessError) as exc:
        sys.exit(str(exc))
