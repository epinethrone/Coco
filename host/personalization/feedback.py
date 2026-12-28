"""Owner-scoped feedback ledger and taste derivation (Feed learning loop).

Every function borrows the caller's ScopeStore connection inside an already
open owner transaction (``ScopeStore.host_operation`` for trusted worker
jobs, ``ScopeStore.operation`` for the authenticated /v1/feedback route),
exactly like publication.py. Nothing here opens a connection, commits,
performs network/model/file I/O, or registers a route. The database file
itself is the owner scope (one ScopeStore per installation/principal/
profile), and every entry point revalidates the exact current scope and
authorization epoch, so feedback can never cross profiles.

Semantics (standing product decisions): like/love = show more like this,
discuss = strongest signal, dismiss/dislike = show less, clear/restore
removes the influence. Reading/dwell is not taste evidence and is not
recorded here. Taste nodes are derived from current feedback state at
composition time via personalization.feed_algorithm; no separate profile
copy is persisted, so deletion of a post (publication tombstone), clearing
feedback, or explicit feedback deletion removes its influence immediately.
"""
import hashlib
import json
import sqlite3

from personalization import feed_algorithm

from . import publication as pub
from .coco_worker import Denied, require, ident, new_id, timestamp_ms, MAX_REQUEST

SCHEMA_VERSION = 1
MAX_TOPIC = 240
CLOCK_SKEW_MS = 5 * 60 * 1000
FEED_ACTIONS = ("like", "love", "dislike", "clear_reaction", "dismiss",
                "restore", "discuss")
IDEA_ACTIONS = FEED_ACTIONS + ("accept", "clear_interest")

# Distinguish feedback meanings. Opening the discussion composer
# is a weak signal; a substantive follow-up or a help request is strong.
# weight drives taste strength (positive attracts, negative suppresses).
# "correct" (fix the personal context, no taste inference) and "complete"
# (resolve the associated need, no taste inference) are defined meanings
# only: they are not wire actions in FEED_ACTIONS or the feedback schema
# yet, so no client can send them.
FEEDBACK_MEANINGS = {
    "like": ("Moderate positive interest", 1.0),
    "love": ("Strong positive interest", 2.0),
    "discuss": ("Weak engagement signal", 0.35),
    "follow_up": ("Stronger interest signal", 2.0),
    "help_request": ("Strong intent signal", 2.5),
    "dismiss": ("Suppress this post and close duplicates", -1.0),
    "dislike": ("Reduce the underlying recommendation pattern", -1.0),
    "correct": ("Correct the personal context", 0.0),
    "complete": ("Resolve the associated need", 0.0),
    "ignore": ("No strong inference", 0.0),
}

DDL = (
    """CREATE TABLE IF NOT EXISTS feedback_meta(
        singleton INTEGER PRIMARY KEY CHECK(singleton=1),
        schema_version INTEGER NOT NULL)""",
    """CREATE TABLE IF NOT EXISTS feedback_events(
        event_id TEXT PRIMARY KEY, digest TEXT NOT NULL,
        artifact_kind TEXT NOT NULL CHECK(artifact_kind IN ('feed_post','idea_proposal')),
        artifact_id TEXT NOT NULL, artifact_revision TEXT NOT NULL,
        action TEXT NOT NULL, topic_label TEXT NOT NULL, category TEXT NOT NULL,
        occurred_ms INTEGER NOT NULL, applied_ms INTEGER NOT NULL,
        authorization_epoch INTEGER NOT NULL)""",
    """CREATE TABLE IF NOT EXISTS feedback_state(
        artifact_kind TEXT NOT NULL CHECK(artifact_kind IN ('feed_post','idea_proposal')),
        artifact_id TEXT NOT NULL, id TEXT NOT NULL, revision TEXT NOT NULL,
        artifact_revision TEXT NOT NULL,
        reaction TEXT NOT NULL CHECK(reaction IN ('none','like','love','dislike')),
        dismissed INTEGER NOT NULL CHECK(dismissed IN (0,1)),
        interest TEXT NOT NULL CHECK(interest IN ('none','accepted')),
        discussed INTEGER NOT NULL CHECK(discussed IN (0,1)),
        topic_label TEXT NOT NULL, category TEXT NOT NULL,
        updated_ms INTEGER NOT NULL, authorization_epoch INTEGER NOT NULL,
        PRIMARY KEY(artifact_kind,artifact_id))""",
    # The meaningful associations behind a post, recorded at
    # composition time so taste can be learned from the underlying need and
    # entities, not the headline alone.
    """CREATE TABLE IF NOT EXISTS feedback_associations(
        artifact_kind TEXT NOT NULL CHECK(artifact_kind IN ('feed_post','idea_proposal')),
        artifact_id TEXT NOT NULL,
        subject TEXT NOT NULL, need TEXT NOT NULL, strategy TEXT NOT NULL,
        entities TEXT NOT NULL, publisher TEXT NOT NULL,
        action_type TEXT NOT NULL, personal_anchor TEXT NOT NULL,
        PRIMARY KEY(artifact_kind,artifact_id))""",
)


