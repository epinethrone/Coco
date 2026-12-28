"""Authority rules for conversation-intent evidence.

Maps an attributed intent signal (its type plus the message author) to the
interpretation Coco may take from it, so an assistant's suggestions or a
publisher's/feed's text can never become the owner's own preferences or
facts. This is the deterministic layer that keeps "an assistant mentioned
five alternatives" from meaning "the owner adopted all five".

The rules mirror the plan's authority table:

    Explicit user statement      -> direct evidence of intent/preference
    User-confirmed decision      -> strong evidence of current state
    Assistant suggestion         -> proposed option, not a user preference
    Assistant-reported completion-> needs supporting outcome evidence
    Repeated user investigation  -> potentially reinforced interest
    Publisher article            -> never creates personal facts
    Feed-generated text          -> never a new independent personal interest
"""

from __future__ import annotations

from dataclasses import dataclass

# The permitted interpretations (kind strings), in decreasing authority.
DIRECT = "direct"
STRONG = "strong"
REINFORCING = "reinforcing"
PROPOSED = "proposed"
NEEDS_SUPPORT = "needs_support"
NON_PERSONAL = "non_personal"

INTERPRETATIONS = (
    DIRECT, STRONG, REINFORCING, PROPOSED, NEEDS_SUPPORT, NON_PERSONAL,
)

# Sources an attributed signal may carry.
USER = "user"
ASSISTANT = "assistant"
PUBLISHER = "publisher"
FEED = "feed"
SOURCES = (USER, ASSISTANT, PUBLISHER, FEED)


@dataclass(frozen=True)
class Interpretation:
    """What Coco may take from an attributed intent signal.

    ``kind`` is one of :data:`INTERPRETATIONS`. ``personal`` is True only
    when the signal may create or update a personal fact or preference
    (interest, project, ownership, like/dislike). ``note`` is a short,
    human-readable reason.
    """
    kind: str
    personal: bool
    note: str = ""


# Explicit user statements: direct evidence of intent or preference.
_USER_DIRECT = (
    "explicit_interest",
    "active_project",
    "preference",
    "constraint",
    "commitment",
    "rejected_option",
    "active_problem",
    "resolution",
)

# User-confirmed decisions: strong evidence of current state.
_USER_STRONG = ("decision",)

# Repeated user investigation: potentially reinforced interest (kept personal
# but weaker, so it can reinforce an existing interest rather than claim one).
_USER_REINFORCING = ("research_request", "comparison")

# The only signal the assistant may ever produce that is worth anything to
# the owner's profile is a reported completion, and even that needs a
# supporting outcome before it becomes a fact.
_ASSISTANT_NEEDS_SUPPORT = ("resolution",)

_EMPTY_SOURCES = (PUBLISHER, FEED)


def interpret(signal_type, source):
    """Return the permitted :class:`Interpretation` for a typed intent.

    ``signal_type`` is one of ``conversation_signals.SIGNAL_TYPES`` and
    ``source`` is "user", "assistant", "publisher" or "feed". Raises
    ``ValueError`` on an unknown source; unknown signal types fall through
    to the conservative (non-personal) branch rather than erroring, so a new
    signal type defaults to "never create a personal fact".
    """
    if source not in SOURCES:
        raise ValueError(f"source must be one of {SOURCES}, got {source!r}")

    # Publisher articles and feed-generated text never create personal facts.
    if source in _EMPTY_SOURCES:
        return Interpretation(NON_PERSONAL, False,
                              "publisher/feed text is never a personal fact")

    if source == USER:
        if signal_type in _USER_DIRECT:
            return Interpretation(DIRECT, True,
                                  "explicit user statement of intent/preference")
        if signal_type in _USER_STRONG:
            return Interpretation(STRONG, True,
                                  "user-confirmed decision of current state")
        if signal_type in _USER_REINFORCING:
            return Interpretation(REINFORCING, True,
                                  "user investigation, potentially reinforced interest")
        if signal_type == "recommendation_received":
            # The user recounting an assistant suggestion is not adoption.
            return Interpretation(PROPOSED, False,
                                  "a recounted suggestion is not a user preference")
        return Interpretation(NON_PERSONAL, False,
                              "unrecognized user signal, treated conservatively")

    # source == ASSISTANT
    if signal_type in _ASSISTANT_NEEDS_SUPPORT:
        return Interpretation(NEEDS_SUPPORT, False,
                              "assistant-reported completion needs outcome evidence")
    return Interpretation(PROPOSED, False,
                          "assistant statement is a proposal, not a user preference")


def interpret_signal(signal):
    """Interpret an attributed :class:`ConversationSignal` directly."""
    return interpret(signal.type, signal.author or USER)


def personal_signals(signals):
    """Return only the signals that may create or update a personal fact."""
    return tuple(s for s in signals if interpret_signal(s).personal)
