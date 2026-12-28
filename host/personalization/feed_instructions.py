"""Standing Feed instructions: the owner's customize-pill text, host-side.

The iOS instructions sheet saves locally first (on-device generation reads
that copy, as it always has) and then sends the same text here through the
signed /v1/settings route, so host generation can steer by it too. This
module owns that one value: a singleton row in the scope DB, written only
through the authenticated settings_update operation, read by the generation
pipeline when it builds the model request.

A settings_update may change standing instructions or the appointed
Feed device's language. The consent flags and excluded categories in
the update must already equal the host's current settings, so this route
can never enable a surface, widen consent, or un-exclude a category --
those remain host-admin decisions. ``expected_revision`` is a CAS against
the revision the client last saw (bootstrap settings revision, which this
module overrides once instructions exist); ``request_id`` makes a retried
save idempotent instead of a second revision.
"""
import hashlib
import json
import re
import sqlite3

from .coco_worker import Denied, require, new_id, MAX_REQUEST

MAX_INSTRUCTIONS = 4000  # matches FeedPreferences.maximumInstructionLength
DEVICE_LANGUAGE_VERSION = 1
DEVICE_LANGUAGE_TAG = re.compile(r"[a-z]{2,3}(?:-[A-Z][a-z]{3})?(?:-(?:[A-Z]{2}|[0-9]{3}))?")
NON_LANGUAGES = frozenset(("und", "mul", "zxx", "mis"))

DDL = (
    """CREATE TABLE IF NOT EXISTS feed_instructions(
        singleton INTEGER PRIMARY KEY CHECK(singleton=1),
        revision TEXT NOT NULL, request_id TEXT NOT NULL,
        text TEXT NOT NULL, updated_ms INTEGER NOT NULL,
        authorization_epoch INTEGER NOT NULL)""",
    """CREATE TABLE IF NOT EXISTS feed_device_language(
        singleton INTEGER PRIMARY KEY CHECK(singleton=1),
        enrollment_id TEXT NOT NULL REFERENCES enrollments(id),
        revision TEXT NOT NULL, tag TEXT)""",
)


def ensure(db):
    """Additive, idempotent creation inside the caller's transaction.

    Existing stores predate this table and opening a store never migrates
    it, so the first settings/generation transaction creates it (the same
    pattern as feedback.ensure).
    """
    require(isinstance(db, sqlite3.Connection) and db.in_transaction, "forbidden")
    for statement in DDL:
        db.execute(statement)


def migrate(db):
    ensure(db)


def _row(db):
    ensure(db)
    return db.execute(
        "SELECT revision,request_id,text FROM feed_instructions WHERE singleton=1"
    ).fetchone()


def current(db):
    """(revision, text) of the saved instructions, or (None, '')."""
    row = _row(db)
    return (row[0], row[2]) if row else (None, "")


def generation_instructions(db):
    """The text generation should steer by; '' when never saved."""
    return current(db)[1]


def _device_language_row(db):
    ensure(db)
    return db.execute("""SELECT p.enrollment_id,p.revision,p.tag
        FROM feed_device_language p JOIN enrollments e ON e.id=p.enrollment_id
        JOIN enrollment_routes r ON r.enrollment_id=e.id AND r.route='/v1/settings'
        JOIN scope s ON s.singleton=1
        WHERE p.singleton=1 AND e.state='active' AND e.expires_ms>s.observed_ms""").fetchone()


def _valid_language(tag):
    """Exact canonical tag, matching the Swift decoder's normalization rules."""
    if type(tag) is not str or DEVICE_LANGUAGE_TAG.fullmatch(tag) is None:
        return False
    parts = tag.split("-")
    if parts[0] in NON_LANGUAGES or any(len(part) != 4 or not part.islower() for part in parts[1:-1]):
        return False
    region = parts[-1]
    return region.isascii() and (len(region) == 2 or len(region) == 3) and region.isalnum()


def generation_language(db):
    """Authorized device default for the current scope, or None; no fallback."""
    row = _device_language_row(db)
    return row[2] if row and _valid_language(row[2]) else None


def approve_device_language_enrollment(store, enrollment_id):
    """Appoint one source via the trusted local owner/admin port, never HTTP.

    None withdraws approval. Pairing alone never appoints a source.
    Replacement starts empty; no grant or authorization epoch is changed.
    """
    scope = store.worker_scope()
    with store.host_operation(scope) as db:
        require(store.verify_local(db, "feed_device_language_approval", scope,
                                   (enrollment_id,)) is True, "forbidden")
        _set_device_language_enrollment(db, enrollment_id)


def _set_device_language_enrollment(db, enrollment_id):
    ensure(db)
    if enrollment_id is None:
        db.execute("DELETE FROM feed_device_language WHERE singleton=1")
        return
    require(db.execute("""SELECT 1 FROM enrollments e
        JOIN enrollment_routes r ON r.enrollment_id=e.id AND r.route='/v1/settings'
        JOIN scope s ON s.singleton=1 WHERE e.id=? AND e.state='active'
        AND e.expires_ms>s.observed_ms""", (enrollment_id,)).fetchone() is not None, "forbidden")
    db.execute("""INSERT INTO feed_device_language(singleton,enrollment_id,revision,tag)
        VALUES(1,?,?,NULL) ON CONFLICT(singleton) DO UPDATE SET
        enrollment_id=excluded.enrollment_id,revision=excluded.revision,tag=NULL
        WHERE feed_device_language.enrollment_id<>excluded.enrollment_id""",
        (enrollment_id, new_id()))


