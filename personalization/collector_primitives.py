"""Bounded read primitives for #73; no wire schema, synthesis or persistence.

The authenticated host integration must supply its live authorization checks
and bounded GET implementation. These functions do not establish authority.
Never log their returned evidence or exception causes.
"""
from __future__ import annotations

from dataclasses import dataclass, field
from datetime import date, datetime, timezone
from types import MappingProxyType
import errno
import math
import os
from pathlib import PurePosixPath
import re
import stat
import time
import unicodedata

ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,199}\Z")
SECRET = re.compile(
    r"(?i)(?:-----BEGIN [A-Z ]*PRIVATE KEY-----|"
    r"\b(?:api[_ -]?key|password|access[_ -]?token|refresh[_ -]?token|"
    r"client[_ -]?secret|authorization)\s*[:=]\s*\S+|"
    r"\bbearer\s+[A-Za-z0-9._~-]{12,}|"
    r"\b(?:sk-[A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|AKIA[A-Z0-9]{16}))"
)
TEXT_EXTENSIONS = frozenset({".md", ".markdown", ".txt", ".org", ".rst", ".adoc"})
PRIVATE = re.compile(r"(?i)(?:^\.|secret|credential|password|token|keychain|^id_rsa|^id_ed25519|^auth\.)")
MAX_TEXT = 1600
MAX_TEXT_BYTES = 6400
MAX_RECORDS = 100
MAX_FILE = 64 * 1024
MAX_RESPONSE = 512 * 1024
MAX_SCAN = 240
MAX_PAGES = 16  # reserve MAX_RESPONSE for each call: at most 8 MiB per slice


class ReadFailure(Exception):
    """Fixed diagnostic only; no paths, source content or provider messages."""
    def __init__(self, reason, retryable=False, *, identity=None):
        super().__init__(reason)
        self.reason = reason
        self.retryable = retryable
        self.identity = identity  # private file metadata, never log or serialize
        self.receipt = None


def check_id(value):
    if not isinstance(value, str) or not ID.fullmatch(value):
        raise ReadFailure("invalid_identity")
    return value


def check_live(authorize, deadline):
    if authorize() is not True:
        raise ReadFailure("authorization_revoked")
    if time.monotonic() >= deadline:
        raise ReadFailure("deadline_exceeded", True)


def http_failure(status):
    if status in (401, 403):
        return ReadFailure("authorization_required")
    if status == 404:
        return ReadFailure("not_found")
    if status in (408, 425, 429, 500, 502, 503, 504):
        return ReadFailure("temporary_host_failure", True)
    return ReadFailure("unsupported_or_invalid_response")


def bounded_catalog(payload, profile, *, nominal=24, cap=100):
    """Pinned backfill is legitimate; a moving window is never a snapshot."""
    if type(nominal) is not int or type(cap) is not int or not 1 <= nominal <= cap <= 100:
        raise ReadFailure("invalid_budget")
    if not isinstance(payload, dict) or payload.get("storage") or payload.get("error"):
        raise ReadFailure("catalog_unavailable")
    rows = payload.get("sessions")
    if not isinstance(rows, list) or len(rows) > 1000:
        raise ReadFailure("catalog_limit")
    unique = {}
    ordinary = 0
    for row in rows:
        if not isinstance(row, dict) or row.get("profile") != profile:
            raise ReadFailure("profile_mismatch")
        sid = check_id(row.get("id"))
        if sid in unique:
            if unique[sid] != row:
                raise ReadFailure("conflicting_session")
            continue
        if row.get("pinned") is not True:
            ordinary += 1
        unique[sid] = row
    if ordinary > nominal:
        raise ReadFailure("unexpected_unpinned_overflow")
    visible = tuple(sid for sid, row in unique.items()
                    if row.get("archived") is False and row.get("hidden") is not True)
    return visible[:cap], len(visible) > cap


@dataclass(frozen=True)
class TranscriptSlice:
    # Provider-native message identities, not the canonical SourceRecord.
    messages: tuple
    before_cursor: str | None
    has_more: bool
    scanned: int
    excluded: int
    observed_keys: tuple = ()
    rejected: tuple = ()  # provider-native key, fixed reason
    native_messages: tuple = ()  # key and permitted message fields
    unkeyed_excluded: int = 0  # cannot identify or withdraw these records
    newest_key: tuple | None = None  # first nonempty chronological page only


def safe_text(value):
    """Conservative content gate, not a DLP or instruction execution boundary."""
    if type(value) is not str or not value.strip():
        raise ReadFailure("empty_record")
    if len(value) > MAX_TEXT:
        raise ReadFailure("oversized_record")
    if any(unicodedata.category(ch) in ("Cc", "Cf", "Cs")
           and ch not in "\n\t\u200c\u200d" for ch in value):
        raise ReadFailure("unsafe_control")
    try:
        if len(value.encode("utf-8", errors="strict")) > MAX_TEXT_BYTES:
            raise ReadFailure("oversized_record")
    except UnicodeError:
        raise ReadFailure("invalid_encoding") from None
    if SECRET.search(value):
        raise ReadFailure("credential_like_record")
    return value


def native_message_key(row):
    """Store-scoped physical fallback; canonical ID mapping is worker-owned."""
    uid = row.get("message_uid")
    if uid is not None:
        return ("uid", check_id(uid))
    rid = row.get("id")
    if type(rid) is not int or rid <= 0:
        raise ReadFailure("invalid_row_id")
    return ("row", check_id(row.get("session_id")), rid)


def _text(row):
    if (row.get("role") not in ("user", "assistant")
            or row.get("tool_calls") or row.get("_compressed_summary")
            or row.get("compacted") or row.get("active") != 1
            or row.get("display_kind") or row.get("display_metadata")
            or row.get("reasoning_only") or row.get("content_truncated")
            or "display_content" in row):
        return None
    content = row.get("content")
    if isinstance(content, list):
        if not all(isinstance(p, dict) and p.get("type") == "text"
                   and isinstance(p.get("text"), str) for p in content):
            return None
        content = "\n".join(p["text"] for p in content)
    if not isinstance(content, str):
        return None
    content = content.strip(" \t\n")
    safe_text(content)
    if row["role"] == "assistant" and len(content) < 40:
        return None
    return content


