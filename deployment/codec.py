"""Translate the flat schema-1 ConfigMap representation at the API boundary."""

from dataclasses import dataclass
from typing import Literal, assert_never

import msgspec

from .domain import (
    Aborting,
    Applying,
    Attempt,
    DeploymentId,
    GenerationNumber,
    GitRevision,
    History,
    Participants,
    Pending,
    Rollback,
    Staging,
    State,
    Switch,
    Test,
    VerificationFailed,
    Verifying,
)

type Phase = Literal[
    "staging", "applying", "verifying", "verification-failed", "aborting"
]
type Action = Literal["test", "switch", "rollback"]


@dataclass(frozen=True)
class SavedAttempt:
    phase: Phase
    op: Action
    id: DeploymentId
    git: str
    roles: Participants
    keep: int
    number: GenerationNumber | None
    aborting: bool = False

    def restore(self, state: "State[SavedAttempt | None]") -> Pending:
        if self.aborting != (self.phase == "aborting") or (
            self.aborting and not state.current
        ):
            raise ValueError("inconsistent abort")
        if self.number is not None and self.op != "rollback":
            raise ValueError("only rollback selects a generation")
        match self.op:
            case "switch":
                op = Switch(self.id, GitRevision(self.git), self.keep)
            case "test":
                op = Test(self.id, self.git)
            case "rollback":
                target = (
                    state.previous
                    if self.number is None
                    else state.generation(self.number).id
                )
                if self.id != target:
                    raise ValueError("invalid rollback target")
                op = Rollback(self.id, self.git, self.number)
        a = Attempt(op, self.roles)
        if state.records[self.id].server not in a.roles:
            raise ValueError("missing server participant")
        match self.phase:
            case "staging":
                return Staging(a)
            case "applying":
                return Applying(a)
            case "verifying":
                return Verifying(a)
            case "verification-failed":
                return VerificationFailed(a)
            case "aborting":
                return Aborting(a)


def flatten(p: Pending) -> SavedAttempt:
    phase: Phase
    match p:
        case Staging():
            phase = "staging"
        case Applying():
            phase = "applying"
        case Verifying():
            phase = "verifying"
        case VerificationFailed():
            phase = "verification-failed"
        case Aborting():
            phase = "aborting"
        case _:
            assert_never(p)
    op = p.attempt.operation
    action: Action
    match op:
        case Switch():
            action = "switch"
        case Test():
            action = "test"
        case Rollback():
            action = "rollback"
        case _:
            assert_never(op)
    return SavedAttempt(
        phase,
        action,
        op.id,
        op.git,
        p.attempt.roles,
        op.keep if isinstance(op, Switch) else 10,
        op.number if isinstance(op, Rollback) else None,
        isinstance(p, Aborting),
    )


def encode(state: History) -> str:
    saved = state.with_phase(flatten(state.pending) if state.pending else None)
    return msgspec.json.encode(saved, enc_hook=dict).decode()


def decode(raw: str) -> History:
    state = msgspec.json.decode(raw, type=State[SavedAttempt | None])
    numbers = [g.number for g in state.generations]
    if numbers != sorted(set(numbers)) or any(n < 1 for n in numbers):
        raise ValueError("invalid generation order")
    if numbers or state.stable is not None:
        state.generation(state.stable)
    if not state.current and (numbers or state.previous):
        raise ValueError("missing current deployment")
    refs = {state.current, state.previous, *(g.id for g in state.generations)}
    if state.pending:
        refs.add(state.pending.id)
    if any(k is not None and k not in state.records for k in refs):
        raise ValueError("missing deployment record")
    if any(k != plan.id for k, plan in state.records.items()):
        raise ValueError("deployment ID mismatch")
    return state.with_phase(state.pending.restore(state) if state.pending else None)
