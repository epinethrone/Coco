"""Context tiers.

Separates durable facts from temporary conditions by classifying each
:class:`PersonalContext` into one of eight tiers with distinct decay and
resurfacing behavior. A city of residence is not the same as a restaurant
asked about once, and an active job search is not the same as a vacancy
already applied for: durable profile facts persist while temporary
interests decay, and completed or rejected subjects are archived instead of
resurfaced.
"""

from __future__ import annotations



# The eight context tiers.
TIERS = (
    "durable_profile",
    "current_circumstances",
    "active_projects",
    "open_decisions",
    "unresolved_problems",
    "short_lived_interests",
    "historical_outcomes",
    "rejected_or_resolved",
)

# Tiers that may resurface in the feed. Archived/blocked tiers never do.
_RESURFACING = frozenset((
    "durable_profile",
    "current_circumstances",
    "active_projects",
    "open_decisions",
    "unresolved_problems",
    "short_lived_interests",
))

# Characteristic decay per tier, in days (None = durable). Actual expiry is
# the per-record ``expires_at`` from the relevance window; this is the
# tier-level policy that shapes resurfacing.
_TIER_DECAY_DAYS = {
    "durable_profile": None,
    "current_circumstances": 7,
    "active_projects": 60,
    "open_decisions": 30,
    "unresolved_problems": 21,
    "short_lived_interests": 3,
    "historical_outcomes": None,
    "rejected_or_resolved": None,
}

# Kind -> tier for the ordinary (non-terminal) kinds.
_KIND_TIER = {
    "project": "active_projects",
    "problem": "unresolved_problems",
    "preference": "durable_profile",
    "constraint": "durable_profile",
    "commitment": "open_decisions",
    "interest": "short_lived_interests",
    "goal": "short_lived_interests",
    "recommendation": "short_lived_interests",
}


def classify_context(context):
    """Classify a :class:`PersonalContext` into one of the eight tiers."""
    if context.kind == "resolution":
        return "historical_outcomes"      # completed/cancelled obligation
    if context.state == "rejected":
        return "rejected_or_resolved"     # blocked subject
    if context.kind == "decision":
        return "durable_profile"          # confirmed ownership
    return _KIND_TIER.get(context.kind, "short_lived_interests")


def tier_decay(tier):
    """The characteristic decay (days) for a tier, or None when durable."""
    return _TIER_DECAY_DAYS[tier]


def is_resurfacing(tier):
    """Whether a tier may resurface in the feed."""
    return tier in _RESURFACING


def resurfacing_contexts(contexts, *, now=None):
    """Return the contexts that should resurface right now.

    Excludes archived/blocked tiers (historical outcomes, rejected subjects)
    and any record whose relevance window has expired. ``now`` is optional:
    when omitted, only the tier decides (expiry is not applied).
    """
    active = []
    for context in contexts:
        tier = classify_context(context)
        if not is_resurfacing(tier):
            continue
        if (now is not None and context.expires_at is not None
                and context.expires_at <= now):
            continue
        active.append(context)
    return tuple(active)
