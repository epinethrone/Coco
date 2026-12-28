"""Evidence bundles for candidate composition.

Turns the flat, recency-ordered evidence selection into prepared bundles so
the composer receives the evidence needed to establish a specific
relationship instead of unrelated recent records. Each bundle holds one
primary development, up to three supporting records (personal context, a
relevant constraint, a supporting relationship, current state, or
contradictory/resolving evidence), an applicable time window, and exact
references. A single-record candidate stays valid; multiple sources are
never forced.

Pure and deterministic: no I/O, no model calls, no persistence. The caller
passes the already-authorized, web-excluded, recency-ordered records and
gets back a structured bundle (or several, one per development).
"""

# Categories that signal something happening now (a development), versus
# durable supporting context. These mirror the two-stage selection's
# purposes (host/personalization/generation.py) but stay self-contained so
# the composer can depend on this module without importing the host ledger.
DEVELOPMENT_CATEGORIES = frozenset(("email", "calendar", "messaging", "conversations"))
CONTEXT_CATEGORIES = frozenset(("memory", "notes", "project", "home", "health", "document"))
RELATIONSHIP_CATEGORIES = frozenset(("contacts",))

# Keys copied onto every slot entry so the composer can cite them exactly.
_SLOT_KEYS = ("record_id", "revision", "category", "text", "source_time",
              "occurred_at", "effective_at", "due_at", "expires_at",
              "source_id", "grant_id", "grant_revision")


def _slot(record):
    """Copy only the bounded, already-authorized fields onto a slot entry."""
    return {k: record.get(k) for k in _SLOT_KEYS}


def references(records):
    """Exact (record_id, revision, source_id, grant_id, grant_revision) refs.

    Missing optional fields are ``None`` rather than raising, so synthetic or
    partial evidence never crashes composition; in production every selected
    record carries all five fields.
    """
    return [dict(record_id=r.get("record_id"), revision=r.get("revision"),
                 source_id=r.get("source_id"), grant_id=r.get("grant_id"),
                 grant_revision=r.get("grant_revision")) for r in records]


def _constraint(record):
    return bool(record.get("due_at") or record.get("effective_at")
                or record.get("expires_at"))


def _resolving(record):
    """Deterministic resolution marker: the record ends or retracts something.

    A record carrying a due/effective/expiry timestamp is a constraint, not a
    resolution; a resolution record is one whose text is an explicit
    completion/cancellation/withdrawal of an earlier development. That is a
    lexical signal only, kept deliberately conservative so we never invent a
    resolution the evidence does not state.
    """
    text = (record.get("text") or "").casefold()
    return any(marker in text for marker in (
        "completed", "cancelled", "canceled", "resolved", "closed",
        "withdrawn", "revoked", "no longer", "changed my mind"))


def build_bundle(records, *, now_ms=None, max_supporting=3):
    """Group one primary development with up to ``max_supporting`` records.

    ``records`` is a recency-ordered sequence of evidence dicts (web records
    already excluded by the caller). Returns a dict with the named slots;
    empty slots are empty lists and ``primary``/``state``/``time_window`` may
    be ``None``, so a single-record candidate stays valid and no source is
    forced into a post.
    """
    records = list(records)
    if not records:
        return dict(primary=None, context=[], constraint=[], relationship=[],
                    state=None, resolving=[], time_window=None, references=[])

    primary = next((r for r in records
                    if r.get("category") in DEVELOPMENT_CATEGORIES), records[0])
    primary_id = (primary["record_id"], primary["revision"])

    context, constraint, relationship, resolving = [], [], [], []
    supporting = 0
    for record in records:
        rid = (record["record_id"], record["revision"])
        if rid == primary_id:
            continue
        if supporting >= max_supporting:
            break
        slot = None
        if record.get("category") in RELATIONSHIP_CATEGORIES:
            slot = relationship
        elif _resolving(record):
            slot = resolving
        elif _constraint(record):
            slot = constraint
        elif record.get("category") in CONTEXT_CATEGORIES:
            slot = context
        if slot is not None:
            slot.append(_slot(record))
            supporting += 1

    # Current state: the most recent record from the primary's own source, or
    # the primary itself when no newer record for that source exists.
    state = None
    for record in records:
        if record.get("source_id") and record["source_id"] == primary.get("source_id"):
            state = _slot(record)
            break
    if state is None:
        state = _slot(primary)

    window = _time_window(primary, now_ms=now_ms)
    bundled = [primary] + [r for r in context] + [r for r in constraint] \
        + [r for r in relationship] + [r for r in resolving]
    return dict(primary=_slot(primary), context=context, constraint=constraint,
                relationship=relationship, state=state, resolving=resolving,
                time_window=window, references=references(bundled))


def _time_window(primary, *, now_ms=None):
    """Applicable time window from the primary's temporal fields, else None."""
    start = primary.get("effective_at") or primary.get("occurred_at") \
        or primary.get("source_time")
    end = primary.get("expires_at") or primary.get("due_at")
    if start is None and end is None:
        return None
    return dict(start=start, end=end)


def build_bundles(records, *, now_ms=None, max_supporting=3, max_bundles=8):
    """One bundle per development record, bounded by ``max_bundles``.

    Every development (email/calendar/messaging/conversation) anchors its own
    candidate; durable context with no development is folded into a single
    trailing bundle so it is never silently dropped. Records never appear as
    primary in more than one bundle.
    """
    records = list(records)
    developments = [r for r in records
                    if r.get("category") in DEVELOPMENT_CATEGORIES]
    if not developments:
        return [build_bundle(records, now_ms=now_ms,
                             max_supporting=max_supporting)]
    bundles = []
    used = set()
    for primary in developments[:max_bundles]:
        used.add((primary["record_id"], primary["revision"]))
        remainder = [r for r in records
                     if (r["record_id"], r["revision"]) not in used]
        bundle = build_bundle([primary] + remainder, now_ms=now_ms,
                              max_supporting=max_supporting)
        bundles.append(bundle)
    return bundles
