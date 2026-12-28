"""Conversation relevance windows.

Maps an attributed conversation intent to how long it stays relevant to the
feed, so a one-off question decays quickly while an active project or a
durable preference stays eligible. This layers on top of the intent
extractor (2.2) and the authority rules (2.3): only personal (user-authored)
signals get a window, an explicit resolution overrides any remaining window,
and a single question never becomes a permanent interest.

The day counts are starting parameters for evaluation, not fixed truths.
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Optional

from .conversation_authority import interpret

# Named window classes with their initial day counts (None = durable, i.e.
# relevant until corrected or no longer supported).
WINDOW_DAYS = {
    "one_off_question": 3,
    "news_research": 7,
    "product_comparison": 14,
    "technical_problem": 21,
    "active_research": 30,
    "active_project": 60,
    "explicit_preference": 180,
    "durable_fact": None,
}

# Default window class per intent type. ``research_request`` is refined from
# the subject (news vs active research vs a one-off factual question);
# ``recommendation_received`` and ``resolution`` are handled specially
# (non-personal / overriding) before this mapping is consulted.
_TYPE_WINDOW = {
    "research_request": "one_off_question",
    "comparison": "product_comparison",
    "active_problem": "technical_problem",
    "explicit_interest": "active_research",
    "active_project": "active_project",
    "preference": "explicit_preference",
    "decision": "durable_fact",
    "constraint": "durable_fact",
    "commitment": "durable_fact",
    "rejected_option": "durable_fact",
}

_NEWS_HINTS = ("news", "latest", "update", "headline", "what's new", "recent")
_RESEARCH_HINTS = ("alternative", "free", "options", "best", "cheaper",
                   "replacement")


@dataclass(frozen=True)
class RelevanceWindow:
    """How long an intent signal stays relevant.

    ``days`` is the initial window in days, or ``None`` when durable
    (relevant until corrected or no longer supported). A zero-day window
    means already resolved or non-personal.
    """
    name: str
    days: Optional[int]
    note: str = ""

    @property
    def durable(self):
        return self.days is None

    @property
    def resolved(self):
        return self.name == "resolved"

    def expires_at(self, now):
        """Expiry timestamp in ``now``'s unit, or None when it never expires."""
        if self.days is None:
            return None
        if self.days == 0:
            return 0
        return now + self.days * 86400


def _refine_research(subject):
    lowered = subject.lower()
    if any(hint in lowered for hint in _NEWS_HINTS):
        return "news_research"
    if any(hint in lowered for hint in _RESEARCH_HINTS):
        return "active_research"
    return "one_off_question"


def relevance_window(signal_type, *, subject="", source="user"):
    """Return the :class:`RelevanceWindow` for an attributed intent signal.

    ``signal_type`` is one of ``conversation_signals.SIGNAL_TYPES``,
    ``subject`` the extracted subject (used only to refine a
    ``research_request``), and ``source`` the message author ("user",
    "assistant", "publisher" or "feed").
    """
    interp = interpret(signal_type, source)
    if not interp.personal:
        return RelevanceWindow("non_personal", 0, interp.note)
    if signal_type == "resolution":
        return RelevanceWindow(
            "resolved", 0,
            "an explicit resolution overrides the remaining window")
    name = _TYPE_WINDOW.get(signal_type, "one_off_question")
    if signal_type == "research_request":
        name = _refine_research(subject)
    days = WINDOW_DAYS[name]
    note = ("starting parameter for evaluation" if days is not None
            else "relevant until corrected or no longer supported")
    return RelevanceWindow(name, days, note)


def is_eligible(signal_type, *, subject="", source="user", age_days=0):
    """Whether the intent is still relevant after ``age_days`` days.

    A durable fact stays eligible; a resolved or non-personal signal is never
    eligible; a timed window expires once ``age_days`` exceeds its day count.
    """
    window = relevance_window(signal_type, subject=subject, source=source)
    if window.days is None:
        return True
    if window.days == 0:
        return False
    return age_days <= window.days
