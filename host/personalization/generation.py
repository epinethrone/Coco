"""Grant-scoped evidence ledger, generation job ledger and run binding (G3/G4 candidate).

Same private scope DB as ScopeStore and publication.py. Every function
borrows the caller's connection inside an owner transaction
(``ScopeStore.host_operation``); nothing here opens a connection, begins,
commits or rolls back, performs network/model/file I/O or registers a route.

What this module provides
- evidence_records: bounded current text evidence persisted only from a
  CollectionAccess bound to the exact current grant (operations read+index),
  rechecked in the commit transaction. Withdrawals purge rows; withheld rows
  are hidden from synthesis, never treated as deletions.
- evidence_roots: local-admin registered root bindings; ``registry_check`` is
  the pure same-DB callback for ``ScopeStore.collector_authorized``.
- generation_runtimes: local-admin authorized local inference runtime
  identity (program SHA-256 digests only, never paths).
- generation_jobs / generation_runs / generation_run_evidence: idempotent
  per-epoch slot jobs, CAS leases, bounded evidence snapshot per run.
- ``ports(plan, output_digest)``: the publication.verify_generation /
  verify_evidence implementation for exactly one leased local run.
- ``invalidate``: ScopeStore invalidate hook composing publication.invalidate
  with evidence purge and job cancellation in the same transaction.

Explicit limits: no remote inference, no capability/template registry, no epoch rotation on
runtime (provider) authorization because ScopeStore exposes no public
transition. These are reported blockers, not silently emulated.
"""
import hashlib
import json
import re
import sqlite3
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path

from .coco_worker import Denied, require, ident, new_id, stamp
from . import publication as pub
from personalization import feed_algorithm

SCHEMA_VERSION = 1
SURFACES = ("feed", "ideas")
SENSITIVITIES = ("ordinary", "personal")
MAX_EVIDENCE_RECORDS = 2000
MAX_RECORD_BYTES = 6400
MAX_RUN_RECORDS = 24                 # ADR-072 inference hard limit
MAX_RUN_EVIDENCE_BYTES = 12 * 1024   # ADR-072 inference hard limit
MAX_JOBS = 4096
LEASE_MS = 120 * 1000                # > 30 s inference deadline plus I/O
MAX_ATTEMPTS = 3
RETRY_BASE_MS = 60 * 1000
DAILY_RUN_LIMIT = 40                 # per surface; reviewed 2026-12-20:
# 24 was exhausted by owner-directed yield iteration before the
# scheduled editions could run (rate_limited until next day).
# Local inference only, no paid cost; bound stays finite.
# Manual/event runs stop SCHEDULED_RESERVE short of the cap so the
# six-hourly scheduled editions (daily-* slots, incl. bounded
# retries) always keep headroom instead of racing manual iteration.
SCHEDULED_RESERVE = 6
RETENTION_MS = 7 * 86400 * 1000
# Event-driven freshness — coalescing and rate limits. Closely
# related changes merge within 15 minutes; at most one event-driven edition
# per hour; a re-trigger for the same fact is suppressed for a day. The
# six-hourly schedule remains the fallback (no separate scheduler).
_EVENT_COALESCE_MS = 15 * 60 * 1000
_EVENT_MIN_INTERVAL_MS = 60 * 60 * 1000
_EVENT_RETENTION_MS = 24 * 60 * 60 * 1000
# Two-stage evidence selection: soft per-purpose allocations.
# These are ceilings, not minimums; unused capacity flows to other groups.
_PURPOSE_ORDER = ("conversation", "immediate", "context", "external", "explore")
# External (discovered articles) gets the largest share: composition
# candidates were exactly the 5 external records live, all generic,
# so the generic cap ranked one and the edition starved however deep
# discovery pooled. Articles compose deterministically and never
# enter the model request; local purposes keep enough seeds/context
# for joins and interest support (reserved explicitly below).
_PURPOSE_LIMITS = {"conversation": 5, "immediate": 4, "context": 4,
                   "external": 8, "explore": 3}
# Categories that are durable supporting personal context (not developments).
_CONTEXT_CATEGORIES = frozenset(("memory", "notes", "contacts", "project",
                                 "home", "health", "document"))
DIGEST = re.compile(r"[a-f0-9]{64}\Z")
REASON = re.compile(r"[a-z][a-z0-9_]{0,63}\Z")
CATEGORY = re.compile(r"[a-z][a-z0-9_]{0,63}\Z")
# Every evidence root kind: filesystem (memory/document), web discovery,
# and the generic read-only MCP collector families. A kind exists in the
# schema for any owner; it holds evidence only under a live grant whose
# root was bound for that exact kind. No owner data belongs here.
ROOT_KINDS = ("memory", "document", "web", "conversations", "mail",
              "calendar", "reminders", "messages", "contacts", "notes",
              "home", "projects", "health")
_ROOT_KIND_CHECK = ",".join("'%s'" % k for k in ROOT_KINDS)

DDL = (
    """CREATE TABLE generation_meta(
        singleton INTEGER PRIMARY KEY CHECK(singleton=1),
        schema_version INTEGER NOT NULL, next_evidence_sequence INTEGER NOT NULL)""",
    """CREATE TABLE evidence_roots(
        root_binding_id TEXT PRIMARY KEY, grant_id TEXT NOT NULL, grant_revision TEXT NOT NULL,
        kind TEXT NOT NULL CHECK(kind IN (%s)),
        identity_digest TEXT NOT NULL CHECK(length(identity_digest)=64), registered_ms INTEGER NOT NULL)"""
        % _ROOT_KIND_CHECK,
    """CREATE TABLE evidence_records(
        id TEXT PRIMARY KEY, revision TEXT NOT NULL, source_id TEXT NOT NULL,
        native_key TEXT NOT NULL, grant_id TEXT NOT NULL, grant_revision TEXT NOT NULL,
        adapter_id TEXT NOT NULL, provider_id TEXT NOT NULL,
        category TEXT NOT NULL, sensitivity TEXT NOT NULL CHECK(sensitivity IN ('ordinary','personal')),
        text TEXT NOT NULL, content_digest TEXT NOT NULL, source_time TEXT,
        occurred_at TEXT, effective_at TEXT, due_at TEXT, expires_at TEXT,
        sequence INTEGER NOT NULL UNIQUE, observed_ms INTEGER NOT NULL,
        authorization_epoch INTEGER NOT NULL,
        state TEXT NOT NULL CHECK(state IN ('current','withheld')),
        UNIQUE(source_id,native_key))""",
    """CREATE TABLE generation_runtimes(
        id TEXT PRIMARY KEY, revision TEXT NOT NULL, provider_id TEXT NOT NULL, model_id TEXT NOT NULL,
        program_digests TEXT NOT NULL, state TEXT NOT NULL CHECK(state IN ('active','revoked')),
        registered_ms INTEGER NOT NULL)""",
    "CREATE UNIQUE INDEX one_active_runtime ON generation_runtimes(state) WHERE state='active'",
    """CREATE TABLE generation_jobs(
        id TEXT PRIMARY KEY, surface TEXT NOT NULL CHECK(surface IN ('feed','ideas')),
        slot_key TEXT NOT NULL, idempotency_key TEXT NOT NULL UNIQUE,
        authorization_epoch INTEGER NOT NULL,
        state TEXT NOT NULL CHECK(state IN ('queued','leased','succeeded','empty','failed','cancelled')),
        attempt INTEGER NOT NULL CHECK(attempt BETWEEN 0 AND 3),
        lease_token TEXT, lease_expires_ms INTEGER, run_id TEXT, reason TEXT,
        retry_at_ms INTEGER, created_ms INTEGER NOT NULL, updated_ms INTEGER NOT NULL,
        CHECK((state='leased')=(lease_token IS NOT NULL AND lease_expires_ms IS NOT NULL)))""",
    "CREATE INDEX generation_job_surface ON generation_jobs(surface,updated_ms)",
    """CREATE TABLE generation_runs(
        id TEXT PRIMARY KEY, job_id TEXT NOT NULL REFERENCES generation_jobs(id),
        attempt INTEGER NOT NULL, surface TEXT NOT NULL,
        inference_mode TEXT NOT NULL CHECK(inference_mode='local'),
        runtime_id TEXT NOT NULL, runtime_revision TEXT NOT NULL,
        provider_id TEXT NOT NULL, model_id TEXT NOT NULL,
        authorization_epoch INTEGER NOT NULL, evidence_digest TEXT NOT NULL,
        source_watermark INTEGER NOT NULL, output_digest TEXT,
        state TEXT NOT NULL CHECK(state IN ('started','published','empty','failed','abandoned')),
        reason TEXT, started_ms INTEGER NOT NULL, completed_ms INTEGER)""",
    "CREATE INDEX generation_run_age ON generation_runs(surface,started_ms)",
    """CREATE TABLE generation_run_evidence(
        run_id TEXT NOT NULL REFERENCES generation_runs(id) ON DELETE CASCADE,
        record_id TEXT NOT NULL, revision TEXT NOT NULL, source_id TEXT NOT NULL,
        grant_id TEXT NOT NULL, grant_revision TEXT NOT NULL,
        PRIMARY KEY(run_id,record_id))""",
    """CREATE TABLE feed_event_triggers(
        fact_key TEXT PRIMARY KEY,
        kind TEXT NOT NULL CHECK(kind IN ('email','appointment','deadline',
            'availability','research','release','need')),
        subject TEXT NOT NULL, fact TEXT NOT NULL,
        created_ms INTEGER NOT NULL, job_id TEXT)""",
    "CREATE INDEX feed_event_trigger_age ON feed_event_triggers(created_ms)",
)


