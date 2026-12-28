"""Feed ranking algorithm: taste profile, value scoring, MMR re-ranking.

Pure and deterministic: no I/O, no model calls, no external access. The
host worker supplies authorized evidence/candidates and persists results;
this module decides what is worth composing and in which order.

Adapted from large-scale feed ranking (inventory -> signals -> predictions
-> value score -> diversity re-rank) to a single-user authored feed:
the objective is usefulness and trust (act / discuss / like), with
delete-risk and repeat-rate as guardrails, never engagement maximisation.
Reading/dwell is not taste evidence; like, discuss and delete are.
"""
from dataclasses import dataclass, field
import hashlib
import math
import re
import unicodedata
from typing import Optional

NODE_KINDS = ("interest", "project", "goal", "preference", "deadline",
              "question", "decision", "need", "rejected",
              # Owner-scoped signal kinds, extracted generically from
              # authorized evidence at runtime (see specificity.py).
              # A named person/place/entity or a life situation is a
              # stronger, more specific signal than a broad topic.
              "person", "place", "entity", "situation")
_HALF_LIFE_DAYS = {"interest": 45.0, "preference": 60.0, "project": 10.0,
                   "goal": 30.0, "deadline": 7.0, "question": 10.0,
                   "decision": 10.0, "need": 21.0, "rejected": 90.0,
                   "person": 30.0, "place": 90.0, "entity": 45.0,
                   "situation": 30.0}
# Node kinds whose match makes a candidate person-specific rather than
# generic topic content that could be shown to anyone. Interest and
# preference are specific by definition: the Feed is based on the
# owner's interests, so new material around a tracked interest is
# theirs, not filler -- place/entity/deadline matches strengthen it,
# they are not a gate it must also pass.
SPECIFIC_KINDS = frozenset(("project", "goal", "deadline", "need",
                            "person", "place", "entity", "situation",
                            "interest", "preference"))
MAX_GENERIC_PUBLISHER = 1   # per edition, however fresh the articles are
MAX_PER_PUBLISHER = 2       # per edition, specific articles included

# Explicit value-model weights (product decision, tunable, tested).
WEIGHTS = {
    "relevance": 3.0, "newness": 2.0, "actionability": 2.0, "urgency": 1.5,
    "informative": 1.0, "source_quality": 0.8, "serendipity": 0.5,
    # Specificity terms: a post naming this person's project, place,
    # deadline, people or situation outranks a fresh generic article.
    "specificity": 2.5, "entity_match": 2.0, "local_relevance": 1.5,
    "interest_match": 0.8,
    "deadline_proximity": 2.0, "personal_impact": 2.0,
    "repeat": -2.5, "rejected": -2.0, "staleness": -1.5,
    "effort_mismatch": -1.0, "delete_risk": -2.0, "irrelevance": -2.0,
    "generic": -2.5,
}
MMR_LAMBDA = 0.7
EXPLORATION_SHARE = 0.10


def _norm(text):
    return " ".join(unicodedata.normalize("NFKC", text or "").casefold().split())


def _tokens(text):
    return set(re.findall(r"[a-z0-9]+", _norm(text)))


def similarity(a, b):
    """Lexical Jaccard similarity in [0, 1]; deterministic, no embeddings."""
    ta, tb = _tokens(a), _tokens(b)
    if not ta or not tb:
        return 0.0
    return len(ta & tb) / len(ta | tb)


def fingerprint(subject, update):
    return hashlib.sha256((_norm(subject) + "\x00" + _norm(update)).encode()).hexdigest()[:40]


@dataclass
class TasteNode:
    label: str
    kind: str = "interest"
    strength: float = 0.5          # 0..1
    confidence: float = 0.5        # uncertain inferences stay low
    explicit: bool = False         # stated in the brief / by the person
    age_days: float = 0.0          # days since last reinforced
    boost: float = 0.0             # discuss reinforcement, decays with age

    def __post_init__(self):
        if self.kind not in NODE_KINDS:
            raise ValueError("unknown taste node kind")
        self.strength = min(1.0, max(0.0, self.strength))
        self.confidence = min(1.0, max(0.0, self.confidence))

    @property
    def effective(self):
        """Decayed strength; explicit statements decay far more slowly."""
        half = _HALF_LIFE_DAYS[self.kind] * (4.0 if self.explicit else 1.0)
        bonus = (1.15 if self.explicit else 1.0) + self.boost
        return self.strength * self.confidence * bonus * \
            math.pow(0.5, self.age_days / half)


