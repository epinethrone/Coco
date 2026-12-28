"""Interest profile: the Feed's primary discovery engine.

A feed is based on the owner's interests, continuously: new articles,
releases, events, guides, deals and local happenings around those
interests are publishable whether or not a seed record changed.
Personal records personalise and localise that discovery; they are not
a gate requiring an external development joined to one specific record
(seed-joins remain one flavour, in feed_semantics). Restating the
owner's own activity is still never a post: an internal topic is not
banned, but the post must carry new external content about it.

Pure and deterministic: no I/O, no model calls, nothing about any
particular owner. Interests derive at runtime from signals extracted
from authorized evidence (specificity.extract_signals), the feedback
taste profile (like/discuss raise an interest, delete suppresses it,
age decays it through TasteNode.effective), and repeated topic phrases
in the evidence body. The same code yields a different profile for a
different owner; no interest, place or topic is hard-coded here.

Privacy shape: extraction never queries anything. Callers planning
external queries must pass every label through the fail-closed screen
(feed_discovery.subject_is_private + minimise_query); person, deadline
and rejected signals never become interests, and need/situation topics
are marked non-queryable here (they seed options discovery through
feed_semantics.seed_queries, with its own screen).
"""
from dataclasses import dataclass
import hashlib
import math
import re
import unicodedata

from .interest_topics import TOPICS

# Signal/node kinds that can ground an interest, with their relative
# weight. Stated interests and named entities/projects are the owner's
# discovery surface; a place is a localising interest of its own; a
# goal/need/situation topic informs ranking and seed discovery but is
# not itself queried as an interest (see module docstring).
_KIND_FACTOR = {
    "interest": 1.0, "preference": 0.95, "entity": 0.9,
    "project": 0.85, "goal": 0.8, "place": 0.75,
    "need": 0.55, "decision": 0.55, "question": 0.5,
    "situation": 0.45,
}
_QUERYABLE_KINDS = frozenset(
    ("interest", "preference", "entity", "project", "goal", "place"))
MAX_INTERESTS = 12
MIN_WEIGHT = 0.18

_STOP = frozenset(
    "the a an and or of to in on for with at by from is are was were be "
    "been this that it its as into about after before over under new "
    "your you our their they them he she his her we i me my het een van "
    "de op te dat die aan met voor bij ik je hij zij wij".split())
# Structural / record-keeping words: repeated in any owner's notes,
# never an interest by themselves.
_GENERIC = frozenset(
    "notes note summary overview update updates status details detail "
    "information general archive history background context contents "
    "index home page pages document documents file files list lists "
    "table section chapter part appendix references links link source "
    "sources records record version versions release released due "
    "deadline payment payments email mail message messages reminder "
    "reminders calendar appointment appointments meeting meetings "
    "reply replies waiting follow check checked send sent today "
    "tomorrow yesterday week month year years time times day days "
    "monday tuesday wednesday thursday friday saturday sunday "
    "january february march april may june july august september "
    "october november december januari februari maart mei juni juli "
    "augustus oktober work working works project projects plan plans "
    "thing things stuff item items name names number numbers "
    "life jan feb mar apr jun jul aug sep sept oct nov dec".split())
# Circumstance words that must never be mined from evidence body into
# an interest label (the query screen is the hard gate; this keeps the
# profile itself clean). Generic vocabulary, EN + NL.
_SENSITIVE = frozenset(
    "bijstand bijstandsuitkering uitkering schulden schuld "
    "huurachterstand inkomen salaris werkloos ontslag ziekte "
    "ziekenhuis huisarts medicatie therapie depressie verslaving "
    "failliet incasso toeslag huurtoeslag zorgtoeslag zorgkosten "
    "bankrekening bsn paspoort wachtwoord lening dakloos zwanger "
    "scheiding asiel salary income debt debts unemployed unemployment "
    "medication diagnosis therapy divorce eviction homeless password "
    "benefits welfare".split())


