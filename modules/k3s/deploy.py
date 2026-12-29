"""Explicit administrative operations on the configured k3s cluster."""

import argparse
import os
import subprocess as sp
import sys
import time
from dataclasses import dataclass, replace

from deployment.kubernetes import run
from deployment.nix import build, preflight, snapshot
from deployment.nodes import Production
from deployment.orchestration import execute, phase
from deployment.transitions import Request


@dataclass(frozen=True)
class Diff:
    pass


def parse(argv: list[str]) -> tuple[Request | Diff, bool]:
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument(
        "--no-rom",
        action="store_true",
        default=argparse.SUPPRESS,
        help="use plain Nix output even in an interactive terminal",
    )
    parser = argparse.ArgumentParser(parents=[common])
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser(
        "diff",
        parents=[common],
        help="Preview manifests and pruning against the current kubectl context",
    )
    for name in ("test", "generations", "resume", "abort-pending", "status"):
        commands.add_parser(name, parents=[common])
    commands.add_parser("switch", parents=[common]).add_argument(
        "--generations-to-keep",
        dest="keep",
        type=int,
        default=int(os.getenv("K3S_DEPLOY_KEEP", "10")),
    )
    rollback = commands.add_parser("rollback", parents=[common])
    rollback.add_argument("number", type=int, nargs="?")
    rollback.add_argument("--previous", action="store_true")
    args = parser.parse_args(argv)
    rom = not hasattr(args, "no_rom") and bool(sys.stderr.isatty())
    if args.command == "diff":
        return Diff(), rom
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
    ), rom


def diff(rom: bool) -> int:
    # Available before the helper is installed. Never acquire a Lease, contact
    # the SSH backend or build the runtime bundles just to inspect manifests.
    try:
        context = run("kubectl", "config", "current-context")
        if not context:
            raise ValueError("no current kubectl context")
        print(
            f"Previewing against {context} (server dry run; no changes applied)",
            flush=True,
        )
        program = build(".#k3s-diff", rom)
        result = sp.run([program, context], check=False)
        return result.returncode if result.returncode in (0, 1) else 2
    except (ValueError, OSError, sp.SubprocessError) as exc:
        print(exc, file=sys.stderr)
        return 2


def main() -> None:
    args, rom = parse(sys.argv[1:])
    try:
        dispatch(args, rom)
    except KeyboardInterrupt as exc:
        command = "diff" if isinstance(args, Diff) else args.command
        print(f"\nInterrupted during {str(exc) or command}.", file=sys.stderr)
        if command not in ("diff", "status", "generations"):
            print(
                "Run `nix run .#deploy -- status`. Confirm local and remote helpers have stopped.\n"
                "If pending, run `nix run .#deploy -- resume` to retry the recorded plan,\n"
                "or `nix run .#deploy -- abort-pending` to restore an existing current deployment.\n"
                "If already committed, `resume` reconciles it. If never staged, rerun the command.",
                file=sys.stderr,
            )
        sys.exit(130)


def dispatch(args: Request | Diff, rom: bool) -> None:
    started = time.monotonic()
    if isinstance(args, Diff):
        sys.exit(diff(rom))
    building = args.command in ("test", "switch")
    rev = preflight(args.command) if building else None
    backend = Production(rom=rom)
    if args.command in ("generations", "status"):
        execute(backend, args)
    else:
        with backend.lease(args.command in ("resume", "abort-pending")):
            candidate = None
            if building:
                print(f"Building {rev or 'tracked working tree (dirty)'}", flush=True)
                with phase("build"):
                    plan, git = snapshot(rev, rom)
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
    except KeyboardInterrupt:
        sys.exit(130)
    except (RuntimeError, ValueError, OSError, sp.SubprocessError) as exc:
        sys.exit(str(exc))