# --- context ----------------------------------------------------------------

def _has(db, name):
    return db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", (name,)).fetchone() is not None


def _context(db, scope):
    """Caller-owned transaction, exact current scope, trusted fenced time."""
    require(isinstance(db, sqlite3.Connection) and db.in_transaction, "forbidden")
    require(db.execute("PRAGMA foreign_keys").fetchone()[0] == 1, "forbidden")
    require(_has(db, "generation_meta"), "unavailable")
    row = db.execute("SELECT schema_version FROM generation_meta WHERE singleton=1").fetchone()
    require(row is not None and row[0] == SCHEMA_VERSION, "unavailable")
    current, observed = pub._scope_row(db)
    require(type(scope) is dict and type(scope.get("authorization_epoch")) is int
            and scope == current, "stale_epoch")
    return current, observed


def _digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":"),
                                     ensure_ascii=False).encode("utf-8")).hexdigest()


def _reason(value):
    require(type(value) is str and REASON.fullmatch(value) is not None)
    return value


def migrate(db):
    """One-time proposed migration after publication.migrate, same owner transaction."""
    require(isinstance(db, sqlite3.Connection) and db.in_transaction, "forbidden")
    require(_has(db, "scope") and _has(db, "source_grants") and _has(db, "publication_meta"), "unavailable")
    require(not _has(db, "generation_meta"), "unavailable")
    for statement in DDL:
        db.execute(statement)
    db.execute("INSERT INTO generation_meta VALUES(1,?,1)", (SCHEMA_VERSION,))


def ensure_event_triggers(db):
    """Idempotently create the event-trigger ledger for stores migrated
    before Task 12.1. Caller stays in its transaction; no-op when present."""
    db.execute("""CREATE TABLE IF NOT EXISTS feed_event_triggers(
        fact_key TEXT PRIMARY KEY,
        kind TEXT NOT NULL CHECK(kind IN ('email','appointment','deadline',
            'availability','research','release','need')),
        subject TEXT NOT NULL, fact TEXT NOT NULL,
        created_ms INTEGER NOT NULL, job_id TEXT)""")


def ensure_material_state(db):
    """Idempotently create the durable material-state ledger.

    One row per suppression/novelty key: the last published material
    state, so a follow-up must show a meaningful change against durable
    state, not against whatever happens to still be in memory.
    """
    db.execute("""CREATE TABLE IF NOT EXISTS feed_material_state(
        fact_key TEXT PRIMARY KEY, state TEXT NOT NULL,
        post_id TEXT, updated_ms INTEGER NOT NULL)""")


def material_state_for(db, fact_key):
    """(state dict, post_id) last published for fact_key, or None."""
    ensure_material_state(db)
    row = db.execute("SELECT state,post_id FROM feed_material_state "
                     "WHERE fact_key=?", (fact_key,)).fetchone()
    if row is None:
        return None
    try:
        return json.loads(row[0]), row[1]
    except ValueError:
        return None


def record_material_state(db, fact_key, state, post_id, now):
    ensure_material_state(db)
    db.execute("""INSERT INTO feed_material_state VALUES(?,?,?,?)
        ON CONFLICT(fact_key) DO UPDATE SET state=excluded.state,
        post_id=excluded.post_id,updated_ms=excluded.updated_ms""",
               (fact_key, json.dumps(state, sort_keys=True), post_id, now))


# --- grants -----------------------------------------------------------------

_GRANT_KEYS = ("id", "revision", "source_id", "authorization_epoch", "adapter_id", "provider_id",
               "root_binding_id", "operations", "allowed_sensitivity", "purpose", "state", "expires_at")


def _grant_row(db, grant_id):
    return db.execute("""SELECT id,revision,source_id,authorization_epoch,adapter_id,provider_id,
        root_binding_id,operations,sensitivities,expires_ms,state FROM source_grants WHERE id=?""",
                      (grant_id,)).fetchone()


def _live_grant(db, scope, grant, now, operations):
    """Exact wire grant equals the current active row, current epoch, unexpired."""
    require(type(grant) is not str and hasattr(grant, "get"), "forbidden")
    row = _grant_row(db, grant.get("id"))
    require(row is not None, "forbidden")
    gid, revision, source_id, epoch, adapter, provider, root, ops, sens, expires_ms, state = row
    ops, sens = json.loads(ops), json.loads(sens)
    require(state == "active" and epoch == scope["authorization_epoch"]
            and (expires_ms is None or expires_ms > now), "forbidden")
    current = dict(id=gid, revision=revision, source_id=source_id, authorization_epoch=epoch,
                   adapter_id=adapter, provider_id=provider, root_binding_id=root,
                   operations=list(ops), allowed_sensitivity=list(sens), purpose="personalization",
                   state=state, expires_at=stamp(expires_ms) if expires_ms is not None else None)
    supplied = {k: (list(grant.get(k)) if k in ("operations", "allowed_sensitivity")
                    and isinstance(grant.get(k), (list, tuple)) else grant.get(k)) for k in _GRANT_KEYS}
    require(supplied == current, "stale_revision")
    require(set(operations) <= set(ops), "forbidden")
    return current


def _synthesis_grant(db, scope, grant_id, grant_revision, source_id, now):
    """Sensitivities when the grant still permits synthesis, else None."""
    return pub._grant_live(db, scope, dict(grant_id=grant_id, grant_revision=grant_revision,
                                           source_id=source_id), now)


# --- roots and collector registry ------------------------------------------

def ensure_evidence_root_kinds(db):
    """Add newer root kinds to stores migrated before they existed.

    Existing evidence_roots tables carry a CHECK over the kinds known
    at migration time ('memory','document', later +'web', now the MCP
    collector families); SQLite cannot alter a CHECK, so rebuild the
    table preserving every row, inside the caller's transaction.
    No-op when the table is absent (migrate creates the current shape)
    or already allows every kind. Grant/epoch authority is revalidated
    by the caller (register_root/ingest_observation) exactly as before.
    """
    require(isinstance(db, sqlite3.Connection) and db.in_transaction, "forbidden")
    row = db.execute("SELECT sql FROM sqlite_master WHERE type='table' "
                     "AND name='evidence_roots'").fetchone()
    if row is None:
        return
    sql = row[0] or ""
    if all(("'%s'" % kind) in sql for kind in ROOT_KINDS):
        return
    db.execute("""CREATE TABLE evidence_roots_kinds(
        root_binding_id TEXT PRIMARY KEY, grant_id TEXT NOT NULL, grant_revision TEXT NOT NULL,
        kind TEXT NOT NULL CHECK(kind IN (%s)),
        identity_digest TEXT NOT NULL CHECK(length(identity_digest)=64), registered_ms INTEGER NOT NULL)"""
               % _ROOT_KIND_CHECK)
    db.execute("INSERT INTO evidence_roots_kinds SELECT * FROM evidence_roots")
    db.execute("DROP TABLE evidence_roots")
    db.execute("ALTER TABLE evidence_roots_kinds RENAME TO evidence_roots")


def ensure_temporal_columns(db):
    """Add the distinct temporal columns to stores migrated before Task 4.1.

    Unlike the root-kind CHECK, these are plain nullable TEXT columns, so an
    additive ALTER TABLE is enough (no CHECK to rebuild). No-op when the
    columns already exist or the table is absent (migrate creates the
    current shape). Caller stays in its transaction.
    """
    require(isinstance(db, sqlite3.Connection) and db.in_transaction, "forbidden")
    if not _has(db, "evidence_records"):
        return
    existing = {row[1] for row in db.execute("PRAGMA table_info(evidence_records)")}
    for column in ("occurred_at", "effective_at", "due_at", "expires_at"):
        if column not in existing:
            db.execute("ALTER TABLE evidence_records ADD COLUMN %s TEXT" % column)


def register_root(db, scope, grant, kind, identity, *, verify_local):
    """Persist a local-admin enrolled RootBinding for the exact current grant.

    identity is RootBinding.identity (device/inode/uid). Only its digest is
    stored; the absolute path is trusted host configuration, never stored.
    """
    scope, now = _context(db, scope)
    require(callable(verify_local), "unavailable")
    ensure_evidence_root_kinds(db)
    live = _live_grant(db, scope, grant, now, ("read", "index"))
    require(live["root_binding_id"] is not None and kind in ROOT_KINDS, "forbidden")
    require(type(identity) is tuple and len(identity) == 3 and all(type(x) is int for x in identity))
    digest = _digest(list(identity))
    details = (live["id"], live["revision"], live["root_binding_id"], kind, digest)
    require(verify_local(db, "evidence_root", dict(scope), details) is True, "forbidden")
    db.execute("""INSERT INTO evidence_roots VALUES(?,?,?,?,?,?) ON CONFLICT(root_binding_id) DO UPDATE SET
        grant_id=excluded.grant_id,grant_revision=excluded.grant_revision,kind=excluded.kind,
        identity_digest=excluded.identity_digest,registered_ms=excluded.registered_ms""",
               (live["root_binding_id"], live["id"], live["revision"], kind, digest, now))
    return digest


def _key_kind(native_key):
    if type(native_key) is tuple and native_key:
        if native_key[0] == "memory_file":
            return "memory"
        if native_key[0] in ROOT_KINDS:
            return native_key[0]
    return None


