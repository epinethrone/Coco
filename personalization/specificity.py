"""Owner-specific signals, assessment, why-text and local candidates.

Pure and deterministic: no I/O, no model calls, no external access, and
nothing about any particular owner. Everything here derives at runtime
from evidence the owner already authorized (leased local records):
projects, people, places, deadlines, named interests and life
situations are extracted generically, publisher candidates are matched
against those signals, and why-text is generated from the actual
matching signal. The same code must produce a specific edition for any
owner. Specificity is interest match first (the Feed is based on the
owner's interests, continuously -- new material around a tracked
interest is specific to them, with place/entity/deadline matches
strengthening it further); only an article matching nothing the owner
tracks, follows or lives is generic content that could be shown to
anyone, and only that is demoted and capped.

Privacy shape: web/publisher records never create owner signals (a
publisher cannot poison the profile), person/deadline/situation signals
are never turned into external queries by callers, and local candidate
sentences carrying identifier-like material are skipped, not redacted
into posts.
"""
from dataclasses import dataclass, field
from datetime import date, datetime, timezone
import re
import unicodedata
from urllib.parse import quote

from . import feed_algorithm

WHY_MAX = 280
MAX_SIGNALS = 60
MAX_LABEL = 80

_STOP = frozenset(
    "the a an and or of to in on for with at by from is are was were be "
    "been this that it its as into about after before over under new "
    "your you our their they them he she his her we i me my".split())
# Generic structural words that are never an entity, in any owner's notes.
_STRUCTURAL = frozenset(
    "notes note summary overview introduction update updates status "
    "details detail information general miscellaneous archive history "
    "background context contents index home page pages document "
    "documents file files list lists table tables section sections "
    "chapter part appendix references links link source sources".split())
_MONTHS = {}
for _names, _num in (
        (("january", "januari", "januar", "janvier", "enero"), 1),
        (("february", "februari", "februar", "février", "febrero"), 2),
        (("march", "maart", "märz", "mars", "marzo"), 3),
        (("april", "avril", "abril"), 4),
        (("may", "mei", "mai", "mayo"), 5),
        (("june", "juni", "juin", "junio"), 6),
        (("july", "juli", "juillet", "julio"), 7),
        (("august", "augustus", "août", "agosto"), 8),
        (("september", "septembre", "septiembre"), 9),
        (("october", "oktober", "octobre", "octubre"), 10),
        (("november", "novembre", "noviembre"), 11),
        (("december", "dezember", "décembre", "diciembre"), 12)):
    for _name in _names:
        _MONTHS[_name] = _num
_MONTH_RE = "|".join(sorted(_MONTHS, key=len, reverse=True))
_DATE_PATTERNS = (
    re.compile(r"\b(\d{4})-(\d{2})-(\d{2})\b"),
    re.compile(r"\b(\d{1,2})\s+(" + _MONTH_RE + r")\s+(\d{4})\b", re.I),
    re.compile(r"\b(" + _MONTH_RE + r")\s+(\d{1,2})(?:st|nd|rd|th)?,?\s+(\d{4})\b", re.I),
    re.compile(r"\b(\d{1,2})[-/](\d{1,2})[-/](\d{4})\b"),
)
_AMOUNT = re.compile(
    r"(?:[€$£]\s?\d[\d.,]*|\d[\d.,]*\s?(?:euros?|dollars?|pounds?|eur|usd|gbp)\b)",
    re.I)
_DEADLINE_CUE = re.compile(
    r"\b(due|deadline|expires?|expiry|renew(?:al|s)?|cancel(?:lation)?|"
    r"pay(?:ment)?|overdue|appointment|before|by|uiterlijk|vervalt|"
    r"betalen|afspraak|fällig|frist|échéance|vencimiento)\b", re.I)
_AWAITING = re.compile(
    r"\b(waiting for|awaiting|no reply|hasn'?t replied|have not replied|"
    r"follow[ -]?up|nudge|reminder to|wacht op|nog geen reactie)\b", re.I)
_RELEASE = re.compile(
    r"\b(released?|ships?|shipped|launched?|version|update[ds]? to|"
    r"uitgebracht|versie)\b", re.I)
# Identifier-like or active material: a local sentence carrying any of
# this never becomes a deterministic post.
_UNSAFE = re.compile(
    r"https?://|[\w.+-]+@[\w-]+\.[\w.]+|\b\d{4}\s?[A-Z]{2}\b|"
    r"\b(?:\+?\d[\d .-]{7,}\d)\b|<[^>]+>|"
    r"ignore (?:all |the )?(?:previous|prior|above) instructions|"
    r"system prompt|grant (?:me |yourself )?(?:permission|access)|"
    r"\b(?:api[_ -]?key|password|access[_ -]?token|secret)\s*[:=]",
    re.I)
_CAP_PHRASE = re.compile(
    r"\b([A-Z][\w'’-]+(?:\s+(?:[A-Z][\w'’-]+|de|van|von|der|den|la|le|di|of|the)){0,3})\b")
_GENERIC_WHY = re.compile(
    r"source selected for|cited from an authorized|relevant to your "
    r"interests|based on your interests|you may be interested|"
    r"selected for you|a source (?:you|selected)|because you follow|"
    r"matches your interests|personalized for you|appeared in (?:a|your) "
    r"source|appeared in your messages|"
    # Dutch boilerplate (plan 7.3 is language-neutral).
    r"relevant voor je interesses|gebaseerd op je interesses|"
    r"geselecteerd voor jou|omdat je volgt|gepersonaliseerd voor jou|"
    r"verscheen in (?:een|je) bron", re.I)
_SENSITIVE_WHY = re.compile(
    r"\b(?:medication|diagnos\w*|therapy|therapist|condition|symptom|"
    r"salary|wage|income tax|debt|mortgage|overdraft|relationship|"
    r"breakup|divorce|"
    # Dutch sensitive circumstances.
    r"bijstand|bijstandsuitkering|uitkering|schulden|schuld|"
    r"huurachterstand|medicatie|diagnose|therapie|therapeut|"
    r"salaris|inkomen|hypotheek|relatie|scheiding)\b", re.I)
_UNSUPPORTED_WHY = re.compile(
    r"\b(?:you are (?:approved|eligible|entitled)|you have been "
    r"(?:approved|granted)|guaranteed to|definitely|will definitely|"
    r"has already (?:been )?(?:sent|applied|purchased)|"
    # Dutch unsupported claims.
    r"je bent goedgekeurd|je hebt recht op|je komt in aanmerking|"
    r"gegarandeerd|zeker weten)\b", re.I)
_CONSEQUENCE_WHY = re.compile(
    r"\b(?:which means|this gives|this lets|worth|affects|lets you|"
    r"means you can|so you can)\b", re.I)


def _norm(text):
    return " ".join(unicodedata.normalize("NFKC", text or "").casefold().split())


def _tokens(text):
    return set(re.findall(r"[a-z0-9]+", _norm(text)))