def transcript_slice(get, authorize, authorized_lineage, profile, session_id, *,
                     before_cursor=None, max_records=24, timeout=15,
                     record_authorize=None, stop_at=None):
    """GET callback: (path, query, max_bytes, deadline) -> (status, JSON).
    authorize(): live trusted principal/epoch check.
    authorized_lineage(session_id): host-owned, live verified set of physical
    session IDs (including ancestors); must check ownership, exclusions and
    continuation edges, not arbitrary client-supplied IDs.
    A transport without these guarantees must not be registered.
    """
    check_id(session_id)
    check_id(profile)
    if type(max_records) is not int or not 1 <= max_records <= 100 or not 0 < timeout <= 30:
        raise ReadFailure("invalid_budget")
    deadline = time.monotonic() + timeout
    cursor = before_cursor
    if cursor is not None and (not isinstance(cursor, str) or not 0 < len(cursor) <= 4096):
        raise ReadFailure("invalid_cursor")
    seen_cursors = {cursor} if cursor else set()
    seen_rows = set()
    records, native_records, observed, rejected = [], [], [], []
    scanned = excluded = pages = unkeyed = 0
    initial_lineage = None
    newest_key = None
    more = True
    while more and len(records) < max_records and scanned < MAX_SCAN and pages < MAX_PAGES:
        check_live(authorize, deadline)
        allowed = frozenset(authorized_lineage(session_id))
        if session_id not in allowed or len(allowed) > 128:
            raise ReadFailure("lineage_unverified")
        for sid in allowed:
            check_id(sid)
        if initial_lineage is None:
            initial_lineage = allowed
        elif initial_lineage != allowed:
            raise ReadFailure("lineage_changed", True)
        limit = min(24, max_records - len(records), MAX_SCAN - scanned)
        query = {"profile": profile, "limit": str(limit), "order": "latest",
                 "inline_images": "false", "include_compacted": "false",
                 "tool_preview_chars": "1"}
        if cursor is not None:
            query["before_cursor"] = cursor
        status, page = get("/api/sessions/" + session_id + "/messages", query,
                           MAX_RESPONSE, deadline)
        pages += 1
        check_live(authorize, deadline)
        if status != 200:
            raise http_failure(status)
        if allowed != frozenset(authorized_lineage(session_id)):
            raise ReadFailure("lineage_changed", True)
        if not isinstance(page, dict) or page.get("profile") != profile or page.get("session_id") not in allowed:
            raise ReadFailure("profile_or_lineage_mismatch")
        if page.get("error"):
            raise ReadFailure("invalid_transcript")
        rows, paging = page.get("messages"), page.get("pagination")
        if not isinstance(rows, list) or len(rows) > limit or not isinstance(paging, dict):
            raise ReadFailure("invalid_transcript")
        if type(paging.get("has_more")) is not bool or "next_cursor" not in paging:
            raise ReadFailure("cursor_not_supported")
        more, following = paging["has_more"], paging["next_cursor"]
        if more:
            if not rows or not isinstance(following, str) or not 0 < len(following) <= 4096 or following in seen_cursors:
                raise ReadFailure("nonadvancing_cursor")
            seen_cursors.add(following)
        elif following is not None:
            raise ReadFailure("invalid_terminal_cursor")
        page_keys = []
        for row in rows:
            check_live(authorize, deadline)
            scanned += 1
            if not isinstance(row, dict) or row.get("session_id") not in allowed:
                raise ReadFailure("row_lineage_mismatch")
            try:
                key = native_message_key(row)
            except ReadFailure:
                # A malformed identity is a per-row failure, not a reason to
                # starve valid messages. Never invent a key or tombstone.
                unkeyed += 1
                excluded += 1
                continue
            if key in seen_rows:
                raise ReadFailure("duplicate_native_message")
            seen_rows.add(key)
            observed.append(key)
            page_keys.append(key)
            rid, stamp = row.get("id"), row.get("timestamp")
            try:
                # The trusted broker must first authorize the source/session page.
                # This fence additionally prevents unauthorized individual indexing.
                if record_authorize is not None and record_authorize(key, row.get("role")) is not True:
                    raise ReadFailure("record_excluded")
                if type(rid) is not int or rid <= 0 or type(stamp) not in (int, float) or not math.isfinite(stamp) or not 0 < stamp <= time.time() + 300:
                    raise ReadFailure("invalid_record_metadata")
                content = _text(row)
                if content is None:
                    # Tool/hidden/rewound rows cannot be retained as evidence.
                    raise ReadFailure("ineligible_record")
            except ReadFailure as error:
                check_live(authorize, deadline)
                if error.retryable or error.reason == "authorization_revoked":
                    raise
                rejected.append((key, error.reason))
                excluded += 1
                continue
            item = (row["session_id"], rid, row["role"], stamp, content)
            records.append(item)
            native_records.append((key, item))
        if newest_key is None and page_keys:
            newest_key = page_keys[-1]  # Hermes latest pages are chronological internally
        cursor = following
        if stop_at is not None and stop_at in observed:
            break
    check_live(authorize, deadline)
    if initial_lineage != frozenset(authorized_lineage(session_id)):
        raise ReadFailure("lineage_changed", True)
    return TranscriptSlice(tuple(records), cursor, more, scanned, excluded,
                           tuple(observed), tuple(rejected), tuple(native_records), unkeyed, newest_key)