def ensure(db):
    """Additive, idempotent table creation inside the caller's transaction.

    Existing stores predate this ledger and opening a store never migrates
    it, so the first feedback/composition transaction creates these tables.
    Creation is owner-scoped by construction (same private DB file) and
    rolls back with the caller's transaction on any failure.
    """
    require(isinstance(db, sqlite3.Connection) and db.in_transaction, "forbidden")
    for statement in DDL:
        db.execute(statement)
    db.execute("INSERT OR IGNORE INTO feedback_meta VALUES(1,?)", (SCHEMA_VERSION,))
    row = db.execute("SELECT schema_version FROM feedback_meta WHERE singleton=1").fetchone()
    require(row is not None and row[0] == SCHEMA_VERSION, "unavailable")


def migrate(db):
    """Owner migration for fresh stores, beside publication/generation."""
    ensure(db)


def _digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":"),
                                     ensure_ascii=False).encode("utf-8")).hexdigest()


def _state_row(db, kind, artifact_id):
    return db.execute(
        "SELECT id,revision,artifact_revision,reaction,dismissed,interest,discussed,"
        "topic_label,category,updated_ms FROM feedback_state "
        "WHERE artifact_kind=? AND artifact_id=?", (kind, artifact_id)).fetchone()


def feedback_meaning(action):
    """Task 10.2: the interpretation and strength of a feedback action."""
    return FEEDBACK_MEANINGS.get(action, ("Unknown", 0.0))


def associations_from_item(item):
    """Task 10.1: the meaningful associations behind a composed post, derived
    from the item's real signals rather than the headline alone."""
    matched = item.get("_matched", ()) or ()
    need, entities, anchor = "", [], ""
    for m in matched:
        kind = getattr(m, "kind", "entity")
        label = getattr(m, "label", "")
        detail = getattr(m, "detail", {}) or {}
        if kind == "need" and not need:
            need = label
        if kind in ("entity", "place", "person", "project", "goal"):
            name = detail.get("name") or label
            if name and name not in entities:
                entities.append(name)
        if not anchor and getattr(m, "sentence", ""):
            anchor = getattr(m, "sentence", "")[:300]
    publisher = item.get("publisher", "")
    action_type = (item.get("action") or {}).get("kind", "")
    return {
        "subject": (item.get("semanticSubject") or "")[:MAX_TOPIC],
        "need": need[:MAX_TOPIC],
        "strategy": (item.get("_strategy") or "")[:64],
        "entities": sorted(entities)[:16],
        "publisher": publisher[:64],
        "action_type": action_type[:64],
        "personal_anchor": anchor,
    }