def _norm(text):
    return " ".join(unicodedata.normalize("NFKC", text or "")
                    .casefold().split())


def _tokens(text):
    return [t for t in re.findall(r"[^\W_]+", _norm(text),
                                  flags=re.UNICODE) if len(t) >= 3]


def _stem(token):
    if len(token) > 4 and token.endswith("ies"):
        return token[:-3] + "y"
    if len(token) > 3 and token.endswith("es"):
        return token[:-2]
    if len(token) > 3 and token.endswith("s"):
        return token[:-1]
    return token


def _stemmed(text):
    return {_stem(t) for t in _tokens(text) if t not in _STOP}


def _similar(a, b):
    """Same interest under two labels: containment or strong overlap."""
    ta, tb = _stemmed(a), _stemmed(b)
    if not ta or not tb:
        return False
    if ta <= tb or tb <= ta:
        return True
    return len(ta & tb) / len(ta | tb) >= 0.6


@dataclass
class Interest:
    label: str
    weight: float = 0.5          # 0..1, recency/feedback already applied
    kinds: tuple = ()            # signal/node kinds that grounded it
    evidence: tuple = ()         # (record_id, revision) pairs, if any
    explicit: bool = False       # stated by the owner / liked / discussed
    mentions: int = 1            # supporting signals/nodes/records
    phrases: tuple = ()          # learned subjects only: public phrases naming it

    @property
    def queryable(self):
        """May plan an external interest query (still privacy-screened)."""
        return bool(_QUERYABLE_KINDS & set(self.kinds)) or not self.kinds

    @property
    def is_place(self):
        return "place" in self.kinds

    def signal(self):
        """specificity.Signal view, so assessment/why treat it uniformly.

        Evidence travels with it: composition cites the personal record
        behind the interest exactly as for any other matched signal.
        Interests with no evidence (feedback-only, body-mined) carry an
        empty evidence tuple and composition's leased-signal filter
        drops them there, as it should.
        """
        from . import specificity
        return specificity.Signal(
            self.label, "interest", min(1.0, self.weight),
            min(1.0, 0.5 + self.weight / 2),
            {"interest_weight": round(self.weight, 3)},
            self.evidence[0] if self.evidence else (), "")


_CUE_PREFIX = frozenset(
    "pay choosing comparing looking waiting reminder check book call "
    "renew cancel submit send reply follow betalen kiezen vergelijken "
    "zoeken wacht herinnering".split())


def _merge(interests, label, weight, kind, evidence=(), explicit=False,
           mentions=1):
    label = " ".join((label or "").split()).strip(" ,;:.")
    # A cue-verb heading ("Pay Acme instalment") names an obligation,
    # not an interest; the entity after the verb is the interest.
    words = label.split()
    while len(words) > 1 and words[0].casefold() in _CUE_PREFIX:
        words = words[1:]
    label = " ".join(words)
    if len(label) < 3 or _norm(label) in _GENERIC:
        return
    if _stemmed(label) and _stemmed(label) <= {_stem(t) for t in _GENERIC}:
        return
    for interest in interests:
        if _similar(interest.label, label):
            # Independent support compounds, bounded: two weak mentions
            # of one interest outweigh one, never exceed a stated one.
            interest.weight = 1.0 - (1.0 - interest.weight) * \
                (1.0 - min(0.95, weight))
            if kind and kind not in interest.kinds:
                interest.kinds = interest.kinds + (kind,)
            for pair in evidence or ():
                if pair and pair not in interest.evidence:
                    interest.evidence = interest.evidence + (tuple(pair),)
            interest.explicit = interest.explicit or explicit
            interest.mentions += mentions
            # Keep the more specific (longer) label for matching/why,
            # unless the existing one is the stated form.
            if len(label) > len(interest.label) and not interest.explicit:
                interest.label = label
            return
    interests.append(Interest(
        label, min(0.98, weight), (kind,) if kind else (),
        tuple(tuple(p) for p in evidence or () if p), explicit, mentions))


