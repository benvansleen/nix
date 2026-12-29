"""Pure state transitions. Neither the clock nor the cluster is read here."""

from dataclasses import dataclass, replace
from datetime import datetime
from typing import Literal, assert_never

from .domain import (
    Aborting,
    Activation,
    Applying,
    Attempt,
    Deployment,
    Generation,
    GenerationNumber,
    GitRevision,
    History,
    Operation,
    Participants,
    Pending,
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


def begin(
    state: History, op: Operation, roles: Participants, plan: Plan
) -> State[Staging]:
    p = state.pending
    if p and not (
        isinstance(p, VerificationFailed)
        and (
            isinstance(op, Rollback)
            or (isinstance(op, Test) and isinstance(p.attempt.operation, Test))
            or (
                isinstance(op, Switch)
                and isinstance(p.attempt.operation, Switch)
                and state.active is None
                and state.stable is None
            )
        )
    ):
        raise RuntimeError("pending operation; use resume or abort-pending")
    return state.with_phase(Staging(Attempt(op, roles, plan)))


def retry(p: Pending, available: Participants) -> Staging | Aborting:
    match p:
        case Staging(a):
            return Staging(replace(a, roles=available))
        case Applying(a) | Verifying(a) | VerificationFailed(a):
            return Staging(a)
        case Aborting():
            return p
        case _:
            assert_never(p)


def commit(state: State[Verified], date: datetime) -> State[None]:
    if type(state.pending) is not Verified:
        raise ValueError("cannot commit before verification")
    op = state.pending.attempt.operation
    plan = state.pending.attempt.plan
    git = op.git
    if (
        state.active
        and state.current == op.id
        and git.endswith("-dirty")
        and not state.active.git.endswith("-dirty")
    ):
        git = state.active.git
    result = replace(state.with_phase(None), active=Deployment(op.id, git, plan))
    if state.current != op.id:
        activation = Activation(op.id, op.git, date)
        result = replace(
            result,
            prior=state.active,
            history=(*state.history, activation)[-100:],
        )
    elif (
        state.history
        and state.history[-1].git.endswith("-dirty")
        and not op.git.endswith("-dirty")
    ):
        result = replace(
            result,
            history=(*state.history[:-1], replace(state.history[-1], git=op.git)),
        )
    match op:
        case Switch():
            if state.stable is None or state.generation(state.stable).id != op.id:
                gens = state.generations
                n = GenerationNumber(gens[-1].number + 1 if gens else 1)
                gen = Generation(op.id, op.git, plan, n, date)
                result = replace(result, stable=n, generations=(*gens, gen)[-op.keep :])
        case Rollback():
            if op.number is not None:
                if state.generation(op.number).id != op.id:
                    raise ValueError("generation changed")
                result = replace(result, stable=op.number)
        case Test():
            pass
        case _:
            assert_never(op)
    return result


@dataclass(frozen=True)
class Request:
    command: Literal[
        "switch", "test", "rollback", "generations", "resume", "abort-pending", "status"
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
            continue
    return result


@dataclass(frozen=True)
class Activate:
    state: State[Staging]
    checkpoint: bool


@dataclass(frozen=True)
class Abort:
    state: State[Aborting]


@dataclass(frozen=True)
class Reconcile:
    pass


@dataclass(frozen=True)
class ListGenerations:
    pass


@dataclass(frozen=True)
class Status:
    pass


type Decision = Activate | Abort | Reconcile | ListGenerations | Status


def decide(
    state: History,
    args: Request,
    roles: Participants,
    candidate: tuple[Plan, str] | None = None,
) -> Decision:
    p = state.pending
    match args.command:
        case "status":
            return Status()
        case "generations":
            return ListGenerations()
        case "resume":
            if not p:
                return Reconcile()
            phase = retry(p, roles)
            if isinstance(phase, Aborting):
                return Abort(state.with_phase(phase))
            return Activate(state.with_phase(phase), isinstance(p, Staging))
        case "abort-pending":
            if not p or not state.active:
                raise ValueError("nothing to restore")
            return Abort(state.with_phase(Aborting(p.attempt)))
        case "rollback":
            target = (
                state.prior
                if args.previous
                else state.generation(
                    state.stable if args.number is None else args.number
                )
            )
            if not target:
                raise ValueError("no previous deployment")
            plan = target.plan
            op = Rollback(
                target.id,
                target.git,
                target.number if isinstance(target, Generation) else None,
            )
        case "switch" | "test":
            if candidate is None:
                raise ValueError("missing build")
            plan, git = candidate
            op = (
                Switch(plan.id, GitRevision(git), args.keep)
                if args.command == "switch"
                else Test(plan.id, git)
            )
        case _:
            assert_never(args.command)
    checks(plan, roles)
    return Activate(begin(state, op, roles, plan), True)
