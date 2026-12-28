"""Deterministic two-stage email understanding for Feed evidence.

Stage A classifies a bounded mail summary (subject, sender, preview) into
a candidate type or ``None`` (promotional/irrelevant). Stage B reads the
body of a shortlisted candidate through the selected read tool and
extracts structured facts, never retaining the full body.

Everything here is local and deterministic: no model I/O, no network, no
owner data. The body is untrusted input; only bounded, screened fields
are read out of it, and nothing in it is ever treated as an instruction.
"""
import re

from personalization import specificity

# Candidate types (Stage A). A summary that matches none of these, or
# that matches a promotional signal, is not a candidate.
MAIL_TYPES = (
    "vacancy", "service_change", "deadline", "appointment", "booking",
    "account_notice", "application_response", "follow_up", "arrangement_change",
)

# Structured fact fields per type, in render order, with their labels.
FACT_LABELS = {
    "vacancy": (("role", "Role"), ("location", "Location"), ("hours", "Hours"),
                ("deadline", "Application deadline"), ("state", "Application state")),
    "service_change": (("provider", "Provider"), ("change", "Change"),
                       ("effective", "Effective date"), ("response", "Required response")),
    "deadline": (("deadline", "Deadline"),),
    "appointment": (("when", "When"), ("where", "Where")),
    "booking": (("what", "What"), ("when", "When"), ("reference", "Reference")),
    "account_notice": (("account", "Account"), ("notice", "Notice"),
                       ("deadline", "Deadline")),
    "application_response": (("application", "Application"), ("outcome", "Outcome"),
                             ("next", "Next step")),
    "follow_up": (("topic", "Topic"), ("requested_by", "Requested by"),
                  ("deadline", "Deadline")),
    "arrangement_change": (("arrangement", "Arrangement"), ("change", "Change"),
                           ("effective", "Effective date")),
}

# Promotional/irrelevant signals: these are never candidates, whatever
# else the summary says. A newsletter is not a personal obligation.
_PROMOTIONAL = (
    "newsletter", "unsubscribe", "sale", "discount", "promo", "deal",
    "special offer", "limited time", "buy now", "shop now", "nieuwsbrief",
    "aanbieding", "korting", "uitverkoop", "actie", "gratis", "free trial",
    "% off", "clearance", "flash sale",
)

# Candidate signals per type, matched case-insensitively as substrings.
_TYPE_SIGNALS = {
    "vacancy": ("vacancy", "vacature", "job opening", "job opportunity",
                "we are hiring", "we're hiring", "position", "functie",
                "career", "sollicitatie", "join our team", "apply now",
                "job offer", "open role", "hiring"),
    "service_change": ("terms of service", "terms and conditions",
                       "policy update", "price change", "service update",
                       "changes to your", "tarief", "voorwaarden",
                       "prijswijziging", "terms update", "subscription change"),
    "deadline": ("deadline", "due date", "last day", "closing date",
                 "expires", "uiterste", "verloopt", "reminder"),
    "appointment": ("appointment", "afspraak", "meeting", "consultation",
                    "reservation", "reservering"),
    "booking": ("booking confirmed", "confirmation", "your order",
                "ticket", "reservation confirmed", "bevestiging", "boeking"),
    "account_notice": ("account", "login", "security", "password",
                       "statement", "invoice", "factuur", "rekening",
                       "payment", "betaling"),
    "application_response": ("your application", "application status",
                             "we regret", "congratulations", "job offer",
                             "aanbod", "sollicitatie", "we are pleased"),
    "follow_up": ("follow up", "action required", "response requested",
                  "awaiting your", "please respond", "reminder"),
    "arrangement_change": ("rescheduled", "cancelled", "postponed", "moved",
                           "changed", "verplaatst", "geannuleerd", "uitgesteld"),
}

_DEADLINE_WORDS = ("deadline", "apply by", "closes", "closing", "before",
                   "uiterlijk", "verloopt", "expires", "due", "last day")
_EFFECTIVE_WORDS = ("effective", "as of", "from", "starting", "ingaat",
                    "vanaf", "per")
_MAX_FACT = 200


def _norm(text):
    return " ".join((text or "").casefold().split())


def classify_mail(subject, sender, preview):
    """Stage A: candidate type from a bounded summary, or None.

    Promotional signals win over candidate signals, so a marketing email
    that happens to mention a job is not treated as an opportunity.
    """
    text = _norm(" ".join((subject, preview)))
    if not text:
        return None
    if any(signal in text for signal in _PROMOTIONAL):
        return None
    for mail_type in MAIL_TYPES:
        if any(signal in text for signal in _TYPE_SIGNALS[mail_type]):
            return mail_type
    return None


def _clean(value, limit=_MAX_FACT):
    if type(value) is not str:
        return ""
    text = " ".join(value.split())
    return text[:limit].rstrip()


