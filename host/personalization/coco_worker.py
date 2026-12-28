"""Canonical host authority for ADR-072, G2 production composition.

No HTTP registration, CLI enrollment, inference, legacy export or second
database. Only the trusted #60 installed binding/enrollment and ingress
adapter may construct this repository; that adapter and installed G2
acceptance are still required. Test authority callbacks are not runtime proof.
"""
from contextlib import contextmanager
from dataclasses import dataclass, asdict
from datetime import datetime, timezone, timedelta
from pathlib import Path
import base64
import hashlib
import json
import os
import re
import secrets
import sqlite3
import stat
import time

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey

from .transaction import worker_write

MAX_SEQUENCE = 9007199254740991
MAX_REQUEST = 512 * 1024
MAX_EXECUTION_REQUEST = 16 * 1024
NONCE_RETENTION_MS = 120000
REQUEST_WINDOW_MS = 60000
MAX_ENROLLMENT_MS = 90 * 86400 * 1000
MAX_NONCES = 20000
MAX_ENROLLMENTS = 256
MAX_KEY_HISTORY = 4096
MAX_GRANTS = 4096
MAX_TIME = 253402300799999
VERSION = 1

DATA_ROUTES = frozenset("/v1/" + x for x in (
    "bootstrap", "sync", "coverage", "preview", "feedback", "impressions", "settings"))
EXECUTION_ROUTES = frozenset("/v1/" + x for x in (
    "reserve-target", "validate-idea", "confirm-idea", "dispatch-status"))