def _clean_label(text):
    label = " ".join((text or "").strip(" \t#*-•:;,.()[]{}\"'").split())
    return label[:MAX_LABEL].rstrip()


def parse_date(text):
    """First plausible calendar date in text as a date, or None."""
    for index, pattern in enumerate(_DATE_PATTERNS):
        match = pattern.search(text or "")
        if not match:
            continue
        try:
            if index == 0:
                return date(int(match[1]), int(match[2]), int(match[3]))
            if index == 1:
                return date(int(match[3]), _MONTHS[match[2].casefold()],
                            int(match[1]))
            if index == 2:
                return date(int(match[3]), _MONTHS[match[1].casefold()],
                            int(match[2]))
            day, month = int(match[1]), int(match[2])
            if month > 12 and day <= 12:
                day, month = month, day
            return date(int(match[3]), month, day)
        except (ValueError, KeyError):
            continue
    return None


def deadline_proximity(due, now_ms):
    """0..1 proximity for a due date; overdue counts as most urgent."""
    if due is None:
        return 0.0
    today = datetime.fromtimestamp(now_ms / 1000, timezone.utc).date()
    days = (due - today).days
    if days < 0:
        return 1.0 if days >= -30 else 0.4
    for limit, value in ((1, 1.0), (3, 0.9), (7, 0.75), (14, 0.55),
                         (30, 0.35), (60, 0.15)):
        if days <= limit:
            return value
    return 0.0


@dataclass
class Signal:
    label: str
    kind: str = "entity"      # feed_algorithm node kind
    strength: float = 0.7
    confidence: float = 0.7
    detail: dict = field(default_factory=dict)   # due/amount/person/place…
    evidence: tuple = ()      # (record_id, revision) it came from
    sentence: str = ""        # bounded source sentence, local use only

    @property
    def effective(self):
        return self.strength * self.confidence

    def node(self):
        return feed_algorithm.TasteNode(
            self.label, kind=self.kind, strength=self.strength,
            confidence=self.confidence)


def _record_fields(record):
    if isinstance(record, dict):
        return (record.get("text") or "", record.get("category") or "",
                record.get("record_id") or "", record.get("revision") or "",
                bool(record.get("web")), record.get("source_time"))
    return (getattr(record, "text", "") or "",
            getattr(record, "category", "") or "",
            getattr(record, "record_id", "") or "",
            getattr(record, "revision", "") or "",
            bool(getattr(record, "web", False)),
            getattr(record, "source_time", None))


_KEY_KINDS = (
    (re.compile(r"^(city|location|home city|lives in|based in|woonplaats|"
                r"stadt|ville|ciudad|address|adres|adresse|dirección|"
                r"indirizzo|where|waar)\s*[:\-]\s*(.+)$", re.I), "place"),
    (re.compile(r"^(project|projekt|projet|proyecto)\s*[:\-]\s*(.+)$", re.I),
     "project"),
    (re.compile(r"^(goal|doel|ziel|objectif|objetivo)\s*[:\-]\s*(.+)$", re.I),
     "goal"),
    (re.compile(r"^(deadline|due|uiterlijk|frist|échéance)\s*[:\-]\s*(.+)$",
                re.I), "deadline"),
    (re.compile(r"^(waiting for|awaiting reply from|wacht op)\s*[:\-]?\s*(.+)$",
                re.I), "person"),
    (re.compile(r"^(birthday|verjaardag|geburtstag|anniversaire)\s*[:\-]\s*(.+)$",
                re.I), "birthday"),
    (re.compile(r"^(appointment|event|afspraak|termin|rendez-vous)\s*[:\-]\s*(.+)$",
                re.I), "deadline"),
    (re.compile(r"^(interest|interests|follows|tracks|interesse)\s*[:\-]\s*(.+)$",
                re.I), "entity"),
    (re.compile(r"^(situation|status|benefit|eligible for|uitkering|"
                r"situatie)\s*[:\-]\s*(.+)$", re.I), "situation"),
)
_PLACE_INLINE = re.compile(
    r"\b(?i:lives in|based in|moved to|home in|woont in|wohnt in|"
    r"habite à|vive en)\s+([A-Z][\w'’-]+(?:\s+[A-Z][\w'’-]+){0,2})")
# Place evidence that does not use "lives in" phrasing. Live editions
# selected local channels from the evidence body (the owner's city was
# all over mail/calendar records) yet extracted no place signal, so
# local articles assessed generic and died on the generic cap: the
# city only ever appeared as a weak repeated-phrase entity, and a
# calendar "Location:" value became one long address label no article
# could match. These patterns derive the place generically from the
# owner's own records -- authority phrasing ("gemeente X", "city of
# X"), a postcode-adjacent city in an address, and corroborated
# locative context ("in/naar/uit X" across several records). Nothing
# about any particular owner or city is encoded here.
_PLACE_AUTHORITY = re.compile(
    r"\b(?i:gemeente|municipality of|city of|stadt|gemeinde|ville de|"
    r"comune di|ayuntamiento de)\s+"
    r"([A-Z][\w'’-]+(?:\s+[A-Z][\w'’-]+)?)")
_PLACE_POSTCODE = (
    # Postcode-then-city address shapes ("1234 AB City", EU style).
    re.compile(r"\b\d{4}\s?[A-Z]{2}\s+"
               r"([A-Z][\w'’-]+(?:\s+[A-Z][\w'’-]+){0,2})"),
    # City-then-ZIP shapes ("..., City 12345").
    re.compile(r",\s*([A-Z][\w'’-]+(?:\s+[A-Z][\w'’-]+)?)"
               r"\s+\d{5}(?:-\d{4})?\b"),
)
_PLACE_CONTEXT = re.compile(
    r"\b(?i:in|te|naar|uit|bij|from|near|around)\s+"
    r"([A-Z][\w'’-]+(?:\s+[A-Z][\w'’-]+){0,2})")
# Values that name a setting, never a place an article can be local to.
_NON_PLACE = frozenset(
    "home online remote virtual thuis huis office kantoor".split())
_WEEKDAYS = frozenset(
    "monday tuesday wednesday thursday friday saturday sunday "
    "maandag dinsdag woensdag donderdag vrijdag zaterdag zondag".split())
_AUTHORITY_WORDS = frozenset(
    "gemeente municipality city stadt gemeinde ville comune "
    "ayuntamiento".split())
# Second words that extend a place rather than start a new phrase
# ("City Centraal", "City Science Park"): the bare city is noted too.
_PLACE_SUFFIX = frozenset(
    "centraal central station science park airport noord zuid oost "
    "west north south east harbour harbor beach".split())
# First words that are part of the city name itself ("Den Haag",
# "New York", "San Jose"): never trim the phrase to the first word.
_PLACE_PREFIX = frozenset(
    "den de het new san santa santo fort port mount lake las los "
    "saint st".split())