@dataclass
class TasteProfile:
    nodes: list = field(default_factory=list)

    def match(self, topics):
        """Best effective strength among nodes matching candidate topics."""
        best = 0.0
        for node in self.nodes:
            if node.kind == "rejected":
                continue
            for topic in topics:
                if similarity(node.label, topic) >= 0.34 or _norm(node.label) in _norm(topic) \
                        or _norm(topic) in _norm(node.label):
                    best = max(best, node.effective)
        return best

    def matched_nodes(self, text, *, kinds=None):
        """Nodes whose label (or its distinctive tokens) appear in text.

        Distinctive-token matching: every label token of length >= 3 must
        be present, so a broad topic word alone does not count as a match
        for a longer, more specific label.
        """
        tokens = _tokens(text)
        found = []
        for node in self.nodes:
            if node.kind == "rejected":
                continue
            if kinds is not None and node.kind not in kinds:
                continue
            label_tokens = {t for t in _tokens(node.label) if len(t) >= 3}
            if label_tokens and label_tokens <= tokens:
                found.append(node)
        return found

    def match_kinds(self, topics, kinds):
        """Best effective strength among nodes of `kinds` matching topics."""
        best = 0.0
        for node in self.nodes:
            if node.kind not in kinds:
                continue
            for topic in topics:
                if similarity(node.label, topic) >= 0.34 or \
                        _norm(node.label) in _norm(topic) or \
                        _norm(topic) in _norm(node.label):
                    best = max(best, node.effective)
        return best

    def specific_match(self, text):
        """Best effective strength among person-specific nodes in text."""
        return max((n.effective for n in
                    self.matched_nodes(text, kinds=SPECIFIC_KINDS)),
                   default=0.0)

    def rejected_match(self, topics):
        best = 0.0
        for node in self.nodes:
            if node.kind != "rejected":
                continue
            for topic in topics:
                if similarity(node.label, topic) >= 0.34 or _norm(node.label) in _norm(topic):
                    best = max(best, node.effective)
        return best

    def rejected_key(self, subject, category="other"):
        """Task 10.4: rejection matched on a stable suppression key, so a
        dismissed post cannot return through a minor headline change."""
        key = suppression_key(subject, category)
        for node in self.nodes:
            if node.kind == "rejected" and node.label == key:
                return node.effective
        return 0.0

    # -- learning loop: fast, visible, next-edition effect -----------------
    def _find(self, label):
        for node in self.nodes:
            if _norm(node.label) == _norm(label):
                return node
        return None

    def like(self, topics):
        """Like = show more like this."""
        for topic in topics:
            node = self._find(topic)
            if node is None:
                self.nodes.append(TasteNode(topic, strength=0.65, confidence=0.8))
            elif node.kind == "rejected":
                node.kind, node.strength, node.age_days = "interest", 0.5, 0.0
            else:
                node.strength = min(1.0, node.strength + 0.25)
                node.confidence = min(1.0, node.confidence + 0.2)
                node.age_days = 0.0

    def discuss(self, topics):
        """Discuss is the strongest signal (stated engagement)."""
        self.like(topics)
        for topic in topics:
            node = self._find(topic)
            if node is not None:
                node.strength = min(1.0, node.strength + 0.15)
                node.explicit = True
                node.boost = min(0.3, node.boost + 0.15)

    def weak_engage(self, topics):
        """Task 10.2: opening the discussion composer is a weak engagement
        signal, never the strongest durable preference. A substantive
        follow-up is the strong signal (see discuss())."""
        for topic in topics:
            node = self._find(topic)
            if node is None:
                self.nodes.append(TasteNode(topic, strength=0.35,
                                            confidence=0.4))
            elif node.kind == "rejected":
                node.kind, node.strength, node.age_days = "interest", 0.35, 0.0
            else:
                node.strength = min(1.0, node.strength + 0.05)
                node.age_days = 0.0

    def delete(self, topics):
        """Delete = show less: suppress the node and near neighbours."""
        for topic in topics:
            node = self._find(topic)
            if node is None:
                self.nodes.append(TasteNode(topic, kind="rejected",
                                            strength=0.85, confidence=0.9))
            else:
                node.kind, node.strength, node.confidence, node.age_days = \
                    "rejected", 0.85, 0.9, 0.0
        for node in self.nodes:
            if node.kind != "rejected" and any(
                    similarity(node.label, t) >= 0.5 for t in topics):
                node.strength *= 0.4


