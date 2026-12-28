"""Immutable values shared by the state machine and its adapters."""

import hashlib
import json
from collections.abc import Mapping
from dataclasses import dataclass, field
from datetime import datetime
from types import MappingProxyType
from typing import Generic, Literal, NewType, TypeVar

import msgspec

DeploymentId = NewType("DeploymentId", str)
GenerationNumber = NewType("GenerationNumber", int)
WorkloadRevision = NewType("WorkloadRevision", str)
GitRevision = NewType("GitRevision", str)
type Role = str
type Participants = tuple[Role, ...]


@dataclass(frozen=True)
class Entry:
    path: str
    rev: WorkloadRevision


@dataclass(frozen=True)
class Runtime:
    bundle: str
    entries: Mapping[str, Entry]

    def __post_init__(self) -> None:
        object.__setattr__(self, "entries", MappingProxyType(dict(self.entries)))


class Policy(
    msgspec.Struct, frozen=True, omit_defaults=True, forbid_unknown_fields=True
):
    """Absent overrides must stay absent when hashing the original Nix plan."""

    containers: tuple[str, ...]
    targets: Participants
    required: bool | None = None
    replicas: int | None = None
    daemon: bool | None = None
    verificationTimeoutSeconds: int | None = None


@dataclass(frozen=True)
class Plan:
    runtime: Mapping[Role, Runtime]
    policy: Mapping[str, Policy]
    image: str
    apply: str
    environment: str
    declarative: str
    externalSecrets: tuple[str, ...]
    server: Role = "server"
    k3sVersion: str = ""

    def __post_init__(self) -> None:
        object.__setattr__(self, "runtime", MappingProxyType(dict(self.runtime)))
        object.__setattr__(self, "policy", MappingProxyType(dict(self.policy)))
        for name, policy in self.policy.items():
            for role in policy.targets:
                if (
                    role not in self.runtime
                    or not set(policy.containers) <= self.runtime[role].entries.keys()
                ):
                    raise ValueError(f"{name}: missing runtime entries on {role}")

    @property
    def id(self) -> DeploymentId:
        # Runtime observations (e.g. the server version) are not artifacts.
        canonical = json.dumps(
            {
                "runtime": {n: r.bundle for n, r in self.runtime.items()},
                "environment": self.environment,
                "declarative": self.declarative,
                "apply": self.apply,
            },
            sort_keys=True,
        )
        return DeploymentId(hashlib.sha256(canonical.encode()).hexdigest())


@dataclass(frozen=True)
class Test:
    id: DeploymentId
    git: str


@dataclass(frozen=True)
class Switch:
    id: DeploymentId
    git: GitRevision
    keep: int

    def __post_init__(self) -> None:
        if self.keep < 1 or not self.git or self.git.endswith("-dirty"):
            raise ValueError("switch requires clean provenance and positive retention")


@dataclass(frozen=True)
class Rollback:
    id: DeploymentId
    git: str
    number: GenerationNumber | None


type Operation = Test | Switch | Rollback


@dataclass(frozen=True)
class Attempt:
    operation: Operation
    roles: Participants

    def __post_init__(self) -> None:
        if not self.roles or len(set(self.roles)) != len(self.roles):
            raise ValueError("expected distinct participants")


@dataclass(frozen=True)
class Staging:
    attempt: Attempt


@dataclass(frozen=True)
class Applying:
    attempt: Attempt


@dataclass(frozen=True)
class Verifying:
    attempt: Attempt


@dataclass(frozen=True)
class VerificationFailed:
    attempt: Attempt


@dataclass(frozen=True)
class Aborting:
    attempt: Attempt


type Pending = Staging | Applying | Verifying | VerificationFailed | Aborting


@dataclass(frozen=True)
class Verified:
    """Ephemeral: recovery must verify again before committing."""

    attempt: Attempt


@dataclass(frozen=True)
class Activation:
    id: DeploymentId
    git: str
    date: datetime


@dataclass(frozen=True)
class Generation:
    number: GenerationNumber
    id: DeploymentId
    git: GitRevision
    date: datetime


P = TypeVar("P", covariant=True)


@dataclass(frozen=True)
class State(Generic[P]):
    pending: P
    current: DeploymentId | None = None
    previous: DeploymentId | None = None
    stable: GenerationNumber | None = None
    generations: tuple[Generation, ...] = ()
    records: Mapping[DeploymentId, Plan] = field(
        default_factory=dict[DeploymentId, Plan]
    )
    history: tuple[Activation, ...] = ()
    schema: Literal[1] = 1

    def __post_init__(self) -> None:
        object.__setattr__(self, "records", MappingProxyType(dict(self.records)))

    def with_phase[Q](self, phase: Q) -> "State[Q]":
        return State(
            phase,
            self.current,
            self.previous,
            self.stable,
            self.generations,
            self.records,
            self.history,
        )

    def generation(self, number: GenerationNumber | None) -> Generation:
        for generation in self.generations:
            if generation.number == number:
                return generation
        raise ValueError(f"No retained generation {number}")


type History = State[Pending | None]