def _device_language_settings(db, settings, data, enrollment_id):
    row = _device_language_row(db)
    require(row is not None and row[0] == enrollment_id, "forbidden")
    _, revision, tag = row
    require(type(data) is dict and type(data.get("version")) is int
            and data["version"] == DEVICE_LANGUAGE_VERSION)
    if "tag" in data:
        require(set(data) == {"version", "expected_revision", "tag"})
        require(_valid_language(data["tag"]))
        require(data["expected_revision"] == revision, "stale_revision")
        if tag != data["tag"]:
            revision, tag = new_id(), data["tag"]
            db.execute("UPDATE feed_device_language SET revision=?,tag=? WHERE singleton=1",
                       (revision, tag))
    else:
        require(set(data) == {"version"})
    return dict(merged_settings(db, settings), feed_device_language=dict(
        version=DEVICE_LANGUAGE_VERSION, revision=revision, tag=tag))


def merged_settings(db, settings):
    """Settings as clients should see them: once instructions are saved,
    their revision becomes the settings revision (the CAS base for the
    next save) and the text rides along for reconciliation."""
    revision, text = current(db)
    if revision is None:
        return settings
    return dict(settings, revision=revision, feed_instructions=text)


def _clean(text):
    require(type(text) is str)
    text = text.strip()
    require(bool(text) and len(text) <= MAX_INSTRUCTIONS)
    return text


def apply_update(db, scope, settings, envelope, *, enrollment_id=None):
    """Apply one settings_update inside the caller's transaction.

    Returns the merged settings dict for the personalization_settings
    response. Raises Denied with a canonical code on any refusal; nothing
    is written on refusal.
    """
    data = envelope["data"]
    require(settings.get("enabled") is True and settings.get("feed_enabled") is True,
            "forbidden")
    # Consent is not client-writable here: flags/exclusions must already
    # match the host's settings exactly.
    require(data["enabled"] is settings.get("enabled")
            and data["feed_enabled"] is settings.get("feed_enabled")
            and data["ideas_enabled"] is settings.get("ideas_enabled")
            and sorted(data["excluded_categories"])
            == sorted(settings.get("excluded_categories") or []), "forbidden")
    if "feed_device_language" in data:
        require("feed_instructions" not in data)
        return _device_language_settings(db, settings, data["feed_device_language"], enrollment_id)
    require("feed_instructions" in data)
    text = _clean(data["feed_instructions"])
    row = _row(db)
    if row is not None and row[1] == data["request_id"]:
        # Retry of an already-applied save (crash after apply, lost ack):
        # same request must carry the same text, then it is a no-op.
        require(row[2] == text, "stale_revision")
        return merged_settings(db, settings)
    accepted = {settings.get("revision")}
    if row is not None:
        accepted.add(row[0])
    require(data["expected_revision"] in accepted, "stale_revision")
    revision = "fi." + hashlib.sha256(
        (data["request_id"] + "\x00" + text).encode("utf-8")).hexdigest()[:32]
    now = db.execute("SELECT observed_ms FROM scope WHERE singleton=1").fetchone()[0]
    db.execute(
        "INSERT INTO feed_instructions VALUES(1,?,?,?,?,?) "
        "ON CONFLICT(singleton) DO UPDATE SET revision=excluded.revision,"
        "request_id=excluded.request_id,text=excluded.text,"
        "updated_ms=excluded.updated_ms,"
        "authorization_epoch=excluded.authorization_epoch",
        (revision, data["request_id"], text, now, scope["authorization_epoch"]))
    return merged_settings(db, settings)


def signed_settings(store, *, method, route, headers, body, routed_identity,
                    outer_verified, read_state, language_only=False):
    """Authenticated /v1/settings operation, mirroring feedback.signed_feedback.

    read_state(db, scope) returns (settings, high_watermark) with this
    module's merge already applied by composition. The response is the
    schema-validated, signed personalization_settings envelope.
    """
    from .reads import _check, _unique, _reject, _validator
    require(route == "/v1/settings")
    admission = store.reserve_request(method=method, route=route, headers=headers,
                                      body=body, routed_identity=routed_identity,
                                      outer_verified=outer_verified)
    try:
        envelope = json.loads(body.decode("utf-8"), object_pairs_hook=_unique,
                              parse_constant=_reject, parse_float=_reject)
    except (ValueError, RecursionError):
        raise Denied("invalid_request") from None
    _check(envelope)
    require(type(envelope) is dict and envelope.get("kind") == "settings_update")
    require(_validator().is_valid(envelope))
    if language_only:
        require("feed_device_language" in envelope["data"] and
                "feed_instructions" not in envelope["data"], "forbidden")
    with store.operation(admission, body, envelope["scope"]) as db:
        scope = store.current_scope(db)
        settings, _high = read_state(db, scope.copy())
        merged = apply_update(db, scope, settings, envelope, enrollment_id=admission.enrollment_id)
        result = dict(schema_version=1, kind="personalization_settings",
                      scope=scope, data=merged)
        _check(result)
        require(_validator().is_valid(result), "admission_unavailable")
        payload = json.dumps(result, ensure_ascii=False, allow_nan=False,
                             separators=(",", ":")).encode()
        require(len(payload) <= MAX_REQUEST)
        response_headers = store.signed_response(db, admission, 200, payload)
        response_headers["Content-Type"] = "application/json"
    return response_headers, payload
