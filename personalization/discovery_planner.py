"""Discovery planner: research intentions from active context.

Turns active, already-authorized personal context into bounded research
intentions. Each intention carries the unresolved need that caused it (the
supporting context reference), the question it answers, the expected personal
benefit, the permitted discovery subject, preferred source families, a
freshness requirement, the last-search timestamp and a stop condition, so the
planner can always explain *why* a request was made.

Pure and deterministic: no I/O, no model, no persistence. Resolved and rejected
context never produces an intention, and ``discovery_policy='local_only'``
context produces a local-only intention that must never be turned into an
external query (Task 5.2 enforces that at query time).
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Optional, Tuple


# The ten supported discovery intentions.
INTENTIONS = (
    "solve_problem", "monitor_development", "reassess_option", "find_opportunity",
    "monitor_dependency", "prepare_decision", "local_discovery",
    "regulatory_change", "contextual_forecast", "adjacent_interest",
)

# States that may drive discovery. Resolved/rejected never do.
_ACTIVE_STATES = frozenset(("active", "considering", "blocked", "waiting"))

# (kind, state) -> intention. Table-driven and deterministic; a pair outside
# this table yields no intention, so resolved/rejected/unknown context never
# consumes discovery budget.
_KIND_STATE_INTENTION = {
    ("problem", "blocked"): "solve_problem",
    ("problem", "active"): "solve_problem",
    ("project", "active"): "monitor_dependency",
    ("recommendation", "considering"): "reassess_option",
    ("goal", "considering"): "find_opportunity",
    ("goal", "active"): "find_opportunity",
    ("decision", "considering"): "prepare_decision",
    ("decision", "active"): "prepare_decision",
    ("interest", "considering"): "monitor_development",
    ("interest", "active"): "monitor_development",
    ("preference", "active"): "adjacent_interest",
    ("constraint", "active"): "regulatory_change",
    ("commitment", "waiting"): "find_opportunity",
}

# Per-intention specification: (question template, benefit, source families,
# freshness hours, stop condition).
_INTENTION_SPEC = {
    "solve_problem": (
        "What practical solutions exist for {subject}?",
        "resolve an unresolved issue",
        ("development", "open_source"),
        48,
        "the problem is resolved or its context is no longer active",
    ),
    "monitor_development": (
        "What changed recently about {subject}?",
        "stay current on a previously discussed subject",
        ("development", "ai"),
        12,
        "the subject is resolved or withdrawn",
    ),
    "reassess_option": (
        "Does {subject} still suit the current need?",
        "confirm a recommendation is still suitable",
        ("ai", "consumer_services", "development"),
        24,
        "a decision is reached or the option is rejected",
    ),
    "find_opportunity": (
        "What programmes, vacancies or alternatives exist for {subject}?",
        "find a programme, vacancy or alternative",
        ("employment", "dutch_government", "local_government"),
        24,
        "the opportunity is found or the goal is abandoned",
    ),
    "monitor_dependency": (
        "What changed in the tools {subject} depends on?",
        "catch changes to tools used by an active project",
        ("development", "open_source", "home_automation"),
        24,
        "the project is completed or the dependency changes",
    ),
    "prepare_decision": (
        "What is relevant to deciding about {subject}?",
        "make an approaching choice with the right facts",
        ("consumer_services", "development"),
        24,
        "the decision is made",
    ),
    "local_discovery": (
        "What is happening nearby relevant to {subject}?",
        "find a nearby event or development",
        ("local_government", "events", "transport"),
        24,
        "the local window closes or the subject changes",
    ),
    "regulatory_change": (
        "What official change affects {subject}?",
        "catch a change affecting an established circumstance",
        ("dutch_government", "local_government", "consumer_services"),
        7 * 24,
        "the circumstance changes or is resolved",
    ),
    "contextual_forecast": (
        "What conditions should be planned around for {subject}?",
        "interpret conditions against a known activity",
        ("weather",),
        6,
        "the activity passes or the window closes",
    ),
    "adjacent_interest": (
        "What useful adjacent subject relates to {subject}?",
        "find useful subjects near an established interest",
        ("development", "open_source", "events"),
        7 * 24,
        "the interest is withdrawn or fully explored",
    ),
}


@dataclass(frozen=True)
class DiscoveryIntention:
    """One bounded research intention with its cause and stop condition."""

    intention: str
    context_ref: str                    # supporting PersonalContext.context_id
    question: str                       # the question that needs answering
    benefit: str                        # expected personal benefit
    subject: str                        # permitted discovery subject (label)
    source_types: Tuple[str, ...]       # preferred source families
    freshness_hours: int                # freshness requirement
    last_searched_ms: Optional[int]     # last search timestamp, if any
    stop: str                           # stop condition
    queryable: bool = True              # False when discovery_policy=local_only


def intention_for(context, *, last_searched_ms=None):
    """Map one active context to a discovery intention, or None.

    Returns None when the context is resolved/rejected, its kind/state pair
    is not a known discovery driver, or its subject is empty. A local-only
    context still yields an intention (so the need is visible and explainable)
    but with ``queryable=False`` so Task 5.2 never sends it out.
    """
    kind = getattr(context, "kind", "")
    state = getattr(context, "state", "")
    subject = (getattr(context, "subject", "") or "").strip()
    if not subject or state not in _ACTIVE_STATES:
        return None
    name = _KIND_STATE_INTENTION.get((kind, state))
    if name is None:
        return None
    question, benefit, sources, freshness, stop = _INTENTION_SPEC[name]
    policy = getattr(context, "discovery_policy", "allowed")
    return DiscoveryIntention(
        intention=name,
        context_ref=getattr(context, "context_id", ""),
        question=question.format(subject=subject),
        benefit=benefit,
        subject=subject,
        source_types=sources,
        freshness_hours=freshness,
        last_searched_ms=last_searched_ms,
        stop=stop,
        queryable=(policy == "allowed"),
    )


def plan_intentions(contexts, *, history=(), now=None):
    """Produce ordered research intentions from a sequence of contexts.

    ``history`` maps a context_id to its last-search millisecond timestamp so
    repeated editions can see when a subject was last researched. Ordering is
    by the context's importance (highest first), then kind/state table order,
    so the planner's output is stable and reproducible.
    """
    lookup = dict(history)
    intentions = []
    for context in contexts:
        intention = intention_for(
            context, last_searched_ms=lookup.get(
                getattr(context, "context_id", "")))
        if intention is None:
            continue
        intentions.append((getattr(context, "importance", 0.0), intention))
    intentions.sort(key=lambda pair: (-pair[0], pair[1].context_ref))
    return tuple(intention for _, intention in intentions)