@dataclass
class Candidate:
    subject: str
    update: str
    category: str = "other"
    topics: tuple = ()
    source_ids: tuple = ()          # provenance; empty = unsourced
    external: bool = False          # claims about the outside world
    publisher: str = ""
    age_hours: float = 0.0          # freshness of the underlying fact
    freshness_window_hours: float = 24 * 7
    actionability: float = 0.0      # 0..1, a real next step exists
    urgency: float = 0.0            # deadline proximity 0..1
    informative: float = 0.5        # model-rated
    source_quality: float = 0.5
    serendipity: float = 0.0        # exploration candidate
    effort_mismatch: float = 0.0
    # Specificity assessment (0..1 each), set by the caller from owner
    # signals when known; score() also derives entity/local terms from
    # the profile so existing callers benefit without new wiring.
    specificity: float = 0.0
    entity_match: float = 0.0
    local_relevance: float = 0.0
    deadline_proximity: float = 0.0
    personal_impact: float = 0.0
    generic_publisher: bool = False  # publisher article, no owner match
    interest_match: float = 0.0      # tracked-interest match 0..1
    interest_label: str = ""         # interest it serves (edition mix)
    matched_labels: tuple = ()       # signal labels that matched (why)
    matched_kinds: tuple = ()        # signal kinds that matched (utility)

    # Personal-utility features, each 0..1, all deterministically
    # derived by utility_features() from the signals above. Absent evidence
    # stays 0 (or the documented neutral) rather than being invented.
    intent_match: float = 0.0           # directly satisfies an expressed need
    goal_alignment: float = 0.0         # advances a current goal
    problem_resolution: float = 0.0     # could solve an existing problem
    decision_relevance: float = 0.0     # changes a pending decision
    personal_consequence: float = 0.0   # material practical effect
    constraint_fit: float = 0.0         # compatible with known requirements
    relationship_confidence: float = 0.0  # reliability of the connection
    timing_fit: float = 0.0             # useful now
    material_novelty: float = 0.0       # the actual facts have changed
    resolution_probability: float = 0.5  # evidence the need is already handled
    sensitivity_cost: float = 0.2       # risk of unnecessary disclosure
    attention_cost: float = 0.0         # expected effort vs expected value

    # Evidence, supplied by the caller when known. None
    # means unknown and is treated as neutral, never as poor or resolved;
    # only explicit evidence triggers a hard rejection.
    need_resolved: Optional[bool] = None        # True/False/None(unknown)
    constraint_fit_evidence: Optional[float] = None  # 0..1 measured fit, or None
    evidence_withdrawn: bool = False    # supporting evidence retracted
    explanation_supported: Optional[bool] = None  # False = unsupported why
    already_acted: bool = False         # owner already acted on it
    expired: bool = False               # opportunity/deadline has passed
    owner_relevant: Optional[bool] = None       # False = another owner's item
    sensitivity_cost_evidence: Optional[float] = None  # measured 0..1, or None

    @property
    def key(self):
        return fingerprint(self.subject, self.update)


def editorial_reject(candidate, *, title="", body=""):
    """Hard integrity filter. Returns a reason string or None."""
    if candidate.external and not candidate.source_ids:
        return "unsourced_external_claim"
    text = title + "\n" + body
    if re.search(r"(?:^|\s)/(?:Users|home|private|var|tmp)/|session[_ -]?id|"
                 r"\bcommit [0-9a-f]{7,}\b|appeared in \d+ of your|"
                 r"suggested question\s*:", text, re.IGNORECASE):
        return "technical_or_digest_copy"
    if re.search(r"you won'?t believe|shocking|mind[- ]blowing|click here",
                 text, re.IGNORECASE):
        return "clickbait"
    if title and len(title.split()) < 2:
        return "bare_topic_headline"
    return None