def record_associations(db, kind, artifact_id, item):
    """Store the meaningful associations for one post."""
    ensure(db)
    a = associations_from_item(item)
    db.execute(
        "INSERT INTO feedback_associations VALUES(?,?,?,?,?,?,?,?,?) "
        "ON CONFLICT(artifact_kind,artifact_id) DO UPDATE SET "
        "subject=excluded.subject,need=excluded.need,strategy=excluded.strategy,"
        "entities=excluded.entities,publisher=excluded.publisher,"
        "action_type=excluded.action_type,personal_anchor=excluded.personal_anchor",
        (kind, artifact_id, a["subject"], a["need"], a["strategy"],
         json.dumps(a["entities"], separators=(",", ":")), a["publisher"],
         a["action_type"], a["personal_anchor"]))


def associations(db, kind, artifact_id):
    """Read the stored associations for one post, or None."""
    row = db.execute(
        "SELECT subject,need,strategy,entities,publisher,action_type,personal_anchor "
        "FROM feedback_associations WHERE artifact_kind=? AND artifact_id=?",
        (kind, artifact_id)).fetchone()
    if row is None:
        return None
    try:
        entities = json.loads(row[3])
    except ValueError:
        entities = []
    return dict(subject=row[0], need=row[1], strategy=row[2],
                entities=entities, publisher=row[4], action_type=row[5],
                personal_anchor=row[6])


def _ack(scope, meta, event_id, applied, feedback_revision):
    return dict(schema_version=1, kind="ack", scope=scope,
                data=dict(event_id=event_id, applied=applied,
                          current_watermark=meta["next_sequence"] - 1,
                          feedback_revision=feedback_revision))


def apply_feedback(db, scope, envelope):
    """Apply one validated feedback envelope; return the ack envelope.

    Fails closed on unknown fields, wrong scope/epoch, unknown or stale
    artifact revision, CAS mismatch on previous_feedback_revision, and
    future-dated events. Identical replay of a committed event_id returns
    applied=False without changing state; the same event_id with a
    different payload is a stale_revision refusal.
    """
    scope, meta, now = pub._context(db, scope)
    ensure(db)
    pub._exact(envelope, ("schema_version", "kind", "scope", "data"))
    require(type(envelope["schema_version"]) is int and envelope["schema_version"] == 1
            and envelope["kind"] == "feedback")
    require(envelope["scope"] == scope, "stale_epoch")
    data = envelope["data"]
    pub._clean(data)
    require(type(data) is dict and pub._validator("feedback").is_valid(data))
    kind, artifact_id = data["artifact_kind"], ident(data["artifact_id"])
    action = data["action"]
    require(action in (FEED_ACTIONS if kind == "feed_post" else IDEA_ACTIONS))
    if kind == "feed_post":
        require(action not in ("accept", "clear_interest"))
    occurred = timestamp_ms(data["occurred_at"])
    require(occurred <= now + CLOCK_SKEW_MS)
    digest = _digest(data)
    prior = db.execute("SELECT digest FROM feedback_events WHERE event_id=?",
                       (data["event_id"],)).fetchone()
    if prior is not None:
        require(prior[0] == digest, "stale_revision")
        state = _state_row(db, kind, artifact_id)
        return _ack(scope, meta, data["event_id"], False,
                    state[1] if state else None)
    live = db.execute(
        "SELECT revision FROM publication_artifacts WHERE entity_kind=? AND id=?",
        (kind, artifact_id)).fetchone()
    require(live is not None and live[0] == data["revision"], "stale_revision")
    payload_row = db.execute(
        "SELECT payload FROM publication_revisions WHERE entity_kind=? AND id=? AND revision=?",
        (kind, artifact_id, live[0])).fetchone()
    require(payload_row is not None, "stale_revision")
    payload = json.loads(payload_row[0])
    topic = payload.get("title") if type(payload.get("title")) is str else ""
    topic = " ".join(topic.split())[:MAX_TOPIC]
    require(bool(topic))
    category = payload.get("category") if type(payload.get("category")) is str else "other"
    state = _state_row(db, kind, artifact_id)
    current_revision = state[1] if state else None
    require(data["previous_feedback_revision"] == current_revision, "stale_revision")
    reaction = state[3] if state else "none"
    dismissed = state[4] if state else 0
    interest = state[5] if state else "none"
    discussed = state[6] if state else 0
    if action in ("like", "love", "dislike"):
        reaction = action
    elif action == "clear_reaction":
        reaction = "none"
    elif action == "dismiss":
        dismissed = 1
    elif action == "restore":
        dismissed = 0
    elif action == "discuss":
        discussed = 1
    elif action == "accept":
        interest = "accepted"
    elif action == "clear_interest":
        interest = "none"
    if kind == "feed_post":
        interest = "none"
    state_id = state[0] if state else "fb." + new_id()
    revision = new_id()
    epoch = scope["authorization_epoch"]
    db.execute(
        "INSERT INTO feedback_state VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?) "
        "ON CONFLICT(artifact_kind,artifact_id) DO UPDATE SET "
        "revision=excluded.revision,artifact_revision=excluded.artifact_revision,"
        "reaction=excluded.reaction,dismissed=excluded.dismissed,"
        "interest=excluded.interest,discussed=excluded.discussed,"
        "topic_label=excluded.topic_label,category=excluded.category,"
        "updated_ms=excluded.updated_ms,authorization_epoch=excluded.authorization_epoch",
        (kind, artifact_id, state_id, revision, live[0], reaction, dismissed,
         interest, discussed, topic, category, now, epoch))
    db.execute("INSERT INTO feedback_events VALUES(?,?,?,?,?,?,?,?,?,?,?)",
               (data["event_id"], digest, kind, artifact_id, live[0], action,
                topic, category, occurred, now, epoch))
    return _ack(scope, meta, data["event_id"], True, revision)


