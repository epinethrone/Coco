"""Deterministic conversation-intent extraction (English and Dutch).

Turns conversation text into typed signals about the owner's relationship to
a subject -- active use, consideration, rejection, resolution, and the other
listed intent states -- instead of bare keyword matches.

This module is deterministic only: a bounded local structured-inference pass
for ambiguous language is reserved for after this deterministic baseline is
evaluated, per the task plan. No model calls and no network. Both English and
Dutch are covered by explicit patterns; ``language=None`` auto-detects Dutch
from common function words and otherwise falls back to English.
"""

from __future__ import annotations

import re
from dataclasses import dataclass

# The initial typed intent categories.
SIGNAL_TYPES = (
    "explicit_interest",        # positive inclination to learn/engage
    "research_request",         # asking to find/look up
    "active_problem",           # something broken/failing
    "active_project",           # currently building/using
    "decision",                 # a choice was made
    "comparison",               # weighing options
    "constraint",               # a requirement/limitation
    "preference",               # liking/preferring
    "commitment",               # an appointment/obligation
    "recommendation_received",  # an assistant/provider suggested it
    "rejected_option",          # declining/not wanting
    "resolution",               # fixed/stopped using
)

_SIGNAL_SET = frozenset(SIGNAL_TYPES)


@dataclass(frozen=True)
class ConversationSignal:
    """One typed intent about a subject, with its source sentence.

    ``confidence`` is 1.0 for deterministic matches (the only kind this
    module emits); it exists so a later structured-inference pass can share
    the shape with lower-confidence results. ``author`` is the message
    author ("user"/"assistant"/"" when unknown); authority rules in
    ``conversation_authority.py`` decide whether a signal may create a
    personal fact.
    """
    type: str
    subject: str = ""
    confidence: float = 1.0
    sentence: str = ""
    author: str = ""