def _body_phrases(evidence_texts):
    """Repeated topic phrases from the evidence body, weakest support.

    A practice the owner writes about across records (their instrument,
    craft, animals, neighbourhood life) is an interest even when no
    cue phrase ("tracks X") ever named it. Only phrases repeated
    across records or repeatedly within them count, structural and
    sensitive vocabulary never does, and the weight stays below any
    stated signal so body mining fills the profile, never leads it.
    """
    per_record = []
    counts = {}
    for text in evidence_texts or ():
        words = [t for t in _tokens(text)
                 if t not in _STOP and t not in _GENERIC
                 and t not in _SENSITIVE and not t.isdigit()]
        seen = set()
        phrases = list(words) + [" ".join(words[i:i + 2])
                                 for i in range(len(words) - 1)]
        for phrase in phrases:
            counts[phrase] = counts.get(phrase, 0) + 1
            seen.add(phrase)
        per_record.append(seen)
    scored = []
    for phrase, total in counts.items():
        records = sum(1 for seen in per_record if phrase in seen)
        if records >= 2 or total >= 4:
            # Two-word phrases are more specific than their parts.
            scored.append((records, total, len(phrase.split()), phrase))
    scored.sort(key=lambda row: (-row[0], -row[1], -row[2], row[3]))
    out, used = [], set()
    for records, total, _words, phrase in scored:
        tokens = _stemmed(phrase)
        if tokens & used and len(phrase.split()) == 1:
            continue    # a kept phrase already covers this word
        used |= tokens
        weight = min(0.45, 0.22 + 0.06 * records + 0.02 * total)
        out.append((phrase, weight, records))
        if len(out) >= 8:
            break
    return out


# Device/sensor vocabulary: a named sensor is evidence about the
# home, not an interest discovery should query or assess against.
_DEVICE_WORDS = frozenset(
    "sensor temperature humidity motion battery brightness voltage "
    "thermostat doorbell camera lock switch plug".split())


_ROOM_WORDS = frozenset(
    "entrance staircase bedroom bathroom kitchen hallway corridor "
    "living dining office garage attic basement porch balcony "
    "terrace garden shed".split())


def _room_label(label):
    tokens = {_stem(t) for t in _tokens(label)}
    return bool(tokens & _ROOM_WORDS)


def _interest_label_ok(label):
    """Entity/project label that can plausibly be an interest.

    Long labels are headings/subjects, digit-bearing labels are
    amounts/dates/order subjects, and device names are home
    inventory. Stated interests/preferences/places bypass this:
    the owner naming it makes it an interest whatever its shape.
    """
    words = (label or "").split()
    if not words or len(words) > 4:
        return False
    if any(any(ch.isdigit() for ch in word) for word in words):
        return False
    tokens = {_stem(t) for t in _tokens(label)}
    if tokens & _DEVICE_WORDS:
        return False
    if label.rstrip().endswith(("...", "…", "!", "?")):
        return False
    return True


