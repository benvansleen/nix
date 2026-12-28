"""Durable checkpoints surround each external effect."""

from dataclasses import dataclass
from datetime import UTC, datetime
from typing import Literal, Protocol

from .domain import (
    Aborting,
    Applying,
    DeploymentId,
    GenerationNumber,
    GitRevision,
    History,
    Participants,
    Plan,
    Role,
    Rollback,
    Staging,
    State,
    Switch,
    Test,
    VerificationFailed,
    Verified,
    Verifying,
)
from .transitions import begin, commit, retain, retry


class Backend(Protocol):
    def load(self) -> History: ...
    def save(self, state: History) -> None: ...
    def participants(self) -> Participants: ...
    def stage(self, role: Role, ident: DeploymentId, plan: Plan) -> None: ...
    def gate(self, plan: Plan, roles: Participants) -> None: ...
    def apply(self, plan: Plan) -> None: ...
    def verify(self, plan: Plan, roles: Participants) -> None: ...
    def reconcile(self, state: History, roles: Participants) -> None: ...


@dataclass(frozen=True)
class Request:
    command: Literal[
        "switch", "test", "rollback", "generations", "resume", "abort-pending"
    ]
    number: GenerationNumber | None = None
    previous: bool = False
    keep: int = 10


def checks(plan: Plan, participants: Participants) -> dict[str, set[Role]]:
    result: dict[str, set[Role]] = {}
    for name, policy in plan.policy.items():
        targets = set(policy.targets).intersection(participants)
        if targets:
            result[name] = targets
        elif policy.required:
            raise RuntimeError(f"{name}: no required capacity")
        else:
            print(f"{name}: deferred")
    return result


def prepare(backend: Backend, plan: Plan, roles: Participants) -> None:
    checks(plan, roles)
    for role in roles:
        backend.stage(role, plan.id, plan)
    backend.gate(plan, roles)
    if not set(roles) <= set(backend.participants()):
        raise RuntimeError("participant went offline before apply; resume staging")


def stage(backend: Backend, state: State[Staging]) -> State[Applying]:
    a = state.pending.attempt
    prepare(backend, state.records[a.operation.id], a.roles)
    return state.with_phase(Applying(a))


def apply(backend: Backend, state: State[Applying]) -> State[Verifying]:
    a = state.pending.attempt
    backend.apply(state.records[a.operation.id])
    return state.with_phase(Verifying(a))


def verify(backend: Backend, state: State[Verifying]) -> State[Verified]:
    a = state.pending.attempt
    try:
        backend.verify(state.records[a.operation.id], a.roles)
    except TimeoutError:
        backend.save(state.with_phase(VerificationFailed(a)))
        raise
    return state.with_phase(Verified(a))


def abort(backend: Backend, state: State[Aborting], roles: Participants) -> State[None]:
    if not state.current:
        raise ValueError("no current deployment")
    backend.save(state)
    plan = state.records[state.current]
    prepare(backend, plan, roles)
    backend.apply(plan)
    backend.verify(plan, roles)
    return retain(state.with_phase(None))


def rollback(state: History, args: Request) -> Rollback:
    if args.previous:
        if not state.previous:
            raise ValueError("no previous deployment")
        git = next(
            (h.git for h in reversed(state.history) if h.id == state.previous), "?"
        )
        return Rollback(state.previous, git, None)
    g = state.generation(state.stable if args.number is None else args.number)
    return Rollback(g.id, g.git, g.number)


def execute(
    backend: Backend, args: Request, candidate: tuple[Plan, str] | None = None
) -> None:
    state = backend.load()
    p = state.pending
    if args.command == "generations":
        for g in reversed(state.generations):
            print(
                g.number,
                g.date.isoformat(),
                g.git,
                "stable" if g.number == state.stable else "",
                "current" if g.id == state.current else "",
            )
        return
    roles = backend.participants()
    if args.command == "resume":
        if p is None:
            backend.reconcile(state, roles)
            return
        phase = retry(p, roles)
    elif args.command == "abort-pending":
        if p is None:
            raise ValueError("nothing to abort")
        phase = Aborting(p.attempt)
    else:
        phase = None
    if isinstance(phase, Aborting):
        result = abort(backend, state.with_phase(phase), roles)
    else:
        if phase is not None:
            staged = state.with_phase(phase)
            roles = phase.attempt.roles
            # Only a staging failure can refresh participation on a later retry.
            if isinstance(p, Staging):
                backend.save(staged)
        else:
            if args.command == "rollback":
                op = rollback(state, args)
                plan = state.records[op.id]
                print("Restoring", op.number, op.id, op.git)
            else:
                if candidate is None:
                    raise ValueError("missing build")
                plan, git = candidate
                op = (
                    Switch(plan.id, GitRevision(git), args.keep)
                    if args.command == "switch"
                    else Test(plan.id, git)
                )
            checks(plan, roles)
            staged = begin(state, op, roles, plan)
            backend.save(staged)
        applying = stage(backend, staged)
        backend.save(applying)
        verifying = apply(backend, applying)
        backend.save(verifying)
        verified = verify(backend, verifying)
        result = commit(verified, datetime.now(UTC))
    try:
        backend.save(result)
    except Exception:
        # Never retry a write whose response may have been lost.
        observed = backend.load()
        print(
            f"Commit response uncertain: current={observed.current}, pending={type(observed.pending).__name__}; check before resume."
        )
        raise
    backend.reconcile(result, roles)
    print(f"current={result.current} stable={result.stable}")