def is_generic_publisher(candidate, profile=None):
    """True for a publisher article matching nothing the owner tracks.

    An interest match is specific: the article is new material around
    something this owner follows, which is what a feed is. Place,
    entity, project, deadline, goal, need and situation matches are
    specific too. Only an article matching none of those -- content
    that could be shown to anyone -- is generic, heavily demoted and
    capped at MAX_GENERIC_PUBLISHER per edition in rerank().
    """
    if not candidate.publisher:
        return False
    if max(candidate.specificity, candidate.entity_match,
           candidate.local_relevance, candidate.deadline_proximity,
           candidate.personal_impact,
           getattr(candidate, "interest_match", 0.0)) > 0:
        return False
    if candidate.generic_publisher:
        # Caller assessment stands unless the profile itself shows an
        # interest/specific match the caller could not see (feedback
        # taste is not in the evidence signals composition assessed).
        if profile is not None:
            text = candidate.subject + " " + candidate.update
            if profile.specific_match(text) > 0 or profile.match_kinds(
                    candidate.topics or (), SPECIFIC_KINDS) > 0:
                return False
        return True
    if profile is not None:
        text = candidate.subject + " " + candidate.update
        if profile.specific_match(text) > 0:
            return False
        # Caller-assigned topics naming a specific node also count: the
        # topic label itself is the entity/project/deadline, not a broad
        # channel name.
        if profile.match_kinds(candidate.topics or (), SPECIFIC_KINDS) > 0:
            return False
    return True


def score(candidate, profile, *, past_posts=()):
    """Value score V with predicted delete-risk as the negative term."""
    relevance = profile.match(candidate.topics or (candidate.subject,))
    rejected = max(profile.rejected_match(candidate.topics or (candidate.subject,)),
                   profile.rejected_key(candidate.subject, candidate.category))
    newness = max(0.0, 1.0 - candidate.age_hours / max(candidate.freshness_window_hours, 1.0))
    staleness = 1.0 - newness
    repeat = 0.0
    for past in past_posts:
        repeat = max(repeat, similarity(
            candidate.subject + " " + candidate.update, past))
    # Specificity derivation from the profile itself: named projects,
    # people, places, entities, deadlines and situations in the text.
    text = candidate.subject + " " + candidate.update
    matched = profile.matched_nodes(text, kinds=SPECIFIC_KINDS)
    derived_entity = max((n.effective for n in matched
                          if n.kind not in ("interest", "preference")),
                         default=0.0)
    derived_local = max((n.effective for n in matched
                         if n.kind == "place"), default=0.0)
    derived_deadline = max((n.effective for n in matched
                            if n.kind == "deadline"), default=0.0)
    derived_entity = max(derived_entity, profile.match_kinds(
        candidate.topics or (),
        SPECIFIC_KINDS - {"interest", "preference"}))
    derived_interest = max(
        (n.effective for n in matched
         if n.kind in ("interest", "preference")), default=0.0)
    derived_interest = max(derived_interest, profile.match_kinds(
        candidate.topics or (), ("interest", "preference")))
    interest_match = max(getattr(candidate, "interest_match", 0.0),
                         min(1.0, derived_interest))
    entity_match = max(candidate.entity_match, min(1.0, derived_entity))
    local_relevance = max(candidate.local_relevance, min(1.0, derived_local))
    deadline_proximity = max(candidate.deadline_proximity,
                             min(1.0, derived_deadline) * candidate.urgency)
    personal_impact = max(candidate.personal_impact, entity_match,
                          deadline_proximity)
    specificity = max(candidate.specificity, entity_match,
                      local_relevance, deadline_proximity)
    generic = 1.0 if is_generic_publisher(candidate, profile) else 0.0
    # Predicted engagement proxies for one user: relevance drives
    # like/discuss/act; rejected similarity and repeats drive delete.
    delete_risk = min(1.0, rejected + 0.6 * repeat)
    signals = {
        "relevance": relevance, "newness": newness,
        "actionability": candidate.actionability, "urgency": candidate.urgency,
        "informative": candidate.informative,
        "source_quality": candidate.source_quality,
        "serendipity": candidate.serendipity, "repeat": repeat,
        "rejected": rejected, "staleness": staleness,
        "effort_mismatch": candidate.effort_mismatch,
        "delete_risk": delete_risk,
        "specificity": specificity, "entity_match": entity_match,
        "interest_match": interest_match,
        "local_relevance": local_relevance,
        "deadline_proximity": deadline_proximity,
        "personal_impact": personal_impact, "generic": generic,
        # An urgent, actionable post about someone else's interests is
        # still not this person's post (exploration excepted). A specific
        # match counts as relevance here even when no broad topic matches.
        "irrelevance": (1.0 - max(relevance, specificity))
        * (1.0 - candidate.serendipity),
    }
    value = sum(WEIGHTS[k] * v for k, v in signals.items())
    return value, signals


