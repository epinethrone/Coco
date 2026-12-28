"""Context reconciliation.

Reconciles multiple :class:`PersonalContext` records about the same subject
into one coherent, traceable view using explicit precedence rules:

1. Confirmed corrections supersede older conflicting statements.
2. Completed or cancelled obligations override earlier open obligations.
3. Confirmed ownership overrides earlier shopping research.
4. Confirmed rejection blocks renewed suggestions without a material change.
5. Current source evidence outranks stale inferred context.
6. Unresolved contradictions reduce confidence.

Supporting revisions are preserved in ``superseded`` rather than silently
merged, so nothing is lost when two records disagree.
"""

from __future__ import annotations

from dataclasses import dataclass, replace
from typing import Tuple

from .personal_context import PersonalContext

# State precedence (higher wins). Terminal states resolve the subject.
_STATE_PRECEDENCE = {
    "resolved": 60,
    "rejected": 50,
    "active": 40,
    "waiting": 30,
    "blocked": 20,
    "considering": 10,
}

# Kind precedence (higher wins). Ownership kinds outrank research kinds
# (rule 3); "resolution" is a state marker, not a kind that wins on its own.
_KIND_PRECEDENCE = {
    "decision": 5,
    "project": 5,
    "preference": 4,
    "commitment": 3,
    "constraint": 3,
    "problem": 2,
    "goal": 1,
    "interest": 1,
    "recommendation": 1,
    "resolution": 0,
}


@dataclass(frozen=True)
class Reconciliation:
    """One subject's reconciled record plus the records it superseded."""
    context: PersonalContext
    superseded: Tuple[PersonalContext, ...]


def _recency(context):
    return context.last_confirmed_at if context.last_confirmed_at is not None \
        else (context.first_observed_at if context.first_observed_at is not None
              else 0)


def _merge_refs(records):
    refs = []
    seen = set()
    for record in records:
        for ref in record.evidence_refs:
            key = (ref.source, ref.key)
            if key not in seen:
                seen.add(key)
                refs.append(ref)
    return tuple(refs)


def _reconciled_kind(records):
    # The "real" kind is the highest-precedence non-resolution kind; a
    # resolution closes some other kind rather than being a kind itself.
    for record in sorted(records, key=lambda r: -_KIND_PRECEDENCE.get(r.kind, 0)):
        if record.kind != "resolution":
            return record.kind
    return "resolution"


def _confidence_factor(ordered):
    # Rule 6: when the winner was chosen by precedence over an equally recent
    # record with a conflicting state, reduce confidence.
    if len(ordered) < 2:
        return 1.0
    winner, runner_up = ordered[0], ordered[1]
    if _recency(winner) == _recency(runner_up) and winner.state != runner_up.state:
        return 0.5
    return 1.0


def _reconcile_group(records):
    ordered = sorted(
        records,
        key=lambda r: (
            -_recency(r),
            -_STATE_PRECEDENCE.get(r.state, 0),
            -_KIND_PRECEDENCE.get(r.kind, 0),
        ),
    )
    winner = ordered[0]
    factor = _confidence_factor(ordered)
    reconciled = replace(
        winner,
        kind=_reconciled_kind(ordered),
        confidence=round(winner.confidence * factor, 4),
        evidence_refs=_merge_refs(ordered),
        last_confirmed_at=max(_recency(r) for r in ordered),
    )
    return Reconciliation(reconciled, tuple(ordered[1:]))


def reconcile_contexts(contexts):
    """Reconcile context records, grouped by normalized subject.

    Returns one :class:`Reconciliation` per distinct subject, in first-seen
    order. Deterministic: the same records produce the same result.
    """
    grouped = {}
    order = []
    for ctx in contexts:
        key = ctx.subject.strip().lower()
        if key not in grouped:
            grouped[key] = []
            order.append(key)
        grouped[key].append(ctx)
    return tuple(_reconcile_group(grouped[key]) for key in order)
