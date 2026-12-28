"""Durable Feed/Ideas publication and SyncPage reader (ADR-072-B, G3 candidate).

Every function borrows the caller's ScopeStore connection inside an already
open owner transaction (``ScopeStore.host_operation`` for trusted worker jobs,
``ScopeStore.operation`` for the authenticated /v1/sync route). Nothing here
opens a connection, begins/commits/rolls back, performs network/model/file
I/O, reads legacy state, or registers a route. A failure raised from any
function leaves the outer transaction to roll back everything it wrote.

Ports (required, never defaulted):
- verify_generation(db, scope, surface, generation, idempotency_key) -> True
  The G4 job/lease/run binding: verifies the lease CAS and that this exact
  local/remote run produced the output, and marks the job successful in the
  same transaction. Diagnostics must never pass.
- verify_evidence(db, scope, evidence_ref) -> True
  Pure same-DB check that the cited record revision is current, lineage is
  verified and the purpose permits synthesis (#73/#75 record ledger).

Not implemented here (explicit limits): preview publication, capability /
requirement and reviewed-template verification, generation_status rows,
retention compaction, outbox delivery, server-side snapshot client caps.
Unsupported inputs are rejected, never silently accepted.
"""
import hashlib
import hmac
import json
import math
import secrets
import sqlite3
from pathlib import Path
from zoneinfo import ZoneInfo

from .coco_worker import Denied, require, ident, new_id, stamp, timestamp_ms, b64, MAX_SEQUENCE, MAX_REQUEST

try:
    from personalization import feed_semantics as _feed_semantics
except ImportError:  # standalone host layout: seed-only posts fail closed
    _feed_semantics = None

SCHEMA_VERSION = 1
MAX_CANDIDATES = 8
MAX_SUPERSEDES = 16
MAX_PAGE_BYTES = 480 * 1024          # leaves headroom under the 512 KiB page cap
MAX_SCAN = 1000                      # rows certified per page, bounds work
LEASE_MS = 15 * 60 * 1000
CURSOR_MS = 5 * 60 * 1000
ARTIFACT_KINDS = ("feed_edition", "feed_post", "idea_proposal")
EVIDENCE_KINDS = ("feed_post", "idea_proposal")
SCHEMA_PATH = Path(__file__).resolve().parents[2] / "contracts/personalization/v1/schema.json"
_FORBIDDEN_CHARS = frozenset(
    [chr(c) for c in range(0x20) if c not in (0x09, 0x0A)] + [chr(c) for c in range(0x7F, 0xA0)]
    + [chr(c) for c in range(0x202A, 0x202F)] + [chr(c) for c in range(0x2066, 0x206A)])

# Migration inside the ScopeStore database.
# It does not touch scope/grant tables or user_version.
DDL = (
    """CREATE TABLE publication_meta(
        singleton INTEGER PRIMARY KEY CHECK(singleton=1),
        schema_version INTEGER NOT NULL,
        next_sequence INTEGER NOT NULL CHECK(next_sequence BETWEEN 1 AND 9007199254740992),
        cursor_key BLOB NOT NULL CHECK(length(cursor_key)=32),
        epoch_floor INTEGER NOT NULL CHECK(epoch_floor>=0),
        retained_floor INTEGER NOT NULL CHECK(retained_floor>=0))""",
    """CREATE TABLE publication_changes(
        sequence INTEGER PRIMARY KEY CHECK(sequence BETWEEN 1 AND 9007199254740991),
        transaction_id TEXT NOT NULL, transaction_start INTEGER NOT NULL, transaction_end INTEGER NOT NULL,
        operation TEXT NOT NULL CHECK(operation IN ('upsert','remove')),
        entity_kind TEXT NOT NULL, entity_id TEXT NOT NULL, revision TEXT NOT NULL,
        reason TEXT, removed_ms INTEGER, authorization_epoch INTEGER NOT NULL,
        CHECK(transaction_start<=sequence AND sequence<=transaction_end),
        CHECK((operation='remove')=(reason IS NOT NULL AND removed_ms IS NOT NULL)))""",
    "CREATE INDEX publication_change_entity ON publication_changes(entity_kind,entity_id,sequence)",
    "CREATE INDEX publication_change_tx ON publication_changes(transaction_id)",
    """CREATE TABLE publication_artifacts(
        entity_kind TEXT NOT NULL CHECK(entity_kind IN ('feed_edition','feed_post','idea_proposal')),
        id TEXT NOT NULL, revision TEXT NOT NULL,
        surface TEXT NOT NULL CHECK(surface IN ('feed','ideas')),
        sequence INTEGER NOT NULL REFERENCES publication_changes(sequence),
        PRIMARY KEY(entity_kind,id))""",
    """CREATE TABLE publication_revisions(
        entity_kind TEXT NOT NULL, id TEXT NOT NULL, revision TEXT NOT NULL, payload TEXT NOT NULL,
        sequence INTEGER NOT NULL UNIQUE REFERENCES publication_changes(sequence),
        PRIMARY KEY(entity_kind,id,revision))""",
    """CREATE TABLE publication_claims(
        claim_key TEXT PRIMARY KEY, entity_kind TEXT NOT NULL, id TEXT NOT NULL,
        FOREIGN KEY(entity_kind,id) REFERENCES publication_artifacts(entity_kind,id))""",
    """CREATE TABLE publication_hide_fences(
        entity_kind TEXT NOT NULL, id TEXT NOT NULL, revision TEXT NOT NULL,
        reason TEXT NOT NULL CHECK(reason IN ('deleted','revoked','expired','superseded','disabled')),
        sequence INTEGER NOT NULL REFERENCES publication_changes(sequence),
        PRIMARY KEY(entity_kind,id))""",
    """CREATE TABLE publication_receipts(
        idempotency_key TEXT PRIMARY KEY, surface TEXT NOT NULL CHECK(surface IN ('feed','ideas')),
        payload_digest TEXT NOT NULL, transaction_id TEXT NOT NULL UNIQUE,
        end_sequence INTEGER NOT NULL REFERENCES publication_changes(sequence),
        authorization_epoch INTEGER NOT NULL, created_ms INTEGER NOT NULL)""",
    """CREATE TABLE publication_outbox(
        transaction_id TEXT PRIMARY KEY,
        end_sequence INTEGER NOT NULL REFERENCES publication_changes(sequence),
        state TEXT NOT NULL CHECK(state IN ('pending','delivered')), created_ms INTEGER NOT NULL)""",
)

