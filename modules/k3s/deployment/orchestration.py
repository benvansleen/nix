"""Durable checkpoints surround each external effect."""

import os
import signal
from collections.abc import Generator
from contextlib import contextmanager
from datetime import UTC, datetime
from types import FrameType
from typing import Protocol, assert_never

from .domain import (
    Aborting,
    Applying,
    History,
    Participants,
    Plan,
    Role,
    Staging,
    State,
    Test,
    VerificationFailed,
    Verified,
    Verifying,
)
from .transitions import (
    Abort,
    Activate,
    ListGenerations,
    Reconcile,
    Request,
    Status,
    checks,
    commit,
    decide,
)


@contextmanager
def phase(name: str) -> Generator[None]:
    try:
        yield
    except KeyboardInterrupt as exc:
        raise KeyboardInterrupt(name) from exc


@contextmanager
def applying_manifests() -> Generator[None]:
    """Keep the Lease until apply and its checkpoint finish, unless forced."""
    interrupted = False

    def interrupt(_signum: int, _frame: FrameType | None) -> None:
        nonlocal interrupted
        if interrupted:
            raise KeyboardInterrupt
        interrupted = True
        os.write(
            2, b"\nWaiting for manifest apply to finish. Ctrl-C again to force exit.\n"
        )

    with phase("manifest application"):
        previous = signal.signal(signal.SIGINT, interrupt)
        try:
            yield
        finally:
            signal.signal(signal.SIGINT, previous)
        if interrupted:
            raise KeyboardInterrupt


class Backend(Protocol):
    def status(self) -> None: ...
    def load(self) -> History: ...
    def save(self, state: History) -> None: ...
    def participants(self) -> Participants: ...
    def check_images(self, plan: Plan, roles: Participants) -> None: ...
    def stage(self, role: Role, plan: Plan) -> None: ...
    def gate(self, plan: Plan, roles: Participants) -> None: ...
    def apply(self, plan: Plan) -> None: ...
    def verify(self, plan: Plan, roles: Participants) -> None: ...
    def reconcile(self, state: History, roles: Participants) -> None: ...


def prepare(backend: Backend, plan: Plan, roles: Participants) -> None:
    for key in plan.policy.keys() - checks(plan, roles).keys():
        print(f"  {key}: deferred (no participating target)")
    for role in roles:
        backend.stage(role, plan)
    backend.gate(plan, roles)
    if not set(roles) <= set(backend.participants()):
        raise RuntimeError("participant went offline before apply; resume staging")


def stage(backend: Backend, state: State[Staging]) -> State[Applying]:
    a = state.pending.attempt
    prepare(backend, a.plan, a.roles)
    return state.with_phase(Applying(a))


def apply(backend: Backend, state: State[Applying]) -> State[Verifying]:
    a = state.pending.attempt
    backend.apply(a.plan)
    return state.with_phase(Verifying(a))


def verify(backend: Backend, state: State[Verifying]) -> State[Verified]:
    a = state.pending.attempt
    try:
        backend.verify(a.plan, a.roles)
    except TimeoutError:
        backend.save(state.with_phase(VerificationFailed(a)))

        options = ["resume"]
        if isinstance(a.operation, Test):
            options.append("test")
        if state.stable is not None:
            options.append("rollback")
        if state.active:
            options.append("abort-pending")
        print(
            f"Stable generation {state.stable} preserved. Recovery: {', '.join(options)}"
        )
        raise
    return state.with_phase(Verified(a))


def abort(backend: Backend, state: State[Aborting], roles: Participants) -> State[None]:
    if not state.active:
        raise ValueError("no current deployment")
    with phase("restoration staging"):
        plan = state.active.plan
        backend.check_images(plan, roles)
        backend.save(state)
        prepare(backend, plan, roles)
    with applying_manifests():
        backend.apply(plan)
    with phase("restoration verification"):
        backend.verify(plan, roles)
    return state.with_phase(None)


def execute(
    backend: Backend, args: Request, candidate: tuple[Plan, str] | None = None
) -> None:
    state = backend.load()
    roles = () if args.command in ("generations", "status") else backend.participants()
    decision = decide(state, args, roles, candidate)
    match decision:
        case Status():
            backend.status()
            return
        case ListGenerations():
            for g in reversed(state.generations):
                print(
                    g.number,
                    g.date.isoformat(),
                    g.git,
                    "stable" if g.number == state.stable else "",
                    "current" if g.id == state.current else "",
                )
            return
        case Reconcile():
            with phase("reconciliation"):
                if state.active:
                    backend.check_images(state.active.plan, roles)
                backend.reconcile(state, roles)
            return
        case Abort(restoring):
            print("Restoring current deployment")
            result = abort(backend, restoring, roles)
        case Activate(staged, checkpoint):
            a = staged.pending.attempt
            roles = a.roles
            with phase("image preflight"):
                backend.check_images(a.plan, roles)
            print(
                f"Staging {a.operation.git} on {', '.join(roles)} (stable: {state.stable})"
            )
            with phase("staging"):
                if checkpoint:
                    backend.save(staged)
                applying = stage(backend, staged)
                backend.save(applying)
            print("Applying manifests")
            with applying_manifests():
                verifying = apply(backend, applying)
                backend.save(verifying)
            print("Verifying rollouts")
            with phase("rollout verification"):
                result = commit(verify(backend, verifying), datetime.now(UTC))
        case _:
            assert_never(decision)
    try:
        with phase("history commit"):
            backend.save(result)
    except Exception:
        # Never retry a write whose response may have been lost.
        observed = backend.load()
        print(
            f"Commit response uncertain: current={observed.current}, pending={type(observed.pending).__name__}; check before resume."
        )
        raise
    with phase("post-commit reconciliation"):
        backend.reconcile(result, roles)
    print(f"Current: {str(result.current)[:12]}   Stable generation: {result.stable}")
