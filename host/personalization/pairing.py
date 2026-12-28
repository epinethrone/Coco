"""Offline local-administrator device pairing for ADR-072-A (#60 candidate).

One interactive ceremony on the host, in one process, with no network
listener, route, bearer secret or persisted challenge:

1. Host shows a signed invitation (QR/text) on the local administrator's
   screen. It pins the installation Ed25519 key and the exact scope.
2. The device generates its own Ed25519 key and returns a possession proof
   over the exact invitation digest. Transport is untrusted (paste, AirDrop).
3. The administrator types the 12-character code the device displays. The
   host never displays it; it is a 60-bit hash of the invitation digest and
   device key, so a substituted response or invitation cannot match without
   a 2^60 second preimage inside the 5-minute window.
4. Only then does ScopeStore.enroll_verified run. Its verify_local callback
   consumes the approved ticket once, inside the same DB transaction, and
   only for the exact key, routes, expiry and scope (including epoch).
5. Host returns a receipt signed by the pinned installation key that binds
   the invitation digest, device key and new enrollment_id.

Any failure ends the ceremony. Nothing in the exchange is secret: the device
private key never leaves the device and the installation key never leaves
the host. Rotation and revocation are delegated (default deny); this module
only enrolls. No installed binding, routing or key storage is provided here.
"""
from dataclasses import dataclass
import hashlib
import hmac
import json
import re
import secrets
import time
from urllib.parse import urlsplit

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey

from .coco_worker import (
    DATA_ROUTES, ID, MAX_ENROLLMENT_MS, Denied, b64, decode64, require, stamp,
)

PAIRING_TTL_MS = 5 * 60 * 1000
MAX_MESSAGE = 4096
CROCKFORD = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
REQUIRED_ROUTES = frozenset(("/v1/bootstrap", "/v1/sync"))
HEX32 = re.compile(r"[0-9a-f]{32}\Z")
INVITATION_KEYS = frozenset((
    "kind", "version", "pairing_id", "challenge", "installation_id", "principal_id", "profile_id",
    "scope_id", "authorization_epoch", "installation_public_key", "hermes_profile", "endpoint",
    "routes", "issued_at", "expires_at", "enrollment_expires_at", "signature"))
RESPONSE_KEYS = frozenset(("kind", "version", "pairing_id", "device_public_key", "signature"))
_BEGIN = object()


def _lines(*values):
    return ("\n".join(values) + "\n").encode("utf-8")


def invitation_transcript(inv):
    """Exact bytes signed by the installation key; see the pairing doc."""
    return _lines("COCO-PAIRING-INVITATION-V1", inv["pairing_id"], inv["challenge"],
                  inv["installation_id"], inv["principal_id"], inv["profile_id"], inv["scope_id"],
                  str(inv["authorization_epoch"]), inv["installation_public_key"], inv["hermes_profile"],
                  inv["endpoint"], ",".join(inv["routes"]), inv["issued_at"], inv["expires_at"],
                  inv["enrollment_expires_at"])


def proof_transcript(digest, device_key):
    return _lines("COCO-PAIRING-PROOF-V1", digest, device_key)


def receipt_transcript(digest, device_key, enrollment_id):
    return _lines("COCO-PAIRING-RECEIPT-V1", digest, device_key, enrollment_id)


def comparison_code(digest, device_key):
    """12 Crockford base32 characters (60 bits). Compared, never displayed by host."""
    raw = hashlib.sha256(_lines("COCO-PAIRING-SAS-V1", digest, device_key)).digest()
    value = int.from_bytes(raw[:8], "big") >> 4
    return "".join(CROCKFORD[(value >> (5 * (11 - i))) & 31] for i in range(12))


def _normalize_code(text):
    require(type(text) is str and len(text) <= 64, "forbidden")
    text = text.strip().upper().replace("-", "").replace(" ", "")
    text = text.translate(str.maketrans("OIL", "011"))
    require(len(text) == 12 and all(c in CROCKFORD for c in text), "forbidden")
    return text


def fingerprint(raw_key):
    digest = hashlib.sha256(raw_key).hexdigest()[:16].upper()
    return "-".join(digest[i:i + 4] for i in range(0, 16, 4))


def _endpoint(value):
    require(type(value) is str and 0 < len(value) <= 2048 and value.isascii())
    require(all(0x21 <= ord(c) <= 0x7e for c in value) and "%" not in value and "\\" not in value)
    try:
        parts = urlsplit(value)
        port = parts.port
    except ValueError:
        raise Denied("invalid_request") from None
    require(parts.scheme == "https" and parts.hostname and parts.username is None
            and parts.password is None and not parts.query and not parts.fragment
            and "?" not in value and "#" not in value)
    require(port is None or 0 < port < 65536)
    path = parts.path
    require(path.startswith("/") and not path.endswith("/") and "//" not in path)
    require(not any(seg in (".", "..") for seg in path.split("/")))
    return value