_VALIDATORS = {}


# --- shared context -----------------------------------------------------

def _has_table(db, name):
    return db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", (name,)).fetchone() is not None


def _scope_row(db):
    row = db.execute("""SELECT installation_id,principal_id,profile_id,scope_id,authorization_epoch,
        observed_ms FROM scope WHERE singleton=1""").fetchone()
    require(row is not None, "unavailable")
    scope = dict(installation_id=row[0], principal_id=row[1], profile_id=row[2], scope_id=row[3],
                 authorization_epoch=row[4])
    return scope, row[5]


def _meta(db):
    require(_has_table(db, "publication_meta"), "unavailable")
    row = db.execute("""SELECT schema_version,next_sequence,cursor_key,epoch_floor,retained_floor
        FROM publication_meta WHERE singleton=1""").fetchone()
    require(row is not None and row[0] == SCHEMA_VERSION, "unavailable")
    return dict(next_sequence=row[1], cursor_key=row[2], epoch_floor=row[3], retained_floor=row[4])


def _context(db, scope):
    """Caller-owned transaction, exact current scope, trusted fenced time."""
    require(isinstance(db, sqlite3.Connection) and db.in_transaction, "forbidden")
    require(db.execute("PRAGMA foreign_keys").fetchone()[0] == 1, "forbidden")
    current, observed = _scope_row(db)
    require(type(scope) is dict and type(scope.get("authorization_epoch")) is int
            and scope == current, "stale_epoch")
    # observed_ms was refreshed by the owner's scope/expiry check at the start
    # of this transaction; it is the trusted high-water, not caller input.
    return current, _meta(db), observed


def _grant_live(db, scope, ref, now):
    row = db.execute("""SELECT revision,source_id,authorization_epoch,operations,sensitivities,
        expires_ms,state FROM source_grants WHERE id=?""", (ref["grant_id"],)).fetchone()
    if row is None:
        return None
    revision, source_id, epoch, operations, sensitivities, expires_ms, state = row
    if not (state == "active" and revision == ref["grant_revision"] and source_id == ref["source_id"]
            and epoch == scope["authorization_epoch"] and "synthesize" in json.loads(operations)
            and (expires_ms is None or expires_ms > now)):
        return None
    return json.loads(sensitivities)


def _entitled(db, scope, kind, entity, now):
    if kind not in EVIDENCE_KINDS:
        return True
    if entity.get("expires_at") is not None and timestamp_ms(entity["expires_at"]) <= now:
        return False
    return all(_grant_live(db, scope, ref, now) is not None for ref in entity["sources"])


# --- legacy restatement class -------------------------------------------
# Deterministic local-rule posts and posts that merely restate their cited
# seed records were published before the anti-copy-paste guard existed.
# Generation rejects that class on write; the store rejects it too, on
# publish and on every sync read, so a legacy row can never be served
# again even before purge_legacy_restatements tombstones it.

# Retrieved developments: publisher channels type evidence "news";
# generic web discovery types by query intent. Either way the post is
# grounded in something external joined to a seed, never a restatement.
_EXTERNAL_CATEGORIES = frozenset((
    "news", "web", "programme", "opportunity", "official_notice",
    "forecast", "release"))
_EXTERNAL_SOURCES = frozenset(("web-search", "publisher-feeds"))
_SEED_CATEGORIES = frozenset((
    "email", "calendar", "messaging", "conversation", "conversations",
    "health", "home"))
# Mirror of feed_semantics.RETROSPECTIVE_CATEGORIES for the standalone
# fallback: diary/vault/agent-memory records are the owner's own
# history; a post grounded only in them is an internal digest.
_RETROSPECTIVE_CATEGORIES = frozenset((
    "vault", "journals", "agent_memory", "user_memory",
    "conversation", "conversations"))


def _strategy(db, entity_id):
    if not _has_table(db, "feed_post_strategy"):
        return None
    row = db.execute("SELECT strategy FROM feed_post_strategy "
                     "WHERE entity_kind='feed_post' AND id=?", (entity_id,)).fetchone()
    return row[0] if row else None


def legacy_restatement(db, entity):
    """True when a feed_post is the banned deterministic/restatement class.

    Deterministic (local_rule) posts are banned outright. Otherwise the
    post is judged against the evidence records it cites, with the same
    guard generation applies on write: a post grounded in an external
    development (publisher/web evidence) is synthesis, never a
    restatement; a post whose cited records cannot be resolved cannot be
    proven a restatement and is left to entitlement checks.
    """
    if not isinstance(entity, dict) or not entity.get("sources"):
        return False
    strategy = _strategy(db, entity.get("id"))
    if strategy == "local_rule":
        return True
    if strategy == "publisher" or not _has_table(db, "evidence_records"):
        return False
    cited = []
    for ref in entity["sources"]:
        if not isinstance(ref, dict):
            return False
        row = db.execute("SELECT category,text,source_id FROM evidence_records WHERE id=?",
                         (ref.get("record_id"),)).fetchone()
        if row is None:
            return False
        cited.append(dict(category=row[0], text=row[1], source_id=row[2],
                          record_id=ref.get("record_id")))
    if any(c["category"] in _EXTERNAL_CATEGORIES
           or c["source_id"] in _EXTERNAL_SOURCES for c in cited):
        return False
    if _feed_semantics is None:
        # Standalone layout: retrospective internal records join the
        # seed categories, fail closed like the full classifier.
        return all(c["category"] in _SEED_CATEGORIES
                   or c["category"] in _RETROSPECTIVE_CATEGORIES
                   for c in cited)
    return (_feed_semantics.is_restatement(
                entity.get("title"), entity.get("body"), cited)
            or _feed_semantics.is_internal_digest(
                entity.get("title"), entity.get("body"), cited))