def registry_check(db, scope, grant, operation, native_key, sensitivity):
    """Pure same-DB registry callback for ScopeStore.collector_authorized.

    Metadata preflight requires a root-bound grant; content access further
    requires the root registered for this exact grant revision and a native
    key of the registered kind. Never grants content authority by itself.
    """
    try:
        if not _has(db, "evidence_roots") or operation not in ("read", "index"):
            return False
        root = grant.get("root_binding_id")
        if root is None:
            return False
        if native_key is None:
            return sensitivity is None
        row = db.execute("SELECT grant_id,grant_revision,kind FROM evidence_roots WHERE root_binding_id=?",
                         (root,)).fetchone()
        return (row is not None and tuple(row) == (grant["id"], grant["revision"], _key_kind(native_key))
                and sensitivity in grant["allowed_sensitivity"])
    except (KeyError, TypeError, AttributeError):
        return False


# --- evidence ingestion -----------------------------------------------------

def _binding(scope, grant):
    return tuple(scope[k] for k in ("installation_id", "principal_id", "profile_id", "scope_id")) + tuple(
        grant[k] for k in ("id", "revision", "source_id", "adapter_id", "provider_id", "purpose", "root_binding_id"))


def _native(key):
    require(type(key) is tuple and 1 <= len(key) <= 6
            and all(type(p) is str or (type(p) is int and p >= 0) for p in key))
    return json.dumps(list(key), separators=(",", ":"), ensure_ascii=False)


def previous_keys(db, scope, grant, prefix):
    """Native keys already in the ledger for this grant, for collector withdrawals."""
    scope, now = _context(db, scope)
    live = _live_grant(db, scope, grant, now, ("read", "index"))
    rows = db.execute("SELECT native_key FROM evidence_records WHERE source_id=? AND grant_id=?",
                      (live["source_id"], live["id"])).fetchall()
    keys = tuple(tuple(json.loads(r[0])) for r in rows)
    return tuple(k for k in keys if k[:len(prefix)] == tuple(prefix))


def ingest_observation(db, scope, access, observation, *, safe_text):
    """Commit one collector LocalObservation for its exact grant.

    access is the CollectionAccess that produced the observation; its binding
    must equal the current scope and live grant, and every receipt must be
    bound to it. safe_text is collector_primitives.safe_text (one gate).
    Returns counts only. Raises Denied on any authority mismatch.
    """
    scope, now = _context(db, scope)
    grant = dict(access.grant)
    live = _live_grant(db, scope, grant, now, ("read", "index"))
    require(tuple(access.binding) == _binding(scope, live), "forbidden")
    require(dict(access.scope) == dict(scope), "stale_epoch")
    ensure_evidence_root_kinds(db)
    ensure_temporal_columns(db)
    root = db.execute("SELECT grant_id,grant_revision,kind FROM evidence_roots WHERE root_binding_id=?",
                      (live["root_binding_id"],)).fetchone()
    require(root is not None and tuple(root[:2]) == (live["id"], live["revision"]), "forbidden")
    for receipt in getattr(observation, "receipts", ()):
        require(receipt.root.binding == access.binding and receipt.root.kind == root[2], "forbidden")
    counts = dict(inserted=0, revised=0, unchanged=0, rejected=0, withdrawn=0, withheld=0)
    triggers = []  # Event-source candidates from this ingest
    withdrawn = set()
    for key in observation.withdrawals:
        row = db.execute(
            "DELETE FROM evidence_records WHERE source_id=? AND native_key=? RETURNING source_id,id",
            (live["source_id"], _native(key))).fetchone()
        if row is not None:
            withdrawn.add(tuple(row))
    counts["withdrawn"] = len(withdrawn)
    pub.retract_records(db, scope, withdrawn)
    for key in observation.withheld:
        counts["withheld"] += db.execute(
            "UPDATE evidence_records SET state='withheld' WHERE source_id=? AND native_key=?",
            (live["source_id"], _native(key))).rowcount
    for record in observation.records:
        native = _native(record.key)
        try:
            text = safe_text(record.text)
            require(len(text.encode("utf-8")) <= MAX_RECORD_BYTES)
            require(record.sensitivity in SENSITIVITIES and record.sensitivity in live["allowed_sensitivity"])
            require(_key_kind(record.key) == root[2])
            category = record.category.replace("-", "_").lower()
            require(CATEGORY.fullmatch(category) is not None)
            require(record.source_time is None or type(record.source_time) is str)
            for temporal in ("occurred_at", "effective_at", "due_at", "expires_at"):
                value = getattr(record, temporal, None)
                require(value is None or type(value) is str)
        except Exception:  # fixed classification only; never log evidence
            counts["rejected"] += 1
            continue
        content = hashlib.sha256(text.encode("utf-8")).hexdigest()
        existing = db.execute("""SELECT id,content_digest,grant_id,grant_revision,sensitivity,category,state,
            source_time,occurred_at,effective_at,due_at,expires_at,text
            FROM evidence_records WHERE source_id=? AND native_key=?""", (live["source_id"], native)).fetchone()
        if existing is not None:
            same_content = tuple(existing[1:7]) == (content, live["id"], live["revision"],
                                                   record.sensitivity, category, "current")
            # A timestamp correction is meaningful even when the text digest is
            # unchanged (e.g. a meeting rescheduled): fall through to revise.
            same_temporal = tuple(existing[7:12]) == (record.source_time, record.occurred_at,
                                                     record.effective_at, record.due_at,
                                                     record.expires_at)
            if same_content and same_temporal:
                db.execute("UPDATE evidence_records SET observed_ms=?,authorization_epoch=? WHERE id=?",
                           (now, scope["authorization_epoch"], existing[0]))
                counts["unchanged"] += 1
                continue
        sequence = db.execute("SELECT next_evidence_sequence FROM generation_meta").fetchone()[0]
        db.execute("UPDATE generation_meta SET next_evidence_sequence=? WHERE next_evidence_sequence=?",
                   (sequence + 1, sequence))
        if existing is None:
            total = db.execute("SELECT COUNT(*) FROM evidence_records").fetchone()[0]
            require(total < MAX_EVIDENCE_RECORDS, "rate_limited")
            db.execute("""INSERT INTO evidence_records(
                        id,revision,source_id,native_key,grant_id,grant_revision,
                        adapter_id,provider_id,category,sensitivity,text,content_digest,source_time,
                        occurred_at,effective_at,due_at,expires_at,sequence,observed_ms,
                        authorization_epoch,state)
                        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,'current')""",
                       (new_id(), new_id(), live["source_id"], native, live["id"], live["revision"],
                        live["adapter_id"], live["provider_id"], category, record.sensitivity, text, content,
                        record.source_time, record.occurred_at, record.effective_at, record.due_at,
                        record.expires_at, sequence, now, scope["authorization_epoch"]))
            counts["inserted"] += 1
            triggers.append((category, text, None))
        else:
            db.execute("""UPDATE evidence_records SET revision=?,grant_id=?,grant_revision=?,category=?,
                sensitivity=?,text=?,content_digest=?,source_time=?,occurred_at=?,effective_at=?,
                due_at=?,expires_at=?,sequence=?,observed_ms=?,
                authorization_epoch=?,state='current' WHERE id=?""",
                       (new_id(), live["id"], live["revision"], category, record.sensitivity, text, content,
                        record.source_time, record.occurred_at, record.effective_at, record.due_at,
                        record.expires_at, sequence, now, scope["authorization_epoch"], existing[0]))
            counts["revised"] += 1
            triggers.append((category, text, existing[12]))
    complete_documents = (root[2] == "document" and observation.status == "partial"
                          and observation.reason == "bounded_document_selection"
                          and observation.scanned > 0 and not observation.excluded
                          and not observation.pending)
    if (observation.status in ("ready", "empty") or complete_documents) and not counts["rejected"]:
        # Do not backfill a successful collection from individual records.
        db.execute("""CREATE TABLE IF NOT EXISTS collection_success(
            grant_id TEXT PRIMARY KEY REFERENCES source_grants(id),
            grant_revision TEXT NOT NULL, observed_ms INTEGER NOT NULL)""")
        db.execute("""INSERT INTO collection_success VALUES(?,?,?)
            ON CONFLICT(grant_id) DO UPDATE SET grant_revision=excluded.grant_revision,
            observed_ms=excluded.observed_ms""", (live["id"], live["revision"], now))
    # This ingest is an event source. A new or materially
    # changed record in an eligible family coalesces into at most one
    # event-driven feed job (material_change enforces coalescing, the
    # hourly cap and per-fact suppression; it never notifies). Bounded
    # so one large collection cannot enqueue unbounded work.
    for category, text, previous_text in triggers[:8]:
        kind = feed_algorithm.event_trigger_kind(category, root[2])
        if kind is None:
            continue
        subject = " ".join(text.splitlines()[0].split())[:120] if text else ""
        previous = (feed_algorithm.material_state(previous_text, "", category)
                    if previous_text else None)
        trigger = feed_algorithm.material_trigger(
            subject, text, category, kind=kind, previous_state=previous)
        if trigger is not None:
            material_change(db, scope, dict(kind=trigger[0],
                                            subject=subject,
                                            fact=trigger[1]))
    return counts


# --- granted-source inventory + stored subscriptions -----------------------

