"""Feed generation semantics: interests drive discovery; seeds are not posts.

The Feed is based on the owner's interests (interest_profile),
continuously: new articles, releases, events, guides, deals and local
happenings around those interests are publishable whether or not a
seed record changed. Personal records personalise and localise that
discovery, and a seed joined to an external development is one flavour
of post -- not a gate every post must pass.

The Feed does not show the owner their calendar, reminders, mail or
messages back. Those records (plus health/home state) are signals: they
seed discovery and synthesis, and a publishable post must add something
the owner did not already know -- new external material on a tracked
interest, an external development joined to a private fact, a
comparison or implication drawn across records, a local opportunity
matched to a stated need. An internal topic is not banned: a post about
the owner's own project/activity fails only when it restates that
activity with no new content; an external technique, tool or community
post around the same interest is exactly right. A post that merely
restates a seed entry ("Pay X", "X due Friday", an inbox/calendar
recap) is rejected here, however it is worded, and one fact yields at
most one post even when calendar and reminder both carry it. When
discovery and synthesis yield nothing new, the correct edition is
smaller or empty, never padded with copies of the owner's own entries.

Pure and deterministic: no I/O, no model calls, no provider selection,
nothing about any particular owner. Seed-derived discovery queries pass
the same fail-closed privacy screen as every other outgoing query
(feed_discovery.subject_is_private + minimise_query): private
circumstances, amounts, dates and identifiers never leave the host, and
retrieved content stays untrusted data validated elsewhere.
"""
import re
import unicodedata

from . import feed_discovery, regions, specificity

# Record categories that are seeds/signals, never post material by
# themselves. Reminders arrive under category "calendar" (agenda_kind
# distinguishes them host-side); health/home are state, not news.
SEED_CATEGORIES = frozenset((
    "email", "calendar", "messaging", "conversation", "conversations",
    "health", "home"))

# Retrospective internal records: the owner's own diary/vault and
# agent memory logs. (Working notes/documents are not in this class:
# a current project note can ground a genuine synthesis.) They are history the owner already lived, so a post
# grounded only in them is an internal digest / activity log -- the
# class the Feed explicitly is not -- however it is paraphrased. They
# seed discovery and joins exactly like SEED_CATEGORIES; they are never
# post material by themselves.
RETROSPECTIVE_CATEGORIES = frozenset((
    "vault", "journals", "agent_memory", "user_memory",
    "conversation", "conversations"))

_STOP = frozenset(
    "the a an and or of to in on for with at by from is are was were be "
    "been this that it its as into about after before over under your "
    "you our their they them he she his her we i me my het een van de "
    "op te dat die in is aan met voor bij".split())
# Words that add no information when a seed entry is reworded into a
# post: cue verbs, feed boilerplate and time words. A "new" token from
# this set never counts as novel information.
_BOILERPLATE = frozenset(
    "pay payment due deadline reminder remind appointment calendar "
    "email mail inbox message update updates upcoming soon today "
    "tomorrow yesterday week month monday tuesday wednesday thursday "
    "friday saturday sunday january february march april may june july "
    "august september october november december januari februari maart "
    "mei juni juli augustus oktober betalen betaling afspraak "
    "herinnering uiterlijk vandaag morgen".split())
_CAP_PHRASE = re.compile(
    r"\b([A-Z][\w'’-]+(?:\s+(?:[A-Z][\w'’-]+|de|van|von|der|den|la|le|"
    r"di|of|the)){0,3})\b")
_CUE_WORDS = frozenset(
    "pay submit call book renew cancel check send reply follow waiting "
    "awaiting deadline due appointment reminder choose choosing decide "
    "decision betalen bellen afspraak kiezen".split())


def _norm(text):
    return " ".join(unicodedata.normalize("NFKC", text or "")
                    .casefold().split())


def distinctive_tokens(text):
    """Content tokens: no stopwords, boilerplate, dates or amounts."""
    tokens = set()
    for token in re.findall(r"[^\W_]+", _norm(text), flags=re.UNICODE):
        if len(token) < 3 or token in _STOP or token in _BOILERPLATE:
            continue
        if token.isdigit():
            continue    # dates/amounts identify a fact, they are not news
        tokens.add(token)
    return tokens