def _edition_dead(db, entity):
    """Edition whose every post is fenced, gone, or legacy-banned."""
    post_ids = entity.get("post_ids") or []
    if not post_ids:
        return True
    for post_id in post_ids:
        row = db.execute("""SELECT a.revision,r.payload FROM publication_artifacts a
            JOIN publication_revisions r ON r.entity_kind=a.entity_kind
              AND r.id=a.id AND r.revision=a.revision
            WHERE a.entity_kind='feed_post' AND a.id=?""", (post_id,)).fetchone()
        if row is not None and not legacy_restatement(db, json.loads(row[1])):
            return False
    return True


def _allocate(db, meta, count):
    start = meta["next_sequence"]
    end = start + count - 1
    require(count > 0 and end <= MAX_SEQUENCE, "unavailable")
    updated = db.execute("UPDATE publication_meta SET next_sequence=? WHERE singleton=1 AND next_sequence=?",
                         (end + 1, start))
    require(updated.rowcount == 1, "unavailable")
    meta["next_sequence"] = end + 1
    return start, end


def _tombstone(db, kind, entity_id, reason, sequence):
    row = db.execute("SELECT revision FROM publication_artifacts WHERE entity_kind=? AND id=?",
                     (kind, entity_id)).fetchone()
    require(row is not None, "stale_revision")
    db.execute("DELETE FROM publication_claims WHERE entity_kind=? AND id=?", (kind, entity_id))
    # Feedback influence dies with the artifact: a purged/superseded post
    # must not keep steering taste (deletion propagation). The ledger is
    # additive, so older stores may not have its tables yet.
    if _has_table(db, "feedback_state"):
        db.execute("DELETE FROM feedback_state WHERE artifact_kind=? AND artifact_id=?",
                   (kind, entity_id))
        db.execute("DELETE FROM feedback_events WHERE artifact_kind=? AND artifact_id=?",
                   (kind, entity_id))
    if _has_table(db, "feedback_associations"):
        db.execute("DELETE FROM feedback_associations "
                   "WHERE artifact_kind=? AND artifact_id=?", (kind, entity_id))
    if _has_table(db, "feed_post_strategy"):
        db.execute("DELETE FROM feed_post_strategy WHERE entity_kind=? AND id=?",
                   (kind, entity_id))
    # Purge every stored revision: removed bytes never return from history.
    db.execute("DELETE FROM publication_revisions WHERE entity_kind=? AND id=?", (kind, entity_id))
    db.execute("DELETE FROM publication_artifacts WHERE entity_kind=? AND id=?", (kind, entity_id))
    db.execute("INSERT INTO publication_hide_fences VALUES(?,?,?,?,?)",
               (kind, entity_id, row[0], reason, sequence))
    return row[0]


# --- migration ----------------------------------------------------------

def migrate(db):
    """One-time proposed migration, run by the owner inside host_operation."""
    require(isinstance(db, sqlite3.Connection) and db.in_transaction, "forbidden")
    require(_has_table(db, "scope") and _has_table(db, "source_grants"), "unavailable")
    require(not _has_table(db, "publication_meta"), "unavailable")
    for statement in DDL:
        db.execute(statement)
    db.execute("INSERT INTO publication_meta VALUES(1,?,1,?,0,0)", (SCHEMA_VERSION, secrets.token_bytes(32)))


# --- validation ---------------------------------------------------------

def _validator(kind):
    if kind not in _VALIDATORS:
        try:
            from jsonschema import Draft202012Validator, FormatChecker
            schema = json.loads(SCHEMA_PATH.read_text(encoding="utf-8"))
            target = {"$ref": "#/$defs/" + kind} if kind != "envelope" else {"oneOf": schema["oneOf"]}
            _VALIDATORS[kind] = Draft202012Validator(dict(target, **{"$defs": schema["$defs"]}),
                                                     format_checker=FormatChecker())
        except (ImportError, OSError, ValueError, KeyError):
            raise Denied("unavailable") from None
    return _VALIDATORS[kind]


def _clean(value):
    if type(value) is str:
        require(not (set(value) & _FORBIDDEN_CHARS))
    elif type(value) is float:
        require(math.isfinite(value))
    elif type(value) is dict:
        for key, item in value.items():
            require(type(key) is str)
            _clean(item)
    elif type(value) is list:
        for item in value:
            _clean(item)
    else:
        require(value is None or type(value) in (bool, int))


def _entity(kind, value):
    _clean(value)
    require(type(value) is dict and _validator(kind).is_valid(value))
    for field in ("created_at", "expires_at"):
        if value.get(field) is not None:
            timestamp_ms(value[field])
    return value


def _exact(value, keys):
    require(type(value) is dict and set(value) == set(keys))
    return value


def _generation(value):
    _exact(value, ("inference_mode", "provider_id", "model_id", "generation_run_id"))
    require(value["inference_mode"] in ("local", "remote"))
    for key in ("provider_id", "model_id", "generation_run_id"):
        ident(value[key])
    return value


def _bound_to(entity, generation):
    require(all(entity[key] == generation[key] for key in generation))