def extract_interests(signals=(), profile=None, evidence_texts=(),
                      limit=MAX_INTERESTS):
    """Weighted interest profile from signals + feedback + evidence body.

    ``signals`` are specificity.Signal rows from authorized local
    evidence; ``profile`` is the feedback TasteProfile (its nodes carry
    recency decay and like/discuss/delete learning in ``effective``);
    ``evidence_texts`` are the same authorized local texts, body-mined
    for repeated topic phrases. Rejected feedback suppresses the
    interest it names and its near neighbours. Returns interests
    strongest first, bounded; an owner with no evidence gets [] and
    discovery stays honestly local-only.
    """
    interests = []
    rejected = []
    for node in getattr(profile, "nodes", ()) or ():
        if node.kind == "rejected":
            rejected.append(node.label)
    for signal in signals or ():
        factor = _KIND_FACTOR.get(signal.kind)
        if factor is None:
            continue    # person/deadline/rejected: never an interest
        if signal.kind == "place" and _room_label(signal.label):
            continue    # a room/entrance is not a locality interest
        if signal.kind in ("entity", "project") and \
                not _interest_label_ok(signal.label):
            # Headings, mail subjects and home-device names extract
            # as high-strength entities and filled the whole
            # interest list live (sensor names, dispatch subjects),
            # crowding out the owner's actual interests and place.
            continue
        if (getattr(signal, "detail", None) or {}).get("seed_label"):
            continue    # deadline/situation-derived entity: a seed
                        # surface for join discovery, not an interest
        evidence = (signal.evidence,) if getattr(signal, "evidence", ()) \
            else ()
        _merge(interests, signal.label, signal.effective * factor,
               signal.kind, evidence)
    for node in getattr(profile, "nodes", ()) or ():
        factor = _KIND_FACTOR.get(node.kind)
        if factor is None or node.effective <= 0.03:
            continue
        _merge(interests, node.label, node.effective * factor, node.kind,
               explicit=bool(getattr(node, "explicit", False)))
    for phrase, weight, records in _body_phrases(evidence_texts):
        _merge(interests, phrase, weight, "interest", mentions=records)
    kept = [i for i in interests
            if i.weight >= MIN_WEIGHT
            and not any(_similar(i.label, label) for label in rejected)]
    kept.sort(key=lambda i: (-i.weight, _norm(i.label)))
    return kept[:limit]


def place_label(interests=(), signals=()):
    """The owner's place interest label, for localising queries, or ''."""
    for interest in interests or ():
        if interest.is_place:
            return interest.label
    for signal in signals or ():
        if signal.kind == "place":
            return signal.label
    return ""


# Narrow, owner-independent equivalences, not broad category membership.
# Longest phrases win: bare "music" cannot match "modular synthesis".
_TOPIC_ALIASES = (
    ("community gardening", "community garden", "allotment", "volkstuin"),
    ("modular synthesis", "modular synthesizer", "modular synth", "eurorack"),
    ("paper animation", "paper cutout animation", "cutout stop motion"),
    ("public transport", "public transit", "openbaar vervoer"),
    ("dental insurance", "tandartsverzekering", "tandartsdekking"),
    ("health insurance", "zorgverzekering"),
    ("electric bike", "e-bike", "elektrische fiets"),
    ("timber framing", "post and beam", "houtskeletbouw"),
)
_PUBLIC_TOPICS = frozenset(
    "cycling|health insurance|workshop group|workshop groups|swift|swiftui|"
    "xcode|ios|macos|home assistant|smart home|home automation|music production|"
    "ableton|logic pro|synthesizer|drum machines|solar panels|open source|"
    "software development|artificial intelligence|ai subscription|weather forecast|"
    "electric bike battery|solar panel subsidies|public transport timetable|"
    "cycling events|outdoor photography|plant care|urban gardening|wildlife gardening|"
    "watercolour painting|creative writing|digital illustration|running shoes"
    .split("|"))


def is_public_topic(label):
    """An inferred label is sendable only as a whole reviewed public phrase."""
    label = _norm(label)
    return (label in _PUBLIC_TOPICS or label in TOPICS
            or any(label in group for group in _TOPIC_ALIASES))


def _topic_stem(token):
    if len(token) > 4 and token.endswith(("tuinen", "fietsen")):
        return token[:-2]
    if len(token) > 4 and token.endswith(("ches", "shes", "xes", "sses", "zzes")):
        return token[:-2]
    if len(token) > 4 and token.endswith("ies"):
        return token[:-3] + "y"
    if len(token) > 3 and token.endswith("s") and not token.endswith(("ss", "us", "is")):
        return token[:-1]
    return token


def _words(text):
    return [_topic_stem(t) for t in re.findall(r"[^\W_]+", _norm(text))]