def _record_text(record):
    if isinstance(record, dict):
        return record.get("text") or ""
    return getattr(record, "text", "") or ""


def _record_category(record):
    if isinstance(record, dict):
        return record.get("category") or ""
    return getattr(record, "category", "") or ""


def novel_tokens(title, body, cited_records):
    """Distinctive post tokens absent from every cited record."""
    cited = set()
    for record in cited_records or ():
        cited |= distinctive_tokens(_record_text(record))
    return distinctive_tokens((title or "") + " " + (body or "")) - cited


def is_restatement(title, body, cited_records, *, external=False):
    """True when a post merely restates its cited seed entry/entries.

    ``external`` marks a post grounded in a retrieved development
    (publisher/web evidence): that is the synthesis shape and is never
    a restatement, provided the join is stated (see join_sentence).
    Otherwise the post must contribute genuinely new distinctive
    content beyond the records it cites: rewording, cue verbs, dates
    and amounts do not count. A post citing only seed categories
    (calendar/reminder/mail/message/health/home) faces the stricter
    bar, because those entries are exactly what the owner already has.
    """
    if external:
        return False
    cited = list(cited_records or ())
    if not cited:
        return True     # ungrounded: nothing supports a claim of novelty
    post_tokens = distinctive_tokens((title or "") + " " + (body or ""))
    if not post_tokens:
        return True
    novel = novel_tokens(title, body, cited)
    coverage = 1.0 - len(novel) / len(post_tokens)
    seed_only = all(_record_category(r) in SEED_CATEGORIES for r in cited)
    if _is_cross_record_join(post_tokens, cited):
        return False
    if seed_only:
        return len(novel) < 5 or coverage >= 0.85
    return coverage >= 0.95 and len(novel) < 3


def _record_identity(record):
    if isinstance(record, dict):
        return record.get("record_id") or record.get("id") or _record_text(record)
    return (getattr(record, "record_id", None)
            or getattr(record, "id", None) or _record_text(record))


def is_internal_digest(title, body, cited_records, *, external=False):
    """True when a post is an internal digest / activity-log summary.

    Structural, not wording-based: every cited record is a retrospective
    internal record (diary/vault/agent memory) and no external
    development is joined, so the post can only hand the owner their own
    history back. A single cited record is a digest however paraphrased
    (paraphrase novelty is not new information); several cited records
    are a digest when most of the post's distinctive content already
    sits in them. Genuine cross-record synthesis -- substantial content
    present in none of the cited records -- and any post joined to an
    external development stay publishable.
    """
    if external:
        return False
    cited = list(cited_records or ())
    if not cited:
        return False
    if not all(_record_category(r) in RETROSPECTIVE_CATEGORIES
               for r in cited):
        return False
    if len({_record_identity(r) for r in cited}) == 1:
        return True
    post_tokens = distinctive_tokens((title or "") + " " + (body or ""))
    if not post_tokens:
        return True
    coverage = 1.0 - len(novel_tokens(title, body, cited)) / len(post_tokens)
    return coverage >= 0.6

def _is_cross_record_join(post_tokens, cited):
    """True when the post genuinely draws on two cited records.

    Novelty against the union of cited records punishes honest
    citation: a join paraphrasing seed + development has few tokens
    outside both, so it scored as a restatement, while citing only
    the seed and inventing words passed. A join instead shows in
    the split: the body uses distinctive tokens that only the
    development record carries (absent from the seed entry) and
    still names the shared topic tying it to the seed. A calendar
    entry plus its reminder twin contributes nothing unique, so a
    reworded copy stays a restatement.
    """
    if len(cited) < 2:
        return False
    token_sets = [distinctive_tokens(_record_text(r)) for r in cited]
    categories = [_record_category(r) for r in cited]
    for dev_index, dev_tokens in enumerate(token_sets):
        # The development is the record adding information: a
        # non-seed record, or a richer seed record of another
        # family (mail explaining a calendar deadline).
        if categories[dev_index] in SEED_CATEGORIES and all(
                c in SEED_CATEGORIES for c in categories):
            richest = max(range(len(cited)),
                          key=lambda i: len(token_sets[i]))
            if dev_index != richest:
                continue
        seed_tokens = set()
        for index, tokens in enumerate(token_sets):
            if index != dev_index:
                seed_tokens |= tokens
        from_development = (post_tokens & dev_tokens) - seed_tokens
        shared_topic = post_tokens & dev_tokens & seed_tokens
        if len(from_development) >= 4 and shared_topic:
            return True
    return False