def _validate_publication(publication):
    require(type(publication) is dict and publication.get("surface") in ("feed", "ideas"))
    surface = publication["surface"]
    if surface == "feed":
        _exact(publication, ("surface", "idempotency_key", "generation", "edition", "posts", "supersedes"))
    else:
        _exact(publication, ("surface", "idempotency_key", "generation", "proposals", "supersedes"))
    ident(publication["idempotency_key"])
    generation = _generation(publication["generation"])
    try:
        encoded = json.dumps(publication, sort_keys=True, separators=(",", ":"),
                             ensure_ascii=False, allow_nan=False).encode("utf-8")
    except (TypeError, ValueError):
        raise Denied("invalid_request") from None
    require(len(encoded) <= MAX_REQUEST)
    supersedes = publication["supersedes"]
    require(type(supersedes) is list and len(supersedes) <= MAX_SUPERSEDES)
    allowed = ("feed_edition", "feed_post") if surface == "feed" else ("idea_proposal",)
    removals = []
    for item in supersedes:
        _exact(item, ("entity_kind", "id"))
        require(item["entity_kind"] in allowed)
        removals.append((item["entity_kind"], ident(item["id"])))
    require(len(set(removals)) == len(removals))

    upserts = []
    if surface == "feed":
        edition = _entity("feed_edition", publication["edition"])
        _bound_to(edition, generation)
        try:
            ZoneInfo(edition["timezone"])
        except (ValueError, KeyError, OSError):
            raise Denied("invalid_request") from None
        posts = publication["posts"]
        require(type(posts) is list and 1 <= len(posts) <= MAX_CANDIDATES)
        posts = [_entity("feed_post", post) for post in posts]
        require(edition["post_ids"] == [post["id"] for post in posts])
        require(all(post["edition_id"] == edition["id"] for post in posts))
        upserts.append(("feed_edition", edition, "feed:slot:" + edition["slot_key"]))
        upserts += [("feed_post", post, "feed:semantic:" + post["semantic_key"]) for post in posts]
    else:
        proposals = publication["proposals"]
        require(type(proposals) is list and 1 <= len(proposals) <= MAX_CANDIDATES)
        for proposal in proposals:
            _entity("idea_proposal", proposal)
            _bound_to(proposal, generation)
            # No capability ledger or reviewed-template authority exists yet.
            require(proposal["requirements"] == [])
            require(proposal["execution_offer"]["mode"] in ("user_authored", "unavailable"))
            upserts.append(("idea_proposal", proposal, "ideas:semantic:" + proposal["semantic_key"]))
    for _kind, entity, _claim in upserts:
        # Preview publication is not implemented: no dangling references.
        require(entity.get("preview_ids", []) == [])
    require(len({(k, e["id"]) for k, e, _ in upserts}) == len(upserts))
    require(len({claim for _, _, claim in upserts}) == len(upserts))
    require(not ({(k, e["id"]) for k, e, _ in upserts} & set(removals)))
    return surface, generation, upserts, removals, hashlib.sha256(encoded).hexdigest()


# --- publication --------------------------------------------------------

def _receipt(row, applied):
    return dict(idempotency_key=row[0], surface=row[1], transaction_id=row[3],
                transaction_end_sequence=row[4], authorization_epoch=row[5], applied=applied)


def publish(db, scope, publication, *, verify_generation, verify_evidence):
    """Atomically publish one verified Feed edition or Ideas batch.

    Revalidates scope, every cited grant (exact id/revision/source, active,
    current epoch, 'synthesize', unexpired) and the required ports in the
    caller's transaction, then writes artifacts, claims, change rows sharing
    one transaction_id/end sequence, supersede tombstones, receipt and outbox.
    Identical replay of a committed idempotency key returns its receipt.
    """
    require(callable(verify_generation) and callable(verify_evidence), "unavailable")
    scope, meta, now = _context(db, scope)
    surface, generation, upserts, removals, digest = _validate_publication(publication)
    key = publication["idempotency_key"]
    prior = db.execute("SELECT * FROM publication_receipts WHERE idempotency_key=?", (key,)).fetchone()
    if prior is not None:
        require(prior[1] == surface and prior[2] == digest, "stale_revision")
        return _receipt(prior, False)

    removed = {}
    for kind, entity_id in removals:
        live = db.execute("SELECT revision FROM publication_artifacts WHERE entity_kind=? AND id=?",
                          (kind, entity_id)).fetchone()
        require(live is not None, "stale_revision")
        removed[(kind, entity_id)] = live[0]
    for kind, entity, claim in upserts:
        require(db.execute("SELECT 1 FROM publication_hide_fences WHERE entity_kind=? AND id=?",
                           (kind, entity["id"])).fetchone() is None, "stale_revision")
        live = db.execute("SELECT revision FROM publication_artifacts WHERE entity_kind=? AND id=?",
                          (kind, entity["id"])).fetchone()
        require(live is None or live[0] != entity["revision"], "stale_revision")
        # The store itself refuses the legacy deterministic/restatement
        # class, whoever the caller is: generation's guard is not the
        # only gate, and a banned post must never enter (or re-enter).
        require(kind != "feed_post" or not legacy_restatement(db, entity),
                "invalid_request")
        owner = db.execute("SELECT entity_kind,id FROM publication_claims WHERE claim_key=?", (claim,)).fetchone()
        require(owner is None or tuple(owner) == (kind, entity["id"]) or tuple(owner) in removed,
                "stale_revision")
        if kind in EVIDENCE_KINDS:
            for ref in entity["sources"]:
                sensitivities = _grant_live(db, scope, ref, now)
                require(sensitivities is not None, "forbidden")
                # Offline text only when every cited grant is ordinary-only.
                require(not entity["offline_display_allowed"] or sensitivities == ["ordinary"])
                require(verify_evidence(db, scope, dict(ref)) is True, "forbidden")
            if entity["expires_at"] is not None:
                require(timestamp_ms(entity["expires_at"]) > now)
    require(verify_generation(db, scope, surface, dict(generation), key) is True, "forbidden")

    start, end = _allocate(db, meta, len(upserts) + len(removals))
    transaction_id = new_id()
    epoch = scope["authorization_epoch"]
    sequence = start
    planned = []
    for kind, entity, claim in upserts:
        db.execute("INSERT INTO publication_changes VALUES(?,?,?,?,'upsert',?,?,?,NULL,NULL,?)",
                   (sequence, transaction_id, start, end, kind, entity["id"], entity["revision"], epoch))
        planned.append((sequence, kind, entity, claim))
        sequence += 1
    for kind, entity_id in removals:
        db.execute("INSERT INTO publication_changes VALUES(?,?,?,?,'remove',?,?,?,'superseded',?,?)",
                   (sequence, transaction_id, start, end, kind, entity_id, removed[(kind, entity_id)], now, epoch))
        _tombstone(db, kind, entity_id, "superseded", sequence)
        sequence += 1
    for sequence, kind, entity, claim in planned:
        payload = json.dumps(entity, separators=(",", ":"), ensure_ascii=False, allow_nan=False)
        db.execute("INSERT INTO publication_revisions VALUES(?,?,?,?,?)",
                   (kind, entity["id"], entity["revision"], payload, sequence))
        db.execute("""INSERT INTO publication_artifacts VALUES(?,?,?,?,?)
            ON CONFLICT(entity_kind,id) DO UPDATE SET revision=excluded.revision,sequence=excluded.sequence""",
                   (kind, entity["id"], entity["revision"], surface, sequence))
        db.execute("DELETE FROM publication_claims WHERE entity_kind=? AND id=? AND claim_key<>?",
                   (kind, entity["id"], claim))
        db.execute("INSERT OR IGNORE INTO publication_claims VALUES(?,?,?)", (claim, kind, entity["id"]))
    db.execute("INSERT INTO publication_receipts VALUES(?,?,?,?,?,?,?)",
               (key, surface, digest, transaction_id, end, epoch, now))
    db.execute("INSERT INTO publication_outbox VALUES(?,?,'pending',?)", (transaction_id, end, now))
    return dict(idempotency_key=key, surface=surface, transaction_id=transaction_id,
                transaction_end_sequence=end, authorization_epoch=epoch, applied=True)