# (type, language, regex). A named 'subject' group is captured when present;
# otherwise subject is the empty string (the type alone is the signal).
_PATTERNS = (
    # --- explicit_interest: positive inclination to learn/engage ----------
    ("explicit_interest", "en",
     r"\bi(?:'d|\s+would)?\s+(?:really\s+)?(?:like|want)\s+to\s+"
     r"(?:learn(?:\s+more)?\s+about|get\s+into|try|explore|dive\s+into)\s+"
     r"(?P<subject>[^.]+)"),
    ("explicit_interest", "en",
     r"\bi'?m\s+(?:interested\s+in|curious\s+about)\s+(?P<subject>[^.]+)"),
    ("explicit_interest", "en",
     r"\bi'?m\s+considering\s+(?P<subject>[^.]+)"),
    ("explicit_interest", "nl",
     r"\bik\s+(?:wil|zou)\s+(?:graag\s+)?(?:meer\s+)?"
     r"(?:leren\s+over|weten\s+over|proberen|verdiepen\s+in)\s+"
     r"(?P<subject>[^.]+)"),
    ("explicit_interest", "nl",
     r"\bik\s+ben\s+(?:geïnteresseerd\s+in|benieuwd\s+naar)\s+"
     r"(?P<subject>[^.]+)"),
    ("explicit_interest", "nl",
     r"\bik\s+overweeg\s+(?P<subject>[^.]+)"),

    # --- research_request: asking to find/look up -------------------------
    ("research_request", "en",
     r"\b(?:find|look\s+up|research|search\s+for)\s+(?:me\s+)?"
     r"(?P<subject>[^.]+)"),
    ("research_request", "en",
     r"\b(?:find\s+me|recommend)\s+(?:a|an|the)?\s*(?P<subject>[^.]+)"),
    ("research_request", "en",
     r"\b(?:what|how)\s+(?:is|do|does|can|are)\s+(?P<subject>[^.]+)\??"),
    ("research_request", "nl",
     r"\bzoek\s+(?:me\s+)?(?:een\s+)?(?P<subject>[^.]+)"),
    ("research_request", "nl",
     r"\b(?:wat|hoe)\s+(?:is|werkt|doe|kan)\s+(?P<subject>[^.]+)\??"),

    # --- active_problem: something broken/failing ------------------------
    ("active_problem", "en",
     r"\b(?P<subject>[^.]+?)\s+(?:isn'?t|is\s+not|doesn'?t|does\s+not|won'?t)\s+"
     r"(?:working|work)\b"),
    ("active_problem", "en",
     r"\b(?P<subject>[^.]+?)\s+(?:is|are)\s+(?:broken|failing|down)\b"),
    ("active_problem", "en",
     r"\b(?:there'?s|i\s+(?:got|get|have))\s+(?:an?\s+)?(?:error|exception)\b"),
    ("active_problem", "nl",
     r"\b(?P<subject>[^.]+?)\s+(?:werkt|doet)\s+(?:niet|het\s+niet)\b"),
    ("active_problem", "nl",
     r"\b(?P<subject>[^.]+?)\s+(?:is|zijn)\s+(?:stuk|kapot)\b"),
    ("active_problem", "nl",
     r"\b(?P<subject>[^.]+?)\s+(?:lukt|gaat)\s+niet\b"),

    # --- active_project: currently building/using -------------------------
    ("active_project", "en",
     r"\bi'?m\s+(?:building|working\s+on|developing)\s+(?P<subject>[^.]+)"),
    ("active_project", "en",
     r"\bi\s+use\s+(?P<subject>[^.]+)"),
    ("active_project", "en",
     r"\bi\s+am\s+(?:building|working\s+on|using)\s+(?P<subject>[^.]+)"),
    ("active_project", "nl",
     r"\bik\s+ben\s+(?:bezig\s+met|aan\s+het\s+bouwen)\s+(?P<subject>[^.]+)"),
    ("active_project", "nl",
     r"\bik\s+gebruik\s+(?P<subject>[^.]+)"),
    ("active_project", "nl",
     r"\bik\s+bouw\s+(?P<subject>[^.]+)"),

    # --- decision: a choice was made --------------------------------------
    ("decision", "en",
     r"\bi'?ve\s+decided\s+to\s+(?P<subject>[^.]+)"),
    ("decision", "en",
     r"\bi\s+decided\s+to\s+(?P<subject>[^.]+)"),
    ("decision", "en",
     r"\bi'?m\s+going\s+(?:with|for)\s+(?P<subject>[^.]+)"),
    ("decision", "en",
     r"\blet'?s\s+(?:use|go\s+with)\s+(?P<subject>[^.]+)"),
    ("decision", "nl",
     r"\bik\s+heb\s+besloten\s+(?:om\s+)?(?P<subject>[^.]+)"),
    ("decision", "nl",
     r"\bik\s+kies\s+(?:voor\s+)?(?P<subject>[^.]+)"),

    # --- comparison: weighing options -------------------------------------
    ("comparison", "en",
     r"\bwhich\s+(?P<subject>[^.]+?)\s+(?:should|do|would)\s+(?:i|you)\s+"
     r"(?:use|choose|pick)\b"),
    ("comparison", "en",
     r"\bshould\s+i\s+(?:use|choose|pick)\s+(?P<subject>[^.]+?)\s+or\b"),
    ("comparison", "en",
     r"\b(?:compare|comparing)\s+(?P<subject>[^.]+)"),
    ("comparison", "nl",
     r"\bwelke\s+(?P<subject>[^.]+?)\s+(?:moet|zal|kan)\s+ik\s+"
     r"(?:gebruiken|kiezen)\b"),
    ("comparison", "nl",
     r"\b(?:vergelijken|vergelijking)\s+(?P<subject>[^.]+)"),

    # --- constraint: a requirement/limitation -----------------------------
    ("constraint", "en",
     r"\b(?:needs|has|must|should)\s+(?:to\s+)?(?:work|run|be)\s+"
     r"(?:without|offline|with)\s+(?P<subject>[^.]+)"),
    ("constraint", "en",
     r"\bwithout\s+(?:a\s+)?(?:subscription|account|cloud)\b"),
    ("constraint", "en",
     r"\b(?:must|has\s+to|needs\s+to)\s+be\s+(?P<subject>[^.]+)"),
    ("constraint", "nl",
     r"\b(?:moet|moeten)\s+(?:werken|zijn)\s+(?:zonder|met)\s+"
     r"(?P<subject>[^.]+)"),
    ("constraint", "nl",
     r"\bzonder\s+(?:abonnement|account|cloud)\b"),

    # --- preference: liking/preferring ------------------------------------
    ("preference", "en",
     r"\bi\s+(?:prefer|like|love|enjoy)\s+(?P<subject>[^.]+)"),
    ("preference", "en",
     r"\bi'?d\s+(?:rather|prefer)\s+(?P<subject>[^.]+)"),
    ("preference", "nl",
     r"\bik\s+(?:geef\s+de\s+voorkeur\s+aan|hou\s+van)\s+(?P<subject>[^.]+)"),
    ("preference", "nl",
     r"\bik\s+vind\s+(?P<subject>[^.]+?)\s+(?:fijn|prettig|leuk)\b"),
    ("preference", "nl",
     r"\bhet\s+liefst\s+(?P<subject>[^.]+)"),

    # --- commitment: an appointment/obligation ----------------------------
    ("commitment", "en",
     r"\bi\s+have\s+(?:an?\s+)?(?:appointment|meeting|call|deadline)\s+"
     r"(?P<subject>[^.]+)"),
    ("commitment", "en",
     r"\bi'?m\s+meeting\s+(?P<subject>[^.]+)"),
    ("commitment", "nl",
     r"\bik\s+heb\s+(?:een\s+)?(?:afspraak|vergadering|deadline)\s+"
     r"(?P<subject>[^.]+)"),
    ("commitment", "nl",
     r"\bvolgende\s+week\b"),

    # --- recommendation_received: an assistant/provider suggested it -------
    ("recommendation_received", "en",
     r"\b(?:you|the\s+assistant|he|she|it)\s+(?:suggested|recommended)\s+"
     r"(?P<subject>[^.]+)"),
    ("recommendation_received", "en",
     r"\b(?:you|the\s+assistant)\s+(?:mentioned|pointed\s+me\s+to)\s+"
     r"(?P<subject>[^.]+)"),
    ("recommendation_received", "nl",
     r"\b(?:je|jij|de\s+assistent)\s+(?:stelde\s+voor|raadde\s+aan|noemde)\s+"
     r"(?P<subject>[^.]+)"),

    # --- rejected_option: declining/not wanting ---------------------------
    ("rejected_option", "en",
     r"\bi\s+don'?t\s+want\s+(?:to\s+)?(?:use\s+)?(?P<subject>[^.]+)"),
    ("rejected_option", "en",
     r"\bi\s+(?:don'?t\s+)?(?:want|need)\s+to\s+use\s+(?P<subject>[^.]+)"),
    ("rejected_option", "en",
     r"\bi'?ll\s+pass\s+on\s+(?P<subject>[^.]+)"),
    ("rejected_option", "en",
     r"\bskip\s+(?P<subject>[^.]+)"),
    ("rejected_option", "nl",
     r"\bik\s+wil\s+(?P<subject>[^.]+?)\s+niet\b"),
    ("rejected_option", "nl",
     r"\bik\s+sla\s+(?P<subject>[^.]+?)\s+over\b"),
    ("rejected_option", "nl",
     r"\b(?P<subject>[^.]+?)\s+hoeft\s+(?:voor\s+mij\s+)?niet\b"),

    # --- resolution: fixed/stopped using ----------------------------------
    ("resolution", "en",
     r"\b(?:has|have|is|was)\s+(?:now\s+)?(?:been\s+)?(?:fixed|resolved)\b"),
    ("resolution", "en",
     r"\bi'?ve\s+stopped\s+using\s+(?P<subject>[^.]+)"),
    ("resolution", "en",
     r"\bi\s+stopped\s+using\s+(?P<subject>[^.]+)"),
    ("resolution", "en",
     r"\bi\s+no\s+longer\s+use\s+(?P<subject>[^.]+)"),
    ("resolution", "en",
     r"\b(?:done|finished)\s+with\s+(?P<subject>[^.]+)"),
    ("resolution", "nl",
     r"\b(?:is|zijn)\s+(?:nu\s+)?(?:opgelost|gefixt)\b"),
    ("resolution", "nl",
     r"\bik\s+ben\s+gestopt\s+met\s+(?P<subject>[^.]+)"),
    ("resolution", "nl",
     r"\bik\s+gebruik\s+(?P<subject>[^.]+?)\s+niet\s+meer\b"),
)