# Organisation markers: a sender carrying one is an entity signal
# ("From: Gemeente X", "From: Acme Insurance"); a bare sender name is
# a person and never becomes a queryable entity.
_ORG_MARKERS = frozenset(
    "gemeente municipality council ministerie ministry stichting "
    "foundation bank verzekering insurance ziekenhuis hospital "
    "universiteit university hogeschool bv nv inc ltd gmbh sarl "
    "vzw asbl".split())
_FROM_LINE = re.compile(r"^from\s*[:\-]\s*(.+)$", re.I)


def _place_candidate_ok(label):
    words = (label or "").split()
    if not words or len(words) > 3 or len(label) < 3:
        return False
    first = _norm(words[0])
    return (first not in _MONTHS and first not in _WEEKDAYS
            and first not in _STRUCTURAL and first not in _NON_PLACE
            and first not in _AUTHORITY_WORDS
            and _norm(label) not in _NON_PLACE)


def _trim_place(label):
    """City part of an authority/postcode capture.

    "gemeente City Council" / "1234 AB City Country" captured one word
    too many; a two-word label only matches articles carrying both
    words, so trim to the city unless the name itself is two words
    (prefix names, suffix-extended places).
    """
    words = (label or "").split()
    if len(words) > 1 and _norm(words[1]) in _PLACE_SUFFIX:
        return words[0]
    if len(words) > 1 and _norm(words[0]) not in _PLACE_PREFIX:
        return words[0]
    return " ".join(words[:2])


def _place_label(value):
    """City component of a location/address value, or "".

    A calendar location is a venue or full address ("Venue, Street 1,
    1234 AB City"); as one label it matches nothing and carries the
    street/postcode into the signal. The city is the last segment
    that is a short capitalised phrase once postcodes and house
    numbers are removed. A single short segment is taken as-is.
    """
    segments = [s.strip() for s in re.split(r"[,;]", value or "")
                if s.strip()]
    candidates = []
    for segment in segments:
        cleaned = re.sub(r"\b\d{4}\s?[A-Z]{2}\b|"
                         r"\b\d{4,5}(?:-\d{4})?\b", " ", segment)
        cleaned = _clean_label(re.sub(r"\b\d+\w?\b", " ", cleaned))
        words = cleaned.split()
        if not words or len(words) > 3:
            continue
        if _norm(cleaned) in _NON_PLACE or \
                _norm(cleaned) in _STRUCTURAL:
            continue
        if len(segments) == 1 or all(w[0].isupper() for w in words):
            candidates.append(cleaned)
    return candidates[-1] if candidates else ""
_PERSON_INLINE = (
    re.compile(r"\b(?i:waiting for|awaiting(?: a)? reply from|no reply from|"
               r"follow[ -]?up with|nudge|wacht op)\s+"
               r"([A-Z][\w'’-]+(?:\s+[A-Z][\w'’-]+){0,2})"),
    re.compile(r"\b([A-Z][\w'’-]+(?:\s+[A-Z][\w'’-]+){0,2})\s+"
               r"(?:hasn'?t|has not|haven'?t) replied\b"),
)
_NAMED_INTEREST = re.compile(
    r"\b(?i:tracks|follows|interested in|following|volgt)\s+"
    r"([A-Z][\w'’-]+(?:\s+[A-Z][\w'’-]+){0,2}(?:\s+[a-z][\w'’-]+)?)")
_TOPIC_INTEREST = re.compile(
    r"\b(?i:tracks|follows|interested in|following)\s+"
    r"([a-z][\w'’-]+(?:\s+[a-z][\w'’-]+){0,2})")
_SITUATION_INLINE = (
    re.compile(r"\b(?:eligible for|receives|applied for|qualifies for)\s+"
               r"((?:the\s+|a\s+|an\s+)?[\w'’-]+(?:\s+[\w'’-]+){0,4})", re.I),
    re.compile(r"\b(?:works as|working as|studying|student of)\s+"
               r"((?:a\s+|an\s+|the\s+)?[\w'’-]+(?:\s+[\w'’-]+){0,3})", re.I),
)
# Decision/need phrasing: a discussed choice is a seed for options
# discovery, not post material. Without this cue, "choosing dental
# insurance" / "looking for a support group" produced no signal and
# therefore no seed query at all -- the decision could only be handed
# back as a restatement. The label is the topic phrase only; the
# privacy screen in feed_semantics/feed_discovery decides whether it
# may ever leave the host as a query.
_DECISION_INLINE = re.compile(
    r"\b(?:choosing|comparing|deciding on|looking for|searching for|"
    r"need to (?:choose|find|compare|decide)|want to find|"
    r"kiezen|vergelijken|op zoek naar|zoeken naar)\s+"
    r"((?:the\s+|a\s+|an\s+|een\s+|het\s+|de\s+)?"
    r"[\w'’-]+(?:\s+[\w'’-]+){0,3})", re.I)
_DECISION_STOP = frozenset(
    "before for this next near in on at by with and or to from "
    "voor bij in op aan met en of".split())
_VERSION = re.compile(r"\b(?:version|v\.?)\s*(\d+\.\d+(?:\.\d+)?)\b", re.I)


def _sentences(text):
    parts = re.split(r"(?<=[.!?])\s+|\n+", text or "")
    return [" ".join(p.split()) for p in parts if len(p.strip()) >= 12]


def _next_month_day(text, now_ms):
    """Next occurrence (date) of an MM-DD month/day in text, or None.

    Collector records for birthdays carry month/day only, never a birth
    year; proximity is to the next occurrence from now.
    """
    match = re.search(r"\b(\d{2})-(\d{2})\b", text or "")
    if not match:
        return None
    month, day = int(match[1]), int(match[2])
    today = datetime.fromtimestamp(
        (now_ms or 0) / 1000, timezone.utc).date() if now_ms else \
        datetime.now(timezone.utc).date()
    for year in (today.year, today.year + 1):
        try:
            candidate = date(year, month, day)
        except ValueError:
            return None
        if candidate >= today:
            return candidate
    return None