def publish_status(db, scope, status):
    """Publish one generation_status entity: a change row plus its revision.

    Statuses cite no evidence, so they never get artifact, claim or fence rows
    (the artifact CHECK covers only feed/idea kinds) and are never superseded;
    each new revision simply rides the delta, and snapshots keep the latest
    per (kind, id). Identical revision replay is a no-op. Rides the caller's
    already-open transaction, like every other function here.
    """
    scope, meta, now = _context(db, scope)
    kind = "generation_status"
    require(isinstance(status, dict) and status.get("surface") in ("feed", "ideas")
            and status.get("id") == "generation-" + status["surface"]
            and isinstance(status.get("revision"), str) and status["revision"], "unavailable")
    entity_id, revision = status["id"], status["revision"]
    if db.execute("SELECT 1 FROM publication_revisions WHERE entity_kind=? AND id=? AND revision=?",
                  (kind, entity_id, revision)).fetchone() is not None:
        return dict(entity_kind=kind, id=entity_id, revision=revision, applied=False)
    start, end = _allocate(db, meta, 1)
    transaction_id = new_id()
    epoch = scope["authorization_epoch"]
    db.execute("INSERT INTO publication_changes VALUES(?,?,?,?,'upsert',?,?,?,NULL,NULL,?)",
               (start, transaction_id, start, end, kind, entity_id, revision, epoch))
    payload = json.dumps(status, separators=(",", ":"), ensure_ascii=False, allow_nan=False)
    db.execute("INSERT INTO publication_revisions VALUES(?,?,?,?,?)",
               (kind, entity_id, revision, payload, start))
    return dict(entity_kind=kind, id=entity_id, revision=revision, applied=True)


# --- authorization invalidation (ScopeStore invalidate port) -------------

_REASONS = {"source_revoked": "revoked", "expiry": "expired"}


def invalidate(db, old_epoch, new_epoch, reason, grant_ids, enrollment_ids):
    """ScopeStore.invalidate hook, run inside its epoch transition.

    Re-evaluates every stored artifact revision against the current grant
    rows: unauthorized historical revisions are purged, unauthorized current
    artifacts are tombstoned (plus editions left without any live post), all
    in one change transaction. Still-authorized rows are retained. Moves the
    delta epoch floor so pre-rotation watermarks must re-snapshot.
    """
    require(isinstance(db, sqlite3.Connection) and db.in_transaction, "forbidden")
    if not _has_table(db, "publication_meta"):
        return  # publication never migrated: no publication state exists
    scope, now = _scope_row(db)
    require(scope["authorization_epoch"] == new_epoch and new_epoch > old_epoch, "stale_epoch")
    _purge(db, scope, now, _REASONS.get(reason, "revoked"), frozenset())


def retract_records(db, scope, records):
    """Purge withdrawn (source, record) pairs in the collector's transaction."""
    scope, _, now = _context(db, scope)
    if records:
        _purge(db, scope, now, "deleted", frozenset(records))