def _strict_json(raw, keys):
    require(type(raw) is bytes and 0 < len(raw) <= MAX_MESSAGE)

    def unique(pairs):
        result = {}
        for key, value in pairs:
            require(key not in result)
            result[key] = value
        return result

    def reject(_):
        raise Denied("invalid_request")

    try:
        value = json.loads(raw.decode("utf-8"), object_pairs_hook=unique, parse_constant=reject,
                           parse_float=reject)
    except (UnicodeError, ValueError, RecursionError):
        raise Denied("invalid_request") from None
    require(type(value) is dict and set(value) == keys)
    require(type(value["version"]) is int and value["version"] == 1)
    return value


@dataclass
class _Ticket:
    store: object
    scope: dict
    public_key: bytes
    routes: tuple
    expires_ms: int
    state: str = "approved"


class LocalPairingAuthority:
    """The ScopeStore verify_local port for local enrollment.

    Returns True exactly once, for the single ticket an interactive ceremony
    approved, and only for the exact transaction details it approved. Every
    other action goes to delegate (default deny); a mismatch burns the ticket.
    """

    def __init__(self, delegate=None):
        self._delegate = delegate
        self._ticket = None
        self._busy = False

    def verify_local(self, db, action, scope, details):
        if action != "enroll":
            if self._delegate is None:
                return False
            return self._delegate(db, action, scope, details) is True
        ticket, self._ticket = self._ticket, None  # single use: consumed or burned here
        if ticket is None or ticket.state != "approved":
            return False
        ticket.state = "consumed"
        return (db is ticket.store.db and db.in_transaction and type(scope) is dict
                and scope == ticket.scope and type(details) is tuple and len(details) == 3
                and details[0] == ticket.public_key and details[1] == ticket.routes
                and type(details[2]) is int and details[2] == ticket.expires_ms)

    def _claim(self):
        require(not self._busy and self._ticket is None, "rate_limited")
        self._busy = True

    def _release(self):
        self._ticket = None
        self._busy = False