_COMPILED = tuple(
    (kind, lang, re.compile(pattern, re.IGNORECASE))
    for kind, lang, pattern in _PATTERNS
)

_SENTENCE_SPLIT = re.compile(r"(?<=[.!?;])\s+|\n+")

_NL_MARKERS = (
    " ik ", " je ", " een ", " het ", " niet ", " geen ", " werkt ", " is ",
    " afspraak ", " besloten ", " gefixt ", " opgelost ", " graag ", " liever ",
    " gebruik ", " overweeg ",
)


def _detect_language(text):
    lowered = " " + text.lower() + " "
    if any(marker in lowered for marker in _NL_MARKERS):
        return "nl"
    return "en"


def _clean_subject(value):
    if value is None:
        return ""
    return value.strip(" \t\n.,;:!?").strip()


def extract_conversation_signals(text, *, language=None, author=None):
    """Extract typed intent signals from one conversation message.

    ``language`` is "en", "nl", or None (auto-detect Dutch, else English).
    ``author`` is the message author ("user"/"assistant"/None for unknown);
    it is copied onto every returned signal. Returns a tuple of
    :class:`ConversationSignal` in discovery order, with at most one signal
    per (type, subject); ``confidence`` is always 1.0 here. An
    empty/whitespace message yields an empty tuple.
    """
    if not isinstance(text, str) or not text.strip():
        return ()
    language = language or _detect_language(text)
    if language not in ("en", "nl"):
        raise ValueError("language must be 'en', 'nl' or None")
    author = author or ""
    sentences = [s.strip() for s in _SENTENCE_SPLIT.split(text) if s.strip()]
    if not sentences:
        sentences = [text.strip()]
    seen = set()
    signals = []
    for sentence in sentences:
        for kind, lang, pattern in _COMPILED:
            if lang != language:
                continue
            match = pattern.search(sentence)
            if match is None:
                continue
            subject = _clean_subject(match.groupdict().get("subject"))
            key = (kind, subject)
            if key in seen:
                continue
            seen.add(key)
            signals.append(ConversationSignal(
                kind, subject, 1.0, sentence, author))
    return tuple(signals)