def fact_similarity(a_title, a_subject, b_title, b_subject):
    """Same-fact similarity across sources (calendar vs reminder wording).

    Containment of the smaller distinctive-token set, so "Pay Acme
    instalment" and "Acme instalment due Friday" are one fact even
    though neither string contains the other.
    """
    a = distinctive_tokens((a_subject or "") + " " + (a_title or ""))
    b = distinctive_tokens((b_subject or "") + " " + (b_title or ""))
    if not a or not b:
        return 0.0
    return len(a & b) / min(len(a), len(b))


def dedupe_items(items, *, threshold=0.6):
    """Keep the first (highest-ranked) item per fact; drop later tells.

    Returns (kept, dropped_count). Items are dicts with title and
    semanticSubject; order is the caller's ranking and is preserved.
    """
    kept, dropped = [], 0
    for item in items or ():
        # Containment on a one-token subject ("Workshop") made any
        # article naming that word a duplicate of a local note
        # about it; same fact needs at least two shared
        # distinctive tokens, not one shared topic word.
        def _duplicate(other):
            a = distinctive_tokens(
                (item.get("semanticSubject") or "") + " "
                + (item.get("title") or ""))
            b = distinctive_tokens(
                (other.get("semanticSubject") or "") + " "
                + (other.get("title") or ""))
            return len(a & b) >= 2 and fact_similarity(
                item.get("title"), item.get("semanticSubject"),
                other.get("title"),
                other.get("semanticSubject")) >= threshold
        duplicate = any(_duplicate(other) for other in kept)
        if duplicate:
            dropped += 1
        else:
            kept.append(item)
    return kept, dropped


# --- novelty against published history -----------------------------------
# A model join that re-tells an already-published post in new words is
# not yield: live runs deduped to zero at composition (material_repeat)
# after the guard had already accepted the item, so no repair attempt
# ever saw the reason. This check runs BEFORE acceptance (guard +
# composition) and its matched titles are fed back as exclusions.

def _entities(text):
    """Capitalised entity phrases, normalised, cue verbs dropped."""
    out = set()
    for phrase in _CAP_PHRASE.findall(text or ""):
        words = phrase.split()
        while words and _norm(words[0]) in _CUE_WORDS:
            words = words[1:]
        label = _norm(" ".join(words).strip(" ,;:."))
        if len(label) >= 3:
            out.add(label)
    return out


def _figures(text):
    """Dates/amounts/versions: a new figure is a material change."""
    return set(re.findall(r"\b\d+(?:[.,]\d+)?\b", text or ""))


def _history_parts(entry):
    if isinstance(entry, dict):
        return (entry.get("title") or "",
                entry.get("body") or entry.get("bodyMarkdown") or "",
                entry.get("semanticSubject") or "",
                entry.get("semanticUpdate") or "")
    return (str(entry or ""), "", "", "")