def delete_feedback(db, scope, artifact_kind, artifact_id):
    """Remove every trace of feedback for one artifact (deletion path)."""
    pub._context(db, scope)
    ensure(db)
    require(artifact_kind in ("feed_post", "idea_proposal"))
    ident(artifact_id)
    db.execute("DELETE FROM feedback_events WHERE artifact_kind=? AND artifact_id=?",
               (artifact_kind, artifact_id))
    db.execute("DELETE FROM feedback_state WHERE artifact_kind=? AND artifact_id=?",
               (artifact_kind, artifact_id))
    # Associations carry a personal anchor: deletion removes them too.
    db.execute("DELETE FROM feedback_associations WHERE artifact_kind=? "
               "AND artifact_id=?", (artifact_kind, artifact_id))


def taste_profile(db, scope, *, now_ms=None):
    """Derive the current taste profile from feedback state, oldest first.

    Latest state per post decides its signal, so clear/restore genuinely
    removes influence and a later delete overrides an earlier like.
    """
    _scope, _meta, observed = pub._context(db, scope)
    ensure(db)
    now = observed if now_ms is None else now_ms
    profile = feed_algorithm.TasteProfile()
    rows = db.execute(
        "SELECT reaction,dismissed,discussed,topic_label,category,updated_ms,artifact_id "
        "FROM feedback_state WHERE artifact_kind='feed_post' "
        "ORDER BY updated_ms,artifact_id").fetchall()
    for reaction, dismissed, discussed, topic, category, updated, artifact_id in rows:
        # A retracted post's positive signal dies with it; a dismissal
        # keeps suppressing close duplicates so dedup cannot resurrect it.
        if not (dismissed or reaction == "dislike") and db.execute(
                "SELECT 1 FROM publication_artifacts WHERE "
                "entity_kind='feed_post' AND id=?",
                (artifact_id,)).fetchone() is None:
            continue
        assoc = associations(db, "feed_post", artifact_id) or {}
        # Learn the underlying need and entities too, not just
        # the headline alone.
        topics = [topic]
        if assoc.get("need"):
            topics.append(assoc["need"])
        topics += assoc.get("entities") or ()
        if dismissed or reaction == "dislike":
            # Suppress by a stable key so a minor headline change
            # cannot resurface a dismissed post.
            keys = [topic, feed_algorithm.suppression_key(topic, category, assoc)]
            profile.delete(keys)
            continue
        if reaction == "love":
            profile.like(topics)
            profile.like(topics)
        elif reaction == "like":
            profile.like(topics)
        if discussed:
            # Opening the composer is a weak extra signal, not
            # the strongest durable preference.
            profile.weak_engage(topics)
        node = profile._find(topic)
        if node is not None:
            node.age_days = max(0.0, (now - updated) / 86400000.0)
    return profile