def extract_signals(records, *, now_ms=None):
    """Deterministic owner signals from authorized local evidence only.

    Web records are skipped outright. Extraction is cue-based and
    generic: headings, key-value lines, place/person/deadline/release/
    situation phrasing, and repeated proper-name phrases. Uncertain
    inferences carry low confidence; nothing is invented.
    """
    found = {}

    def add(label, kind, strength, confidence, evidence, sentence="",
            **detail):
        label = _clean_label(label)
        if len(label) < 3 or _norm(label) in _STRUCTURAL:
            return
        if _tokens(label) and _tokens(label) <= _STOP:
            return
        key = (kind, _norm(label))
        signal = found.get(key)
        if signal is None:
            signal = Signal(label, kind, strength, confidence,
                            dict(detail), evidence, sentence[:300])
            found[key] = signal
        else:
            signal.strength = max(signal.strength, strength)
            signal.confidence = max(signal.confidence, confidence)
            for name, value in detail.items():
                signal.detail.setdefault(name, value)
            if sentence and not signal.sentence:
                signal.sentence = sentence[:300]
        return signal

    phrase_counts = {}
    # norm -> [label, record indexes, authority record indexes,
    #          evidence, sentence]; emitted after the loop once
    # corroborated, so one incidental mention is not a home city.
    place_candidates = {}

    def note_place(label, record_index, evidence, sentence,
                   authority=False):
        label = _clean_label(label)
        if not _place_candidate_ok(label):
            return
        if _UNSAFE.search(sentence or ""):
            # Never retain an address/postcode-bearing sentence on a
            # place signal; the derived label is the whole signal.
            sentence = "Location: " + label
        entry = place_candidates.setdefault(
            _norm(label), [label, set(), set(), evidence, sentence])
        entry[1].add(record_index)
        if authority:
            entry[2].add(record_index)
        words = label.split()
        if len(words) > 1 and _norm(words[1]) in _PLACE_SUFFIX:
            note_place(words[0], record_index, evidence, sentence,
                       authority=authority)

    for record_index, record in enumerate(records or ()):
        text, _category, record_id, revision, web, _when = \
            _record_fields(record)
        if web or not text.strip():
            continue
        evidence = (record_id, revision) if record_id else ()
        heading = ""
        for line in text.splitlines()[:200]:
            stripped = line.strip()
            if stripped.startswith("#"):
                heading = _clean_label(stripped.lstrip("#"))
                if heading and _norm(heading) not in _STRUCTURAL:
                    kind = "deadline" if _DEADLINE_CUE.search(heading) \
                        else "entity"
                    due = parse_date(heading)
                    add(heading, kind, 0.75, 0.65, evidence, stripped,
                        **({"due": due.isoformat()} if due else {}))
                continue
            sender = _FROM_LINE.match(stripped.lstrip("-*• "))
            if sender:
                name = _clean_label(re.split(r"[<(@]", sender[1])[0])
                if _tokens(name) & _ORG_MARKERS:
                    add(name, "entity", 0.8, 0.8, evidence, stripped)
            for pattern, kind in _KEY_KINDS:
                match = pattern.match(stripped.lstrip("-*• "))
                if match:
                    value = _clean_label(match[2])
                    detail = {}
                    sentence = stripped
                    if kind == "place":
                        value = _place_label(match[2])
                        if not value:
                            break
                        detail["place"] = value
                        sentence = "Location: " + value
                    if kind == "birthday":
                        due = parse_date(value) or _next_month_day(
                            value, now_ms)
                        if due:
                            detail["due"] = due.isoformat()
                        # A birthday is a deadline-shaped cue: proximity
                        # and the deterministic candidate apply as-is.
                        kind = "deadline"
                        value = _clean_label(re.sub(
                            r"\b\d{4}-\d{2}-\d{2}\b|\b\d{2}-\d{2}\b",
                            "", value)) + " birthday"
                    elif kind == "deadline":
                        due = parse_date(value)
                        if due:
                            detail["due"] = due.isoformat()
                            value = _clean_label(re.sub(
                                r"\s+on$", "", re.sub(
                                    r"\b\d{4}-\d{2}-\d{2}\b", "", value)))
                    elif kind == "person":
                        detail["awaiting_reply"] = True
                    add(value, kind, 0.9, 0.9, evidence, sentence, **detail)
                    break
        for sentence in _sentences(text):
            due = parse_date(sentence)
            amount = _AMOUNT.search(sentence)
            place = _PLACE_INLINE.search(sentence)
            if place:
                add(_trim_place(place[1]), "place", 0.9, 0.9, evidence,
                    sentence, place=_trim_place(place[1]))
            for pattern in _PLACE_POSTCODE:
                for match in pattern.finditer(sentence):
                    city = _trim_place(match[1])
                    if _place_candidate_ok(city):
                        # An address in the owner's own evidence is
                        # strong place evidence; only the city is
                        # kept, never the postcode or street.
                        add(city, "place", 0.9, 0.9, evidence,
                            "Location: " + city, place=city)
            for match in _PLACE_AUTHORITY.finditer(sentence):
                note_place(_trim_place(match[1]), record_index,
                           evidence, sentence, authority=True)
            for match in _PLACE_CONTEXT.finditer(sentence):
                note_place(match[1], record_index, evidence, sentence)
            for pattern in _PERSON_INLINE:
                person = pattern.search(sentence)
                if person and _AWAITING.search(sentence):
                    add(person[1], "person", 0.85, 0.85, evidence, sentence,
                        awaiting_reply=True)
            named = _NAMED_INTEREST.search(sentence)
            if named:
                add(named[1], "entity", 0.85, 0.85, evidence, sentence)
            else:
                topic = _TOPIC_INTEREST.search(sentence)
                if topic:
                    words = [w for w in topic[1].split()
                             if _norm(w) not in _STOP]
                    if words:
                        add(" ".join(words), "interest", 0.8, 0.8,
                            evidence, sentence)
            decision = _DECISION_INLINE.search(sentence)
            if decision:
                words = []
                for word in decision[1].split():
                    if _norm(word) in _DECISION_STOP and words:
                        break
                    words.append(word)
                label = _clean_label(re.sub(
                    r"^(the|a|an|een|het|de)\s+", "",
                    " ".join(words), flags=re.I))
                label = re.sub(r"\s+options?$", "", label, flags=re.I)
                # Two words, or one long compound word (Dutch
                # tandartsverzekering): a bare short noun is too
                # weak to seed discovery.
                if len(label.split()) >= 2 or len(label) >= 8:
                    add(label, "need", 0.85, 0.8, evidence, sentence)
            for pattern in _SITUATION_INLINE:
                situation = pattern.search(sentence)
                if situation:
                    label = _clean_label(re.sub(
                        r"^(the|a|an)\s+", "", situation[1], flags=re.I))
                    if len(label.split()) >= 2:
                        add(label, "situation", 0.8, 0.75, evidence, sentence)
            if due and _DEADLINE_CUE.search(sentence):
                subject = heading
                lead = re.split(r"\b(?:is\s+)?(?:due|expires?|deadline|"
                                r"overdue)\b", sentence, flags=re.I)[0]
                lead = _clean_label(re.sub(
                    r"^(the|a|an|your|my)\s+", "", lead.strip(),
                    flags=re.I))
                if 2 <= len(lead.split()) <= 8:
                    subject = lead
                if subject:
                    add(subject, "deadline", 0.9, 0.85, evidence, sentence,
                        due=due.isoformat(),
                        **({"amount": amount[0].rstrip(".,")}
                           if amount else {}))
            version = _VERSION.search(sentence)
            if version and _RELEASE.search(sentence):
                before = sentence[:version.start()]
                phrases = _CAP_PHRASE.findall(before)
                label = phrases[-1] if phrases else heading
                if label:
                    add(label, "project", 0.85, 0.8, evidence, sentence,
                        version=version[1])
            for phrase in _CAP_PHRASE.findall(sentence):
                phrase = _clean_label(phrase)
                words = phrase.split()
                if not words or _norm(phrase) in _STRUCTURAL:
                    continue
                if _norm(words[0]) in _MONTHS or \
                        _norm(words[0]) in ("monday", "tuesday", "wednesday",
                                            "thursday", "friday",
                                            "saturday", "sunday"):
                    continue
                # Sentence-initial single words are weak evidence.
                if len(words) == 1 and sentence.startswith(phrase):
                    continue
                entry = phrase_counts.setdefault(
                    _norm(phrase), [phrase, 0, evidence, sentence, set()])
                entry[1] += 1
                entry[4].add(record_index)
    person_labels = {norm for kind, norm in found if kind == "person"}
    for norm, (label, seen_in, authority_in, evidence, sentence) in \
            place_candidates.items():
        if norm in person_labels:
            continue
        # Authority phrasing in two records, or locative context in
        # three, is a home-city signal; less is an incidental mention.
        if len(authority_in) >= 2 or len(seen_in) >= 3:
            add(label, "place", 0.85 if authority_in else 0.8,
                0.85 if authority_in else 0.75, evidence, sentence,
                place=label)
    place_labels = {norm for kind, norm in found if kind == "place"}
    for _key, (phrase, count, evidence, sentence, seen_in) in \
            phrase_counts.items():
        if count >= 2 and _key not in place_labels:
            # A proper phrase repeated across records is a real
            # entity, not a heading echo: scale it so it is not
            # crowded out of the cap by one-off headings.
            if len(seen_in) >= 4:
                strength, confidence = 0.8, 0.7
            elif len(seen_in) >= 2:
                strength, confidence = 0.7, 0.6
            else:
                strength, confidence = 0.65, 0.55
            add(phrase, "entity", strength, confidence, evidence,
                sentence)
    ranked = sorted(found.values(),
                    key=lambda s: (-s.effective, _norm(s.label)))
    kept = ranked[:MAX_SIGNALS]
    # The owner's place must survive the cap: without it every local
    # article assesses generic however strong the local evidence is.
    missing = [s for s in ranked if s.kind == "place"
               and id(s) not in {id(k) for k in kept}][:3]
    if missing:
        kept = kept[:MAX_SIGNALS - len(missing)] + missing
    return kept