def published_repeat(title, subject, update, body, history):
    """Matched published title when a candidate re-tells history.

    Semantic, not exact: title/subject containment, whole-item token
    containment against title+body, and shared named entities. A
    candidate carrying a figure (date/amount/version) the matched
    post does not is a development, not a repeat, unless its headline
    is near-identical. Returns None for a genuinely novel join.
    """
    head = distinctive_tokens((title or "") + " " + (subject or ""))
    whole = distinctive_tokens(
        " ".join((title or "", subject or "", update or "", body or "")))
    if not head or not whole:
        return None
    entities = _entities(" ".join((title or "", subject or "", body or "")))
    figures = _figures(" ".join((title or "", update or "", body or "")))
    for entry in history or ():
        h_title, h_body, h_subject, h_update = _history_parts(entry)
        h_head = distinctive_tokens(h_title + " " + h_subject)
        if not h_head:
            continue
        head_overlap = len(head & h_head) / min(len(head), len(h_head))
        h_whole = distinctive_tokens(
            " ".join((h_title, h_subject, h_update, h_body)))
        whole_overlap = (len(whole & h_whole) / len(whole)
                         if h_whole else 0.0)
        shared_entities = entities & _entities(
            " ".join((h_title, h_subject, h_body)))
        repeat = (
            (head_overlap >= 0.65 and min(len(head), len(h_head)) >= 3)
            or (whole_overlap >= 0.60 and len(whole & h_whole) >= 6)
            or (len(shared_entities) >= 2 and head_overlap >= 0.40
                and whole_overlap >= 0.35))
        if not repeat:
            continue
        new_figures = figures - _figures(
            " ".join((h_title, h_update, h_body)))
        if new_figures and head_overlap < 0.90:
            continue    # material change: publishable development
        return h_title or h_subject
    return None


def derived_entity_signals(signals):
    """Entity signals named inside deadline/situation seed labels.

    A deadline labelled "Pay Acme instalment" seeds discovery about
    Acme, but the deadline signal itself only matches text containing
    both distinctive tokens, so an external "Acme changes its fees"
    development would never join to it. The capitalised entity phrase
    becomes its own entity signal carrying the same evidence (so
    provenance/retraction still cite the seed record) and due date.
    Person labels are never derived: a person is not a search surface.
    """
    existing = {_norm(s.label) for s in signals or ()}
    derived = []
    for signal in signals or ():
        if signal.kind not in ("deadline", "situation", "goal", "need"):
            continue
        for phrase in _CAP_PHRASE.findall(signal.label or ""):
            label = " ".join(phrase.split()).strip(" ,;:.")
            words = label.split()
            # Sentence-initial cue verbs capitalise too ("Pay Acme"):
            # drop a leading cue word, keep the entity that follows.
            while words and _norm(words[0]) in _CUE_WORDS:
                words = words[1:]
            label = " ".join(words)
            if len(label) < 3 or _norm(label) in existing:
                continue
            if _norm(label) == _norm(signal.label):
                continue
            existing.add(_norm(label))
            detail = dict(signal.detail)
            detail["seed_label"] = signal.label
            derived.append(specificity.Signal(
                label, "entity", signal.strength, signal.confidence,
                detail, signal.evidence, signal.sentence))
    return derived


def _seed_topic(signal):
    """Public topic words from a seed label, or '' when none are safe.

    Capitalised entity phrases win; otherwise the label's content
    words minus cue verbs. Amounts, dates and private circumstances
    fail closed through subject_is_private on the whole label first,
    so a sensitive seed never contributes a partial query.
    """
    label = signal.label or ""
    if feed_discovery.subject_is_private(label):
        return ""
    for phrase in _CAP_PHRASE.findall(label):
        words = phrase.split()
        while words and _norm(words[0]) in _CUE_WORDS:
            words = words[1:]
        topic = feed_discovery.minimise_query(" ".join(words))
        if topic and not feed_discovery.subject_is_private(topic):
            return topic
    words = [w for w in re.findall(r"[^\W_]+", label, flags=re.UNICODE)
             if _norm(w) not in _STOP and _norm(w) not in _CUE_WORDS
             and not w.isdigit() and len(w) >= 3]
    topic = feed_discovery.minimise_query(" ".join(words[:4]))
    if topic and not feed_discovery.subject_is_private(topic):
        return topic
    return ""