def _purge(db, scope, now, tombstone_reason, records):
    new_epoch = scope["authorization_epoch"]
    meta = _meta(db)
    current = {(k, i): r for k, i, r in db.execute(
        "SELECT entity_kind,id,revision FROM publication_artifacts")}
    doomed = []
    for kind, entity_id, revision, payload in db.execute(
            "SELECT entity_kind,id,revision,payload FROM publication_revisions").fetchall():
        if kind not in EVIDENCE_KINDS:
            continue
        entity = json.loads(payload)
        if records:
            if not any((ref['source_id'], ref['record_id']) in records for ref in entity['sources']):
                continue
        elif _entitled(db, scope, kind, entity, now):
            continue
        if current.get((kind, entity_id)) == revision:
            doomed.append((kind, entity_id))
        else:
            db.execute("DELETE FROM publication_revisions WHERE entity_kind=? AND id=? AND revision=?",
                       (kind, entity_id, revision))
    dead_posts = {i for k, i in doomed if k == "feed_post"}
    live_posts = {i for (k, i) in current if k == "feed_post"} - dead_posts
    for (kind, entity_id), revision in current.items():
        if kind != "feed_edition":
            continue
        payload = db.execute("SELECT payload FROM publication_revisions WHERE entity_kind=? AND id=? AND revision=?",
                             (kind, entity_id, revision)).fetchone()
        if payload is None or not (set(json.loads(payload[0])["post_ids"]) & live_posts):
            doomed.append((kind, entity_id))
    doomed = list(dict.fromkeys(doomed))
    if doomed:
        start, end = _allocate(db, meta, len(doomed))
        transaction_id = new_id()
        for offset, (kind, entity_id) in enumerate(doomed):
            sequence = start + offset
            db.execute("INSERT INTO publication_changes VALUES(?,?,?,?,'remove',?,?,?,?,?,?)",
                       (sequence, transaction_id, start, end, kind, entity_id, current[(kind, entity_id)],
                        tombstone_reason, now, new_epoch))
            _tombstone(db, kind, entity_id, tombstone_reason, sequence)
        db.execute("INSERT INTO publication_outbox VALUES(?,?,'pending',?)", (transaction_id, end, now))
    if not records:
        db.execute("UPDATE publication_meta SET epoch_floor=? WHERE singleton=1", (meta["next_sequence"] - 1,))


def purge_legacy_restatements(db, scope, *, dry_run=False):
    """Tombstone every live legacy deterministic/restatement feed post.

    One transaction in the caller's host_operation: remove change rows
    (so delta sync propagates the deletions to devices that already hold
    the posts), hide fences (so no snapshot, replay or re-publish can
    resurrect them), revision/claim/feedback purge via _tombstone, and
    tombstones for editions left without a live post. Historical
    revisions of the banned class under a still-live post are deleted.
    Idempotent: a clean store allocates no sequences. dry_run reports
    what would go without writing. Returns the doomed ids.
    """
    scope, meta, now = _context(db, scope)
    current = {(k, i): r for k, i, r in db.execute(
        "SELECT entity_kind,id,revision FROM publication_artifacts")}
    doomed_posts, stale_revisions = [], []
    for kind, entity_id, revision, payload in db.execute(
            "SELECT entity_kind,id,revision,payload FROM publication_revisions "
            "WHERE entity_kind='feed_post'").fetchall():
        if not legacy_restatement(db, json.loads(payload)):
            continue
        if current.get((kind, entity_id)) == revision:
            doomed_posts.append(entity_id)
        else:
            stale_revisions.append((entity_id, revision))
    live_posts = {i for (k, i) in current if k == "feed_post"} - set(doomed_posts)
    doomed_editions = []
    for (kind, entity_id), revision in current.items():
        if kind != "feed_edition":
            continue
        row = db.execute("SELECT payload FROM publication_revisions "
                         "WHERE entity_kind=? AND id=? AND revision=?",
                         (kind, entity_id, revision)).fetchone()
        if row is None or not (set(json.loads(row[0])["post_ids"]) & live_posts):
            doomed_editions.append(entity_id)
    result = dict(posts=sorted(doomed_posts), editions=sorted(doomed_editions),
                  stale_revisions=len(stale_revisions), applied=False)
    if dry_run or not (doomed_posts or doomed_editions or stale_revisions):
        return result
    for entity_id, revision in stale_revisions:
        db.execute("DELETE FROM publication_revisions "
                   "WHERE entity_kind='feed_post' AND id=? AND revision=?",
                   (entity_id, revision))
    doomed = [("feed_post", i) for i in doomed_posts] + \
             [("feed_edition", i) for i in doomed_editions]
    if doomed:
        start, end = _allocate(db, meta, len(doomed))
        transaction_id = new_id()
        epoch = scope["authorization_epoch"]
        for offset, (kind, entity_id) in enumerate(doomed):
            sequence = start + offset
            db.execute("INSERT INTO publication_changes VALUES(?,?,?,?,'remove',?,?,?,?,?,?)",
                       (sequence, transaction_id, start, end, kind, entity_id,
                        current[(kind, entity_id)], "deleted", now, epoch))
            _tombstone(db, kind, entity_id, "deleted", sequence)
        db.execute("INSERT INTO publication_outbox VALUES(?,?,'pending',?)",
                   (transaction_id, end, now))
        result["transaction_end_sequence"] = end
    result["applied"] = True
    return result


# --- hero backfill / honest ageing for already-published posts -----------
# Updates must apply backwards: a publisher post published before its
# feed carried a thumbnail (or before thumbnails existed) keeps showing
# picture-less forever, because the composition-time backfill can only
# fire inside the article's freshness window. This maintenance pass
# revises the SAME post (same id, edition, text, created_at, sources)
# with the validated hero its channel feed now carries, and gives every
# picture-less publisher post that has no source image an honest
# expires_at instead of eternal life. It is not new content: no
# freshness gate is loosened and nothing is re-dated.

_HERO_AGEING_MS = 7 * 24 * 3600 * 1000


def _pictureless_publisher_block(entity):
    for block in entity.get("blocks") or []:
        if (isinstance(block, dict)
                and block.get("kind") == "publisher_article"
                and block.get("destination")
                and not block.get("imageURL")):
            return block
    return None


