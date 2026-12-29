"""ty reports an unused suppression if any forbidden call becomes valid."""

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
    apply(backend, staging)  # ty: ignore[invalid-argument-type]
    verify(backend, staging)  # ty: ignore[invalid-argument-type]
    commit(verifying, date)  # ty: ignore[invalid-argument-type]
    encode(verified)  # ty: ignore[invalid-argument-type]
    print(staging.records[revision])  # ty: ignore[invalid-argument-type]
