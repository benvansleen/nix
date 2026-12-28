"""Pure state transitions. Neither the clock nor the cluster is read here."""

from dataclasses import replace
from datetime import datetime
from typing import assert_never

from .domain import (
    Aborting,
    Activation,
    Applying,
    Attempt,
    Generation,
    GenerationNumber,
    History,
    Operation,
    Participants,
    Pending,
    Plan,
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
        )
    ):
        raise RuntimeError("pending operation; use resume or abort-pending")
    if op.id != plan.id:
        raise ValueError("wrong candidate")
    return replace(
        state.with_phase(Staging(Attempt(op, roles))),
        records={**state.records, op.id: plan},
    )


def retry(p: Pending, available: Participants) -> Staging | Aborting:
    match p:
        case Staging(a):
            return Staging(Attempt(a.operation, available))
        case Applying(a) | Verifying(a) | VerificationFailed(a):
            return Staging(a)
        case Aborting():
            return p
        case _:
            assert_never(p)


def retain(state: State[None]) -> State[None]:
    ids = {state.current, state.previous, *(g.id for g in state.generations)}
    return replace(state, records={k: v for k, v in state.records.items() if k in ids})


def commit(state: State[Verified], date: datetime) -> State[None]:
    if type(state.pending) is not Verified:
        raise ValueError("cannot commit before verification")
    op = state.pending.attempt.operation
    result = state.with_phase(None)
    if state.current != op.id:
        activation = Activation(op.id, op.git, date)
        result = replace(
            result,
            previous=state.current,
            current=op.id,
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
                gen = Generation(n, op.id, op.git, date)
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
    return retain(result)