def list_granted_sources(db, scope):
    """Live grants with their bound root kind and evidence counts.

    Counts and grant metadata only -- never evidence text. The host
    admin / run script uses this to build re-collection descriptors for
    already-granted sources and to report which configured families
    still need a grant. Expired, revoked or other-epoch grants and
    grants without a bound root are not listed as collectable.
    """
    scope, now = _context(db, scope)
    ensure_evidence_root_kinds(db)
    rows = db.execute(
        """SELECT g.id,g.revision,g.source_id,g.adapter_id,g.provider_id,
                  g.root_binding_id,g.operations,g.sensitivities,
                  r.kind,
                  (SELECT COUNT(*) FROM evidence_records e
                    WHERE e.grant_id=g.id AND e.state='current'
                      AND e.category<>'interest')
             FROM source_grants g
             LEFT JOIN evidence_roots r
               ON r.root_binding_id=g.root_binding_id
              AND r.grant_id=g.id AND r.grant_revision=g.revision
            WHERE g.state='active' AND g.authorization_epoch=?
              AND (g.expires_ms IS NULL OR g.expires_ms>?)
            ORDER BY g.id""",
        (scope["authorization_epoch"], now)).fetchall()
    return [dict(grant_id=r[0], grant_revision=r[1], source_id=r[2],
                 adapter_id=r[3], provider_id=r[4], root_binding_id=r[5],
                 operations=json.loads(r[6]),
                 allowed_sensitivity=json.loads(r[7]),
                 root_kind=r[8], evidence_records=r[9]) for r in rows]


def _ensure_subscriptions(db):
    db.execute("""CREATE TABLE IF NOT EXISTS publisher_subscriptions(
        grant_id TEXT NOT NULL, grant_revision TEXT NOT NULL,
        topic TEXT NOT NULL, created_ms INTEGER NOT NULL,
        PRIMARY KEY(grant_id, grant_revision, topic))""")


def set_publisher_subscription(db, scope, grant, topics, *, verify_local):
    """Store the owner's explicit publisher-topic subscription.

    Stored against the exact grant revision, created only through the
    local-admin verify_local proof -- a subscription is an owner
    choice recorded in the grant's config, never a code default.
    Replaces any previous subscription for that grant revision.
    """
    scope, now = _context(db, scope)
    require(callable(verify_local), "unavailable")
    live = _live_grant(db, scope, grant, now, ("discover", "read", "index"))
    require(type(topics) in (list, tuple) and len(topics) <= 8
            and all(type(t) is str and 1 <= len(t) <= 80 for t in topics)
            and len(set(topics)) == len(topics), "forbidden")
    details = (live["id"], live["revision"], tuple(topics))
    require(verify_local(db, "publisher_subscription", dict(scope),
                         details) is True, "forbidden")
    _ensure_subscriptions(db)
    db.execute("DELETE FROM publisher_subscriptions WHERE grant_id=? "
               "AND grant_revision=?", (live["id"], live["revision"]))
    for topic in topics:
        db.execute("INSERT INTO publisher_subscriptions VALUES(?,?,?,?)",
                   (live["id"], live["revision"], topic, now))
    return tuple(topics)


def publisher_subscription(db, scope, grant):
    """Stored explicit topics for this exact grant revision, or ()."""
    scope, now = _context(db, scope)
    live = _live_grant(db, scope, grant, now, ("read",))
    _ensure_subscriptions(db)
    rows = db.execute(
        "SELECT topic FROM publisher_subscriptions WHERE grant_id=? "
        "AND grant_revision=? ORDER BY created_ms, topic",
        (live["id"], live["revision"])).fetchall()
    return tuple(r[0] for r in rows)


# --- local runtime authorization ------------------------------------------

def register_runtime(db, scope, *, provider_id, model_id, program_digests, verify_local):
    """Local-admin authorization of one local inference runtime identity.

    program_digests are SHA-256 of the exact program files (1: binary, 2:
    interpreter+script). Replaces any previous active runtime; runs bound to
    the old revision are fenced at publication. Registration is not proof of
    egress isolation: run_local additionally requires verify_isolation.
    """
    scope, now = _context(db, scope)
    require(callable(verify_local), "unavailable")
    ident(provider_id)
    ident(model_id)
    require(type(program_digests) in (tuple, list) and 1 <= len(program_digests) <= 2
            and all(type(d) is str and DIGEST.fullmatch(d) for d in program_digests))
    details = (provider_id, model_id, tuple(program_digests))
    require(verify_local(db, "local_inference_runtime", dict(scope), details) is True, "forbidden")
    db.execute("UPDATE generation_runtimes SET state='revoked' WHERE state='active'")
    runtime = dict(id=new_id(), revision=new_id(), provider_id=provider_id, model_id=model_id,
                   program_digests=list(program_digests))
    db.execute("INSERT INTO generation_runtimes VALUES(?,?,?,?,?,'active',?)",
               (runtime["id"], runtime["revision"], provider_id, model_id,
                json.dumps(runtime["program_digests"]), now))
    return runtime


def revoke_runtime(db, scope, runtime_id, revision, *, verify_local):
    scope, now = _context(db, scope)
    require(verify_local(db, "local_inference_revoke", dict(scope), (runtime_id, revision)) is True, "forbidden")
    changed = db.execute("UPDATE generation_runtimes SET state='revoked' WHERE id=? AND revision=? AND state='active'",
                         (runtime_id, revision)).rowcount
    require(changed == 1, "stale_revision")
    _abandon_started(db, now, "runtime_revoked", "WHERE runtime_id=?", (runtime_id,))


def _active_runtime(db):
    row = db.execute("""SELECT id,revision,provider_id,model_id,program_digests FROM generation_runtimes
        WHERE state='active'""").fetchone()
    if row is None:
        return None
    return dict(id=row[0], revision=row[1], provider_id=row[2], model_id=row[3],
                program_digests=json.loads(row[4]))


# --- jobs -------------------------------------------------------------------

@dataclass(frozen=True)
class RunPlan:
    """One leased local run. evidence carries transient text for inference only."""
    job_id: str
    run_id: str
    lease_token: str = field(repr=False)
    surface: str = ""
    slot_key: str = ""
    idempotency_key: str = ""
    authorization_epoch: int = 0
    runtime: dict = field(default_factory=dict)
    evidence: tuple = field(default=(), repr=False)
    source_watermark: int = 0
    # Counts-only bucketing funnel for this lease (funnel.py schema):
    # available/selected/withheld per purpose and family. Never text.
    selection_stats: dict = field(default_factory=dict, repr=False)

    @property
    def generation(self):
        return dict(inference_mode="local", provider_id=self.runtime["provider_id"],
                    model_id=self.runtime["model_id"], generation_run_id=self.run_id)


def _job(db, job_id):
    row = db.execute("""SELECT id,surface,slot_key,idempotency_key,authorization_epoch,state,attempt,
        lease_token,lease_expires_ms,run_id,reason,retry_at_ms,created_ms,updated_ms
        FROM generation_jobs WHERE id=?""", (job_id,)).fetchone()
    if row is None:
        return None
    keys = ("id", "surface", "slot_key", "idempotency_key", "authorization_epoch", "state", "attempt",
            "lease_token", "lease_expires_ms", "run_id", "reason", "retry_at_ms", "created_ms", "updated_ms")
    return dict(zip(keys, row))


def _public_job(job):
    return {k: v for k, v in job.items() if k != "lease_token"}


def _prune(db, now):
    old = now - RETENTION_MS
    terminal = "('succeeded','empty','failed','cancelled')"
    for (job_id,) in db.execute(f"SELECT id FROM generation_jobs WHERE state IN {terminal} AND updated_ms<?",
                                (old,)).fetchall():
        db.execute("DELETE FROM generation_runs WHERE job_id=?", (job_id,))
        db.execute("DELETE FROM generation_jobs WHERE id=?", (job_id,))


def enqueue(db, scope, surface, slot_key):
    """Idempotent per (surface, slot, epoch) job. Returns the job (no lease token)."""
    scope, now = _context(db, scope)
    require(surface in SURFACES)
    ident(slot_key)
    epoch = scope["authorization_epoch"]
    key = "gen." + _digest([surface, slot_key, epoch])[:40]
    existing = db.execute("SELECT id FROM generation_jobs WHERE idempotency_key=?", (key,)).fetchone()
    if existing is not None:
        return _public_job(_job(db, existing[0]))
    _prune(db, now)
    require(db.execute("SELECT COUNT(*) FROM generation_jobs").fetchone()[0] < MAX_JOBS, "rate_limited")
    job_id = new_id()
    db.execute("INSERT INTO generation_jobs VALUES(?,?,?,?,?,'queued',0,NULL,NULL,NULL,NULL,NULL,?,?)",
               (job_id, surface, slot_key, key, epoch, now, now))
    return _public_job(_job(db, job_id))