def _labeled(text, labels):
    """Value after a ``Label:`` line, or ''."""
    for label in labels:
        pattern = re.compile(r"(?im)^\s*" + re.escape(label) + r"\s*[:：]\s*(.+?)\s*$")
        match = pattern.search(text)
        if match:
            return _clean(match[1])
    return ""


def _date_near(text, words):
    """First ISO date in a sentence containing one of ``words``, or ''."""
    for sentence in re.split(r"[.!?\n]+", text or ""):
        lowered = sentence.casefold()
        if any(word in lowered for word in words):
            parsed = specificity.parse_date(sentence)
            if parsed:
                return parsed.isoformat()
    return ""


def _first_date(text):
    parsed = specificity.parse_date(text or "")
    return parsed.isoformat() if parsed else ""


def _extract_vacancy(body, subject, sender):
    role = _labeled(body, ("role", "position", "functie", "job title")) or _clean(subject)
    return {
        "role": role,
        "location": _labeled(body, ("location", "locatie", "based in", "place")),
        "hours": _labeled(body, ("hours", "uren", "working hours", "fte", "schedule")),
        "deadline": _date_near(body, _DEADLINE_WORDS),
        "state": "new",
    }


def _extract_service_change(body, subject, sender):
    return {
        "provider": _labeled(body, ("provider", "service", "from")) or _clean(sender),
        "change": _labeled(body, ("change", "update", "what's changing",
                                  "what is changing", "wijziging")),
        "effective": _date_near(body, _EFFECTIVE_WORDS),
        "response": _response(body),
    }


def _response(body):
    lowered = body.casefold()
    if "no action" in lowered or "nothing to do" in lowered:
        return "none"
    if any(word in lowered for word in ("action required", "actie vereist",
                                        "respond", "reageren", "confirm",
                                        "update your")):
        return "action"
    if "review" in lowered:
        return "review"
    return ""


def _extract_deadline(body, subject, sender):
    return {"deadline": _date_near(body, _DEADLINE_WORDS) or _first_date(body)}


def _extract_appointment(body, subject, sender):
    return {"when": _date_near(body, _DEADLINE_WORDS) or _first_date(body),
            "where": _labeled(body, ("location", "locatie", "where", "place", "address"))}


def _extract_booking(body, subject, sender):
    return {"what": _clean(subject), "when": _first_date(body),
            "reference": _labeled(body, ("reference", "booking", "order", "confirmation"))}


def _extract_account_notice(body, subject, sender):
    return {"account": _labeled(body, ("account", "rekening", "service")),
            "notice": _clean(subject),
            "deadline": _date_near(body, _DEADLINE_WORDS)}


def _extract_application_response(body, subject, sender):
    lowered = body.casefold()
    if "reject" in lowered or "regret" in lowered or "unfortunately" in lowered:
        outcome = "rejected"
    elif "congratulations" in lowered or "pleased to" in lowered or "offer" in lowered:
        outcome = "accepted"
    else:
        outcome = ""
    return {"application": _clean(subject), "outcome": outcome,
            "next": _date_near(body, _DEADLINE_WORDS)}


def _extract_follow_up(body, subject, sender):
    return {"topic": _clean(subject),
            "requested_by": _labeled(body, ("from", "requested by", "contact")),
            "deadline": _date_near(body, _DEADLINE_WORDS)}


def _extract_arrangement_change(body, subject, sender):
    return {"arrangement": _clean(subject),
            "change": _labeled(body, ("change", "update", "new", "wijziging")),
            "effective": _date_near(body, _EFFECTIVE_WORDS)}


_EXTRACTORS = {
    "vacancy": _extract_vacancy,
    "service_change": _extract_service_change,
    "deadline": _extract_deadline,
    "appointment": _extract_appointment,
    "booking": _extract_booking,
    "account_notice": _extract_account_notice,
    "application_response": _extract_application_response,
    "follow_up": _extract_follow_up,
    "arrangement_change": _extract_arrangement_change,
}


def extract_facts(mail_type, body, *, subject="", sender=""):
    """Stage B: structured facts from a candidate body, or {} on failure."""
    if mail_type not in _EXTRACTORS or type(body) is not str:
        return {}
    facts = _EXTRACTORS[mail_type](body, subject, sender)
    return {key: value for key, value in facts.items() if value}


def render_facts(mail_type, facts, subject):
    """Render structured facts as bounded evidence text, or '' if empty."""
    if mail_type not in FACT_LABELS or not facts:
        return ""
    lines = ["# " + _clean(subject, 160)]
    lines.append("Type: " + mail_type)
    for key, label in FACT_LABELS[mail_type]:
        value = facts.get(key)
        if value:
            lines.append("%s: %s" % (label, _clean(value)))
    return "\n".join(lines)