def backfill_hero_images(db, scope, image_by_destination, *, dry_run=False):
    """Revise live picture-less publisher posts backwards, in one tx.

    ``image_by_destination`` maps a post block's destination URL to a
    thumbnail URL the caller already validated against that channel's
    CDN allowlist (publisher_feeds.hero_images); structurally invalid
    URLs are refused here too. Posts whose destination has no image
    keep their picture-less block but gain expires_at (created + 7d,
    at least a day from now) when they had none, so an old post ages
    out honestly instead of posing as current forever. Same post id
    and edition: delta sync upserts the revision onto devices that
    already hold the post. Idempotent; dry_run writes nothing.
    """
    scope, meta, now = _context(db, scope)
    images = image_by_destination or {}
    hero, aged, no_image, revisions = [], [], [], []
    for entity_id, revision, payload in db.execute(
            """SELECT a.id,a.revision,r.payload FROM publication_artifacts a
               JOIN publication_revisions r ON r.entity_kind=a.entity_kind
                 AND r.id=a.id AND r.revision=a.revision
               WHERE a.entity_kind='feed_post' ORDER BY a.sequence""").fetchall():
        entity = json.loads(payload)
        block = _pictureless_publisher_block(entity)
        if block is None:
            # Already has a hero: only honest ageing can still be owed
            # (published before expires_at existed, so it would live
            # forever while new news posts expire in a day).
            if entity.get("expires_at") is not None or not any(
                    isinstance(b, dict)
                    and b.get("kind") == "publisher_article"
                    for b in entity.get("blocks") or []):
                continue
            block = {}
        if legacy_restatement(db, entity):
            continue
        if not _entitled(db, scope, "feed_post", entity, now):
            continue
        image = images.get(block.get("destination")) or ""
        if image and _feed_semantics is not None and not \
                _feed_semantics.feed_discovery.valid_image_url(image):
            image = ""
        updated = json.loads(payload)
        changed = False
        if image:
            for candidate in updated.get("blocks") or []:
                if (isinstance(candidate, dict)
                        and candidate.get("kind") == "publisher_article"
                        and candidate.get("destination") == block["destination"]
                        and not candidate.get("imageURL")):
                    candidate["imageURL"] = image
                    changed = True
            hero.append(entity_id)
        if updated.get("expires_at") is None:
            created = timestamp_ms(updated["created_at"])
            updated["expires_at"] = stamp(
                max(created + _HERO_AGEING_MS, now + 24 * 3600 * 1000))
            changed = True
            aged.append(entity_id)
            if not image and block:
                # Picture-less and the feed carries no source image;
                # a later pass reports nothing (idempotent).
                no_image.append(entity_id)
        if changed:
            updated["revision"] = new_id()
            _entity("feed_post", updated)
            revisions.append(updated)
    result = dict(hero=sorted(hero), aged=sorted(aged),
                  no_image=sorted(no_image), applied=False)
    if dry_run or not revisions:
        return result
    start, end = _allocate(db, meta, len(revisions))
    transaction_id = new_id()
    epoch = scope["authorization_epoch"]
    for offset, entity in enumerate(revisions):
        sequence = start + offset
        db.execute("INSERT INTO publication_changes VALUES(?,?,?,?,'upsert',"
                   "?,?,?,NULL,NULL,?)",
                   (sequence, transaction_id, start, end, "feed_post",
                    entity["id"], entity["revision"], epoch))
        db.execute("INSERT INTO publication_revisions VALUES(?,?,?,?,?)",
                   ("feed_post", entity["id"], entity["revision"],
                    json.dumps(entity, separators=(",", ":"),
                               ensure_ascii=False, allow_nan=False),
                    sequence))
        db.execute("UPDATE publication_artifacts SET revision=?,sequence=? "
                   "WHERE entity_kind='feed_post' AND id=?",
                   (entity["revision"], sequence, entity["id"]))
    db.execute("INSERT INTO publication_outbox VALUES(?,?,'pending',?)",
               (transaction_id, end, now))
    result["applied"] = True
    result["transaction_end_sequence"] = end
    return result


# --- sync reader ----------------------------------------------------------

def _sync_request(request, scope):
    """Accept the canonical wire envelope (as host/personalization/reads.py
    passes it) or its bare data object. The envelope scope must equal the
    authenticated current scope; it is never used to retarget."""
    if type(request) is dict and "kind" in request:
        _exact(request, ("schema_version", "kind", "scope", "data"))
        require(type(request["schema_version"]) is int and request["schema_version"] == 1
                and request["kind"] == "sync_request")
        require(request["scope"] == scope, "stale_epoch")
        request = request["data"]
    _exact(request, ("mode", "cursor", "base_watermark", "limit"))
    require(request["mode"] in ("snapshot", "delta", "history"))
    cursor = request["cursor"]
    require(cursor is None or (type(cursor) is str and 1 <= len(cursor) <= 1024))
    require(type(request["base_watermark"]) is int and 0 <= request["base_watermark"] <= MAX_SEQUENCE)
    require(type(request["limit"]) is int and 1 <= request["limit"] <= 50)
    return request


def high_watermark(db, scope):
    """Last committed change sequence, for bootstrap/read_state composition."""
    _scope, meta, _now = _context(db, scope)
    return meta["next_sequence"] - 1


def _unb64(value):
    import base64
    try:
        raw = base64.urlsafe_b64decode(value + "=" * (-len(value) % 4))
    except (ValueError, UnicodeError):
        raise Denied("reset_required") from None
    require(b64(raw) == value, "reset_required")
    return raw


def _cursor_mac(key, body):
    return hmac.new(key, b"COCO-SYNC-CURSOR-V1\n" + body, hashlib.sha256).digest()


def _seal(key, state):
    body = json.dumps(state, sort_keys=True, separators=(",", ":")).encode("ascii")
    token = b64(body) + "." + b64(_cursor_mac(key, body))
    require(len(token) <= 1024, "unavailable")
    return token


def _open(key, scope, token, now):
    parts = token.split(".")
    require(len(parts) == 2, "reset_required")
    body = _unb64(parts[0])
    require(hmac.compare_digest(_unb64(parts[1]), _cursor_mac(key, body)), "reset_required")
    try:
        state = json.loads(body)
    except ValueError:
        raise Denied("reset_required") from None
    require(type(state) is dict and state.get("scope") == [scope["installation_id"], scope["principal_id"],
            scope["profile_id"], scope["scope_id"], scope["authorization_epoch"]], "reset_required")
    require(type(state.get("expires")) is int and now < state["expires"] <= now + CURSOR_MS, "reset_required")
    require(all(type(state.get(k)) is int for k in ("pinned", "position", "complete", "limit"))
            and (state.get("snapshot") is None or type(state.get("snapshot")) is str), "reset_required")
    return state