def material_change(db, scope, change):
    """Task 12.1/12.2: coalesce an eligible material change into an
    event-driven generation job, or suppress it (best-effort).

    ``change`` carries ``kind`` (one of EVENT_TRIGGER_KINDS), ``subject`` and
    ``fact`` (a stable material fact from feed_algorithm.material_trigger).
    Reuses the existing enqueue() idempotency on an hourly slot key, so there
    is at most one event-driven edition per hour; a repeated trigger for the
    same fact within the 15-minute coalescing window reuses its job, and a
    fact handled by a recent edition is suppressed. The six-hourly schedule
    is untouched and remains the fallback.

    Task 12.3: this enqueues a 'feed' surface job only — it never schedules
    or emits a notification; a useful post is not itself a notification.

    Returns the public job, or None when ineligible, coalesced, suppressed
    or rate-limited. Duplicate coverage across the scheduled and event-driven
    paths is handled at compose/publication time by the existing semantic
    dedup, not re-implemented here.
    """
    scope, now = _context(db, scope)
    ensure_event_triggers(db)
    kind = change.get("kind", "")
    subject = (change.get("subject") or "").strip()[:240]
    fact = change.get("fact") or ""
    if kind not in feed_algorithm.EVENT_TRIGGER_KINDS or not subject or not fact:
        return None
    fact_key = "evt." + _digest([kind, fact])[:40]
    row = db.execute("SELECT job_id,created_ms FROM feed_event_triggers WHERE fact_key=?",
                     (fact_key,)).fetchone()
    if row is not None:
        if now - row[1] <= _EVENT_COALESCE_MS:
            return _public_job(_job(db, row[0])) if row[0] else None
        if now - row[1] <= _EVENT_RETENTION_MS:
            return None
    db.execute("DELETE FROM feed_event_triggers WHERE created_ms<?",
               (now - _EVENT_RETENTION_MS,))
    try:
        job = enqueue(db, scope, "feed", "event-" + str(now // _EVENT_MIN_INTERVAL_MS))
    except Denied:
        return None
    db.execute("""INSERT INTO feed_event_triggers VALUES(?,?,?,?,?,?)
        ON CONFLICT(fact_key) DO UPDATE SET created_ms=excluded.created_ms,
        job_id=excluded.job_id""",
               (fact_key, kind, subject, fact, now, job["id"]))
    return job


def _abandon_started(db, now, reason, where, args):
    for (run_id, job_id) in db.execute(f"SELECT id,job_id FROM generation_runs {where} AND state='started'"
                                       if where else "SELECT id,job_id FROM generation_runs WHERE state='started'",
                                       args).fetchall():
        db.execute("UPDATE generation_runs SET state='abandoned',reason=?,completed_ms=? WHERE id=?",
                   (reason, now, run_id))
        db.execute("""UPDATE generation_jobs SET state='failed',lease_token=NULL,lease_expires_ms=NULL,reason=?,
            retry_at_ms=CASE WHEN attempt<? THEN ? ELSE NULL END,updated_ms=? WHERE id=? AND state='leased'""",
                   (reason, MAX_ATTEMPTS, now, now, job_id))


def _evidence_purpose(category, *, web):
    """Stage 1 classification: which evidence purpose a record serves.

    Durable personal context (preferences, notes, contacts, projects, home,
    health, documents) is "context"; conversation/messaging is an "active
    conversation need"; mail/calendar are "immediate developments"; web is
    "external". Everything else is "exploration and rediscovery" material.
    The conversation collector emits category "conversation"
    (collector_primitives.collect_conversations); the messages family emits
    "messaging". Both belong in the conversation bucket (cap 6), not
    explore (cap 3).
    """
    if web:
        return "external"
    if category in ("conversation", "messaging"):
        return "conversation"
    if category in ("email", "calendar"):
        return "immediate"
    if category in _CONTEXT_CATEGORIES:
        return "context"
    return "explore"


def _family(record):
    """Source family for fairness: mail, calendar and reminders are
    distinct families even though they share the immediate purpose."""
    return record.get("agenda_kind") or record.get("category") or "other"


def _round_robin(records):
    """Interleave families, preserving order inside each family, so a
    plentiful family (mail) cannot take a purpose bucket's whole
    allocation before calendar/reminders are heard."""
    families, order = {}, []
    for record in records:
        family = _family(record)
        if family not in families:
            families[family] = []
            order.append(family)
        families[family].append(record)
    out, index = [], 0
    while len(out) < len(records):
        for family in order:
            if index < len(families[family]):
                out.append(families[family][index])
        index += 1
    return out


def _select_bounded(buckets, *, max_records, max_bytes):
    """Stage 2: bounded per-purpose selection with soft allocation.

    Each purpose fills up to its ceiling, round-robin across source
    families inside the purpose; then unused capacity flows to other
    eligible records. Overflow is family-capped: when more than one
    family is present, no single family (mail above all) may exceed a
    third of the run, so plentiful mail cannot starve calendar,
    reminders, messages or context seeds. A single-family run still
    fills to the hard limits. The per-source spread cap and total
    byte limit are enforced throughout.
    """
    chosen, size, per_source, per_family = [], 0, {}, {}
    counts = {purpose: 0 for purpose in _PURPOSE_ORDER}
    chosen_ids = set()
    families_present = {_family(r) for purpose in _PURPOSE_ORDER
                        for r in buckets[purpose]}
    family_cap = (max(3, -(-max_records // 3))
                  if len(families_present) > 1 else max_records)

    def admit(record, *, overflow=False):
        nonlocal size
        if record["record_id"] in chosen_ids:
            return False
        if overflow and per_family.get(_family(record), 0) >= family_cap:
            return False
        if per_source.get(record["source_id"], 0) >= max(max_records // 2, 3) \
                and len(chosen) >= 3:
            return False
        length = len(record["text"].encode("utf-8"))
        if size + length > max_bytes:
            return False
        size += length
        per_source[record["source_id"]] = per_source.get(record["source_id"], 0) + 1
        per_family[_family(record)] = per_family.get(_family(record), 0) + 1
        chosen.append(record)
        chosen_ids.add(record["record_id"])
        return True

    for purpose in _PURPOSE_ORDER:
        for record in _round_robin(buckets[purpose]):
            if len(chosen) >= max_records:
                return chosen
            if counts[purpose] >= _PURPOSE_LIMITS[purpose]:
                break
            if admit(record):
                counts[purpose] += 1
    # Unused capacity flows to other eligible groups, family-capped.
    for purpose in _PURPOSE_ORDER:
        for record in _round_robin(buckets[purpose]):
            if len(chosen) >= max_records:
                return chosen
            admit(record, overflow=True)
    return chosen


def _evidence_time(value):
    if not isinstance(value, str):
        return None
    try:
        when = datetime.fromisoformat(value)
        return int(when.timestamp() * 1000) if when.utcoffset() is not None else None
    except (ValueError, OverflowError, OSError):
        return None


def _prioritize_agenda(records, now):
    """Reserve at most one upcoming event and one due reminder as seeds
    inside the existing cap. Timely agenda records seed discovery and
    synthesis; they are never post material by themselves."""
    next_by_kind = {}
    for record in records:
        kind = record.get("agenda_kind")
        if kind not in ("calendar", "reminders"):
            continue
        when = _evidence_time(record.get("due_at"))
        if when is None or not now < when <= now + 7 * 86400 * 1000:
            continue
        if kind not in next_by_kind or when < next_by_kind[kind][0]:
            next_by_kind[kind] = when, record
    first = [record for _, record in sorted(next_by_kind.values(), key=lambda pair: pair[0])]
    for record in first:
        record["timely_agenda"] = True
    first_ids = {record["record_id"] for record in first}
    return first + [record for record in records if record["record_id"] not in first_ids]


def learned_interests(db, now, taste=None):
    """Subjects learned from granted history, strongest first; [] on any fault.

    They carry no record to cite: only subject, dates and counts are kept.
    Revoked or expired grants stop counting here, at every read.
    """
    try:
        from personalization import interest_profile
        from personalization.interest_topics import TOPICS
        from . import interest_history
        rejected = [n.label for n in getattr(taste, "nodes", ()) or () if n.kind == "rejected"]
        return [interest_profile.Interest(topic, weight, ("interest",), mentions=weeks,
                                          phrases=TOPICS[topic])
                for topic, weight, weeks, _families in interest_history.interests(db, now)
                if not any(interest_profile.label_matches(topic, label) for label in rejected)]
    except Exception:
        return []


LEARNED_KIND = "learned"


def sync_learned_subjects(db, scope):
    """One citable record per learned subject, under the grant that taught it.

    The record says only which subject keeps coming up, never what was read, so
    an idea can cite its reason and disappears when that permission is revoked.
    Returns {record_id: (topic, weight, families)}.
    """
    from . import interest_history
    scope, now = _context(db, scope)
    rows, found = {}, {}
    for topic, weight, _weeks, families in interest_history.interests(db, now):
        for grant_id, revision, source, adapter, provider in db.execute(
                """SELECT g.id,g.revision,g.source_id,g.adapter_id,g.provider_id
                   FROM interest_evidence i JOIN source_grants g
                     ON g.id=i.grant_id AND g.revision=i.grant_revision
                   WHERE i.topic=? AND g.state='active' AND i.family IN (%s)
                   GROUP BY g.id ORDER BY COUNT(*) DESC,g.id""" % ",".join("?" * len(interest_history.OWN)),
                (topic, *interest_history.OWN)).fetchall():
            allowed = _synthesis_grant(db, scope, grant_id, revision, source, now)
            if allowed:
                rows[source, _native((LEARNED_KIND, topic))] = (
                    topic, weight, families, grant_id, revision, adapter, provider,
                    "personal" if "personal" in allowed else allowed[0])
                break
    gone = set()
    for record_id, source, native, grant_id, revision in db.execute(
            "SELECT id,source_id,native_key,grant_id,grant_revision FROM evidence_records "
            "WHERE native_key LIKE '[\"learned\",%'").fetchall():
        want = rows.get((source, native))
        if want is None or want[3:5] != (grant_id, revision):
            db.execute("DELETE FROM evidence_records WHERE id=?", (record_id,))
            gone.add((source, record_id))
        else:
            db.execute("UPDATE evidence_records SET observed_ms=?,authorization_epoch=? WHERE id=?",
                       (now, scope["authorization_epoch"], record_id))
            found[record_id] = want[:3]
            del rows[source, native]
    pub.retract_records(db, scope, gone)
    for (source, native), (topic, weight, families, grant_id, revision, adapter, provider, sens) in rows.items():
        require(db.execute("SELECT COUNT(*) FROM evidence_records").fetchone()[0] < MAX_EVIDENCE_RECORDS,
                "rate_limited")
        sequence = db.execute("SELECT next_evidence_sequence FROM generation_meta").fetchone()[0]
        db.execute("UPDATE generation_meta SET next_evidence_sequence=?", (sequence + 1,))
        record_id = new_id()
        db.execute("""INSERT INTO evidence_records(id,revision,source_id,native_key,grant_id,grant_revision,
            adapter_id,provider_id,category,sensitivity,text,content_digest,sequence,observed_ms,
            authorization_epoch,state) VALUES(?,?,?,?,?,?,?,?,'interest',?,?,?,?,?,?,'current')""",
                   (record_id, new_id(), source, native, grant_id, revision, adapter, provider, sens, topic,
                    hashlib.sha256(topic.encode("utf-8")).hexdigest(), sequence, now,
                    scope["authorization_epoch"]))
        found[record_id] = (topic, weight, families)
    return found


def interest_basis(db, scope, local, now, taste=None, learned=None):
    """Discovery-stage interest basis from the full authorized pool.

    Returns (signals, interests, taste): the same extraction
    discovery runs over up to 200 records (signals + feedback taste
    + body-mined phrases), NOT the narrow leased slice. Composition
    and lease reservation both consume this so an interest that
    planned discovery is the interest composition assesses against;
    re-extracting from leased signals alone yielded zero
    interest/place/entity match live (2026-12-20) because the
    supporting records were never leased. Failure-isolated: any
    extraction fault degrades to empty basis, never fails a lease.
    """
    try:
        from personalization import (feed_semantics, interest_profile,
                                     specificity)
        signals = specificity.extract_signals(local, now_ms=now)
        signals = signals + feed_semantics.derived_entity_signals(signals)
        if taste is None and db is not None:
            try:
                from . import feedback as _fb
                taste = _fb.taste_profile(db, scope, now_ms=now)
            except Exception:
                taste = None
        if learned is None and db is not None:
            learned = learned_interests(db, now, taste)
        if learned:
            # Learned subjects replace word-mined ones; the person's place
            # and what they liked or discussed still count.
            interests = learned + interest_profile.extract_interests(
                [s for s in signals if s.kind == "place"], taste)
            interests.sort(key=lambda i: -i.weight)
            return signals, interests, taste
        interests = interest_profile.extract_interests(
            signals, taste,
            evidence_texts=[e.get("text") or "" for e in local])
        # Channel-topic interests: a reviewed channel whose tags the
        # owner's evidence actually names is an interest surface
        # (channel selection already treats it that way), but the
        # extracted interest list rarely names the topic itself
        # ("music production"), so its articles assessed generic at
        # composition and died on the cap. Derive the topic
        # interest from the same evidence, citing the supporting
        # record; lease reservation then leases that support.
        from .channel_registry import CHANNEL_TAGS
        known = {i.label.casefold() for i in interests}
        for topic, tags in CHANNEL_TAGS.items():
            if topic.casefold() in known:
                continue
            support, support_records = None, 0
            for record in local:
                text = (record.get("text") or "").casefold()
                if any(tag in text for tag in tags):
                    support_records += 1
                    if support is None or len(record.get("text") or "") \
                            < len(support.get("text") or ""):
                        support = record
            if support is None:
                continue
            interests.append(interest_profile.Interest(
                topic, 0.65 if support_records >= 2 else 0.55,
                ("interest",),
                ((support["record_id"], support["revision"]),),
                mentions=support_records))
        interests.sort(key=lambda i: -i.weight)
        return signals, interests, taste
    except Exception:
        return [], [], None


def _support_record(interest, local, by_pair):
    """Shortest local record that can cite this interest, or None.

    The interest's own evidence pairs first; body-mined/taste
    interests carry none, so any authorized record naming every
    label token supports it (that record is what composition cites,
    so withdrawal retracts the post as for any matched signal).
    """
    for pair in interest.evidence or ():
        record = by_pair.get(tuple(pair))
        if record is not None:
            return record
    tokens = {t for t in re.findall(r"[^\W_]+", interest.label.casefold())
              if len(t) >= 3}
    if not tokens:
        return None
    matches = [r for r in local
               if tokens <= set(re.findall(
                   r"[^\W_]+", (r.get("text") or "").casefold()))]
    if not matches:
        return None
    return min(matches, key=lambda r: len(r.get("text") or ""))


def _select_evidence(db, scope, now, *, surface="feed", stats=None,
                     max_records=MAX_RUN_RECORDS,
                     max_bytes=MAX_RUN_EVIDENCE_BYTES):
    # Two-stage selection. Stage 1 classifies authorized, relevant
    # evidence by purpose; stage 2 selects bounded records per purpose with
    # soft allocations, so an older supporting preference can still be
    # retrieved even when it is not among the most recent records.
    rows = db.execute("""SELECT id,revision,source_id,grant_id,grant_revision,category,sensitivity,text,
        source_time,occurred_at,effective_at,due_at,expires_at,sequence,native_key
        FROM evidence_records WHERE state='current' AND authorization_epoch=?
        ORDER BY CASE WHEN source_time IS NULL THEN 1 ELSE 0 END, source_time DESC, sequence DESC""",
        (scope["authorization_epoch"],)).fetchall()
    buckets = {purpose: [] for purpose in _PURPOSE_ORDER}
    withheld = {}
    def _withhold(reason):
        withheld[reason] = withheld.get(reason, 0) + 1
    for row in rows:
        sens = _synthesis_grant(db, scope, row[3], row[4], row[2], now)
        if sens is None or row[6] not in sens:
            _withhold("no_synthesis_grant_or_sensitivity")
            continue
        if row[12] is not None:
            expires = _evidence_time(row[12])
            if expires is None or expires <= now:
                _withhold("expired")
                continue
        try:
            kind = json.loads(row[14])[0]
            web = kind == 'web'
        except (ValueError, TypeError, IndexError, KeyError):
            _withhold("malformed_native_key")
            continue    # malformed native key: withhold, never crash the lease
        if kind == LEARNED_KIND and surface != "ideas":
            continue    # a subject is not a record of anything Feed could report
        if web:
            # Subscriptions are Feed-only. Recheck age at every lease.
            from personalization.feed_discovery import FRESHNESS_HOURS
            from .coco_worker import timestamp_ms
            try:
                age_ms = now - timestamp_ms(row[8]) if row[8] else None
            except Exception:
                age_ms = None
            if (surface != 'feed' or age_ms is None or not 0 <= age_ms <=
                    FRESHNESS_HOURS.get(row[5], 48) * 3600000):
                _withhold("web_stale_or_wrong_surface")
                continue
        purpose = _evidence_purpose(row[5], web=web)
        buckets[purpose].append(dict(record_id=row[0], revision=row[1], source_id=row[2],
                                     grant_id=row[3], grant_revision=row[4], category=row[5],
                                     sensitivity=row[6], text=row[7], source_time=row[8],
                                     occurred_at=row[9], effective_at=row[10], due_at=row[11],
                                     expires_at=row[12], sequence=row[13], web=web,
                                     agenda_kind=kind if row[5] == "calendar" and kind in
                                     ("calendar", "reminders") else None))
    if surface == "ideas":
        # Ideas start from subjects. With any learned, no private record joins the run.
        learned = [r for rows_ in buckets.values() for r in rows_ if r["category"] == "interest"]
        if learned:
            if stats is not None:
                stats.update(available=len(learned), selected=len(learned[:max_records]), withheld=withheld)
            return learned[:max_records]
    if surface == "feed":
        buckets["immediate"] = _prioritize_agenda(buckets["immediate"], now)
    # Lease-sized selection only: carry the discovery interest basis
    # into the lease itself. Interest-matched external records sort
    # first in their bucket (fresh generic gov/NU/RTV records must
    # not crowd the interest pool out of the external share), and
    # each top interest's supporting local record is reserved below
    # so composition can cite it as leased evidence.
    basis_interests = []
    if surface == "feed" and max_records <= MAX_RUN_RECORDS:
        local_pool = [r for purpose in _PURPOSE_ORDER
                      for r in buckets[purpose] if not r.get("web")]
        _signals, basis_interests, _taste = interest_basis(
            db, scope, local_pool, now)
        if basis_interests and buckets["external"]:
            from personalization import interest_profile as _ip
            from .channel_registry import CHANNELS as _channels, CHANNEL_SUBJECT as _subjects
            _publisher_topic = {name: topic for topic, (_url, name, _art)
                                in _channels.items()}
            _topic_weight = {i.label: i.weight
                             for i in basis_interests}
            def _external_rank(record):
                text = record.get("text") or ""
                weight, _hit = _ip.match_interest(text, basis_interests)
                # Channel articles rarely name their topic phrase;
                # the publisher provenance maps back to the channel
                # interest that selected it.
                publisher = text.rsplit("\n\nSource: ", 1)[-1] \
                    .split(" — ")[0] if "\n\nSource: " in text else ""
                topic = _publisher_topic.get(publisher, "")
                return -max(weight, _topic_weight.get(topic, 0.0))
            buckets["external"] = sorted(
                buckets["external"], key=_external_rank)
            if any(i.phrases for i in basis_interests):
                turns = {i.label: turn for turn, i in enumerate(
                    _ip.take_turns(basis_interests, now))}

                def _subject(record):
                    text = record.get("text") or ""
                    publisher = text.rsplit("\n\nSource: ", 1)[-1].split(" — ")[0]
                    subject = _subjects.get(_publisher_topic.get(publisher))
                    if subject in turns:
                        return subject
                    _w, hit = _ip.match_interest(text, basis_interests)
                    return hit.label if hit is not None else ""
                buckets["external"].sort(key=lambda r: turns.get(_subject(r), len(turns)))
                from personalization.feed_discovery import is_story

                def _usable(record):
                    title, _, rest = (record.get("text") or "").partition("\n\n")
                    return bool(_subject(record)) and is_story(
                        title, rest.rpartition("\n\nSource: ")[0])
                # The few places go to stories that can actually publish.
                usable = [r for r in buckets["external"] if _usable(r)]
                kept = {id(r) for r in usable}
                buckets["external"] = _ip.spread(usable, _subject) + [
                    r for r in buckets["external"] if id(r) not in kept]
    # Inference leases keep the ADR-072 bounds (defaults); signal
    # extraction for discovery may widen them (same synthesis
    # authorization, signals never leave the host unscreened) --
    # the 24-record/12KB lease slice carried no place/music/health
    # signal live, so channel selection starved.
    selected = _select_bounded(buckets, max_records=max_records,
                               max_bytes=max_bytes)
    reserved = 0
    if basis_interests:
        local_pool = [r for purpose in _PURPOSE_ORDER
                      for r in buckets[purpose] if not r.get("web")]
        by_pair = {(r["record_id"], r["revision"]): r
                   for r in local_pool}
        chosen = {r["record_id"] for r in selected}
        protected = {r["record_id"] for r in selected
                     if r.get("timely_agenda") or r.get("web")}
        size = sum(len((r.get("text") or "").encode("utf-8"))
                   for r in selected)
        # Every basis interest, place first: the place interest sat
        # at #11 live and a top-10 reserve left it uncitable, so
        # local articles assessed generic and died on the cap.
        ordered = sorted(basis_interests,
                         key=lambda i: not i.is_place)
        for interest in ordered:
            support = _support_record(interest, local_pool, by_pair)
            if support is None or support["record_id"] in chosen:
                if support is not None:
                    protected.add(support["record_id"])
                continue
            support_len = len((support.get("text") or "")
                              .encode("utf-8"))
            if len(selected) < max_records and \
                    size + support_len <= max_bytes:
                selected.append(support)
                chosen.add(support["record_id"])
                protected.add(support["record_id"])
                size += support_len
                reserved += 1
                continue
            # Swap out the least load-bearing local record: never a
            # timely agenda seed, a web article, or another
            # interest's reserved support; explore/conversation
            # overflow goes before context/immediate seeds.
            victims = [r for r in selected
                       if r["record_id"] not in protected]
            _victim_rank = {"explore": 0, "conversation": 1,
                            "immediate": 2, "context": 3,
                            "external": 4}
            victims.sort(key=lambda r: (
                _victim_rank.get(_evidence_purpose(
                    r["category"], web=False), 9),
                -len(r.get("text") or "")))
            for victim in victims:
                victim_len = len((victim.get("text") or "")
                                 .encode("utf-8"))
                if size - victim_len + support_len <= max_bytes:
                    selected[selected.index(victim)] = support
                    chosen.discard(victim["record_id"])
                    chosen.add(support["record_id"])
                    protected.add(support["record_id"])
                    size += support_len - victim_len
                    reserved += 1
                    break
    if stats is not None:
        # Full counts, never sampled: what bucketing saw, withheld
        # (by reason) and selected, per purpose and per family.
        from collections import Counter as _Counter
        available = [r for purpose in _PURPOSE_ORDER
                     for r in buckets[purpose]]
        stats.update(
            available=len(available), selected=len(selected),
            available_by_purpose={p: len(buckets[p])
                                  for p in _PURPOSE_ORDER if buckets[p]},
            selected_by_purpose=dict(_Counter(
                _evidence_purpose(r["category"], web=r.get("web"))
                for r in selected)),
            available_by_family=dict(_Counter(
                _family(r) for r in available)),
            selected_by_family=dict(_Counter(
                _family(r) for r in selected)),
            withheld=withheld,
            basis_interests=len(basis_interests),
            basis_reserved=reserved)
    return selected


def lease(db, scope, job_id, *, stats=None):
    """CAS-lease a job and snapshot bounded current evidence for one run.

    Returns a RunPlan, or None when there is no synthesizable evidence (job
    becomes 'empty', truthful no-output). Raises Denied('unavailable') when
    no authorized local runtime exists and Denied('rate_limited') over the
    daily run budget. Expired leases are recovered: the old run is abandoned
    and can never publish.
    """
    scope, now = _context(db, scope)
    job = _job(db, job_id)
    require(job is not None and job["authorization_epoch"] == scope["authorization_epoch"], "stale_epoch")
    if job["state"] == "leased":
        require(job["lease_expires_ms"] <= now, "conflict")
        _abandon_started(db, now, "lease_expired", "WHERE id=?", (job["run_id"],))
        job = _job(db, job_id)
    require(job["state"] in ("queued", "failed"), "conflict")
    if job["state"] == "failed":
        require(job["retry_at_ms"] is not None and job["retry_at_ms"] <= now
                and job["attempt"] < MAX_ATTEMPTS, "conflict")
    runtime = _active_runtime(db)
    require(runtime is not None, "unavailable")
    started = db.execute("SELECT COUNT(*) FROM generation_runs WHERE surface=? AND started_ms>?",
                         (job["surface"], now - 86400000)).fetchone()[0]
    limit = (DAILY_RUN_LIMIT if job["slot_key"].startswith("daily-")
             else DAILY_RUN_LIMIT - SCHEDULED_RESERVE)
    require(started < limit, "rate_limited")
    selection_stats = stats if stats is not None else {}
    evidence = _select_evidence(db, scope, now, surface=job["surface"],
                                stats=selection_stats)
    if not evidence:
        db.execute("""UPDATE generation_jobs SET state='empty',reason='insufficient_evidence',retry_at_ms=NULL,
            updated_ms=? WHERE id=?""", (now, job_id))
        return None
    run_id, token = new_id(), new_id()
    refs = [[e[k] for k in ("record_id", "revision", "source_id", "grant_id", "grant_revision")] for e in evidence]
    watermark = max(e["sequence"] for e in evidence)
    attempt = job["attempt"] + 1
    db.execute("INSERT INTO generation_runs VALUES(?,?,?,?,'local',?,?,?,?,?,?,?,NULL,'started',NULL,?,NULL)",
               (run_id, job_id, attempt, job["surface"], runtime["id"], runtime["revision"],
                runtime["provider_id"], runtime["model_id"], scope["authorization_epoch"], _digest(refs),
                watermark, now))
    for ref in refs:
        db.execute("INSERT INTO generation_run_evidence VALUES(?,?,?,?,?,?)", (run_id, *ref))
    changed = db.execute("""UPDATE generation_jobs SET state='leased',attempt=?,lease_token=?,lease_expires_ms=?,
        run_id=?,reason=NULL,retry_at_ms=NULL,updated_ms=? WHERE id=? AND state=? AND attempt=?""",
                         (attempt, token, now + LEASE_MS, run_id, now, job_id, job["state"], job["attempt"]))
    require(changed.rowcount == 1, "conflict")
    return RunPlan(job_id, run_id, token, job["surface"], job["slot_key"], job["idempotency_key"],
                   scope["authorization_epoch"], runtime, tuple(evidence), watermark,
                   selection_stats=selection_stats)


def _check_lease(db, scope, plan, now):
    require(isinstance(plan, RunPlan), "forbidden")
    job = _job(db, plan.job_id)
    require(job is not None and job["state"] == "leased" and job["lease_token"] == plan.lease_token
            and job["run_id"] == plan.run_id and job["lease_expires_ms"] > now
            and job["authorization_epoch"] == scope["authorization_epoch"] == plan.authorization_epoch,
            "forbidden")
    run = db.execute("""SELECT state,runtime_id,runtime_revision,provider_id,model_id FROM generation_runs
        WHERE id=?""", (plan.run_id,)).fetchone()
    runtime = _active_runtime(db)
    require(run is not None and run[0] == "started" and runtime is not None
            and tuple(run[1:]) == (runtime["id"], runtime["revision"], runtime["provider_id"],
                                   runtime["model_id"]), "forbidden")
    return job


def _run_refs(db, run_id):
    return {(r[0], r[1], r[2], r[3], r[4]) for r in db.execute(
        """SELECT record_id,revision,source_id,grant_id,grant_revision FROM generation_run_evidence
        WHERE run_id=?""", (run_id,))}


def _record_current(db, scope, ref, now):
    record_id, revision, source_id, grant_id, grant_revision = ref
    row = db.execute("""SELECT revision,source_id,grant_id,grant_revision,state,authorization_epoch,sensitivity,expires_at
        FROM evidence_records WHERE id=?""", (record_id,)).fetchone()
    if row is None or tuple(row[:6]) != (revision, source_id, grant_id, grant_revision, "current",
                                         scope["authorization_epoch"]):
        return False
    if row[7] is not None:
        expires = _evidence_time(row[7])
        if expires is None or expires <= now:
            return False
    sens = _synthesis_grant(db, scope, grant_id, grant_revision, source_id, now)
    return sens is not None and row[6] in sens


# Lexical resolution markers. A newer record from the same source
# whose text carries one of these supersedes the snapshot record it refers to.
_RESOLUTION_MARKERS = ("completed", "cancelled", "canceled", "resolved", "closed",
                       "withdrawn", "revoked", "no longer", "changed my mind")


def _resolution_marker(text):
    text = (text or "").casefold()
    return any(marker in text for marker in _RESOLUTION_MARKERS)


def _record_resolved(db, scope, ref, now):
    """True when a snapshot record was resolved by a newer current record.

    The snapshot record itself may still be 'current' in the ledger (its
    revision is unchanged); the newer record from the same source with a
    completion/cancellation/withdrawal marker supersedes it semantically. The
    final resolution check consults this before publication.
    """
    record_id, revision, source_id, grant_id, grant_revision = ref
    rows = db.execute("""SELECT text FROM evidence_records WHERE source_id=? AND state='current'
        AND authorization_epoch=? AND sequence >
        (SELECT sequence FROM evidence_records WHERE id=?)""",
        (source_id, scope["authorization_epoch"], record_id)).fetchall()
    return any(_resolution_marker(text) for (text,) in rows)


def ports(plan, output_digest):
    """publication.publish ports bound to exactly this leased local run.

    verify_evidence: the ref is in the run's snapshot and the record revision,
    grant and synthesis permission are still current.
    verify_generation: CAS lease still held, runtime still the authorized
    revision, every snapshot record still current, generation binding equals
    this run; marks run published and job succeeded in the same transaction.
    """
    require(type(output_digest) is str and DIGEST.fullmatch(output_digest) is not None)

    def verify_evidence(db, scope, ref):
        scope, now = _context(db, scope)
        _check_lease(db, scope, plan, now)
        key = tuple(ref.get(k) for k in ("record_id", "revision", "source_id", "grant_id", "grant_revision"))
        return key in _run_refs(db, plan.run_id) and _record_current(db, scope, key, now)

    def verify_generation(db, scope, surface, generation, idempotency_key):
        scope, now = _context(db, scope)
        _check_lease(db, scope, plan, now)
        require(surface == plan.surface and idempotency_key == plan.idempotency_key
                and generation == plan.generation, "forbidden")
        require(all(_record_current(db, scope, ref, now) for ref in _run_refs(db, plan.run_id)), "forbidden")
        db.execute("UPDATE generation_runs SET state='published',output_digest=?,completed_ms=? WHERE id=?",
                   (output_digest, now, plan.run_id))
        changed = db.execute("""UPDATE generation_jobs SET state='succeeded',lease_token=NULL,lease_expires_ms=NULL,
            reason=NULL,updated_ms=? WHERE id=? AND lease_token=?""", (now, plan.job_id, plan.lease_token))
        require(changed.rowcount == 1, "forbidden")
        return True

    return dict(verify_generation=verify_generation, verify_evidence=verify_evidence)


def finish(db, scope, plan, state, reason, *, retryable=False, output_digest=None):
    """Record a non-published outcome ('empty' or 'failed') for a held lease.

    Returns False when the lease was already lost (recovered, cancelled or
    epoch-rotated); never resurrects. Failed + retryable schedules a fresh
    admitted attempt with exponential backoff, bounded by MAX_ATTEMPTS.
    """
    scope, now = _context(db, scope)
    require(state in ("empty", "failed"))
    _reason(reason)
    try:
        job = _check_lease(db, scope, plan, now)
    except Denied:
        return False
    retry = None
    if state == "failed" and retryable and job["attempt"] < MAX_ATTEMPTS:
        retry = now + RETRY_BASE_MS * (2 ** (job["attempt"] - 1))
    db.execute("UPDATE generation_runs SET state=?,reason=?,output_digest=?,completed_ms=? WHERE id=?",
               (state, reason, output_digest, now, plan.run_id))
    db.execute("""UPDATE generation_jobs SET state=?,lease_token=NULL,lease_expires_ms=NULL,reason=?,retry_at_ms=?,
        updated_ms=? WHERE id=?""", (state, reason, retry, now, plan.job_id))
    return True


def run_offline_display(db, plan, record_ids):
    """True only when every cited record and its grant are ordinary-only."""
    for record_id in record_ids:
        row = db.execute("SELECT sensitivity,grant_id FROM evidence_records WHERE id=?", (record_id,)).fetchone()
        if row is None or row[0] != "ordinary":
            return False
        grant = db.execute("SELECT sensitivities FROM source_grants WHERE id=?", (row[1],)).fetchone()
        if grant is None or json.loads(grant[0]) != ["ordinary"]:
            return False
    return True


# --- status ----------------------------------------------------------------

_STATUS_VALIDATOR = []


def _status_validator():
    if not _STATUS_VALIDATOR:
        from jsonschema import Draft202012Validator, FormatChecker
        schema = json.loads(Path(pub.SCHEMA_PATH).read_text(encoding="utf-8"))
        _STATUS_VALIDATOR.append(Draft202012Validator(
            {"$ref": "#/$defs/generation_status", "$defs": schema["$defs"]}, format_checker=FormatChecker()))
    return _STATUS_VALIDATOR[0]


def generation_status(db, scope, surface):
    """Truthful generation_status entity derived from the job/run ledger."""
    scope, now = _context(db, scope)
    require(surface in SURFACES)
    job = db.execute("""SELECT id FROM generation_jobs WHERE surface=? AND authorization_epoch=?
        ORDER BY updated_ms DESC, rowid DESC LIMIT 1""", (surface, scope["authorization_epoch"])).fetchone()
    job = _job(db, job[0]) if job else None
    attempt = db.execute("SELECT MAX(started_ms) FROM generation_runs WHERE surface=? AND authorization_epoch=?",
                         (surface, scope["authorization_epoch"])).fetchone()[0]
    success = db.execute("""SELECT MAX(completed_ms) FROM generation_runs WHERE surface=? AND state='published'
        AND authorization_epoch=?""", (surface, scope["authorization_epoch"])).fetchone()[0]
    runtime = _active_runtime(db)
    run_id, retry_at, output = None, None, "none"
    if runtime is None:
        phase, reason = "unavailable", "local_runtime_unavailable"
    elif job is None:
        phase, reason = "idle", "no_job"
    else:
        run_id = job["run_id"]
        if job["state"] == "queued":
            phase, reason = "waiting", "queued"
        elif job["state"] == "leased":
            phase, reason = "generating", "running"
        elif job["state"] == "succeeded":
            phase, reason, output = "ready", "published", "personalized"
        elif job["state"] == "empty":
            phase, reason = "idle", job["reason"] or "no_output"
        elif job["state"] == "cancelled":
            phase, reason = "idle", job["reason"] or "cancelled"
        elif job["retry_at_ms"] is not None:
            phase, reason, retry_at = "waiting", job["reason"] or "retry_scheduled", job["retry_at_ms"]
        else:
            phase, reason = "failed", job["reason"] or "generation_failed"
    body = dict(surface=surface, phase=phase, run_id=run_id,
                last_attempt_at=stamp(attempt) if attempt is not None else None,
                last_success_at=stamp(success) if success is not None else None,
                next_run_at=None, retry_at=stamp(retry_at) if retry_at is not None else None,
                reason=reason, output_class=output)
    status = dict(id="generation-" + surface, revision="r" + _digest([body, scope["authorization_epoch"]])[:40],
                  **body)
    require(_status_validator().is_valid(status), "unavailable")
    return status


# --- authorization invalidation --------------------------------------------

def invalidate(db, old_epoch, new_epoch, reason, grant_ids, enrollment_ids):
    """ScopeStore.invalidate hook: publication first, then generation state.

    Purges evidence and root registrations whose grant is no longer the
    active same revision, re-stamps still-authorized evidence with the new
    epoch, cancels every non-terminal job of older epochs and abandons their
    runs. Never commits; raises to roll back the whole epoch transition.
    """
    pub.invalidate(db, old_epoch, new_epoch, reason, grant_ids, enrollment_ids)
    if not _has(db, "generation_meta"):
        return
    scope, now = pub._scope_row(db)
    require(scope["authorization_epoch"] == new_epoch and new_epoch > old_epoch, "stale_epoch")
    stale = """NOT EXISTS(SELECT 1 FROM source_grants g WHERE g.id={t}.grant_id AND g.revision={t}.grant_revision
        AND g.state='active' AND (g.expires_ms IS NULL OR g.expires_ms>?))"""
    db.execute("DELETE FROM evidence_records WHERE " + stale.format(t="evidence_records"), (now,))
    db.execute("DELETE FROM evidence_roots WHERE " + stale.format(t="evidence_roots"), (now,))
    if _has(db, "collection_success"):
        db.execute("DELETE FROM collection_success WHERE " + stale.format(t="collection_success"), (now,))
    db.execute("UPDATE evidence_records SET authorization_epoch=?", (new_epoch,))
    for (run_id,) in db.execute("""SELECT r.id FROM generation_runs r JOIN generation_jobs j ON j.id=r.job_id
            WHERE r.state='started' AND j.authorization_epoch<?""", (new_epoch,)).fetchall():
        db.execute("UPDATE generation_runs SET state='abandoned',reason='authorization_changed',completed_ms=? "
                   "WHERE id=?", (now, run_id))
    db.execute("""UPDATE generation_jobs SET state='cancelled',lease_token=NULL,lease_expires_ms=NULL,
        reason='authorization_changed',retry_at_ms=NULL,updated_ms=?
        WHERE authorization_epoch<? AND state IN ('queued','leased','failed')""", (now, new_epoch))