class PairingCeremony:
    """One local pairing attempt. Any failure or cancel ends it for good."""

    @classmethod
    def begin(cls, store, authority, *, endpoint, hermes_profile, routes,
              enrollment_lifetime_ms, ttl_ms=PAIRING_TTL_MS, monotonic=time.monotonic):
        return cls(_BEGIN, store, authority, endpoint=endpoint, hermes_profile=hermes_profile,
                   routes=routes, enrollment_lifetime_ms=enrollment_lifetime_ms, ttl_ms=ttl_ms,
                   monotonic=monotonic)

    def __init__(self, token, store, authority, *, endpoint, hermes_profile, routes,
                 enrollment_lifetime_ms, ttl_ms, monotonic):
        require(token is _BEGIN, "admission_unavailable")
        require(isinstance(authority, LocalPairingAuthority) and store.verify_local == authority.verify_local,
                "admission_unavailable")
        require(type(hermes_profile) is str and ID.fullmatch(hermes_profile) is not None)
        endpoint = _endpoint(endpoint)
        require(type(routes) in (list, tuple) and all(type(r) is str for r in routes))
        routes = tuple(sorted(routes))
        require(len(set(routes)) == len(routes) and set(routes) <= DATA_ROUTES
                and REQUIRED_ROUTES <= set(routes))
        require(type(enrollment_lifetime_ms) is int and 0 < enrollment_lifetime_ms <= MAX_ENROLLMENT_MS)
        require(type(ttl_ms) is int and 0 < ttl_ms <= PAIRING_TTL_MS)
        authority._claim()
        self._authority = authority
        self._state = "invited"
        self._device_key = None
        self._code = None
        try:
            scope = store.worker_scope()  # fenced, persisted clock high-water
            now = store.fence()
            self._store = store
            self._scope = scope
            self._routes = routes
            self._deadline = monotonic() + ttl_ms / 1000.0
            self._monotonic = monotonic
            self._expires_ms = now + ttl_ms
            self._enrollment_expires_ms = now + enrollment_lifetime_ms
            inv = dict(kind="coco_pairing_invitation", version=1, pairing_id=secrets.token_hex(16),
                       challenge=b64(secrets.token_bytes(32)), installation_id=scope["installation_id"],
                       principal_id=scope["principal_id"], profile_id=scope["profile_id"],
                       scope_id=scope["scope_id"], authorization_epoch=scope["authorization_epoch"],
                       installation_public_key=b64(store.public), hermes_profile=hermes_profile,
                       endpoint=endpoint, routes=list(routes), issued_at=stamp(now),
                       expires_at=stamp(self._expires_ms),
                       enrollment_expires_at=stamp(self._enrollment_expires_ms))
            transcript = invitation_transcript(inv)
            inv["signature"] = b64(store.installation_key.sign(transcript))
            self._invitation = inv
            self._digest = hashlib.sha256(transcript).hexdigest()
        except BaseException:
            authority._release()
            raise

    def invitation_bytes(self):
        require(self._state in ("invited", "responded"), "forbidden")
        return json.dumps(self._invitation, separators=(",", ":"), sort_keys=True).encode("ascii")

    def _end(self):
        if self._state not in ("ended", "completed"):
            self._state = "ended"
            self._authority._release()

    def cancel(self):
        self._end()

    def _live(self, state):
        require(self._state == state, "forbidden")
        try:
            require(self._monotonic() < self._deadline, "unauthenticated")
            require(self._store.fence() < self._expires_ms, "unauthenticated")
        except BaseException:
            self._end()
            raise

    def receive(self, raw):
        """Verify the device's possession proof. Returns a display summary."""
        self._live("invited")
        try:
            msg = _strict_json(raw, RESPONSE_KEYS)
            require(msg["kind"] == "coco_pairing_response" and type(msg["pairing_id"]) is str
                    and HEX32.fullmatch(msg["pairing_id"]) is not None
                    and hmac.compare_digest(msg["pairing_id"], self._invitation["pairing_id"]), "forbidden")
            require(type(msg["device_public_key"]) is str and type(msg["signature"]) is str)
            device = decode64(msg["device_public_key"], 32)
            require(device != self._store.public, "forbidden")
            try:
                Ed25519PublicKey.from_public_bytes(device).verify(
                    decode64(msg["signature"], 64), proof_transcript(self._digest, msg["device_public_key"]))
            except (InvalidSignature, ValueError):
                raise Denied("unauthenticated") from None
        except BaseException:
            self._end()
            raise
        self._device_key = device
        self._code = comparison_code(self._digest, msg["device_public_key"])
        self._state = "responded"
        inv = self._invitation
        return dict(hermes_profile=inv["hermes_profile"], profile_id=inv["profile_id"],
                    scope_id=inv["scope_id"], endpoint=inv["endpoint"], routes=list(self._routes),
                    enrollment_expires_at=inv["enrollment_expires_at"],
                    device_fingerprint=fingerprint(device))

    def approve(self, typed_code):
        """Local administrator typed the code shown on the device: enroll once."""
        self._live("responded")
        try:
            match = hmac.compare_digest(_normalize_code(typed_code), self._code)
            require(match, "forbidden")
            self._authority._ticket = _Ticket(self._store, dict(self._scope), self._device_key,
                                              self._routes, self._enrollment_expires_ms)
            enrollment_id = self._store.enroll_verified(self._device_key, list(self._routes),
                                                        self._enrollment_expires_ms)
            require(type(enrollment_id) is str and ID.fullmatch(enrollment_id) is not None,
                    "admission_unavailable")
            device = b64(self._device_key)
            signature = self._store.installation_key.sign(receipt_transcript(self._digest, device, enrollment_id))
        except BaseException:
            self._end()
            raise
        self._state = "completed"
        self._authority._release()
        return json.dumps(dict(kind="coco_pairing_receipt", version=1, pairing_id=self._invitation["pairing_id"],
                               enrollment_id=enrollment_id, signature=b64(signature)),
                          separators=(",", ":"), sort_keys=True).encode("ascii")


def interactive_pair(ceremony, tty_in, tty_out, *, show):
    """Run one ceremony on a real local terminal. show(bytes) renders a QR/text.

    Both streams must be TTYs: a pipe, socket or file cannot approve.
    """
    try:
        require(tty_in.isatty() and tty_out.isatty(), "admission_unavailable")
        show(ceremony.invitation_bytes())
        tty_out.write("Scan the invitation in Coco, then paste the device response and press Return:\n")
        tty_out.flush()
        summary = ceremony.receive(tty_in.readline(MAX_MESSAGE + 2).strip().encode("utf-8"))
        tty_out.write("Pair device {device_fingerprint} with Hermes profile {hermes_profile} "
                      "(scope {scope_id}) at {endpoint}\nRoutes: {r}\nExpires: {enrollment_expires_at}\n"
                      "Type the 12-character code shown on the device to approve, or press Return to cancel:\n"
                      .format(r=", ".join(summary["routes"]), **summary))
        tty_out.flush()
        code = tty_in.readline(66).strip()
        if not code:
            raise Denied("forbidden")
        receipt = ceremony.approve(code)
    except BaseException:
        ceremony.cancel()
        raise
    show(receipt)
    tty_out.write("Paired. Scan the receipt in Coco to finish.\n")
    tty_out.flush()
    return receipt