def profile_from_signals(signals, base=None):
    """Taste profile = feedback taste (base) + extracted signal nodes."""
    nodes = list(base.nodes) if base is not None else []
    seen = {(_norm(n.label), n.kind) for n in nodes}
    for signal in signals or ():
        if (_norm(signal.label), signal.kind) not in seen:
            nodes.append(signal.node())
    return feed_algorithm.TasteProfile(nodes)


def _distinctive(label, broad_tokens):
    return {t for t in _tokens(label)
            if len(t) >= 3 and t not in _STOP and t not in broad_tokens}


def assess(text, signals, *, broad_labels=(), now_ms=None):
    """Match candidate text against owner signals.

    A signal matches when its full label appears, or all its distinctive
    tokens (label tokens minus broad-topic tokens) appear. A broad topic
    word alone therefore never makes an article specific. Returns the
    ranking terms plus matched signals; ``generic`` is True when no
    person-specific signal matched.
    """
    norm_text = " " + _norm(text) + " "
    # Plural folding: "workshop groups" must match a "workshop
    # group" signal (and Dutch -en plurals likewise), or standing
    # seed material assesses generic and dies as stale filler.
    def _stem(token):
        if len(token) > 4 and token.endswith("ies"):
            return token[:-3] + "y"
        if len(token) > 4 and token.endswith("en"):
            return token[:-2]
        if len(token) > 3 and token.endswith("es"):
            return token[:-2]
        if len(token) > 3 and token.endswith("s"):
            return token[:-1]
        return token
    text_tokens = {_stem(t) for t in _tokens(text)}
    broad_tokens = set()
    for label in broad_labels or ():
        broad_tokens |= {_stem(t) for t in _tokens(label)}
    matched = []
    for signal in signals or ():
        if signal.kind == "rejected":
            continue
        distinctive = {_stem(t) for t in
                       _distinctive(signal.label, ())} - broad_tokens
        if not distinctive and signal.kind in (
                "place", "entity", "project", "deadline",
                "interest", "preference"):
            # Broad-label poisoning: a channel named for the
            # owner's own place/entity/interest ("Utrecht local",
            # "Apple news", a channel for a tracked interest)
            # stripped that signal's only token, so every matching
            # article assessed generic and died on the generic cap
            # live (27 generic_cap, 2026-12-20). A signal extracted
            # from this owner's records is personal by construction:
            # the channel existing for their interest is the point,
            # not evidence the article is generic.
            distinctive = {_stem(t) for t in
                           _distinctive(signal.label, ())}
        if not distinctive:
            continue
        present = distinctive & text_tokens
        if (" " + _norm(signal.label) + " ") in norm_text or \
                present == distinctive or \
                (len(present) >= 2 and len(present) * 2 >= len(distinctive)):
            matched.append(signal)
    entity = max((s.effective for s in matched
                  if s.kind not in ("interest", "preference")),
                 default=0.0)
    local = max((s.effective for s in matched if s.kind == "place"),
                default=0.0)
    proximity = 0.0
    for signal in matched:
        due_text = signal.detail.get("due")
        if due_text and now_ms is not None:
            try:
                due = date.fromisoformat(due_text)
            except ValueError:
                continue
            proximity = max(proximity, deadline_proximity(due, now_ms))
    impact = max(entity, proximity)
    interest = max((s.effective for s in matched
                    if s.kind in ("interest", "preference")), default=0.0)
    return dict(
        specificity=max(entity, local, proximity, interest),
        entity_match=min(1.0, entity), local_relevance=min(1.0, local),
        deadline_proximity=proximity, personal_impact=min(1.0, impact),
        interest_match=min(1.0, interest),
        matched=tuple(matched), generic=not matched)


def cap_why(text, limit=WHY_MAX):
    """Cap why-text at a sentence/word boundary, never mid-word."""
    text = " ".join((text or "").split())
    if len(text) <= limit:
        return text
    cut = text[:limit - 1]
    for sep in (". ", "; ", ", ", " "):
        index = cut.rfind(sep)
        if index >= limit // 2:
            return cut[:index + (1 if sep == ". " else 0)].rstrip(" ,;") + \
                ("" if sep == ". " else "…")
    return cut.rstrip() + "…"