def memory_parts(text, *, enabled, authorize=lambda: True, timeout=10):
    """Full bounded file parsing; preserve duplicates and multiline entries.
    No identity is allocated here. Unsafe text never becomes a returned part.
    The digest identifies a current occurrence for worker-ledger reconciliation,
    not a public record ID, and must remain inside private host storage.
    """
    import hashlib
    if enabled is not True:
        raise ReadFailure("memory_disabled")
    if type(text) is not str:
        raise ReadFailure("invalid_encoding")
    if not 0 < timeout <= 30:
        raise ReadFailure("invalid_budget")
    deadline = time.monotonic() + timeout
    check_live(authorize, deadline)
    try:
        if len(text.encode("utf-8", errors="strict")) > MAX_FILE:
            raise ReadFailure("oversized_file")
    except UnicodeError:
        raise ReadFailure("invalid_encoding") from None
    parts = []
    occurrences = {}
    for entry in text.replace("\r\n", "\n").split("\n§\n"):
        check_live(authorize, deadline)
        entry = entry.strip(" \t\n")
        if not entry:
            continue
        fingerprint = hashlib.sha256(entry.encode("utf-8")).hexdigest()
        occurrence = occurrences.get(fingerprint, 0)
        occurrences[fingerprint] = occurrence + 1
        reason = None
        try:
            safe_text(entry)
        except ReadFailure as error:
            reason = error.reason
        parts.append((fingerprint, occurrence, entry if reason is None else None, reason))
    check_live(authorize, deadline)
    return tuple(parts)


def memory_entries(text, *, enabled, limit=MAX_RECORDS):
    if type(limit) is not int or not 1 <= limit <= MAX_RECORDS:
        raise ReadFailure("invalid_budget")
    accepted, excluded = [], 0
    for _, _, entry, reason in memory_parts(text, enabled=enabled):
        if reason is not None or len(accepted) >= limit:
            excluded += 1
        else:
            accepted.append(entry)
    return tuple(accepted), excluded


def _relative_parts(relative):
    if not isinstance(relative, str) or "\x00" in relative:
        raise ReadFailure("invalid_path")
    parts = relative.split("/")
    if len(relative) > 4096 or "\\" in relative or not 1 <= len(parts) <= 12 or any(
            not p or p in (".", "..") or PRIVATE.search(p)
            or PurePosixPath(p).suffix.lower() in (".pem", ".key", ".p12", ".pfx", ".kdbx", ".env")
            or any(unicodedata.category(ch).startswith("C") for ch in p) for p in parts):
        raise ReadFailure("excluded_path")
    return parts


def granted_text(root_fd, relative, authorize, *, timeout=10, memory=False, receipt=False):
    """Read under an already-authorized directory fd, never open a grant path.
    Caller must bind fd to root grant and close it. No symlinks, special files
    or hardlinks; recheck live authority throughout. No filesystem writes.
    """
    if not 0 < timeout <= 30:
        raise ReadFailure("invalid_budget")
    deadline = time.monotonic() + timeout
    check_live(authorize, deadline)
    parts = _relative_parts(relative)
    if memory:
        if relative not in ("memories/USER.md", "memories/MEMORY.md"):
            raise ReadFailure("excluded_path")
    elif PurePosixPath(relative).suffix.lower() not in TEXT_EXTENSIONS:
        raise ReadFailure("unsupported_format")
    if not all(hasattr(os, x) for x in ("O_NOFOLLOW", "O_DIRECTORY", "O_NONBLOCK", "O_CLOEXEC")):
        raise ReadFailure("secure_open_unsupported")
    fd = os.dup(root_fd)
    try:
        if not stat.S_ISDIR(os.fstat(fd).st_mode):
            raise ReadFailure("invalid_root")
        for i, part in enumerate(parts):
            check_live(authorize, deadline)
            flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | (os.O_DIRECTORY if i < len(parts)-1 else os.O_NONBLOCK)
            child = os.open(part, flags, dir_fd=fd)
            os.close(fd)
            fd = child
        before = os.fstat(fd)
        if not stat.S_ISREG(before.st_mode) or before.st_nlink != 1 or before.st_uid != os.getuid():
            raise ReadFailure("unsafe_file")
        if before.st_size > MAX_FILE:
            raise ReadFailure("oversized_file")
        data = bytearray()
        while True:
            check_live(authorize, deadline)
            chunk = os.read(fd, min(8192, MAX_FILE + 1 - len(data)))
            if not chunk:
                break
            data.extend(chunk)
            if len(data) > MAX_FILE:
                raise ReadFailure("oversized_file")
        after = os.fstat(fd)
        if (len(data) != after.st_size or
                (before.st_dev, before.st_ino, before.st_nlink, before.st_size,
                 before.st_mtime_ns, before.st_ctime_ns) !=
                (after.st_dev, after.st_ino, after.st_nlink, after.st_size,
                 after.st_mtime_ns, after.st_ctime_ns)):
            raise ReadFailure("file_changed", True)
        identity = (after.st_dev, after.st_ino, after.st_nlink, after.st_size,
                    after.st_mtime_ns, after.st_ctime_ns)
        check_live(authorize, deadline)
        try:
            body = data.decode("utf-8", errors="strict")
        except UnicodeError:
            raise ReadFailure("invalid_encoding", identity=identity) from None
        if "\x00" in body:
            raise ReadFailure("unsupported_format", identity=identity)
        check_live(authorize, deadline)
        return (body, identity) if receipt else (body, after.st_mtime_ns)
    except OSError as exc:
        if exc.errno == errno.ENOENT:
            raise ReadFailure("not_found") from None
        if exc.errno in (errno.EINTR, errno.EAGAIN, errno.EBUSY, errno.ETIMEDOUT):
            raise ReadFailure("temporary_file_failure", True) from None
        raise ReadFailure("file_access_refused") from None
    finally:
        os.close(fd)


# Integration seam for #74. These are private adapter inputs/results, not wire
# entities or a second grant registry. Only the worker may construct this
# access fence from canonical DB authority. No production registration here.
CANONICAL_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}\Z")
SCOPE_KEYS = ("installation_id", "principal_id", "profile_id", "scope_id")
MEMORY_FILES = {"user_memory": "memories/USER.md", "agent_memory": "memories/MEMORY.md"}
DOCUMENT_CATEGORIES = frozenset(("vault", "notes", "journals", "documents", "files"))
UNSAFE_RECORD_REASONS = frozenset(("record_excluded", "unsafe_control",
                                  "credential_like_record", "oversized_record",
                                  "invalid_encoding", "empty_record"))
MAX_PREVIOUS_KEYS = 20000


def canonical_id(value):
    if type(value) is not str or CANONICAL_ID.fullmatch(value) is None:
        raise ReadFailure("invalid_canonical_identity")
    return value


