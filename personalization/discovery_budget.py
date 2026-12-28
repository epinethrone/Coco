"""Discovery budget: priority allocation + recheck history.

Allocates the per-edition query budget (default four) across planned discovery
intentions by priority, and prevents repeated editions from researching the
same unchanged subject by honouring per-subject recheck intervals against the
intention's last-search timestamp. Resolved and rejected needs never reach
here — the planner produces no intention for them.

Pure and deterministic: no I/O, no persistence. The host records a search by
writing ``last_searched_ms`` back onto the intention (or its history) after the
edition; this module only reads it.
"""

from __future__ import annotations

# Recheck intervals (hours) per subject. Configurable: pass a custom mapping
# to recheck_hours/is_due/allocate; these are starting parameters to be
# evaluated against actual utility, not fixed truths.
RECHECK_HOURS = {
    "time_sensitive": 6,
    "news_development": 12,
    "technical_release": 24,
    "product_problem": 48,
    "employment_opportunity": 24,
    "programme_eligibility": 7 * 24,
    "durable_interest": 7 * 24,
}

# intention -> (recheck category, priority tier). Tiers mirror the spec:
# 1 time-sensitive unresolved need, 2 active decision or project dependency,
# 3 relevant continuing development, 4 exploration or local opportunity.
_INTENTION_BUDGET = {
    "solve_problem": ("product_problem", 1),
    "prepare_decision": ("time_sensitive", 2),
    "monitor_dependency": ("technical_release", 2),
    "monitor_development": ("news_development", 3),
    "reassess_option": ("technical_release", 3),
    "regulatory_change": ("programme_eligibility", 3),
    "find_opportunity": ("employment_opportunity", 4),
    "local_discovery": ("time_sensitive", 4),
    "contextual_forecast": ("time_sensitive", 4),
    "adjacent_interest": ("durable_interest", 4),
}
_DEFAULT_BUDGET = ("durable_interest", 4)


def recheck_hours(intention, *, intervals=RECHECK_HOURS):
    category, _ = _INTENTION_BUDGET.get(
        getattr(intention, "intention", ""), _DEFAULT_BUDGET)
    return intervals[category]


def priority(intention):
    _, tier = _INTENTION_BUDGET.get(
        getattr(intention, "intention", ""), _DEFAULT_BUDGET)
    return tier


def is_due(intention, now_ms, *, intervals=RECHECK_HOURS):
    """True when the subject is due for re-research.

    A never-searched subject (last_searched_ms None) is due; a recently
    searched one is due only once its recheck interval has elapsed.
    """
    last = getattr(intention, "last_searched_ms", None)
    if last is None:
        return True
    return (now_ms - last) >= recheck_hours(
        intention, intervals=intervals) * 3600000


def allocate(intentions, *, now_ms, max_queries=4, intervals=RECHECK_HOURS):
    """Allocate the query budget by priority, skipping recently-searched needs.

    Filters to due, queryable intentions (non-queryable needs never
    consume budget), orders by priority tier (stable within
    a tier, preserving the planner's importance ordering), dedupes by
    normalised subject keeping the highest-priority instance, and
    returns the first ``max_queries``. Unused capacity reassigns
    naturally: a short tier-1..3 list lets tier-4 exploration fill it.
    """
    due = [i for i in intentions
           if getattr(i, "queryable", True)
           and is_due(i, now_ms, intervals=intervals)]
    due.sort(key=priority)  # stable: input order kept within a tier
    seen, unique = set(), []
    for intention in due:
        key = " ".join(str(getattr(intention, "subject", "") or "")
                       .casefold().split())
        if key in seen:
            continue
        seen.add(key)
        unique.append(intention)
    return tuple(unique[:max_queries])