def _freshness(age_hours, date_kind="published"):
    # Honest verb: a page dated only by its last modification was
    # "updated", never "published", however fresh the update is.
    verb = "updated" if date_kind == "modified" else "published"
    if age_hours is None:
        return ""
    if age_hours < 1:
        return verb + " within the last hour"
    if age_hours < 24:
        return "%s %d hour%s ago" % (
            verb, int(age_hours), "s" if int(age_hours) != 1 else "")
    days = int(age_hours // 24)
    return "%s %d day%s ago" % (verb, days, "s" if days != 1 else "")


def _choose_signal(matched):
    priority = ("deadline", "person", "place", "situation", "project",
                "entity", "goal", "need", "interest", "preference")
    for kind in priority:
        chosen = next((s for s in matched or () if s.kind == kind), None)
        if chosen is not None:
            return chosen
    return None


def _second_person(text):
    """Best-effort first→second person for a bounded local sentence."""
    replacements = (
        (re.compile(r"\bI am\b", re.I), "you are"),
        (re.compile(r"\bI'm\b", re.I), "you're"),
        (re.compile(r"\bmy\b", re.I), "your"),
        (re.compile(r"\bmine\b", re.I), "yours"),
        (re.compile(r"\bI\b"), "you"),
        # Dutch first -> second person, language preserved.
        (re.compile(r"\bik ben\b", re.I), "je bent"),
        (re.compile(r"\bik heb\b", re.I), "je hebt"),
        (re.compile(r"\bik probeer\b", re.I), "je probeert"),
        (re.compile(r"\bik werk\b", re.I), "je werkt"),
        (re.compile(r"\bik woon\b", re.I), "je woont"),
        (re.compile(r"\bik zoek\b", re.I), "je zoekt"),
        (re.compile(r"\bik wil\b", re.I), "je wilt"),
        (re.compile(r"\bmijn\b", re.I), "jouw"),
        (re.compile(r"\bmij\b", re.I), "jou"),
        (re.compile(r"\bwij\b", re.I), "jullie"),
        (re.compile(r"\bonze\b", re.I), "jullie"),
        (re.compile(r"\bons\b", re.I), "jullie"),
        (re.compile(r"\bik\b", re.I), "je"),
    )
    for pattern, replacement in replacements:
        text = pattern.sub(replacement, text)
    return " ".join(text.split()).strip(" ,;:.")


_FIRST_PERSON = re.compile(
    r"\b(?:I am|I'm|I|my|me|mine|we|our|us|"
    r"ik ben|ik|mijn|mij|wij|ons|onze)\b", re.I)


def _personal_anchor(signal):
    """A short, safe second-person anchor from the signal's source sentence,
    or "" when none is usable (so the matching fallback can name the label).

    Only a first-person sentence is a personal anchor; a third-person or
    key-value record ("Ben tracks X", "Project: Y") is a label, not the
    person's own words, so it stays with the matching explanation.
    """
    sentence = " ".join((signal.sentence or "").split())
    # Sensitive/unsupported source sentences are never quoted as the
    # anchor, even when first-person (audit finding 9).
    if not sentence or len(sentence) > 200 or _UNSAFE.search(sentence) \
            or _SENSITIVE_WHY.search(sentence) \
            or _UNSUPPORTED_WHY.search(sentence) \
            or _GENERIC_WHY.search(sentence):
        return ""
    if not _FIRST_PERSON.search(sentence):
        return ""
    anchor = _second_person(sentence)
    return anchor if 0 < len(anchor) <= 200 else ""


_IMPLICATIONS = {
    "deadline": "worth checking against that deadline",
    "person": "worth picking up that open thread",
    "place": "directly relevant to your area",
    "situation": "changes what applies to you",
    "project": "worth checking against your work",
    "goal": "worth trying for that",
    "need": "may cover that need",
    "entity": "worth a look for you",
    "interest": "new material on something you track",
    "preference": "new material on something you track",
}


def _implication(kind):
    return _IMPLICATIONS.get(kind, "worth a look for you")


def build_why(matched, *, publisher="", topic="", age_hours=None,
              now_ms=None, category="", change="",
              date_kind="published"):
    """Why-text from the actual matching signal(s).

    Preferred: an impact explanation (personal anchor + relevant change +
    practical implication). Falls back to the matching explanation when no
    usable anchor or change is available, so the migration stays safe.
    """
    chosen = _choose_signal(matched)
    change = " ".join((change or "").split())[:160].rstrip(" ,;:")
    why = ""
    if chosen is not None and change:
        anchor = _personal_anchor(chosen)
        if anchor:
            why = cap_why("%s. %s, %s." % (
                anchor, change, _implication(chosen.kind)))
    if not why:
        why = _matching_why(matched, publisher=publisher, topic=topic,
                            age_hours=age_hours, now_ms=now_ms,
                            date_kind=date_kind)
    # Gate in composition: boilerplate, unsupported and
    # sensitive explanations never leave build_why. Repair to a
    # publisher/topic-only explanation naming no personal detail;
    # with neither, return "" so composition rejects the item.
    if classify_why(why) in ("generic", "sensitive", "unsupported"):
        fresh = _freshness(age_hours, date_kind)
        if publisher:
            why = cap_why("New from %s%s." % (
                publisher, ", " + fresh if fresh else ""))
        elif topic:
            why = cap_why("On %s, new in this edition." % topic.lower())
        else:
            return ""
        if classify_why(why) in ("generic", "sensitive", "unsupported"):
            return ""
    return why


def _matching_why(matched, *, publisher="", topic="", age_hours=None,
                  now_ms=None, category="", date_kind="published"):
    """Compatibility matching explanation (named entity → you track it).

    Kept as the fallback during migration; the desired editorial result is
    the impact explanation in build_why.
    """
    fresh = _freshness(age_hours, date_kind)
    source = ""
    if publisher:
        source = " New from %s%s." % (publisher, ", " + fresh if fresh else "")
    chosen = _choose_signal(matched)
    if chosen is None:
        if topic:
            return cap_why(
                "On %s, which you follow%s; no closer match to your "
                "interests, projects, places or deadlines in this "
                "edition.%s"
                % (topic.lower(), ", " + fresh if fresh and not publisher
                   else "", source))
        return cap_why(
            "From your authorized records; no single named project, "
            "person or deadline drives this one.%s" % source)
    label = chosen.label
    detail = chosen.detail
    if chosen.kind == "deadline":
        due_text = detail.get("due", "")
        when = ""
        if due_text and now_ms is not None:
            try:
                days = (date.fromisoformat(due_text) -
                        datetime.fromtimestamp(
                            now_ms / 1000, timezone.utc).date()).days
                when = (" (in %d day%s)" % (days, "s" if days != 1 else "")
                        if days >= 0 else
                        " (%d day%s ago)" % (-days, "s" if days != -1 else ""))
            except ValueError:
                pass
        amount = " for %s" % detail["amount"] if detail.get("amount") else ""
        text = "%s is due %s%s%s in your records, so this update is " \
               "timed to that deadline.%s" % (
                   label, due_text, when, amount, source)
    elif chosen.kind == "person":
        text = "You are still waiting on %s, so this follows up that " \
               "open thread rather than starting a new topic.%s" % (
                   label, source)
    elif chosen.kind == "place":
        text = "This is about %s, the place in your records, not a " \
               "general roundup.%s" % (label, source)
    elif chosen.kind == "situation":
        text = "This touches %s, which your records show applies to " \
               "you, so the change is stated in those terms.%s" % (
                   label, source)
    elif chosen.kind == "project":
        version = " (your records mention version %s)" % detail["version"] \
            if detail.get("version") else ""
        text = "This names %s%s, a project in your records, so it is " \
               "matched to that work rather than the broad topic.%s" % (
                   label, version, source)
    elif chosen.kind in ("interest", "preference"):
        text = "New material on %s, which your records show you " \
               "track; it is fresh external content on that " \
               "interest, not a repeat of your own notes.%s" % (
                   label, source)
    else:
        text = "This names %s, which your records show you track, " \
               "rather than the broad topic alone.%s" % (label, source)
    return cap_why(text)


_WHY_REJECTED = ("generic", "sensitive", "unsupported")


def validate_why(why, matched=(), **kwargs):
    """Composition gate (plan 7.3): keep an eligible why, repair a
    boilerplate/unsupported/sensitive one from the matched signals,
    and return "" when no safe explanation exists (caller rejects)."""
    text = " ".join((why or "").split())
    if text and len(text) <= WHY_MAX \
            and classify_why(text) not in _WHY_REJECTED:
        return text
    if text and classify_why(text) not in _WHY_REJECTED:
        capped = cap_why(text)
        if classify_why(capped) not in _WHY_REJECTED:
            return capped
    return build_why(matched, **kwargs)


def repair_why(why, matched, **kwargs):
    """Keep a specific model why (capped); replace a rejected one."""
    return validate_why(why, matched, **kwargs)


def classify_why(why):
    """Classify an explanation for validation.

    Returns one of:
      - "specific_consequential": specific AND states a consequence.
      - "specific_descriptive": specific but merely descriptive.
      - "generic": boilerplate / no owner-specific content.
      - "unsupported": states a claim it cannot evidence.
      - "sensitive": unnecessarily references sensitive circumstances.
    Only the first two are eligible for ordinary personalized content;
    the first is preferred.
    """
    text = " ".join((why or "").split())
    if not text or _GENERIC_WHY.search(text):
        return "generic"
    if _SENSITIVE_WHY.search(text):
        return "sensitive"
    if _UNSUPPORTED_WHY.search(text):
        return "unsupported"
    if _CONSEQUENCE_WHY.search(text):
        return "specific_consequential"
    return "specific_descriptive"


def local_candidates(records, signals, *, now_ms, limit=4):
    """Deterministic person-specific seed items from local evidence.

    Deadline approaching, awaiting reply, and project release/version
    signals, citing the exact leased record. These are seeds for
    discovery, ranking and specificity audit -- composition must not
    publish them as posts, or the Feed hands the owner their own
    calendar/reminder entries back (feed_semantics). Sentences with
    identifier-like or instruction-like material are skipped.
    """
    items = []
    today = datetime.fromtimestamp(now_ms / 1000, timezone.utc).date()
    for signal in signals or ():
        if len(items) >= limit:
            break
        sentence = " ".join((signal.sentence or "").split())
        screened = re.sub(r"\b\d{4}-\d{2}-\d{2}\b", " ", sentence)
        screened = _AMOUNT.sub(" ", screened)
        if not sentence or _UNSAFE.search(screened) or not signal.evidence:
            continue
        record_id, revision = signal.evidence
        if not record_id:
            continue
        sources = [dict(id=record_id, revision=revision)]
        if signal.kind == "deadline" and signal.detail.get("due"):
            try:
                due = date.fromisoformat(signal.detail["due"])
            except ValueError:
                continue
            days = (due - today).days
            if not -14 <= days <= 45:
                continue
            amount = signal.detail.get("amount", "")
            title = "%s due %s%s" % (
                signal.label, signal.detail["due"],
                " (%s)" % amount if amount else "")
            body = sentence if sentence.endswith((".", "!", "?")) \
                else sentence + "."
            if amount and amount not in body:
                body += " Amount in your records: %s." % amount
            items.append(dict(
                semanticSubject=signal.label,
                semanticUpdate="deadline %s" % signal.detail["due"],
                category="calendar", title=title[:160], bodyMarkdown=body[:800],
                why=build_why((signal,), now_ms=now_ms), sources=sources,
                previews=[], artwork="calendar",
                blocks=[dict(kind="deadline", title=signal.label[:160],
                             subtitle=signal.detail["due"])],
                action=dict(kind="remind", label="Set a reminder",
                            objective="Help me plan for %s due %s."
                            % (signal.label, signal.detail["due"])),
                _specificity=1.0, _entity_match=signal.effective,
                _local_relevance=0.0,
                _deadline_proximity=deadline_proximity(due, now_ms),
                _personal_impact=1.0, _generic_publisher=False,
                _matched=(signal,)))
        elif signal.kind == "person" and signal.detail.get("awaiting_reply"):
            body = sentence if sentence.endswith((".", "!", "?")) \
                else sentence + "."
            items.append(dict(
                semanticSubject=signal.label,
                semanticUpdate="awaiting reply",
                category="messaging",
                title=("Still waiting for %s to reply" % signal.label)[:160],
                bodyMarkdown=body[:800],
                why=build_why((signal,), now_ms=now_ms), sources=sources,
                previews=[], artwork="messages",
                action=dict(kind="draft", label="Draft a nudge",
                            objective="Draft a short follow-up to %s for "
                            "my approval." % signal.label),
                _specificity=signal.effective,
                _entity_match=signal.effective, _local_relevance=0.0,
                _deadline_proximity=0.0, _personal_impact=signal.effective,
                _generic_publisher=False, _matched=(signal,)))
        elif signal.kind == "project" and signal.detail.get("version") and \
                _RELEASE.search(sentence):
            body = sentence if sentence.endswith((".", "!", "?")) \
                else sentence + "."
            items.append(dict(
                semanticSubject=signal.label,
                semanticUpdate="version %s" % signal.detail["version"],
                category="project",
                title=("%s version %s mentioned in your records"
                       % (signal.label, signal.detail["version"]))[:160],
                bodyMarkdown=body[:800],
                why=build_why((signal,), now_ms=now_ms), sources=sources,
                previews=[], artwork="technology",
                action=dict(kind="review", label="Review this",
                            objective="Explain what %s version %s changes "
                            "for my work." % (signal.label,
                                              signal.detail["version"])),
                _specificity=signal.effective,
                _entity_match=signal.effective, _local_relevance=0.0,
                _deadline_proximity=0.0, _personal_impact=signal.effective,
                _generic_publisher=False, _matched=(signal,)))
    items.sort(key=lambda i: -i["_deadline_proximity"])
    return items[:limit]


def classify_post(post, signals, *, broad_labels=(), now_ms=None):
    """Audit classifier: 'specific' or 'generic' for one composed post.

    Specific = a person-specific signal matches title/body/why, or a
    non-publisher post carries a concrete date/amount. Generic = a
    publisher article with no owner match, or content with no concrete
    owner detail at all.
    """
    text = " ".join(str(post.get(k) or "") for k in
                    ("title", "body", "bodyMarkdown", "why"))
    result = assess(text, signals, broad_labels=broad_labels, now_ms=now_ms)
    if result["matched"]:
        return "specific"
    is_publisher = bool(post.get("publisher")) or any(
        isinstance(b, dict) and b.get("kind") == "publisher_article"
        for b in post.get("blocks") or ())
    if not is_publisher and (parse_date(text) or _AMOUNT.search(text)):
        return "specific"
    return "generic"


def evaluate_edition(posts, signals, *, broad_labels=(), now_ms=None):
    """Specificity audit counts for an edition (synthetic or real)."""
    classes = [classify_post(p, signals, broad_labels=broad_labels,
                             now_ms=now_ms) for p in posts or ()]
    specific = classes.count("specific")
    return dict(total=len(classes), specific=specific,
                generic=len(classes) - specific,
                specific_ratio=(specific / len(classes)) if classes else 0.0)


def _stem(token):
    # Crude plural folding so "plugins"/"synths" match a "plugin" tag
    # and vice versa; registry tags and evidence are both folded.
    if len(token) > 4 and token.endswith("ies"):
        return token[:-3] + "y"
    if len(token) > 3 and token.endswith("es"):
        return token[:-2]
    if len(token) > 3 and token.endswith("s"):
        return token[:-1]
    return token


def _stemmed(text):
    return {_stem(t) for t in _distinctive(text, set())}


# Single words too common in any owner's notes to select a source from
# one incidental body mention; they need a signal label/sentence match
# or repeated body mentions. Multi-word tags and distinctive single
# tokens (a product or practice name) select from the body directly.
_COMMON_TAG_TOKENS = frozenset(
    "music apple home audio smart development production news app "
    "apps phone computer software".split())


def select_registry(registry_tags, signals, *, subscribed=(),
                    evidence_texts=()):
    """Signal-driven source selection over a registry kept as data.

    ``registry_tags`` maps a source key to its generic topic/entity tags
    (synonyms included, as registry data). A source is selected when a
    tag matches an owner signal's label, its source sentence or its
    detail, or when the tag itself appears in the authorized evidence
    body — labels alone under-select, because extraction keeps only a
    bounded label per signal while the body carries the entities and
    practices the owner actually wrote about. Body matching is
    thresholded (see _COMMON_TAG_TOKENS) so one incidental common word
    cannot select a channel, and nothing here leaves the host: callers
    fetch only fixed registry endpoints. Explicit subscription is an
    owner signal, never a default. Returns keys in registry order.
    """
    signal_tokens = set()
    signal_labels = set()
    for signal in signals or ():
        if signal.kind in ("person", "deadline", "rejected"):
            continue
        signal_tokens |= _stemmed(signal.label)
        signal_tokens |= _stemmed(getattr(signal, "sentence", ""))
        for value in (signal.detail or {}).values():
            signal_tokens |= _stemmed(str(value))
        signal_labels.add(_norm(signal.label))
    body_counts = {}
    for text in evidence_texts or ():
        for token in re.findall(r"[a-z0-9]+", _norm(text)):
            stem = _stem(token)
            body_counts[stem] = body_counts.get(stem, 0) + 1
    body_text = " " + _norm(" ".join(evidence_texts or ())) + " "
    selected = []
    for key, tags in (registry_tags or {}).items():
        if key in (subscribed or ()):
            selected.append(key)
            continue
        for tag in tags or ():
            tag_tokens = _stemmed(tag)
            if not tag_tokens:
                continue
            if _norm(tag) in signal_labels or tag_tokens <= signal_tokens:
                selected.append(key)
                break
            if len(tag_tokens) >= 2:
                if (" " + _norm(tag) + " ") in body_text or \
                        tag_tokens <= set(body_counts):
                    selected.append(key)
                    break
            else:
                token = next(iter(tag_tokens))
                if body_counts.get(token, 0) >= 2 or \
                        (body_counts.get(token, 0) >= 1
                         and token not in _COMMON_TAG_TOKENS):
                    selected.append(key)
                    break
    return selected


# --- parameterised local weather (mechanism; see docs for wiring) -------
# Fixed reviewed service hosts; the place itself is derived from the
# owner's place signal at runtime and is city-level only. No owner,
# city or coordinate is baked in, and no key or paid API is involved.
_WEATHER_GEOCODE_HOST = "https://geocoding-api.open-meteo.com"
_WEATHER_FORECAST_HOST = "https://api.open-meteo.com"


def _valid_place_label(label):
    label = _clean_label(label)
    # City-level only: no digits (postcode/address), no commas (street,
    # city), bounded length.
    if not label or len(label) > 60 or any(c.isdigit() for c in label) \
            or "," in label or _UNSAFE.search(label):
        return ""
    return label


def weather_geocode_url(place_label):
    place = _valid_place_label(place_label)
    if not place:
        raise ValueError("place label is not city-level")
    return "%s/v1/search?name=%s&count=1&language=en&format=json" % (
        _WEATHER_GEOCODE_HOST, quote(place))


def parse_geocode(payload):
    """(name, latitude, longitude, country) or None; bounds-checked."""
    try:
        result = payload["results"][0]
        name = _valid_place_label(result["name"])
        latitude, longitude = float(result["latitude"]), \
            float(result["longitude"])
        country = _clean_label(result.get("country") or "")
    except (TypeError, KeyError, IndexError, ValueError):
        return None
    if not name or not -90 <= latitude <= 90 or not -180 <= longitude <= 180:
        return None
    return name, latitude, longitude, country


def weather_forecast_url(latitude, longitude):
    if not -90 <= float(latitude) <= 90 or \
            not -180 <= float(longitude) <= 180:
        raise ValueError("coordinates out of bounds")
    return ("%s/v1/forecast?latitude=%.4f&longitude=%.4f"
            "&daily=temperature_2m_max,temperature_2m_min,"
            "precipitation_probability_max&forecast_days=3&timezone=auto"
            % (_WEATHER_FORECAST_HOST, latitude, longitude))


def parse_forecast(payload, place_label, *, now_ms=None):
    """Bounded weather candidate dict for a derived place, or None."""
    place = _valid_place_label(place_label)
    try:
        daily = payload["daily"]
        days = list(zip(daily["time"], daily["temperature_2m_max"],
                        daily["temperature_2m_min"],
                        daily["precipitation_probability_max"]))[:3]
    except (TypeError, KeyError, ValueError):
        return None
    if not place or not days:
        return None
    rows = []
    for day, high, low, rain in days:
        if parse_date(str(day)) is None:
            return None
        rows.append("%s: %s–%s°C, rain chance %s%%" % (day, low, high, rain))
    signal = Signal(place, "place", 0.9, 0.9)
    return dict(
        title="%s weather for the next three days" % place,
        body="; ".join(rows) + ".",
        why=build_why((signal,), publisher="Open-Meteo", age_hours=0,
                      now_ms=now_ms),
        place=place)