class CollectionAccess:
    """Trusted worker-only policy seam, using #83 scope/grant fields verbatim.

    authorize(scope, grant, operation, native_key, sensitivity) checks actual
    current DB policy (including registry operation, purpose, source and key).
    classify(native_key, text_or_none) is trusted sensitivity classification;
    None means metadata/pre-read classification. No implicit permission.
    """
    def __init__(self, scope, grant, authorize, classify, *, seconds=30):
        if not 0 < seconds <= 30 or not callable(authorize) or not callable(classify):
            raise ReadFailure("invalid_budget")
        self.scope = MappingProxyType(dict(scope))
        g = dict(grant)
        if "root_binding_id" not in g or "expires_at" not in g:
            raise ReadFailure("invalid_grant")
        for key in ("operations", "allowed_sensitivity"):
            values = g.get(key)
            if not isinstance(values, (tuple, list)) or not all(type(v) is str for v in values):
                raise ReadFailure("invalid_grant")
            g[key] = tuple(values)
        self.grant = MappingProxyType(g)
        self.authorize = authorize
        self.classify = classify
        self.deadline = time.monotonic() + seconds
        for key in SCOPE_KEYS:
            canonical_id(self.scope.get(key))
        for key in ("id", "revision", "source_id", "adapter_id", "provider_id"):
            canonical_id(g.get(key))
        if g.get("root_binding_id") is not None:
            canonical_id(g["root_binding_id"])
        epoch = self.scope.get("authorization_epoch")
        if (type(epoch) is not int or not 1 <= epoch <= 9007199254740991
                or type(g.get("authorization_epoch")) is not int or g["authorization_epoch"] != epoch):
            raise ReadFailure("scope_epoch_mismatch")
        self.require()

    def remaining(self):
        left = self.deadline - time.monotonic()
        if left <= 0:
            raise ReadFailure("deadline_exceeded", True)
        return left

    def current(self):
        self.remaining()
        g = self.grant
        if (g.get("state") != "active" or g.get("purpose") != "personalization"
                or not {"read", "index"} <= set(g["operations"])
                or not set(g["operations"]) <= {"discover", "read", "index", "synthesize", "preview"}
                or not g["allowed_sensitivity"] or not set(g["allowed_sensitivity"]) <= {"ordinary", "personal"}):
            return False
        expiry = g.get("expires_at")
        if expiry is not None:
            try:
                instant = datetime.strptime(expiry, "%Y-%m-%dT%H:%M:%S.%fZ").replace(tzinfo=timezone.utc)
                if instant.timestamp() <= time.time():
                    return False
            except (TypeError, ValueError, OverflowError):
                return False
        return all(self.authorize(self.scope, g, op, None, None) is True for op in ("read", "index"))

    def require(self):
        if not self.current():
            raise ReadFailure("authorization_revoked")

    def permit(self, key, text=None):
        self.require()
        sensitivity = self.classify(key, text)
        if sensitivity not in self.grant["allowed_sensitivity"]:
            return None
        if all(self.authorize(self.scope, self.grant, op, key, sensitivity) is True
               for op in ("read", "index")):
            return sensitivity
        return None

    @property
    def binding(self):
        return tuple(self.scope[k] for k in SCOPE_KEYS) + tuple(self.grant[k] for k in (
            "id", "revision", "source_id", "adapter_id", "provider_id", "purpose", "root_binding_id"))


@dataclass(frozen=True)
class RootBinding:
    # Worker persists this in its existing authorized root registry, never
    # accepts it from a request, and invalidates on grant/root re-enrollment.
    binding: tuple = field(repr=False)
    kind: str
    absolute: str = field(repr=False)
    identity: tuple = field(repr=False)


def _root_fd(absolute):
    if (type(absolute) is not str or not absolute.startswith("/") or len(absolute) > 4096
            or "\\" in absolute or absolute in ("/", os.path.expanduser("~"))):
        raise ReadFailure("invalid_root")
    parts = absolute[1:].split("/")
    if len(parts) > 32 or any(not p or p in (".", "..") or
            p.casefold() in (".ssh", ".aws", ".gnupg", ".keychain", "keychains") or
            re.search(r"(?i)secret|credential|password|token", p) or
            any(unicodedata.category(ch).startswith("C") for ch in p) for p in parts):
        raise ReadFailure("invalid_root")
    if os.name != "posix" or os.open not in os.supports_dir_fd or not all(
            hasattr(os, flag) for flag in ("O_NOFOLLOW", "O_DIRECTORY", "O_CLOEXEC", "O_NONBLOCK")):
        raise ReadFailure("secure_open_unsupported")
    fd = None
    try:
        flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
        fd = os.open("/", flags)
        for part in parts:
            child = os.open(part, flags, dir_fd=fd)
            os.close(fd)
            fd = child
        info = os.fstat(fd)
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o022:
            raise ReadFailure("unsafe_root")
        return os.dup(fd)
    except OSError:
        raise ReadFailure("root_unavailable") from None
    finally:
        if fd is not None:
            os.close(fd)


def _root_identity(fd):
    info = os.fstat(fd)
    return (info.st_dev, info.st_ino, info.st_uid)


def enroll_root(access, absolute, kind, admin_allowed):
    """Trusted selected-profile local admin enrollment ONLY.

    The caller verifies the exact approved root and root_binding_id in its DB.
    This function performs no enrollment persistence or authentication.
    """
    access.require()
    if (kind not in ("memory", "document") or access.grant.get("root_binding_id") is None
            or admin_allowed(access.scope, access.grant, absolute, kind) is not True):
        raise ReadFailure("root_enrollment_denied")
    fd = _root_fd(absolute)
    try:
        access.require()
        if admin_allowed(access.scope, access.grant, absolute, kind) is not True:
            raise ReadFailure("root_enrollment_denied")
        return RootBinding(access.binding, kind, absolute, _root_identity(fd))
    finally:
        os.close(fd)