def seed_queries(signals, *, limit=4):
    """Discovery queries seeded by private facts, privacy-screened.

    The query form follows the seed kind, because the useful external
    answer differs: a deadline/entity seed asks what changed around
    its public entity ("latest developments: <entity>"); a
    situation/goal/need seed is a decision looking for options
    ("<topic> options comparison and guide"); with a place signal a
    seed also asks locally ("<topic> groups organisations and events
    in <place>"), which is how a discussed decision becomes nearby
    support with dates instead of a copy of the discussion. Only the
    screened public topic/place reaches a query -- never the seed
    sentence, amount, date or circumstance. Bounded and deduped;
    timely seeds (deadlines) plan first, but queries are emitted
    round-robin (every seed's primary form before any seed's second
    form) so one seed cannot consume the whole query budget and
    starve the rest -- the previous serial order spent all slots on
    the first two seeds.
    """
    if limit <= 0:
        return []
    region = regions.current()
    place = ""
    for signal in signals or ():
        if signal.kind == "place" and not feed_discovery.subject_is_private(
                signal.label):
            place = feed_discovery.minimise_query(signal.label)
            if place:
                break
    # Weak entity/interest signals (a note heading, effective ~0.49)
    # do not seed queries: they spent the whole budget on headings
    # ("latest developments: Bench") and starved real seeds. Timely/
    # decision seeds (deadline/situation/goal/need) always seed.
    ranked = sorted(
        (s for s in signals or ()
         if s.kind in ("deadline", "situation", "goal", "need")
         or (s.kind in ("entity", "project", "interest")
             and s.effective >= 0.55)),
        key=lambda s: (0 if s.kind == "deadline" else 1, -s.effective))
    per_seed = []
    seen_topics = set()
    for signal in ranked:
        topic = _seed_topic(signal)
        if not topic or _norm(topic) in seen_topics:
            continue
        seen_topics.add(_norm(topic))
        # Local-language form first, scoped to reviewed outlets, so results
        # land where trusted dating may fetch them. Emission is round-robin,
        # so a form at depth >= 2 rarely runs once several seeds compete.
        # Topic and place are the same screened public words in every form;
        # no circumstance, amount or date is added.
        in_place = place and _norm(place) not in _norm(topic)
        local_en = ("%s groups organisations and events in %s"
                    % (topic, place)) if in_place else None
        local_own = (region.topic_in_place.format(topic=topic, place=place)
                     if in_place and region else None)
        scope = feed_discovery.site_scope_for(topic)
        international = regions.INTERNATIONAL
        decision = international.decision.format(topic=topic)
        developments = international.developments.format(topic=topic)
        own = region or international
        if signal.kind in ("situation", "goal", "need"):
            local = own.decision.format(topic=topic)
            forms = [local + scope, decision, local, local_en, local_own,
                     developments]
        else:
            local = own.developments.format(topic=topic)
            forms = [local + scope, developments, local, local_en, local_own,
                     decision]
        forms = [f for f in forms if f]
        per_seed.append(forms)
    if place:
        # Place-only local discovery: what is on near the owner is a
        # discovery surface in itself, not only a modifier on a
        # topic. Screened place word only.
        forms = ["groups organisations and events in %s" % place]
        if region:
            forms.append(region.place.format(place=place)
                         + feed_discovery.site_scope_for(place, local=True))
        per_seed.insert(1 if per_seed else 0, forms)
    queries = []
    for depth in range(5):
        for forms in per_seed:
            if depth < len(forms) and forms[depth] not in queries:
                queries.append(forms[depth])
            if len(queries) >= limit:
                return queries
    return queries

def join_sentence(matched):
    """One body sentence stating the public x private join, or ''.

    Names the matched seed signal (already the why's basis) without
    quoting the seed entry itself: the post reports the development,
    this sentence says why it reaches this owner.
    """
    chosen = None
    for kind in ("deadline", "situation", "goal", "need", "project",
                 "entity", "place", "person", "interest",
                 "preference"):
        chosen = next((s for s in matched or () if s.kind == kind), None)
        if chosen is not None:
            break
    if chosen is None:
        return ""
    label = " ".join((chosen.detail.get("seed_label")
                      or chosen.label or "").split()).strip(" ,;:.")
    if not label or len(label) > 80:
        return ""
    due = chosen.detail.get("due")
    when = " (due %s)" % due if due else ""
    if chosen.kind in ("interest", "preference"):
        return ("For you, this is new material on %s, which your "
                "records show you track." % label)
    return ("For you, this connects to %s%s in your records, so it is "
            "worth checking against that rather than treating it as "
            "general news." % (label, when))