def past_post_texts(db, *, limit=50):
    """Bounded recent post title+body texts for repeat suppression."""
    rows = db.execute(
        "SELECT payload FROM publication_revisions WHERE entity_kind='feed_post' "
        "ORDER BY sequence DESC LIMIT ?", (limit,)).fetchall()
    texts = []
    for (payload,) in rows:
        entity = json.loads(payload)
        texts.append((entity.get("title", "") + " " + entity.get("body", ""))[:2000])
    return texts


def published_history(db, *, limit=24, exclude_ids=()):
    """Live published posts (newest first) for novelty/dedup.

    Title + bounded body excerpt only: enough for the pre-acceptance
    repeat check and for the model exclusion list, never full text.
    Superseded revisions are excluded (live artifact join), as are
    ``exclude_ids`` (this slot's own previous posts being recomposed).
    """
    rows = db.execute(
        "SELECT a.id, r.payload FROM publication_artifacts a "
        "JOIN publication_revisions r ON r.entity_kind=a.entity_kind "
        "AND r.id=a.id AND r.revision=a.revision "
        "WHERE a.entity_kind='feed_post' ORDER BY a.sequence DESC "
        "LIMIT ?", (limit + len(tuple(exclude_ids)),)).fetchall()
    excluded = set(exclude_ids or ())
    history, seen = [], set()
    for post_id, payload in rows:
        if post_id in excluded or len(history) >= limit:
            continue
        entity = json.loads(payload)
        title = (entity.get("title") or "").strip()
        if not title or title.casefold() in seen:
            continue
        seen.add(title.casefold())
        history.append(dict(title=title[:160],
                            body=(entity.get("body") or "")[:600]))
    return history


def signed_feedback(store, *, method, route, headers, body, routed_identity,
                    outer_verified, read_state):
    """Authenticated /v1/feedback operation, mirroring reads.signed_read.

    read_state(db, scope) returns (settings, high_watermark); feedback is
    refused unless personalization and the relevant surface are enabled.
    The ack is schema-validated and signed before it leaves.
    """
    from .reads import _check, _unique, _reject, _validator
    require(route == "/v1/feedback")
    admission = store.reserve_request(method=method, route=route, headers=headers,
                                      body=body, routed_identity=routed_identity,
                                      outer_verified=outer_verified)
    try:
        envelope = json.loads(body.decode("utf-8"), object_pairs_hook=_unique,
                              parse_constant=_reject, parse_float=_reject)
    except (ValueError, RecursionError):
        raise Denied("invalid_request") from None
    _check(envelope)
    require(type(envelope) is dict and envelope.get("kind") == "feedback")
    require(_validator().is_valid(envelope))
    with store.operation(admission, body, envelope["scope"]) as db:
        scope = store.current_scope(db)
        settings, _high = read_state(db, scope.copy())
        require(settings.get("enabled") is True, "forbidden")
        flag = "feed_enabled" if envelope["data"]["artifact_kind"] == "feed_post" \
            else "ideas_enabled"
        require(settings.get(flag) is True, "forbidden")
        result = apply_feedback(db, scope, envelope)
        _check(result)
        require(_validator().is_valid(result), "admission_unavailable")
        payload = json.dumps(result, ensure_ascii=False, allow_nan=False,
                             separators=(",", ":")).encode()
        require(len(payload) <= MAX_REQUEST)
        response_headers = store.signed_response(db, admission, 200, payload)
        response_headers["Content-Type"] = "application/json"
    return response_headers, payload