def _open_bound_root(access, root, kind):
    access.require()
    if (type(root) is not RootBinding or root.binding != access.binding or
            root.kind != kind or access.grant.get("root_binding_id") is None):
        raise ReadFailure("root_grant_mismatch")
    fd = _root_fd(root.absolute)
    try:
        if _root_identity(fd) != root.identity:
            raise ReadFailure("root_replaced")
        access.require()
        return os.dup(fd)
    finally:
        os.close(fd)


def _file_identity_at(fd, relative, access):
    parts = _relative_parts(relative)
    child_fd = os.dup(fd)
    try:
        for i, part in enumerate(parts):
            access.require()
            flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC
            flags |= os.O_DIRECTORY if i < len(parts) - 1 else os.O_NONBLOCK
            child = os.open(part, flags, dir_fd=child_fd)
            os.close(child_fd)
            child_fd = child
        info = os.fstat(child_fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_nlink != 1:
            raise ReadFailure("unsafe_file")
        return (info.st_dev, info.st_ino, info.st_nlink, info.st_size,
                info.st_mtime_ns, info.st_ctime_ns)
    except OSError:
        raise ReadFailure("file_identity_changed", True) from None
    finally:
        os.close(child_fd)


@dataclass(frozen=True)
class FileReceipt:
    root: RootBinding = field(repr=False)
    native_key: tuple = field(repr=False)
    relative: str = field(repr=False)
    identity: tuple = field(repr=False)


def verify_file_receipt(access, receipt, resolve_path):
    """Before handing evidence to worker, recheck selected path and file identity.

    Worker rechecks canonical grant/epoch at commit as well. Filesystem
    stat cannot provide a transaction with the authority DB.
    """
    if access.permit(receipt.native_key) is None:
        raise ReadFailure("record_excluded")
    if resolve_path(receipt.native_key) != receipt.relative:
        raise ReadFailure("file_selection_changed", True)
    fd = _open_bound_root(access, receipt.root, receipt.root.kind)
    try:
        if _file_identity_at(fd, receipt.relative, access) != receipt.identity:
            raise ReadFailure("file_identity_changed", True)
        access.require()
    finally:
        os.close(fd)


def read_bound_text(access, root, key, resolve_path, *, kind):
    if access.permit(key) is None:
        raise ReadFailure("record_excluded")
    relative = resolve_path(key)  # worker-owned selected-file registry, not client path
    if type(relative) is not str:
        raise ReadFailure("file_selection_unavailable")
    fd = _open_bound_root(access, root, kind)
    try:
        try:
            body, identity = granted_text(fd, relative, lambda: access.permit(key) is not None,
                timeout=min(10, access.remaining()), memory=kind == "memory", receipt=True)
        except ReadFailure as error:
            if error.identity is not None:
                receipt = FileReceipt(root, key, relative, error.identity)
                verify_file_receipt(access, receipt, resolve_path)
                error.receipt = receipt
            raise
        receipt = FileReceipt(root, key, relative, identity)
        verify_file_receipt(access, receipt, resolve_path)
        return body, receipt
    finally:
        os.close(fd)


@dataclass(frozen=True)
class LocalRecord:
    key: tuple = field(repr=False)
    category: str
    text: str = field(repr=False)
    sensitivity: str
    # Activity time (when the source record was updated) -- drives recency.
    source_time: str | None = None
    # Distinct temporal fields. ``occurred_at`` is when the
    # event happened (message date, meeting time); ``due_at`` is when it is
    # due; ``effective_at``/``expires_at`` bound the useful window. A meeting
    # months away carries its date in ``occurred_at``, never in ``source_time``.
    occurred_at: str | None = None
    effective_at: str | None = None
    due_at: str | None = None
    expires_at: str | None = None


@dataclass(frozen=True)
class LocalObservation:
    # Native keys and content are private; canonical IDs/revisions/sequences
    # and transactions are assigned by the existing worker DB.
    records: tuple = field(repr=False)
    withdrawals: tuple = field(repr=False)
    withheld: tuple = field(repr=False)
    status: str
    reason: str
    retrieved_count: int | None
    scanned: int
    excluded: int
    pending: int = 0
    retryable: bool = False
    receipts: tuple = field(default=(), repr=False)
    observed_keys: tuple = field(default=(), repr=False)

    def coverage_fields(self):
        """Subset of canonical coverage; worker owns IDs, times and counts at index/contribution."""
        return dict(status=self.status, reason=self.reason,
                    retrieved_count=self.retrieved_count, indexed_count=None,
                    contributed_count=None)


def _previous_keys(keys, prefix):
    previous = set()
    for key in keys:
        if type(key) is not tuple or key[:len(prefix)] != prefix:
            raise ReadFailure("invalid_record_ledger")
        if prefix == ("document",):
            if len(key) != 2 or type(key[1]) is not str or CANONICAL_ID.fullmatch(key[1]) is None:
                raise ReadFailure("invalid_record_ledger")
        elif (len(key) != len(prefix) + 2 or type(key[-2]) is not str
                or re.fullmatch(r"[a-f0-9]{64}", key[-2]) is None
                or type(key[-1]) is not int or key[-1] < 0):
            raise ReadFailure("invalid_record_ledger")
        previous.add(key)
        if len(previous) > MAX_PREVIOUS_KEYS:
            raise ReadFailure("invalid_record_ledger")
    return previous


def _failed_observation(error, previous):
    if error.reason in ("record_excluded", "memory_disabled"):
        # Source-level policy changes must be revalidated and applied by the
        # authority transaction; this is not a substitute for epoch rotation.
        return LocalObservation((), tuple(sorted(previous))[:MAX_RECORDS], (),
            "excluded", error.reason, 0, 0, 0,
            pending=max(0, len(previous)-MAX_RECORDS))
    status = ("transient_error" if error.retryable else
              "unavailable" if error.reason in ("not_found", "root_unavailable", "file_selection_unavailable",
                                                "secure_open_unsupported", "memory_state_unknown")
              else "permanent_error")
    if error.receipt is not None and error.reason in ("invalid_encoding", "unsupported_format"):
        return LocalObservation((), tuple(sorted(previous))[:MAX_RECORDS], (), "partial",
            error.reason, 0, 0, len(previous), pending=max(0, len(previous)-MAX_RECORDS),
            receipts=(error.receipt,))
    # Retryable errors retain still-authorized last-good data until its prior
    # expiry. Ambiguous permanent/unsafe source errors require a hide fence,
    # not an invented deletion.
    return LocalObservation((), (), () if error.retryable else tuple(sorted(previous)), status,
                            error.reason, None, 0, 0, retryable=error.retryable)


def _utc_stamp(seconds):
    try:
        return datetime.fromtimestamp(seconds, timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")
    except (ValueError, TypeError, OverflowError, OSError):
        raise ReadFailure("invalid_source_time") from None


def collect_memory(access, root, category, *, enabled, previous_keys=()):
    """Read one explicitly authorized native memory file, never configuration.

    enabled(category) is the trusted host's live per-store flag. Only a
    fully verified file parse permits per-file absence withdrawals; selection
    caps do not imply deletion. Worker supplies current-grant ledger keys.
    """
    if category not in MEMORY_FILES:
        raise ReadFailure("invalid_memory_category")
    prefix = ("memory", category)
    previous = _previous_keys(previous_keys, prefix)
    file_key = ("memory_file", category)
    resolve = lambda key: MEMORY_FILES[category] if key == file_key else None
    access.require()
    flag = enabled(category)
    if flag is not True:
        return _failed_observation(ReadFailure("memory_disabled" if flag is False else "memory_state_unknown"), previous)
    try:
        body, receipt = read_bound_text(access, root, file_key, resolve, kind="memory")
        parts = memory_parts(body, enabled=True, authorize=access.current,
                             timeout=min(10, access.remaining()))
    except ReadFailure as error:
        if error.reason == "authorization_revoked":
            raise
        return _failed_observation(error, previous)
    seen, accepted, records, withdraw = set(), [], [], set()
    excluded = pending = 0
    for digest, occurrence, entry, reason in parts:
        access.require()
        key = prefix + (digest, occurrence)
        seen.add(key)
        sensitivity = None if reason else access.permit(key, entry)
        if sensitivity is None:
            excluded += 1
            if key in previous:
                withdraw.add(key)
            continue
        accepted.append((key, entry, sensitivity))
        if key in previous:
            continue
        if len(records) >= MAX_RECORDS:
            pending += 1
            continue
        records.append(LocalRecord(key, category, entry, sensitivity))
    withdraw.update(previous - seen)
    verify_file_receipt(access, receipt, resolve)
    flag = enabled(category)
    if flag is not True:
        return _failed_observation(ReadFailure("memory_disabled" if flag is False else "memory_state_unknown"), previous)
    # Revalidate each accepted occurrence immediately before return. Worker
    # repeats per-record and scope/grant checks under its commit fence.
    denied = {key for key, entry, sensitivity in accepted if access.permit(key, entry) != sensitivity}
    if denied:
        withdraw.update(denied & previous)
        records = [record for record in records if record.key not in denied]
        accepted = [item for item in accepted if item[0] not in denied]
        excluded += len(denied)
    pending += max(0, len(withdraw) - MAX_RECORDS)
    partial = bool(excluded or pending)
    access.require()
    return LocalObservation(tuple(records), tuple(sorted(withdraw))[:MAX_RECORDS], (),
        "partial" if partial else ("ready" if accepted else "empty"),
        "memory_partial" if partial else ("content_retrieved" if accepted else "verified_empty"),
        len(accepted), len(parts), excluded, pending, receipts=(receipt,),
        observed_keys=tuple(item[0] for item in accepted))


def collect_documents(access, root, category, keys, *, resolve_path, previous_keys=()):
    """Concrete bounded selected-file adapter (one record per supported file).

    A bad sibling does not invalidate good records. Unknown path absence is
    withheld for revalidation, not a deletion. No recursive account scan.
    """
    if category not in DOCUMENT_CATEGORIES or len(keys) > 16 or len(set(keys)) != len(keys):
        raise ReadFailure("invalid_document_selection")
    previous = _previous_keys(previous_keys, ("document",))
    records, receipts, withdrawals, withheld = [], [], set(), set()
    errors = []
    observed = []
    for opaque in keys:
        canonical_id(opaque)
        key = ("document", opaque)
        access.require()
        receipt = None
        try:
            body, receipt = read_bound_text(access, root, key, resolve_path, kind="document")
            body = body.strip(" \t\n")
            safe_text(body)
            sensitivity = access.permit(key, body)
            if sensitivity is None:
                raise ReadFailure("record_excluded")
            records.append(LocalRecord(key, category, body, sensitivity,
                                      _utc_stamp(receipt.identity[4] / 1e9)))
            receipts.append(receipt)
            observed.append(key)
        except ReadFailure as error:
            access.require()
            errors.append(error)
            receipt = receipt or error.receipt
            if key not in previous:
                continue
            if error.reason == "record_excluded":
                withdrawals.add(key)
            elif receipt is not None and error.reason in UNSAFE_RECORD_REASONS | {"unsupported_format"}:
                try:
                    verify_file_receipt(access, receipt, resolve_path)
                    withdrawals.add(key)
                    receipts.append(receipt)
                except ReadFailure as verify_error:
                    access.require()
                    errors.append(verify_error)
                    if not verify_error.retryable:
                        withheld.add(key)
            elif not error.retryable:
                withheld.add(key)
    # Revalidate the exact record and root before return. Separate good and
    # unsafe receipts so a failing sibling cannot invalidate another record.
    verified, verified_receipts = [], []
    by_key = {receipt.native_key: receipt for receipt in receipts}
    for record in records:
        receipt = by_key[record.key]
        try:
            verify_file_receipt(access, receipt, resolve_path)
            if access.permit(record.key, record.text) != record.sensitivity:
                raise ReadFailure("record_excluded")
            verified.append(record)
            verified_receipts.append(receipt)
        except ReadFailure as error:
            access.require()
            errors.append(error)
            observed.remove(record.key)
            if record.key in previous:
                if error.reason == "record_excluded":
                    withdrawals.add(record.key)
                elif not error.retryable:
                    withheld.add(record.key)
    for key in tuple(withdrawals):
        receipt = by_key.get(key)
        if receipt is None:
            continue  # explicit policy denial; authority transaction rechecks it
        try:
            verify_file_receipt(access, receipt, resolve_path)
            verified_receipts.append(receipt)
        except ReadFailure as error:
            access.require()
            errors.append(error)
            if error.reason != "record_excluded":
                withdrawals.remove(key)
                if not error.retryable:
                    withheld.add(key)
    access.require()
    status = "partial"
    if not verified and not withdrawals and errors and len(errors) >= len(keys):
        if all(error.retryable for error in errors):
            status = "transient_error"
        elif all(error.reason == "record_excluded" for error in errors):
            status = "excluded"
    return LocalObservation(tuple(verified), tuple(sorted(withdrawals)), tuple(sorted(withheld)),
        status, "document_reads_incomplete" if errors else "bounded_document_selection",
        len(verified) if status == "partial" or status == "excluded" else None,
        len(keys), len(keys)-len(verified), retryable=any(error.retryable for error in errors),
        receipts=tuple(verified_receipts), observed_keys=tuple(observed))


PROJECT_INDEX_CATEGORY = "project_index"
_PROJECT_INDEX_NAME = "Projects index.md"
_ACTIVE_PROJECT_HEADER = ("id", "title", "state", "updated", "next action", "note")
_CLOSED_PROJECT_HEADER = ("id", "title", "state", "closed", "result", "note")
_ACTIVE_PROJECT_STATES = {"idea", "ordered", "in-progress"}
_CLOSED_PROJECT_STATES = {"done", "cancelled"}
_PROJECT_ID = re.compile(r"[a-z0-9]+(?:-[a-z0-9]+)*\Z")


def _project_index_rows(body):
    """Strictly project the two registry tables; never interpret notes or next actions."""
    table = None
    separator = False
    tables = set()
    ids = set()
    projects = []
    for line in body.splitlines():
        line = line.strip()
        if not line.startswith("|"):
            if separator or (table is not None and line and not line.startswith("#")):
                raise ReadFailure("invalid_project_index")
            table = None
            continue
        if not line.endswith("|"):
            raise ReadFailure("invalid_project_index")
        cells = tuple(value.strip() for value in re.split(r"(?<!\\)\|", line[1:-1]))
        if table is None:
            if cells not in (_ACTIVE_PROJECT_HEADER, _CLOSED_PROJECT_HEADER) or cells in tables:
                raise ReadFailure("invalid_project_index")
            tables.add(cells)
            table, separator = cells, True
            continue
        if len(cells) != len(table):
            raise ReadFailure("invalid_project_index")
        if separator:
            if not all(re.fullmatch(r":?-{3,}:?", cell) for cell in cells):
                raise ReadFailure("invalid_project_index")
            separator = False
            continue
        project_id, title, state, stamp = cells[:4]
        active = table == _ACTIVE_PROJECT_HEADER
        if (len(ids) >= MAX_RECORDS or len(project_id) > 80 or not _PROJECT_ID.fullmatch(project_id)
                or project_id in ids or state not in
                (_ACTIVE_PROJECT_STATES if active else _CLOSED_PROJECT_STATES)):
            raise ReadFailure("invalid_project_index")
        try:
            if date.fromisoformat(stamp).isoformat() != stamp:
                raise ValueError
        except ValueError:
            raise ReadFailure("invalid_project_index") from None
        ids.add(project_id)
        if active:
            if not 1 <= len(title) <= 120 or re.search(r"[\[\]<>|`/@\\]", title):
                raise ReadFailure("invalid_project_index")
            projects.append((project_id, title, state, stamp))
    if separator or _ACTIVE_PROJECT_HEADER not in tables:
        raise ReadFailure("invalid_project_index")
    return projects


def collect_project_index(access, root, keys, *, resolve_path, previous_keys=()):
    """Read exactly one selected Projects index; evidence is per active registry row."""
    if len(keys) != 1:
        raise ReadFailure("invalid_project_index_selection")
    opaque, = keys
    canonical_id(opaque)
    selected = ("document", opaque)
    if len(previous_keys) > MAX_PREVIOUS_KEYS or any(
            type(key) is not tuple or len(key) != 3 or key[:2] != selected
            or type(key[2]) is not str or not _PROJECT_ID.fullmatch(key[2])
            for key in previous_keys):
        raise ReadFailure("invalid_record_ledger")
    previous = set(previous_keys)

    def index_path(key):
        relative = resolve_path(key)
        if relative != _PROJECT_INDEX_NAME:
            raise ReadFailure("invalid_project_index_selection")
        return relative

    body, receipt = read_bound_text(access, root, selected, index_path, kind="document")
    rows = _project_index_rows(body)
    records, excluded = [], 0
    for project_id, title, state, stamp in rows:
        key = (*selected, project_id)
        text = f"# {title}\nProject: {title}\nStatus: {state}\nUpdated: {stamp}"
        safe_text(text)
        sensitivity = access.permit(key, text)
        if sensitivity is not None:
            records.append(LocalRecord(key, "project", text, sensitivity, stamp + "T00:00:00.000Z"))
        else:
            excluded += 1
    verify_file_receipt(access, receipt, index_path)
    observed = tuple(record.key for record in records)
    withdrawn = tuple(sorted(previous - set(observed)))
    access.require()
    return LocalObservation(tuple(records), withdrawn, (),
        "partial" if excluded else ("ready" if records else "empty"),
        "project_index_policy_exclusions" if excluded else "selected_project_index",
        len(records), len(rows), excluded, receipts=(receipt,), observed_keys=observed)


def known_unsafe_withdrawals(rejected, previous_keys):
    """No deletion from malformed, truncated or omitted transcript rows."""
    previous = set(previous_keys)
    return tuple(dict.fromkeys(key for key, reason in rejected
                               if key in previous and reason in UNSAFE_RECORD_REASONS))


def verified_lineage(store, requested, native_profile, authorize_session):
    """Verified Hermes v1.0.4 read-only repository interface, opened by #74.

    A profile-less legacy row or logical binding outside its proven physical
    compression chain requires independent authority and fails closed here.
    """
    check_id(requested)
    check_id(native_profile)
    if authorize_session(requested) is not True:
        raise ReadFailure("record_excluded")
    target = store.lineage.current_segments((requested,)).get(requested)
    if not isinstance(target, str):
        raise ReadFailure("lineage_unverified")
    chain = tuple(store.lineage.resume_lineage_ids(target))
    if (not chain or len(chain) > 24 or len(set(chain)) != len(chain)
            or requested not in chain or chain[-1] != target):
        raise ReadFailure("lineage_unverified")
    for sid in chain:
        check_id(sid)
        if authorize_session(sid) is not True:
            raise ReadFailure("record_excluded")
        row = store.sessions.get(sid)
        if (row is None or str(row.session_id) != sid or row.profile_name != native_profile
                or row.archived or row.hidden):
            raise ReadFailure("profile_or_lineage_mismatch")
    return chain


def collect_conversations(access, read, profile, *,
                          authorize_session=None, max_records=MAX_RECORDS):
    """Read verified owner conversation transcripts into bounded evidence.

    ``read`` is the trusted Hermes read-only transport: read.get(path,
    query, max_bytes, deadline) -> (status, JSON), plus read.lineage and
    read.sessions for verified_lineage. ``profile`` is the exact native
    profile. ``authorize_session`` is the host's live session-exclusion
    check (default: no extra exclusion beyond verified_lineage).

    Each eligible user/assistant message becomes one record keyed
    ("conversations",) + its native message key, preserving role, timestamp
    and content. transcript_slice's _text already drops hidden reasoning,
    system rows, tool calls, display/compact metadata and inactive records,
    so only owner-authored conversation text reaches evidence; automated
    prompts and feed-post echoes are further held back by the generation
    stage's constant-rejection and specificity extraction. A bounded recent
    view is never a deletion, so nothing is withdrawn here.
    """
    check_id(profile)
    access.require()
    authorize_session = authorize_session or (lambda _sid: True)
    deadline = time.monotonic() + min(30, max(1, access.remaining()))

    def auth():
        return access.current()

    status, payload = read.get(
        "/api/sessions",
        {"profile": profile, "limit": "24", "order": "recent"},
        MAX_RESPONSE, deadline)
    check_live(auth, deadline)
    if status != 200:
        raise http_failure(status)
    visible, _ = bounded_catalog(payload, profile)
    records, scanned, excluded = [], 0, 0
    for sid in visible:
        check_live(auth, deadline)
        chain = verified_lineage(read, sid, profile, authorize_session)
        allowed = frozenset(chain)

        def record_authorize(native_key, _role):
            return access.permit(("conversations",) + native_key) is not None

        try:
            page = transcript_slice(
                read.get, auth, lambda _sid: allowed, profile, sid,
                max_records=min(24, max_records - len(records)),
                timeout=max(1, min(30, int(deadline - time.monotonic()))),
                record_authorize=record_authorize)
        except ReadFailure as error:
            if error.retryable or error.reason == "authorization_revoked":
                raise
            continue
        scanned += page.scanned
        excluded += page.excluded + page.unkeyed_excluded
        for native_key, item in page.native_messages:
            _sid, rid, role, stamp, content = item
            key = ("conversations",) + native_key
            sensitivity = access.permit(key, content)
            if sensitivity is None:
                excluded += 1
                continue
            if len(records) >= max_records:
                break
            text = ("User: " if role == "user" else "Assistant: ") + content
            records.append(LocalRecord(key, "conversation", text,
                                       sensitivity, _utc_stamp(stamp)))
        if len(records) >= max_records:
            break
    access.require()
    status = "ready" if records else "empty"
    reason = "conversation_retrieved" if records else "verified_empty"
    return LocalObservation(tuple(records), (), (), status, reason,
                            len(records), scanned, excluded)


@dataclass(frozen=True)
class TranscriptCheckpoint:
    """Private provider checkpoint, stored in the existing worker cursor ledger."""
    incarnation: str
    root: str
    anchor: tuple | None = field(default=None, repr=False)
    head_cursor: str | None = field(default=None, repr=False)
    pending_head: tuple | None = field(default=None, repr=False)
    backfill_cursor: str | None = field(default=None, repr=False)
    backfill_done: bool = False
    reconcile_required: bool = False


def next_transcript_checkpoint(current, window, *, lane, incarnation, root):
    """Pure proposal only; #74 persists it with the corresponding ingest ACK.

    Never advance head anchor across a bounded gap or a missing old anchor.
    Backfill and head lanes have separate cursors. No deletion from omissions.
    """
    canonical_id(incarnation)
    check_id(root)
    if lane not in ("head", "backfill"):
        raise ReadFailure("invalid_cursor_lane")
    if current is None:
        if lane != "head":
            raise ReadFailure("invalid_cursor_lane")
        return TranscriptCheckpoint(incarnation, root, anchor=window.newest_key,
            backfill_cursor=window.before_cursor, backfill_done=not window.has_more)
    if (current.incarnation, current.root) != (incarnation, root) or current.reconcile_required:
        raise ReadFailure("checkpoint_reconcile_required")
    if lane == "backfill":
        if current.backfill_done or current.backfill_cursor is None:
            raise ReadFailure("invalid_cursor_lane")
        return TranscriptCheckpoint(incarnation, root, current.anchor, current.head_cursor,
            current.pending_head, window.before_cursor, not window.has_more)
    if current.anchor is None:
        return TranscriptCheckpoint(incarnation, root, anchor=window.newest_key,
            backfill_cursor=window.before_cursor, backfill_done=not window.has_more)
    newest = current.pending_head or window.newest_key
    if current.anchor in window.observed_keys:
        return TranscriptCheckpoint(incarnation, root, newest or current.anchor,
            backfill_cursor=current.backfill_cursor, backfill_done=current.backfill_done)
    if window.has_more:
        return TranscriptCheckpoint(incarnation, root, current.anchor, window.before_cursor,
            newest, current.backfill_cursor, current.backfill_done)
    return TranscriptCheckpoint(incarnation, root, current.anchor,
        backfill_cursor=current.backfill_cursor, backfill_done=current.backfill_done,
        reconcile_required=True)