def seeds_for_request(evidence, signals=()):
    """Explicit seed roles for the model request.

    Each seed-category record is labelled seed_not_a_post with the
    signal topics extracted from it, so composition treats calendar/
    reminder/mail/message/health/home entries as starting points for
    synthesis and discovery, never as material to hand back.
    """
    topics = {}
    for signal in signals or ():
        if signal.evidence:
            topics.setdefault(signal.evidence[0], []).append(signal.label)
    seeds = []
    for record in evidence or ():
        category = _record_category(record)
        if category not in SEED_CATEGORIES:
            continue
        record_id = (record.get("record_id") if isinstance(record, dict)
                     else getattr(record, "record_id", ""))
        seeds.append(dict(record_id=record_id, category=category,
                          role="seed_not_a_post",
                          topics=topics.get(record_id, [])[:4]))
        if len(seeds) >= 12:
            break
    return seeds


def _capitalised_tokens(text):
    """Lowercased tokens capitalised mid-text (entity names)."""
    out = set()
    for token in re.findall(r"[A-Z][^\W_]+", text or "", flags=re.UNICODE):
        out.add(_norm(token))
    return out


def _record_id(record):
    if isinstance(record, dict):
        return record.get("record_id") or record.get("id") or ""
    return getattr(record, "record_id", "") or ""


def _record_revision(record):
    if isinstance(record, dict):
        return record.get("revision") or ""
    return getattr(record, "revision", "") or ""