def _boundary(db, sequence):
    if sequence == 0:
        return True
    row = db.execute("SELECT transaction_end FROM publication_changes WHERE sequence=?", (sequence,)).fetchone()
    return row is not None and row[0] == sequence


def _complete(db, end, previous):
    if end == 0:
        return previous
    row = db.execute("SELECT transaction_start,transaction_end FROM publication_changes WHERE sequence=?",
                     (end,)).fetchone()
    if row is None:
        return previous
    return max(previous, end if row[1] == end else row[0] - 1)


def _materialize(db, scope, row, now):
    sequence, transaction_id, _start, end, operation, kind, entity_id, revision, reason, removed_ms = row
    if operation == "remove":
        entity = dict(entity_kind=kind, id=entity_id, revision=revision, reason=reason,
                      removed_at=stamp(removed_ms))
        kind = "tombstone"
    else:
        if db.execute("SELECT 1 FROM publication_hide_fences WHERE entity_kind=? AND id=?",
                      (kind, entity_id)).fetchone():
            return None
        payload = db.execute("SELECT payload FROM publication_revisions WHERE entity_kind=? AND id=? AND revision=?",
                             (kind, entity_id, revision)).fetchone()
        if payload is None:
            return None
        entity = json.loads(payload[0])
        if not _entitled(db, scope, kind, entity, now):
            return None
        # Read-side ban: a legacy deterministic/restatement post still
        # sitting in the store is never served, in any sync mode, even
        # before the purge tombstones it. An edition left with no
        # servable post is likewise never served.
        if kind == "feed_post" and legacy_restatement(db, entity):
            return None
        if kind == "feed_edition" and _edition_dead(db, entity):
            return None
    return dict(sequence=sequence, operation=operation, entity_kind=kind, entity=entity,
                transaction_id=transaction_id, transaction_end_sequence=end)


_COLUMNS = ("c.sequence,c.transaction_id,c.transaction_start,c.transaction_end,c.operation,"
            "c.entity_kind,c.entity_id,c.revision,c.reason,c.removed_ms")


def read_sync(db, scope, request):
    """Pure bounded SyncPage read inside the caller's authenticated transaction.

    request is the parsed sync_request; returns the complete sync_page
    envelope dict. Raises Denied with a fixed code (invalid_request,
    reset_required, stale_epoch, forbidden, unavailable); never writes.
    """
    scope, meta, now = _context(db, scope)
    request = _sync_request(request, scope)
    pinned_now = meta["next_sequence"] - 1
    key = meta["cursor_key"]
    mode, limit = request["mode"], request["limit"]
    if request["cursor"] is None:
        if mode == "delta":
            base = request["base_watermark"]
            require(base <= pinned_now and base >= max(meta["epoch_floor"], meta["retained_floor"])
                    and _boundary(db, base), "reset_required")
            state = dict(mode=mode, pinned=pinned_now, position=base, complete=base, snapshot=None)
        else:
            require(request["base_watermark"] == 0)
            state = dict(mode=mode, pinned=pinned_now, position=0, complete=0, snapshot=new_id())
        state["limit"] = limit
    else:
        state = _open(key, scope, request["cursor"], now)
        require(state.get("mode") == mode and state.get("limit") == limit
                and state.get("position") == request["base_watermark"]
                and state["position"] >= meta["retained_floor"], "reset_required")
    pinned, position = state["pinned"], state["position"]

    if mode == "delta":
        rows = db.execute(f"""SELECT {_COLUMNS} FROM publication_changes c
            WHERE c.sequence>? AND c.sequence<=? ORDER BY c.sequence LIMIT ?""",
                          (position, pinned, MAX_SCAN)).fetchall()
    else:
        rows = db.execute(f"""SELECT {_COLUMNS} FROM publication_changes c
            WHERE c.operation='upsert' AND c.sequence>? AND c.sequence<=?
            AND c.sequence=(SELECT MAX(d.sequence) FROM publication_changes d WHERE d.operation='upsert'
                AND d.entity_kind=c.entity_kind AND d.entity_id=c.entity_id AND d.sequence<=?)
            AND NOT EXISTS(SELECT 1 FROM publication_hide_fences h
                WHERE h.entity_kind=c.entity_kind AND h.id=c.entity_id)
            ORDER BY c.sequence LIMIT ?""", (position, pinned, pinned, MAX_SCAN)).fetchall()

    changes, size, end, stopped = [], 0, position, False
    for row in rows:
        change = _materialize(db, scope, row, now)
        if change is not None:
            encoded = len(json.dumps(change, separators=(",", ":"), ensure_ascii=False).encode("utf-8"))
            if len(changes) == limit or size + encoded > MAX_PAGE_BYTES:
                stopped = True
                break
            changes.append(change)
            size += encoded
        end = row[0]
    if not stopped and len(rows) < MAX_SCAN:
        end = pinned
    has_more = end < pinned
    complete = _complete(db, end, state["complete"])
    cursor = None
    if has_more:
        cursor = _seal(key, dict(scope=[scope["installation_id"], scope["principal_id"], scope["profile_id"],
                                        scope["scope_id"], scope["authorization_epoch"]],
                                 mode=mode, pinned=pinned, position=end, complete=complete, limit=limit,
                                 snapshot=state["snapshot"], expires=now + CURSOR_MS))
    data = dict(mode=mode, base_watermark=position, end_watermark=end, cursor=cursor,
                snapshot_id=state["snapshot"], has_more=has_more, changes=changes,
                generated_at=stamp(now), lease_expires_at=stamp(now + LEASE_MS),
                complete_watermark=complete, pinned_watermark=pinned)
    envelope = dict(schema_version=1, kind="sync_page", scope=scope, data=data)
    require(_validator("envelope").is_valid(envelope), "unavailable")
    return envelope
