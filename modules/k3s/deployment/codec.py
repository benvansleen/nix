"""Native tagged history; only cross-record validation lives here."""

import msgspec

from .domain import Aborting, History, Rollback

_decoder = msgspec.json.Decoder[History](History)


def encode(state: History) -> str:
    encoded = msgspec.json.encode(state, enc_hook=dict)
    return encoded.decode()


def decode(raw: str) -> History:
    state = _decoder.decode(raw)
    numbers = [g.number for g in state.generations]
    if numbers != sorted(set(numbers)) or any(n < 1 for n in numbers):
        raise ValueError("invalid generation order")

    if numbers or state.stable is not None:
        state.generation(state.stable)

    if state.current is None and (numbers or state.previous is not None):
        raise ValueError("missing current deployment")
    if (state.history[-1].id if state.history else None) != state.current:
        raise ValueError("activation history disagrees with current deployment")
    if (state.history[-2].id if len(state.history) > 1 else None) != state.previous:
        raise ValueError("activation history disagrees with previous deployment")
    if any(not g.git or g.git.endswith("-dirty") for g in state.generations):
        raise ValueError("invalid generation provenance")
    if isinstance(state.pending, Aborting) and not state.active:
        raise ValueError("nothing to restore")

    if state.pending:
        a = state.pending.attempt
        op = a.operation
        if isinstance(op, Rollback):
            target = state.prior if op.number is None else state.generation(op.number)
            if not target or (op.id, op.git, a.plan) != (
                target.id,
                target.git,
                target.plan,
            ):
                raise ValueError("invalid rollback target")

    return state