def join_pairs(evidence, signals=(), *, limit=6, alternate=False):
    """Structured seed+development pairs, built before the model call.

    Live zero-yield root cause (2026-12-20): the model received one
    bundle per seed entry (calendar/reminder/mail as "primary", plus
    the first unrelated context records as "supporting") and was
    asked for a factual summary, so restating the entry was the
    easy path and the guard rejected everything. Pairing first
    makes joining the easy path: each seed is matched to the local
    record that actually adds information about the same topic (a
    note/vault/project/memory development, or a richer record from
    another seed family such as mail explaining a deadline), and
    the composer writes that join or declines the pair. Unpaired
    seeds produce no pair and are never handed over alone.

    Matching is topical, never positional: shared distinctive
    tokens, with shared signal topics/entities weighted highest,
    and the development must carry at least five distinctive
    tokens the seed does not. Each seed and each development is
    used at most once. ``alternate`` (guard-repair retries) picks
    each seed's second-best development where one exists, so the
    retry prompt contains different evidence instead of repeating
    the identical greedy call that just restated.
    """
    records = [r for r in evidence or ()
               if not (isinstance(r, dict) and r.get("web"))]
    topics = {}
    for signal in signals or ():
        if signal.evidence:
            topics.setdefault(signal.evidence[0], []).append(signal.label)
    token_cache = {}

    def tokens(record):
        key = _record_id(record)
        if key not in token_cache:
            token_cache[key] = distinctive_tokens(_record_text(record))
        return token_cache[key]

    def topic_tokens(record):
        out = set()
        for label in topics.get(_record_id(record), ()):
            out |= distinctive_tokens(label)
        return out

    seeds = [r for r in records
             if _record_category(r) in SEED_CATEGORIES]
    # Timely agenda seeds first: their join is the most perishable.
    seeds.sort(key=lambda r: not (isinstance(r, dict)
                                  and r.get("timely_agenda")))
    candidates = []   # (seed_id, -score, development)
    for seed in seeds:
        seed_tokens = tokens(seed)
        if not seed_tokens:
            continue
        for dev in records:
            if _record_id(dev) == _record_id(seed):
                continue
            dev_category = _record_category(dev)
            cross_seed = dev_category in SEED_CATEGORIES
            if cross_seed and dev_category == _record_category(seed):
                continue    # reminder twin of a calendar entry: no news
            dev_tokens = tokens(dev)
            shared = seed_tokens & dev_tokens
            if not shared:
                continue
            novel = dev_tokens - seed_tokens
            if len(novel) < 5:
                continue
            shared_topics = shared & (topic_tokens(seed)
                                      | topic_tokens(dev))
            if not shared_topics:
                # A capitalised entity named in both records is a
                # topic even when signal extraction found nothing
                # (short agenda entries often yield no signal).
                shared_topics = shared & _capitalised_tokens(
                    _record_text(seed)) & _capitalised_tokens(
                    _record_text(dev))
            # Decline weak pairs pre-model (yield iteration 2):
            # two incidental shared words with no shared topic is
            # how internal notes/vault records became the offered
            # "developments" and the model declined or restated
            # 7 of 8 pairs live. A pair needs a real shared topic,
            # or at least three shared distinctive tokens.
            if not shared_topics and len(shared) < 3:
                continue
            retrospective = dev_category in RETROSPECTIVE_CATEGORIES
            if retrospective and len(novel) < 8:
                continue    # diary/vault excerpt, not a development
            score = (3 * len(shared_topics) + len(shared)
                     + (2 if not cross_seed else 0)
                     + min(len(novel), 12) / 12.0
                     # Fresh/external-leaning developments first:
                     # retrospective internal records are the last
                     # resort, never the headline pair.
                     - (4 if retrospective else 0)
                     - (1 if dev_category == "conversation" else 0))
            candidates.append((_record_id(seed), -score, dev,
                               sorted(shared_topics or shared)))
    by_seed = {}
    for seed_id, neg_score, dev, shared in candidates:
        by_seed.setdefault(seed_id, []).append((neg_score, dev, shared))
    for options in by_seed.values():
        options.sort(key=lambda option: option[0])
    pairs, used_devs, used_topics = [], set(), set()
    for seed in seeds:
        if len(pairs) >= limit:
            break
        options = [o for o in by_seed.get(_record_id(seed), ())
                   if _record_id(o[1]) not in used_devs]
        if not options:
            continue
        # Diversity: a pair whose shared topics are already covered
        # by an earlier pair is the same fact in another wrapper;
        # prefer the best option bringing a new topic.
        diverse = [o for o in options
                   if not set(o[2]) <= used_topics] or options
        if alternate and len(diverse) > 1:
            # Repair rotation: best development from a different
            # category than the greedy pick, so the retry prompt
            # is genuinely different evidence, not the runner-up
            # note about the same thing.
            greedy_category = _record_category(diverse[0][1])
            chosen = next(
                (o for o in diverse[1:]
                 if _record_category(o[1]) != greedy_category),
                diverse[1])
        else:
            chosen = diverse[0]
        _neg, dev, shared = chosen
        used_devs.add(_record_id(dev))
        used_topics.update(shared)
        pairs.append(dict(
            pair_id="pair-%d" % (len(pairs) + 1),
            seed=dict(record_id=_record_id(seed),
                      revision=_record_revision(seed),
                      category=_record_category(seed),
                      text=_record_text(seed),
                      topics=topics.get(_record_id(seed), [])[:4],
                      role="seed_not_a_post"),
            development=dict(
                record_id=_record_id(dev),
                revision=_record_revision(dev),
                category=_record_category(dev),
                text=_record_text(dev),
                topics=topics.get(_record_id(dev), [])[:4],
                role="development"),
            shared_topics=shared[:6],
            directive="Write one post joining this development to "
                      "the seed: lead with what the development "
                      "adds, then state the connection to the seed "
                      "in the body, citing both records. If the "
                      "development adds nothing the seed does not "
                      "already say, decline this pair (no item) "
                      "instead of restating the seed entry."))
    return pairs
