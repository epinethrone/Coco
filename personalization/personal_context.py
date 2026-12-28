"""Typed personal-context record.

A normalized, deterministic representation of one thing the owner cares
about -- a project, goal, problem, preference and so on -- derived from
already-authorized evidence during generation. It is NOT a second
authoritative memory database: records are recomputed from the evidence on
demand, and every field that asserts a fact is traceable through
``evidence_refs`` to the supporting record(s).

Persistent derived state should be introduced only if the benchmark shows
recomputation is insufficient; this module therefore stays pure (same
evidence -> same record).
"""

from __future__ import annotations

import hashlib
from dataclasses import dataclass
from typing import Optional, Tuple

from .conversation_authority import interpret
from .conversation_relevance import relevance_window

# Context kinds (a superset of the conversation intent types).
KINDS = (
    "project",
    "goal",
    "problem",
    "preference",
    "interest",
    "decision",
    "constraint",
    "commitment",
    "recommendation",
    "resolution",
)

# Context states.
STATES = (
    "active",
    "considering",
    "blocked",
    "waiting",
    "resolved",
    "rejected",
)

# Discovery policies: whether and how a context may influence retrieval.
DISCOVERY_ALLOWED = "allowed"
DISCOVERY_LOCAL_ONLY = "local_only"
DISCOVERY_POLICIES = (DISCOVERY_ALLOWED, DISCOVERY_LOCAL_ONLY)

# Signal type -> (kind, state).
_SIGNAL_KIND = {
    "explicit_interest": "interest",
    "research_request": "goal",
    "active_problem": "problem",
    "active_project": "project",
    "decision": "decision",
    "comparison": "goal",
    "constraint": "constraint",
    "preference": "preference",
    "commitment": "commitment",
    "recommendation_received": "recommendation",
    "rejected_option": "preference",
    "resolution": "resolution",
}

_SIGNAL_STATE = {
    "explicit_interest": "considering",
    "research_request": "considering",
    "active_problem": "blocked",
    "active_project": "active",
    "decision": "resolved",
    "comparison": "considering",
    "constraint": "active",
    "preference": "active",
    "commitment": "waiting",
    "recommendation_received": "considering",
    "rejected_option": "rejected",
    "resolution": "resolved",
}

_INTENT_TEMPLATE = {
    "explicit_interest": "learn more about {subject}",
    "research_request": "find information about {subject}",
    "active_problem": "fix {subject}",
    "active_project": "work on {subject}",
    "decision": "act on the decision about {subject}",
    "comparison": "compare options for {subject}",
    "constraint": "respect the constraint {subject}",
    "preference": "use {subject}",
    "commitment": "honor the commitment about {subject}",
    "rejected_option": "avoid {subject}",
    "resolution": "record that {subject} is resolved",
}

_DESIRED_OUTCOME_TEMPLATE = {
    "explicit_interest": "understand {subject}",
    "research_request": "obtain an answer about {subject}",
    "active_problem": "{subject} works as intended",
    "active_project": "complete {subject}",
    "decision": "{subject} is settled",
    "comparison": "choose the best option for {subject}",
    "constraint": "stay within {subject}",
    "preference": "use {subject} going forward",
    "commitment": "meet the commitment about {subject}",
    "rejected_option": "{subject} is avoided",
    "resolution": "{subject} is closed",
}


@dataclass(frozen=True)
class EvidenceRef:
    """A reference to one supporting record and its revision."""
    source: str
    key: Tuple = ()
    revision: str = ""


@dataclass(frozen=True)
class PersonalContext:
    """One normalized, traceable personal-context record."""
    context_id: str
    kind: str
    subject: str
    entities: Tuple[str, ...]
    intent: str
    desired_outcome: str
    constraints: Tuple[str, ...]
    state: str
    confidence: float
    importance: float
    first_observed_at: Optional[float]
    last_confirmed_at: Optional[float]
    effective_at: Optional[float]
    expires_at: Optional[float]
    evidence_refs: Tuple[EvidenceRef, ...]
    sensitivity: str
    discovery_policy: str


def context_id(kind, subject, *, owner="default"):
    """A stable, owner-scoped identity for a (kind, subject) pair.

    Deterministic: the same owner, kind and subject always map to the same
    id, while different owners never collide.
    """
    digest = hashlib.sha256(
        f"{owner}|{kind}|{subject}".encode("utf-8")).hexdigest()[:16]
    return f"ctx:{digest}"


def _importance(window):
    """A deterministic importance score from the relevance window."""
    if window.durable:
        return 1.0
    if window.days <= 3:
        return 0.2
    if window.days <= 7:
        return 0.3
    if window.days <= 14:
        return 0.4
    if window.days <= 21:
        return 0.5
    if window.days <= 30:
        return 0.6
    if window.days <= 60:
        return 0.8
    return 0.9


def _template(template_map, signal_type, subject):
    return template_map.get(signal_type, "work on {subject}").format(
        subject=subject or "this")


def derive_context(signal, *, evidence_refs=(), now=None, owner="default"):
    """Derive one :class:`PersonalContext` from an attributed intent signal.

    Returns ``None`` for a non-personal signal (assistant, publisher or feed
    text), which the authority rules (2.3) say never creates a personal fact.
    The result is deterministic for a given (signal, evidence_refs, now,
    owner) and carries the supporting references in ``evidence_refs`` so
    every factual field is traceable to its source.
    """
    source = signal.author or "user"
    interp = interpret(signal.type, source)
    if not interp.personal:
        return None
    subject = signal.subject.strip()
    kind = _SIGNAL_KIND.get(signal.type, "goal")
    state = _SIGNAL_STATE.get(signal.type, "considering")
    window = relevance_window(signal.type, subject=subject, source=source)

    # Best-effort associated entities: only split on commas, so a single
    # subject is not mistaken for its own entity. Refined entity extraction
    # is a later task.
    entities = ()
    if "," in subject:
        entities = tuple(
            part.strip() for part in subject.split(",") if part.strip())
    constraints = (subject,) if signal.type == "constraint" else ()

    expires_at = window.expires_at(now) if now is not None else None

    return PersonalContext(
        context_id=context_id(kind, subject, owner=owner),
        kind=kind,
        subject=subject,
        entities=entities,
        intent=_template(_INTENT_TEMPLATE, signal.type, subject),
        desired_outcome=_template(_DESIRED_OUTCOME_TEMPLATE, signal.type, subject),
        constraints=constraints,
        state=state,
        confidence=signal.confidence,
        importance=_importance(window),
        first_observed_at=now,
        last_confirmed_at=now,
        effective_at=now,
        expires_at=expires_at,
        evidence_refs=tuple(evidence_refs),
        sensitivity="personal",
        discovery_policy=DISCOVERY_ALLOWED,
    )


def derive_contexts(signals, *, evidence_refs=(), now=None, owner="default"):
    """Derive context records for each personal signal, in order.

    ``evidence_refs`` (a sequence of :class:`EvidenceRef`) is attached to
    every derived record. Non-personal signals are skipped. For per-signal
    references, call :func:`derive_context` directly.
    """
    refs = tuple(evidence_refs)
    records = []
    for signal in signals:
        record = derive_context(
            signal, evidence_refs=refs, now=now, owner=owner)
        if record is not None:
            records.append(record)
    return tuple(records)