ROUTES = DATA_ROUTES | EXECUTION_ROUTES
OPERATIONS = frozenset(("discover", "read", "index", "synthesize", "preview"))
SENSITIVITIES = frozenset(("ordinary", "personal"))
ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}\Z")
STAMP = re.compile(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z\Z")
HEADERS = (
    "enrollment", "installation", "scope", "profile", "issued-at", "nonce", "signature")
EPOCH = datetime(1970, 1, 1, tzinfo=timezone.utc)

# Internal persistence, not a second wire schema. Every row belongs to the
# one immutable scope; no external file UUID/URL/profile selector can bind it.
DDL = (
    """CREATE TABLE scope(
        singleton INTEGER PRIMARY KEY CHECK(singleton=1),
        installation_id TEXT NOT NULL, principal_id TEXT NOT NULL,
        profile_id TEXT NOT NULL, scope_id TEXT NOT NULL UNIQUE,
        installation_public_key BLOB NOT NULL CHECK(length(installation_public_key)=32),
        authorization_epoch INTEGER NOT NULL CHECK(authorization_epoch BETWEEN 1 AND 9007199254740991),
        observed_ms INTEGER NOT NULL CHECK(observed_ms>=0))""",
    """CREATE TABLE enrollments(
        id TEXT PRIMARY KEY, key_revision TEXT NOT NULL,
        public_key BLOB NOT NULL CHECK(length(public_key)=32),
        expires_ms INTEGER NOT NULL, state TEXT NOT NULL CHECK(state IN ('active','revoked','expired')))""",
    """CREATE TABLE enrollment_routes(
        enrollment_id TEXT NOT NULL REFERENCES enrollments(id),
        route TEXT NOT NULL, PRIMARY KEY(enrollment_id,route))""",
    """CREATE TABLE used_device_keys(
        public_key BLOB PRIMARY KEY CHECK(length(public_key)=32))""",
    """CREATE TABLE nonces(
        enrollment_id TEXT NOT NULL REFERENCES enrollments(id),
        nonce BLOB NOT NULL CHECK(length(nonce)=32), reserved_ms INTEGER NOT NULL,
        key_revision TEXT NOT NULL, authorization_epoch INTEGER NOT NULL,
        route TEXT NOT NULL, body_digest TEXT NOT NULL,
        operation_used INTEGER NOT NULL CHECK(operation_used IN (0,1)),
        PRIMARY KEY(enrollment_id,nonce))""",
    "CREATE INDEX nonce_age ON nonces(reserved_ms)",
    """CREATE TABLE source_grants(
        id TEXT PRIMARY KEY, revision TEXT NOT NULL, source_id TEXT NOT NULL,
        authorization_epoch INTEGER NOT NULL, adapter_id TEXT NOT NULL,
        provider_id TEXT NOT NULL, root_binding_id TEXT,
        operations TEXT NOT NULL, sensitivities TEXT NOT NULL,
        expires_ms INTEGER, state TEXT NOT NULL CHECK(state IN ('active','revoked','expired')))""",
    "CREATE UNIQUE INDEX one_active_source_grant ON source_grants(source_id) WHERE state='active'",
)


class Denied(RuntimeError):
    """Fixed canonical error code only, never raw request/SQL/path detail."""
    def __init__(self, code):
        super().__init__(code)
        self.code = code


def require(ok, code="invalid_request"):
    if not ok:
        raise Denied(code)


def ident(value):
    require(type(value) is str and ID.fullmatch(value) is not None)
    return value


def new_id():
    return secrets.token_hex(16)


def time_value(value):
    require(type(value) is int and 0 <= value <= MAX_TIME, "admission_unavailable")
    return value


def timestamp_ms(value):
    require(type(value) is str and STAMP.fullmatch(value) is not None)
    try:
        dt = datetime.fromisoformat(value.replace("Z", "+00:00"))
        delta = dt - EPOCH
        return time_value((delta.days * 86400 + delta.seconds) * 1000 + delta.microseconds // 1000)
    except (ValueError, OverflowError):
        raise Denied("invalid_request") from None


def stamp(value):
    return (EPOCH + timedelta(milliseconds=time_value(value))).isoformat(
        timespec="milliseconds").replace("+00:00", "Z")


def b64(raw):
    return base64.urlsafe_b64encode(raw).decode("ascii").rstrip("=")


def decode64(value, size):
    try:
        raw = base64.urlsafe_b64decode(value + "=" * (-len(value) % 4))
        require(len(raw) == size and b64(raw) == value)
        return raw
    except (ValueError, UnicodeError):
        raise Denied("invalid_request") from None


def key_bytes(key):
    return key.public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)


def body_hash(body):
    require(type(body) is bytes)
    return hashlib.sha256(body).hexdigest()


def tokens(values, allowed):
    require(type(values) in (tuple, list, frozenset) and 0 < len(values) <= len(allowed))
    require(all(type(x) is str and x in allowed for x in values))
    require(len(set(values)) == len(values))
    return tuple(sorted(values))


@dataclass(frozen=True)
class ScopeIdentity:
    installation_id: str
    principal_id: str
    profile_id: str
    scope_id: str

    def __post_init__(self):
        for value in asdict(self).values():
            ident(value)


@dataclass(frozen=True)
class Admission:
    # Produced only after a durable nonce reservation, not caller JSON.
    identity: ScopeIdentity
    epoch: int
    enrollment_id: str
    key_revision: str
    route: str
    nonce: str
    body_digest: str
    nonce_reserved_ms: int


@dataclass(frozen=True)
class Proof:
    enrollment_id: str
    installation_id: str
    scope_id: str
    profile_id: str
    issued_at: str
    nonce: str
    signature: str

    def transcript(self, route, digest):
        return ("\n".join(("COCO-PERSONALIZATION-V1", "POST", route,
            self.enrollment_id, self.installation_id, self.scope_id, self.profile_id,
            self.issued_at, self.nonce, digest)) + "\n").encode("utf-8")


def parse_proof(headers):
    # Raw ASGI header pairs, never a dict that collapses duplicates.
    seen = {}
    content = []
    try:
        for name, value in headers:
            name = name.decode("ascii").lower()
            if name == "content-type":
                content.append(value)
            if name.startswith("x-coco-"):
                name = name[len("x-coco-"):]
                require(name in HEADERS and name not in seen, "unauthenticated")
                seen[name] = value.decode("ascii")
    except (AttributeError, UnicodeError, TypeError, ValueError):
        raise Denied("unauthenticated") from None
    require(content == [b"application/json"] and set(seen) == set(HEADERS), "unauthenticated")
    proof = Proof(*(seen[x] for x in HEADERS))
    for value in (proof.enrollment_id, proof.installation_id, proof.scope_id, proof.profile_id):
        ident(value)
    timestamp_ms(proof.issued_at)
    decode64(proof.nonce, 32)
    decode64(proof.signature, 64)
    return proof


def _private_file(st):
    return (stat.S_ISREG(st.st_mode) and st.st_uid == os.getuid()
            and stat.S_IMODE(st.st_mode) == 0o600 and st.st_nlink == 1)


def _identity(st):
    return (st.st_dev, st.st_ino)


def open_private_db(root, *, initialize=False):
    """root is selected by a verified local binding, never HTTP data.

    The private directory and exclusive trusted OS writer remain the security
    boundary: ordinary SQLite path opening is not a custom safe VFS. No
    untrusted process may write/rebind this directory or its ancestors.
    """
    require(os.name == "posix", "admission_unavailable")
    root = Path(root)
    require(root.is_absolute() and root.resolve(strict=True) == root, "admission_unavailable")
    directory = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    fd = None
    db = None
    try:
        st = os.fstat(directory)
        require(stat.S_ISDIR(st.st_mode) and st.st_uid == os.getuid()
                and stat.S_IMODE(st.st_mode) == 0o700, "admission_unavailable")
        name = "scope-v1.sqlite3"
        flags = os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK
        if initialize:
            flags |= os.O_CREAT
        fd = os.open(name, flags, 0o600, dir_fd=directory)
        file_st = os.fstat(fd)
        require(_private_file(file_st), "admission_unavailable")
        for suffix in ("-journal", "-wal", "-shm"):
            try:
                sidecar = os.stat(name+suffix, dir_fd=directory, follow_symlinks=False)
            except FileNotFoundError:
                continue
            require(_private_file(sidecar), "admission_unavailable")
        db = sqlite3.connect(root / name, timeout=5, isolation_level=None)
        require(_identity(root.stat()) == _identity(st) and
                _identity((root/name).lstat()) == _identity(file_st), "admission_unavailable")
        db.row_factory = sqlite3.Row
        db.execute("PRAGMA foreign_keys=ON")
        db.execute("PRAGMA secure_delete=ON")
        db.execute("PRAGMA temp_store=MEMORY")
        require(db.execute("PRAGMA journal_mode=DELETE").fetchone()[0] == "delete",
                "admission_unavailable")
        return db
    except BaseException:
        if db is not None:
            db.close()
        raise
    finally:
        if fd is not None:
            os.close(fd)
        os.close(directory)


class ScopeStore:
    """One DB, one worker-owned connection per request/job.

    verify_binding(identity, installation_public_key, root) and
    verify_local(db, action, scope, exact_details) must be the trusted
    installed #60/admin adapter consuming the verified one-use local pairing/
    current-key receipt inside the supplied transaction. No I/O or commit.
    No public constructor or route is registered here. invalidate(db, old,
    new, reason, grant_ids, enrollment_ids) belongs to G3's same-DB change/
    tombstone/lease invalidator; it must never commit or perform I/O.
    """
    def __init__(self, root, identity, installation_key, *, verify_binding,
                 verify_local, invalidate, initialize=False,
                 clock=lambda: time.time_ns() // 1000000):
        self.identity = identity
        self.installation_key = installation_key
        self.public = key_bytes(installation_key.public_key())
        self.verify_local = verify_local
        self.invalidate = invalidate
        self.clock = clock
        self.observed = 0
        self._active_admission = None
        self._active_worker_scope = None
        require(isinstance(identity, ScopeIdentity) and len(self.public) == 32
                and callable(verify_local) and callable(invalidate)
                and verify_binding(identity, self.public, Path(root)) is True,
                "admission_unavailable")
        self.db = open_private_db(root, initialize=initialize)
        try:
            self._initialize(initialize)
        except BaseException:
            self.db.close()
            raise

    def close(self):
        self.db.close()

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def _initialize(self, initialize):
        with worker_write(self.db) as db:
            version = db.execute("PRAGMA user_version").fetchone()[0]
            if version == 0:
                require(initialize and not db.execute(
                    "SELECT 1 FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' LIMIT 1").fetchone(),
                    "admission_unavailable")
                for statement in DDL:
                    db.execute(statement)
                db.execute("INSERT INTO scope VALUES(1,?,?,?,?,?,1,?)",
                           (*asdict(self.identity).values(), self.public, time_value(self.clock())))
                db.execute("PRAGMA user_version=1")
            else:
                require(version == VERSION, "admission_unavailable")
            row = self._scope_row()
            require(tuple(row[x] for x in asdict(self.identity)) == tuple(asdict(self.identity).values())
                    and row["installation_public_key"] == self.public, "forbidden")

    def _scope_row(self):
        row = self.db.execute("SELECT * FROM scope WHERE singleton=1").fetchone()
        require(row is not None, "admission_unavailable")
        return row

    def current_scope(self, db):
        require(db is self.db and db.in_transaction, "admission_unavailable")
        return dict(asdict(self.identity), authorization_epoch=self._scope_row()["authorization_epoch"])

    def _sample(self):
        wall = time_value(self.clock())
        self.observed = max(self.observed, wall)
        return wall

    def clock_fence(self):
        """Persist the observed high-water BEFORE an operation may use data.

        This is a separate owner transaction in the same DB. Rejection or
        rollback of a subsequent operation cannot undo it. Clock regression
        denies until trusted wall time catches the persisted high-water.
        """
        with worker_write(self.db) as db:
            previous = self._scope_row()["observed_ms"]
            wall = self._sample()
            high = max(previous, self.observed)
            db.execute("UPDATE scope SET observed_ms=? WHERE singleton=1", (high,))
        require(wall >= high, "admission_unavailable")
        return wall

    def _transition(self, db, reason, grant_ids=(), enrollment_ids=()):
        old = self._scope_row()["authorization_epoch"]
        require(old < MAX_SEQUENCE, "admission_unavailable")
        updated = db.execute("UPDATE scope SET authorization_epoch=? WHERE singleton=1 AND authorization_epoch=?",
                             (old+1, old))
        require(updated.rowcount == 1, "stale_epoch")
        db.execute("UPDATE source_grants SET authorization_epoch=? WHERE state='active'", (old+1,))
        for gid in grant_ids:
            db.execute("UPDATE source_grants SET authorization_epoch=? WHERE id=?", (old+1, gid))
        # The real G3 adapter must update dependent claims, leases, changes,
        # tombstones and receipts here; missing actual adapter blocks routes.
        self.invalidate(db, old, old+1, reason, tuple(grant_ids), tuple(enrollment_ids))
        return old+1

    def fence(self):
        now = self.clock_fence()
        with worker_write(self.db) as db:
            now = max(now, self._scope_row()["observed_ms"])
            enrolled = tuple(row[0] for row in db.execute(
                "SELECT id FROM enrollments WHERE state='active' AND expires_ms<=?", (now,)))
            grants = tuple(row[0] for row in db.execute(
                "SELECT id FROM source_grants WHERE state='active' AND expires_ms<=?", (now,)))
            if enrolled or grants:
                db.execute("UPDATE enrollments SET state='expired' WHERE state='active' AND expires_ms<=?", (now,))
                for gid in grants:
                    db.execute("UPDATE source_grants SET state='expired',revision=? WHERE id=?",
                               (new_id(), gid))
                self._transition(db, "expiry", grants, enrolled)
        return now

    def enroll_verified(self, public_key, routes, expires_ms):
        """Only local-admin proof adapter may call; no remote pairing route."""
        require(type(public_key) is bytes and len(public_key) == 32)
        routes = tokens(routes, DATA_ROUTES)  # execution embargo
        now = self.fence()
        require(now < time_value(expires_ms) <= now + MAX_ENROLLMENT_MS)
        details = (public_key, routes, expires_ms)
        with worker_write(self.db) as db:
            require(self.verify_local(db, "enroll", self.current_scope(db), details) is True, "forbidden")
            now = self._scope_row()["observed_ms"]
            require(now < expires_ms <= now + MAX_ENROLLMENT_MS, "forbidden")
            count = db.execute("SELECT COUNT(*) FROM enrollments").fetchone()[0]
            require(count < MAX_ENROLLMENTS, "rate_limited")
            self._reserve_new_key(db, public_key)
            eid = new_id()
            db.execute("INSERT INTO enrollments VALUES(?,?,?,?,'active')",
                       (eid, new_id(), public_key, expires_ms))
            for route in routes:
                db.execute("INSERT INTO enrollment_routes VALUES(?,?)", (eid, route))
            if count:
                self._transition(db, "device_enrolled", enrollment_ids=(eid,))
        return eid

    def rotate_verified(self, enrollment_id, public_key, expires_ms):
        ident(enrollment_id)
        require(type(public_key) is bytes and len(public_key) == 32)
        now = self.fence()
        require(now < time_value(expires_ms) <= now + MAX_ENROLLMENT_MS)
        try:
            with worker_write(self.db) as db:
                scope = self.current_scope(db)
                self._check_worker_scope(db, scope)
                current = self._enrollment(enrollment_id)
                require(current is not None and current["state"] == "active"
                        and current["expires_ms"] > self._scope_row()["observed_ms"], "unauthenticated")
                # The local verifier must prove current and replacement key
                # possession without changing scope or enrollment state.
                details = (enrollment_id, current["key_revision"], current["public_key"], public_key, expires_ms)
                require(self.verify_local(db, "rotate", scope, details) is True, "forbidden")
                # The verifier may take time: recheck the same scope and all
                # expiry constraints before reserving or replacing a key.
                self._check_worker_scope(db, scope)
                latest = self._enrollment(enrollment_id)
                now = self._scope_row()["observed_ms"]
                require(latest is not None and tuple(latest) == tuple(current)
                        and latest["expires_ms"] > now, "unauthenticated")
                require(now < expires_ms <= now + MAX_ENROLLMENT_MS, "forbidden")
                self._reserve_new_key(db, public_key)
                changed = db.execute(
                    "UPDATE enrollments SET public_key=?,key_revision=?,expires_ms=? WHERE id=? AND key_revision=? AND state='active'",
                    (public_key, new_id(), expires_ms, enrollment_id, current["key_revision"]))
                require(changed.rowcount == 1, "unauthenticated")
        except BaseException:
            # Preserve observed clock progress and process expiry after rollback.
            self.fence()
            raise
        # Routine credential rotation is NOT an epoch change.

    def _reserve_new_key(self, db, public_key):
        require(not db.execute("SELECT 1 FROM used_device_keys WHERE public_key=?", (public_key,)).fetchone(),
                "forbidden")
        require(db.execute("SELECT COUNT(*) FROM used_device_keys").fetchone()[0] < MAX_KEY_HISTORY, "rate_limited")
        db.execute("INSERT INTO used_device_keys VALUES(?)", (public_key,))

    def revoke_verified(self, enrollment_id):
        ident(enrollment_id)
        self.fence()
        with worker_write(self.db) as db:
            require(self.verify_local(db, "revoke", self.current_scope(db), (enrollment_id,)) is True, "forbidden")
            row = self._enrollment(enrollment_id)
            require(row is not None and row["state"] == "active", "forbidden")
            db.execute("UPDATE enrollments SET state='revoked' WHERE id=?", (enrollment_id,))
            self._transition(db, "device_revoked", enrollment_ids=(enrollment_id,))

    def _enrollment(self, eid):
        return self.db.execute("SELECT * FROM enrollments WHERE id=?", (eid,)).fetchone()

    def grant_verified(self, *, source_id, adapter_id, provider_id, root_binding_id,
                       operations, allowed_sensitivity, expires_ms=None):
        """Called only by trusted source registry/local grant adapter, not settings."""
        for value in (source_id, adapter_id, provider_id):
            ident(value)
        if root_binding_id is not None:
            ident(root_binding_id)
        operations = tokens(operations, OPERATIONS)
        allowed_sensitivity = tokens(allowed_sensitivity, SENSITIVITIES)
        now = self.fence()
        require(expires_ms is None or time_value(expires_ms) > now)
        details = (source_id, adapter_id, provider_id, root_binding_id,
                   operations, allowed_sensitivity, expires_ms)
        with worker_write(self.db) as db:
            require(self.verify_local(db, "source_grant", self.current_scope(db), details) is True, "forbidden")
            require(expires_ms is None or expires_ms > self._scope_row()["observed_ms"], "forbidden")
            require(db.execute("SELECT COUNT(*) FROM source_grants").fetchone()[0] < MAX_GRANTS, "rate_limited")
            require(not db.execute("SELECT 1 FROM source_grants WHERE source_id=? AND state='active'",
                                   (source_id,)).fetchone(), "stale_revision")
            gid = new_id()
            epoch = self._scope_row()["authorization_epoch"]
            db.execute("INSERT INTO source_grants VALUES(?,?,?,?,?,?,?,?,?,?,'active')",
                       (gid, new_id(), source_id, epoch, adapter_id, provider_id, root_binding_id,
                        json.dumps(operations), json.dumps(allowed_sensitivity), expires_ms))
            self._transition(db, "source_granted", grant_ids=(gid,))
            return self._grant_wire(db.execute("SELECT * FROM source_grants WHERE id=?", (gid,)).fetchone())

    def revoke_grant_verified(self, grant_id, revision):
        ident(grant_id)
        ident(revision)
        self.fence()
        with worker_write(self.db) as db:
            require(self.verify_local(db, "source_revoke", self.current_scope(db), (grant_id, revision)) is True, "forbidden")
            row = db.execute("SELECT * FROM source_grants WHERE id=?", (grant_id,)).fetchone()
            require(row is not None and row["state"] == "active" and row["revision"] == revision, "stale_revision")
            db.execute("UPDATE source_grants SET state='revoked',revision=? WHERE id=?", (new_id(), grant_id))
            self._transition(db, "source_revoked", grant_ids=(grant_id,))

    @staticmethod
    def _grant_wire(row):
        return dict(id=row["id"], revision=row["revision"], source_id=row["source_id"],
            authorization_epoch=row["authorization_epoch"], adapter_id=row["adapter_id"],
            provider_id=row["provider_id"], root_binding_id=row["root_binding_id"],
            operations=json.loads(row["operations"]), allowed_sensitivity=json.loads(row["sensitivities"]),
            purpose="personalization", state=row["state"],
            expires_at=stamp(row["expires_ms"]) if row["expires_ms"] is not None else None)

    def _check_worker_scope(self, db, expected_scope):
        require(type(expected_scope) is dict and type(expected_scope.get("authorization_epoch")) is int
                and self.current_scope(db) == expected_scope, "stale_epoch")
        now = self._sample()
        require(now >= self._scope_row()["observed_ms"] and now >= self.observed, "admission_unavailable")
        require(not db.execute("SELECT 1 FROM enrollments WHERE state='active' AND expires_ms<=?", (now,)).fetchone()
                and not db.execute("SELECT 1 FROM source_grants WHERE state='active' AND expires_ms<=?", (now,)).fetchone(),
                "stale_epoch")
        db.execute("UPDATE scope SET observed_ms=? WHERE singleton=1", (now,))

    def worker_scope(self):
        """Trusted scheduler/collector snapshot, not an HTTP scope selector."""
        self.fence()
        try:
            with worker_write(self.db) as db:
                scope = self.current_scope(db)
                self._check_worker_scope(db, scope)
                return scope
        except BaseException:
            self.fence()
            raise

    @contextmanager
    def host_operation(self, expected_scope):
        """Caller-owned G3 transaction for trusted worker jobs/receipts.

        Collect/read upstream outside this transaction. Recheck the exact
        DB scope and expiry before and after the callback. Callers
        must borrow the yielded connection and never commit.
        """
        require(self._active_admission is None and self._active_worker_scope is None, "forbidden")
        self.fence()
        try:
            with worker_write(self.db) as db:
                self._check_worker_scope(db, expected_scope)
                self._active_worker_scope = dict(expected_scope)
                try:
                    yield db
                    self._check_worker_scope(db, self._active_worker_scope)
                finally:
                    self._active_worker_scope = None
        except BaseException:
            self.fence()
            raise

    def collector_authorized(self, scope, grant, operation, native_key, sensitivity, *, registry_check):
        """Exact #82 CollectionAccess.authorize callback shape.

        Invoked only by the trusted collector, OUTSIDE a publication
        transaction. Registry callback is a pure DB check of provider/
        adapter/root/lineage/native-key and operation policy, supplied by
        #73/#75. Metadata preflight never confers content authority.
        """
        try:
            scope = dict(scope)
            grant = dict(grant)
            require(operation in ("read", "index") and
                    (native_key is None) == (sensitivity is None), "forbidden")
            require(grant.get("purpose") == "personalization" and
                    type(grant.get("authorization_epoch")) is int and
                    grant["authorization_epoch"] == scope.get("authorization_epoch"), "stale_epoch")
            with self.host_operation(scope) as db:
                live = self.require_grant(db, scope, grant["id"], grant["revision"],
                    source_id=grant["source_id"], adapter_id=grant["adapter_id"],
                    provider_id=grant["provider_id"], root_binding_id=grant["root_binding_id"],
                    operation=operation, sensitivity=sensitivity, metadata_only=native_key is None)
                for key in ("operations","allowed_sensitivity"):
                    grant[key] = list(grant[key])
                require(grant == live, "stale_revision")
                require(registry_check(db, scope, live, operation, native_key, sensitivity) is True, "forbidden")
            return True
        except (Denied, KeyError, TypeError, ValueError):
            return False

    def require_grant(self, db, scope, grant_id, revision, *, source_id, adapter_id,
                      provider_id, root_binding_id, operation, sensitivity, metadata_only=False):
        # Trusted registry/lineage/root proof is additionally required by the
        # collector; matching these columns is not a generic read capability.
        require(self._active_admission is not None or self._active_worker_scope is not None, "forbidden")
        require(type(metadata_only) is bool and
                ((metadata_only and sensitivity is None and operation in ("read","index"))
                 or (not metadata_only and sensitivity in SENSITIVITIES)), "forbidden")
        require(type(scope) is dict and type(scope.get("authorization_epoch")) is int
                and self.current_scope(db) == scope, "stale_epoch")
        row = db.execute("SELECT * FROM source_grants WHERE id=?", (grant_id,)).fetchone()
        now = self._sample()
        require(now >= self._scope_row()["observed_ms"], "admission_unavailable")
        require(row is not None and row["state"] == "active"
                and row["authorization_epoch"] == scope["authorization_epoch"]
                and row["revision"] == revision and row["source_id"] == source_id
                and row["adapter_id"] == adapter_id and row["provider_id"] == provider_id
                and row["root_binding_id"] == root_binding_id
                and operation in json.loads(row["operations"])
                and (metadata_only or sensitivity in json.loads(row["sensitivities"]))
                and (row["expires_ms"] is None or row["expires_ms"] > now), "forbidden")
        return self._grant_wire(row)

    def reserve_request(self, *, method, route, headers, body, routed_identity, outer_verified):
        """Internal admission port for the future actual installed adapter.

        outer_verified and routed_identity MUST come from installed #60
        verified routing/admission and ingress policy, not from headers,
        query, config, envelope or hosted Boolean alone. No mounted route
        can call this until that adapter is independently accepted.
        """
        require(outer_verified is True and routed_identity == self.identity, "admission_unavailable")
        require(method == "POST" and route in ROUTES and type(body) is bytes, "invalid_request")
        require(len(body) <= (MAX_EXECUTION_REQUEST if route in EXECUTION_ROUTES else MAX_REQUEST))
        proof = parse_proof(headers)
        require((proof.installation_id, proof.scope_id, proof.profile_id) ==
                (self.identity.installation_id, self.identity.scope_id, self.identity.profile_id), "forbidden")
        digest = body_hash(body)
        self.fence()
        failure = None
        result = None
        with worker_write(self.db) as db:
            now = self._scope_row()["observed_ms"]
            row = self._enrollment(proof.enrollment_id)
            require(row is not None and row["state"] == "active" and row["expires_ms"] > now,
                    "unauthenticated")
            require(abs(timestamp_ms(proof.issued_at) - now) <= REQUEST_WINDOW_MS, "unauthenticated")
            try:
                Ed25519PublicKey.from_public_bytes(row["public_key"]).verify(
                    decode64(proof.signature, 64), proof.transcript(route, digest))
            except (InvalidSignature, ValueError):
                raise Denied("unauthenticated") from None
            raw_nonce = decode64(proof.nonce, 32)
            db.execute("DELETE FROM nonces WHERE reserved_ms<?", (now-NONCE_RETENTION_MS,))
            if db.execute("SELECT 1 FROM nonces WHERE enrollment_id=? AND nonce=?",
                          (proof.enrollment_id, raw_nonce)).fetchone():
                failure = "replay_detected"
            elif db.execute("SELECT COUNT(*) FROM nonces").fetchone()[0] >= MAX_NONCES:
                failure = "rate_limited"
            else:
                # The nonce commit is independent of later application
                # parsing, stale epoch, authorization denial or rollback.
                epoch = self._scope_row()["authorization_epoch"]
                db.execute("INSERT INTO nonces VALUES(?,?,?,?,?,?,?,0)",
                           (proof.enrollment_id, raw_nonce, now, row["key_revision"], epoch, route, digest))
                if route in EXECUTION_ROUTES:
                    failure = "admission_unavailable"
                elif not db.execute("SELECT 1 FROM enrollment_routes WHERE enrollment_id=? AND route=?",
                                    (proof.enrollment_id, route)).fetchone():
                    failure = "forbidden"
                elif route == "/v1/bootstrap" and body != b"{}":
                    failure = "invalid_request"
                else:
                    result = Admission(self.identity, self._scope_row()["authorization_epoch"],
                                       proof.enrollment_id, row["key_revision"], route,
                                       proof.nonce, digest, now)
        if failure is not None:
            raise Denied(failure)
        return result

    def _check_current(self, db, admission, *, used=1):
        require(db is self.db and db.in_transaction and isinstance(admission, Admission)
                and admission.identity == self.identity, "forbidden")
        now = self._sample()
        scope = self._scope_row()
        require(now >= scope["observed_ms"] and now >= self.observed, "admission_unavailable")
        require(admission.epoch == scope["authorization_epoch"], "stale_epoch")
        row = self._enrollment(admission.enrollment_id)
        require(row is not None and row["state"] == "active"
                and row["key_revision"] == admission.key_revision and row["expires_ms"] > now,
                "unauthenticated")
        require(not db.execute("SELECT 1 FROM enrollments WHERE state='active' AND expires_ms<=?", (now,)).fetchone()
                and not db.execute("SELECT 1 FROM source_grants WHERE state='active' AND expires_ms<=?", (now,)).fetchone(),
                "stale_epoch")
        require(admission.route in DATA_ROUTES and db.execute(
            "SELECT 1 FROM enrollment_routes WHERE enrollment_id=? AND route=?",
            (admission.enrollment_id, admission.route)).fetchone() is not None, "forbidden")
        reserved = db.execute("""SELECT operation_used FROM nonces WHERE enrollment_id=? AND nonce=?
            AND reserved_ms=? AND key_revision=? AND authorization_epoch=? AND route=? AND body_digest=?""",
            (admission.enrollment_id, decode64(admission.nonce, 32), admission.nonce_reserved_ms,
             admission.key_revision, admission.epoch, admission.route, admission.body_digest)).fetchone()
        require(0 <= now-admission.nonce_reserved_ms <= REQUEST_WINDOW_MS and reserved is not None,
                "unauthenticated")
        require(reserved["operation_used"] == used, "replay_detected" if used == 0 else "unauthenticated")
        db.execute("UPDATE scope SET observed_ms=? WHERE singleton=1", (now,))

    @contextmanager
    def operation(self, admission, body, claimed_scope):
        """Use reserved admission for one short owner operation.

        No network/model/file collection inside. Returned response bytes
        must not be delivered before the context commits. JSON decoding and
        full canonical validation belong to the eventual route handler.
        """
        require(isinstance(admission, Admission) and self._active_admission is None
                and self._active_worker_scope is None, "forbidden")
        self.fence()
        try:
            # Atomically claim this *reserved* proof once. The durable claim
            # remains consumed even if application validation or work fails.
            with worker_write(self.db) as db:
                self._check_current(db, admission, used=0)
                count = db.execute("UPDATE nonces SET operation_used=1 WHERE enrollment_id=? AND nonce=? AND operation_used=0",
                                   (admission.enrollment_id, decode64(admission.nonce, 32))).rowcount
                require(count == 1, "replay_detected")
            require(body_hash(body) == admission.body_digest, "invalid_request")
            with worker_write(self.db) as db:
                self._check_current(db, admission)
                if admission.route == "/v1/bootstrap":
                    require(body == b"{}" and claimed_scope is None)
                else:
                    require(type(claimed_scope) is dict and
                            type(claimed_scope.get("authorization_epoch")) is int
                            and claimed_scope == self.current_scope(db), "stale_epoch")
                self._active_admission = admission
                try:
                    yield db
                    self._check_current(db, admission)
                finally:
                    self._active_admission = None
        except BaseException:
            # Even a denied/rolled-back operation cannot unwind the trusted
            # wall-time observation made by this process. No response bytes
            # have been released. If invalidation fails, keep failing closed.
            self.fence()
            raise

    def signed_response(self, db, admission, status, body):
        """Only authenticated, current-scope response materialization.

        Gateway errors are transport failures; no generic signing oracle or
        unauthenticated error endpoint. Full response schema and preview MIME
        validation must occur in the approved route before calling.
        """
        require(self._active_admission is admission, "forbidden")
        self._check_current(db, admission)
        require(type(status) is int and 100 <= status <= 599 and type(body) is bytes)
        require(len(body) <= (10*1024*1024 if admission.route == "/v1/preview" else MAX_REQUEST))
        epoch = str(admission.epoch)
        message = ("\n".join(("COCO-PERSONALIZATION-RESPONSE-V1", "POST", admission.route,
            admission.enrollment_id, self.identity.installation_id, self.identity.scope_id,
            self.identity.profile_id, admission.nonce, f"{status:03d}", epoch, body_hash(body)))+"\n").encode("utf-8")
        return {"Cache-Control": "no-store, private", "X-Coco-Response-Epoch": epoch,
                "X-Coco-Response-Signature": b64(self.installation_key.sign(message))}
