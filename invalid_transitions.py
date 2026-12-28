"""Pyright fails on an unused suppression if any forbidden call becomes valid."""

from datetime import datetime

from deployment.codec import encode
from deployment.domain import Staging, State, Verified, Verifying, WorkloadRevision
from deployment.orchestration import Backend, apply, verify
from deployment.transitions import commit


def invalid(
    backend: Backend,
    staging: State[Staging],
    verifying: State[Verifying],
    verified: State[Verified],
    revision: WorkloadRevision,
    date: datetime,
) -> None:
    apply(backend, staging)  # pyright: ignore[reportArgumentType]
    verify(backend, staging)  # pyright: ignore[reportArgumentType]
    commit(verifying, date)  # pyright: ignore[reportArgumentType]
    encode(verified)  # pyright: ignore[reportArgumentType]
    print(staging.records[revision])  # pyright: ignore[reportArgumentType]