_ALIASED_PHRASES = sorted(
    ((tuple(_words(alias)), f"#topic{idx}")
     for idx, aliases in enumerate(_TOPIC_ALIASES) for alias in aliases),
    key=lambda row: -len(row[0]),
)


def _topic_tokens(text):
    tokens = _words(text)
    result = []
    pos = 0
    while pos < len(tokens):
        for phrase, concept in _ALIASED_PHRASES:
            if tuple(tokens[pos:pos + len(phrase)]) == phrase:
                result.append(concept)
                pos += len(phrase)
                break
        else:
            token = tokens[pos]
            if token not in _STOP and token not in _GENERIC and not token.isdigit():
                result.append(token)
            pos += 1
    return result


def topical_match(text, label):
    """Match a phrase, its inflections or narrow paraphrases in the actual text.

    Distinctive terms must occur close together, not as disjoint words
    scattered across an unrelated result snippet.
    """
    wanted = set(_topic_tokens(label))
    if not wanted:
        return False
    tokens = _topic_tokens(text)
    span = len(wanted) + 4
    return any(wanted.issubset(tokens[i:i + span]) for i in range(len(tokens)))


def names_subject(text, interest):
    """A learned subject needs one of its phrases whole: "open source" must
    never shrink to "open" and match a shop that is open."""
    return any(re.search(r"\b%s(?:s|es)?\b" % re.escape(_norm(name)), _norm(text))
               for name in (interest.label, *interest.phrases))


def match_interest(text, interests):
    """(weight, interest|None): strongest topical, not geographic, match."""
    places = {_norm(i.label) for i in interests or () if i.is_place}
    best, chosen = 0.0, None
    for interest in interests or ():
        if (not interest.is_place and _norm(interest.label) not in places
                and interest.weight > best
                and (names_subject(text, interest) if interest.phrases
                     else topical_match(text, interest.label))):
            best, chosen = interest.weight, interest
    return best, chosen


def select_registry_by_interest(registry_tags, interests, *,
                                subscribed=()):
    """Registry keys ranked by interest match (publisher channels).

    A channel is selected when an interest matches one of its generic
    tags (either direction: the interest names the tag, or the tag is
    the broader family the interest sits in); its rank is the strongest
    matching interest's weight. Explicit subscription is itself an
    owner signal and ranks first. Nothing is selected by default: an
    owner whose interests match no tag gets only their subscription.
    """
    scored = []
    for order, (key, tags) in enumerate((registry_tags or {}).items()):
        if key in (subscribed or ()):
            scored.append((2.0, order, key))
            continue
        best = 0.0
        for interest in interests or ():
            for tag in tags or ():
                if any(_similar(name, tag)
                       for name in (interest.label, *interest.phrases)):
                    best = max(best, interest.weight)
        if best >= MIN_WEIGHT:
            scored.append((best, order, key))
    scored.sort(key=lambda row: (-row[0], row[1]))
    return [key for _score, _order, key in scored]


TURN_MS = 3600000


def take_turns(interests, now):
    """A weighted draw, fixed within the hour: strong interests come first
    most often, and weak ones still get their turn."""
    def key(interest):
        seed = hashlib.sha256(b"%d %s" % (now // TURN_MS, interest.label.encode())).digest()
        draw = (int.from_bytes(seed[:8], "big") + 1) / (2 ** 64 + 1)
        return math.log(draw) / max(interest.weight, 0.01)
    return sorted(interests, key=key, reverse=True)


def spread(rows, label_of):
    """Strongest first, but one per subject before any subject's second."""
    seen, ranked = {}, []
    for row in rows:
        label = label_of(row)
        seen[label] = seen.get(label, 0) + 1
        ranked.append((seen[label], row))
    return [row for _turn, row in sorted(ranked, key=lambda pair: pair[0])]


def label_matches(a, b):
    """True when two labels name the same interest/topic family."""
    return _similar(a, b)
