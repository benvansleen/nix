"""Immutable values shared by the state machine and its adapters."""

import hashlib
import json
from collections.abc import Mapping
from dataclasses import dataclass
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
    images: tuple[str, ...] = ()

    def __post_init__(self) -> None:
        object.__setattr__(self, "entries", MappingProxyType(dict(self.entries)))


class Policy(
    msgspec.Struct, frozen=True, omit_defaults=True, forbid_unknown_fields=True
):
    """Verification policy captured with each activation."""

    containers: tuple[str, ...]
    targets: Participants
    required: bool = False
    replicas: int = 1
    daemon: bool = False
    verificationTimeoutSeconds: int = 300

    def __post_init__(self) -> None:
        if self.verificationTimeoutSeconds < 1 or self.replicas < 0:
            raise ValueError("invalid rollout policy")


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
        for role, runtime in self.runtime.items():
            if runtime.images and self.image not in runtime.images:
                raise ValueError(f"{role}: workload image absent from k3s images")
        for name, policy in self.policy.items():
            for role in policy.targets:
                if (
                    role not in self.runtime
                    or not set(policy.containers) <= self.runtime[role].entries.keys()
                ):
                    raise ValueError(f"{name}: missing runtime entries on {role}")

    def required_images(self, role: Role) -> tuple[str, ...]:
        return self.runtime[role].images or (self.image,)

    @property
    def id(self) -> DeploymentId:
        # Runtime observations (e.g. the server version) are not artifacts.
        images = {n: r.images for n, r in self.runtime.items() if r.images}
        canonical = json.dumps(
            {
                # Preserve IDs of historical plans without per-node images.
                **({"images": images} if images else {}),
                "runtime": {n: r.bundle for n, r in self.runtime.items()},
                "environment": self.environment,
                "declarative": self.declarative,
                "apply": self.apply,
            },
            sort_keys=True,
        )
        return DeploymentId(hashlib.sha256(canonical.encode()).hexdigest())


class Test(
    msgspec.Struct, frozen=True, tag="test", tag_field="op", forbid_unknown_fields=True
):
    id: DeploymentId
    git: str


class Switch(
    msgspec.Struct,
    frozen=True,
    tag="switch",
    tag_field="op",
    forbid_unknown_fields=True,
):
    id: DeploymentId
    git: GitRevision
    keep: int

    def __post_init__(self) -> None:
        if self.keep < 1 or not self.git or self.git.endswith("-dirty"):
            raise ValueError("switch requires clean provenance and positive retention")


class Rollback(
    msgspec.Struct,
    frozen=True,
    tag="rollback",
    tag_field="op",
    forbid_unknown_fields=True,
):
    id: DeploymentId
    git: str
    number: GenerationNumber | None


type Operation = Test | Switch | Rollback


@dataclass(frozen=True)
class Attempt:
    operation: Operation
    roles: Participants
    plan: Plan

    def __post_init__(self) -> None:
        if (
            self.operation.id != self.plan.id
            or self.plan.server not in self.roles
            or not set(self.roles) <= self.plan.runtime.keys()
        ):
            raise ValueError("invalid candidate or participants")
        if not self.roles or len(set(self.roles)) != len(self.roles):
            raise ValueError("expected distinct participants")


class Phase(msgspec.Struct, frozen=True, tag_field="phase", forbid_unknown_fields=True):
    attempt: Attempt


class Staging(Phase, frozen=True, tag="staging"):
    pass


class Applying(Phase, frozen=True, tag="applying"):
    pass


class Verifying(Phase, frozen=True, tag="verifying"):
    pass


class VerificationFailed(Phase, frozen=True, tag="verification-failed"):
    pass


class Aborting(Phase, frozen=True, tag="aborting"):
    pass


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
class Deployment:
    id: DeploymentId
    git: str
    plan: Plan

    def __post_init__(self) -> None:
        if self.id != self.plan.id:
            raise ValueError("deployment ID mismatch")


@dataclass(frozen=True)
class Generation(Deployment):
    number: GenerationNumber
    date: datetime


P_co = TypeVar("P_co", covariant=True)


@dataclass(frozen=True)
class State(Generic[P_co]):
    pending: P_co
    active: Deployment | None = None
    prior: Deployment | None = None
    stable: GenerationNumber | None = None
    generations: tuple[Generation, ...] = ()
    history: tuple[Activation, ...] = ()
    schema: Literal[2] = 2

    @property
    def current(self) -> DeploymentId | None:
        return self.active.id if self.active else None

    @property
    def previous(self) -> DeploymentId | None:
        return self.prior.id if self.prior else None

    @property
    def records(self) -> Mapping[DeploymentId, Plan]:
        # Deduplicate only for delivery. Policy belongs to the activation.
        return MappingProxyType(
            {d.id: d.plan for d in (*self.generations, self.prior, self.active) if d}
        )

    def with_phase[Q](self, phase: Q) -> "State[Q]":
        return State(
            phase, self.active, self.prior, self.stable, self.generations, self.history
        )

    def generation(self, number: GenerationNumber | None) -> Generation:
        for generation in self.generations:
            if generation.number == number:
                return generation
        raise ValueError(f"No retained generation {number}")


type History = State[Pending | None]