def _same_story(candidate, past_text):
    """True only for genuinely the same story as a published post.

    Whole-text Jaccard at 0.85 killed fresh interest material that
    merely shared a topic's vocabulary with a published post (the
    pool then survived only as generic). The same story re-fetched
    carries its headline verbatim inside the published title+body,
    or near-identical whole text; a different development on the
    same interest does neither and must survive to ranking, where
    the material-state guard still stops a true re-tell.
    """
    if similarity(candidate.subject + " " + candidate.update,
                  past_text) >= 0.92:
        return True
    head = _tokens(candidate.subject)
    return len(head) >= 4 and head <= _tokens(past_text)


def rerank(candidates, profile, *, edition_size=6, past_posts=(),
           pool_pick=False):
    """Greedy MMR with per-topic/publisher/kind caps and exploration slot.

    Returns (picked, rejected) where rejected is [(candidate, reason)].
    Hard-filtered and near-duplicate candidates never publish.

    ``pool_pick`` is discovery's ingestion pick, not an edition:
    caps are edition rules, and applying them at discovery (kind
    cap 2 on a 4-candidate pool) killed interest articles as
    below_cut_or_capped before they were ever ingested, so the
    next run re-fetched and re-killed the same pool. Pool pick
    keeps editorial/near-duplicate hard filters and MMR order up
    to the caller's candidate budget; composition reranks with
    caps and decides the edition.
    """
    if pool_pick:
        if not 1 <= edition_size <= 32:
            raise ValueError("pool pick size must be 1..32")
    elif not 1 <= edition_size <= 8:
        raise ValueError("edition size must be 1..8")
    pool, rejected = [], []
    seen_keys = set()
    for cand in candidates:
        reason = editorial_reject(cand)
        if reason:
            rejected.append((cand, reason))
            continue
        if cand.key in seen_keys or any(
                _same_story(cand, p) for p in past_posts):
            rejected.append((cand, "near_duplicate"))
            continue
        seen_keys.add(cand.key)
        value, _signals = score(cand, profile, past_posts=past_posts)
        pool.append((value, cand))
    pool.sort(key=lambda item: -item[0])

    picked, picked_values = [], []
    topic_counts, publisher_counts, kind_counts = {}, {}, {}
    matched_label_counts = {}   # Same need/project concentration
    interest_counts = {}        # edition mixes interests, not one topic
    generic_used = 0
    exploration_budget = max(1, round(edition_size * EXPLORATION_SHARE)) \
        if edition_size >= 5 else 0
    exploration_used = 0
    while pool and len(picked) < edition_size:
        best, best_rank = None, None
        for value, cand in pool:
            topics = cand.topics or (cand.subject,)
            if not pool_pick and any(
                    topic_counts.get(_norm(t), 0) >= 2 for t in topics):
                continue
            if not pool_pick and cand.publisher and \
                    publisher_counts.get(cand.publisher, 0) \
                    >= MAX_PER_PUBLISHER:
                continue
            # Editorial specificity cap: at most one generic publisher
            # article per edition, however fresh. Specific articles
            # (entity/local/deadline/situation match) are not capped here.
            if not pool_pick and generic_used >= MAX_GENERIC_PUBLISHER \
                    and is_generic_publisher(cand, profile):
                continue
            if not pool_pick and kind_counts.get(cand.category, 0) \
                    >= max(2, edition_size // 2):
                continue
            if cand.serendipity > 0.5 and exploration_used >= exploration_budget \
                    and len(picked) >= 1:
                continue
            diversity_penalty = 0.0
            for chosen in picked:
                diversity_penalty = max(diversity_penalty, similarity(
                    cand.subject + " " + cand.update,
                    chosen.subject + " " + chosen.update))
            # Soft semantic diversity — avoid stacking posts that
            # name the same need/project/place/person, so one project or one
            # unresolved need does not crowd the edition. A genuinely
            # independent consequence may still enter via a high value.
            semantic_penalty = 0.0
            for label in cand.matched_labels or ():
                if matched_label_counts.get(_norm(label), 0) >= 1:
                    semantic_penalty = max(semantic_penalty, 1.0)
            # Interest mix: a second post on one interest is fine, a
            # third crowds out the owner's other interests, so it pays
            # a growing penalty (never a hard cap: a genuinely strong
            # third post can still earn its slot).
            interest_label = _norm(getattr(cand, "interest_label", ""))
            if interest_label and interest_counts.get(interest_label, 0) >= 2:
                semantic_penalty = max(
                    semantic_penalty,
                    0.8 * interest_counts[interest_label])
            rank = MMR_LAMBDA * value - (1 - MMR_LAMBDA) * diversity_penalty * 4.0 \
                - semantic_penalty * 1.5
            if best_rank is None or rank > best_rank:
                best, best_rank = (value, cand), rank
        if best is None:
            break
        value, cand = best
        pool.remove(best)
        picked.append(cand)
        picked_values.append(value)
        for topic in cand.topics or (cand.subject,):
            topic_counts[_norm(topic)] = topic_counts.get(_norm(topic), 0) + 1
        for label in cand.matched_labels or ():
            matched_label_counts[_norm(label)] = \
                matched_label_counts.get(_norm(label), 0) + 1
        if getattr(cand, "interest_label", ""):
            key = _norm(cand.interest_label)
            interest_counts[key] = interest_counts.get(key, 0) + 1
        if cand.publisher:
            publisher_counts[cand.publisher] = publisher_counts.get(cand.publisher, 0) + 1
            if is_generic_publisher(cand, profile):
                generic_used += 1
        kind_counts[cand.category] = kind_counts.get(cand.category, 0) + 1
        if cand.serendipity > 0.5:
            exploration_used += 1
    for _value, cand in pool:
        # Distinct cap reasons: callers may re-append kind/topic-capped
        # local posts when the edition has room, but generic-capped and
        # publisher-capped articles must stay cut.
        if is_generic_publisher(cand, profile) and \
                generic_used >= MAX_GENERIC_PUBLISHER:
            reason = "generic_cap"
        elif cand.publisher and publisher_counts.get(cand.publisher, 0) \
                >= MAX_PER_PUBLISHER:
            reason = "publisher_cap"
        else:
            reason = "below_cut_or_capped"
        rejected.append((cand, reason))
    return picked, rejected


# Novelty and change detection. A different headline must
# not automatically mean new information, and a follow-up must name a real
# difference.

_VERSION = re.compile(
    r"\b(?:v|version\s+)?(\d+(?:\.\d+){1,3})(?:[-+._]?(?:rc|beta|alpha|final)\d*)?\b",
    re.I)
_DATE = re.compile(r"\b(\d{4}-\d{2}-\d{2})\b")


def material_state(subject, update="", category="other"):
    """The minimum material state to detect a meaningful change.

    Extracted from the candidate's own content; a field is present only when
    its evidence is. Returns the prior/current observable facts (subject,
    category, version, date) so a follow-up can name the actual difference
    instead of re-telling the subject.
    """
    text = _norm((subject or "") + " " + (update or ""))
    state = {"subject": _norm(subject or ""),
             "category": _norm(category or "other")}
    m = _VERSION.search(text)
    if m:
        state["version"] = m.group(1).lower()
    m = _DATE.search(text)
    if m:
        state["date"] = m.group(1)
    # Observable quantities (price, count, capacity) are material state:
    # a changed amount is a development, a reworded headline is not.
    amounts = sorted(set(re.findall(r"\b\d+(?:[.,]\d+)?\b", text))
                     - {state.get("version"), state.get("date")})
    if amounts:
        state["amounts"] = ",".join(amounts)
    return state


_CHANGE_REASONS = {
    "date": "The date moved from %(prev)s to %(curr)s.",
    "due": "The deadline moved from %(prev)s to %(curr)s.",
    "version": "The version changed from %(prev)s to %(curr)s.",
    "status": "The status changed from %(prev)s to %(curr)s.",
    "requirement": "The applicable requirement changed from %(prev)s to %(curr)s.",
    "development": "The story developed: %(curr)s (was %(prev)s).",
    "amounts": "The figures changed from %(prev)s to %(curr)s.",
    "window": "The forecast window changed from %(prev)s to %(curr)s.",
    "solution": "A solution is now documented: %(curr)s.",
    "opened": "A previously unavailable opportunity has opened: %(curr)s.",
    "invalidated": "A previous recommendation is now invalid: %(curr)s.",
}


def meaningful_change(previous, current):
    """Task 9.3: whether a resurfacing is a meaningful development.

    Permitted only when the material state changed in one of the supported
    ways — a response arrived, terms/version changed, a deadline moved, a
    solution appeared, an opportunity opened, the story developed, or a
    recommendation became invalid. Otherwise it is a re-tell, not new
    information. Returns (bool, explanation).
    """
    prev = previous or {}
    curr = current or {}
    for field in ("date", "due", "version", "status", "requirement",
                  "development", "window", "amounts"):
        p, c = prev.get(field), curr.get(field)
        if c is not None and p is not None and _norm(str(p)) != _norm(str(c)):
            return True, _CHANGE_REASONS[field] % {"prev": p, "curr": c}
    for flag in ("solution", "opened", "invalidated"):
        if curr.get(flag):
            return True, _CHANGE_REASONS[flag] % {"curr": curr[flag],
                                                  "prev": prev.get(flag)}
    return False, ""


def suppression_key(subject, category="other", associations=None):
    """Task 10.4: a stable suppression key so a dismissed/disliked post does
    not return through a minor headline change. Prefers the underlying need
    or entities over the headline, then the structured material fact (Phase 9:
    version/date), so only a genuine material change can resurface it.
    """
    if associations:
        if associations.get("need"):
            return "need:" + _norm(associations["need"])
        if associations.get("entities"):
            return "entity:" + "+".join(_norm(e) for e in associations["entities"])
    state = material_state(subject, "", category)
    if state.get("version"):
        return "version:" + state["version"]
    if state.get("date"):
        return "date:" + state["date"]
    return "subject:" + _norm(subject)


EVENT_TRIGGER_KINDS = ("email", "appointment", "deadline", "availability",
                       "research", "release", "need")


def material_trigger(subject, update="", category="other", kind=None,
                     previous_state=None):
    """Task 12.1: decide whether a development is an eligible material-change
    trigger for event-driven generation.

    A trigger must name one of the eligible kinds and a stable material fact
    (a version, date, or non-empty subject). When ``previous_state`` is given
    (a change to an existing thing) the material state must actually differ —
    re-telling the same state is not a trigger. Returns ``(kind, fact)`` or
    ``None``. ``fact`` is the stable key for coalescing and suppression, so a
    wording change does not create a new trigger.
    """
    if kind not in EVENT_TRIGGER_KINDS:
        return None
    state = material_state(subject, update, category)
    if not state.get("subject"):
        return None
    if previous_state is not None:
        changed, _reason = meaningful_change(previous_state, state)
        if not changed:
            return None
    if state.get("version"):
        fact = "version:" + state["version"]
    elif state.get("date"):
        fact = "date:" + state["date"]
    else:
        fact = "subject:" + state["subject"]
    return kind, fact


def expiration_ms(cutoffs_ms, now_ms, window_hours):
    """Task 9.4 policy: earliest evidence-backed future cutoff wins.

    Cutoffs cover deadline due dates, event starts, vacancy closings and
    offer expiries alike -- the caller gathers every concrete cutoff the
    evidence carries, for any category. With none, the category freshness
    window applies. A past cutoff never extends a post's life.
    """
    future = [c for c in cutoffs_ms if isinstance(c, (int, float)) and c > now_ms]
    if future:
        return int(min(future))
    return int(now_ms + max(window_hours, 1) * 3600000)


_TRIGGER_BY_CATEGORY = {
    "mail": "email", "email": "email", "calendar": "appointment",
    "appointment": "appointment", "event": "appointment",
    "reminder": "deadline", "reminders": "deadline",
    "deadline": "deadline", "opportunity": "availability",
    "vacancy": "availability", "research": "research",
    "release": "release", "project": "release", "need": "need",
    "messages": "need", "messaging": "need", "conversation": "need",
}


def event_trigger_kind(category, root_kind=None):
    """Task 12.1: map an ingested evidence family to a trigger kind.

    Only families that can carry a material development trigger event
    generation; durable context (notes, contacts, documents, home,
    health) never does on its own. Returns None when ineligible.
    """
    for value in (category, root_kind):
        kind = _TRIGGER_BY_CATEGORY.get(_norm(value or "").replace("-", "_"))
        if kind:
            return kind
    return None
