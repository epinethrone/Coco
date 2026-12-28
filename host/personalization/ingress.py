"""Coco personalization read ingress (ASGI) behind injected native admission.

Mounted by host-extension/coco-host.patch. It adapts one HTTP request into ``reads.signed_read`` or
``feedback.signed_feedback`` / ``feed_instructions.signed_settings``
(``/v1/bootstrap``,
``/v1/sync``, ``/v1/feedback``).

Trust model (ADR-072-A):
- ``admit(scope)`` is injected trusted host code. It returns the verified
  ``ScopeIdentity`` that the installed native admission bound to this request,
  or None. The adapter never reads ``scope['state']['hosted_http_authenticated']``
  (the installed host's generic plugin Boolean) and never derives identity from
  client headers, query, path or body. The Coco proof headers are verified by
  ``ScopeStore`` against that admitted identity, not used to select it.
- The request body is bounded while it is received from ASGI, before it is
  assembled: a declared Content-Length above the route cap is refused without
  a single ``receive()``, and a streamed body stops at the cap. This cannot bound
  bytes an upstream gateway has already buffered (installed Hermes does).
- Only ``content-type`` and ``x-coco-*`` header pairs reach the store; gateway
  credentials (Authorization, Cookie, Hermes tickets/tokens, anything else) are
  never forwarded, logged or echoed.
- Every outer error is an unsigned ADR-072 ``error`` envelope with
  ``scope: null``, a fixed canonical code, ``Cache-Control: no-store, private``
  and no exception, SQL, path or request detail. The iOS client treats an
  unsigned reply as a transport failure; signed errors remain blocked.
- The store holds one SQLite connection with no thread handoff, so the read
  runs inline on the event loop and requests are naturally serialized.
"""
import asyncio
import json
import re

from .coco_worker import Denied, MAX_REQUEST, ScopeIdentity
from .feedback import signed_feedback
from .feed_instructions import signed_settings
from .reads import signed_read

__all__ = ["BOOTSTRAP_LIMIT", "SYNC_LIMIT", "CocoReadIngress"]

BOOTSTRAP_LIMIT = 64          # bootstrap body must be exactly b"{}"
SYNC_LIMIT = MAX_REQUEST      # same cap ScopeStore.reserve_request enforces
LIMITS = {"/v1/bootstrap": BOOTSTRAP_LIMIT, "/v1/sync": SYNC_LIMIT,
          "/v1/feedback": SYNC_LIMIT, "/v1/settings": SYNC_LIMIT}
RECEIVE_TIMEOUT = 30.0
RATE_LIMIT_RETRY_SECONDS = 120   # NONCE_RETENTION_MS: reservations drain by then
UNAVAILABLE_RETRY_SECONDS = 30
DIGITS = re.compile(rb"[0-9]{1,16}\Z")

# Canonical schema code -> (HTTP status, retryable, Retry-After seconds).
CODES = {
    "unauthenticated": (401, False, None),
    "forbidden": (403, False, None),
    "stale_epoch": (409, False, None),
    "stale_revision": (409, False, None),
    "reset_required": (409, False, None),
    "reconfirmation_required": (409, False, None),
    "replay_detected": (409, False, None),
    "invalid_request": (422, False, None),
    "unsupported_schema": (426, False, None),
    "rate_limited": (429, True, RATE_LIMIT_RETRY_SECONDS),
    "unavailable": (503, True, UNAVAILABLE_RETRY_SECONDS),
    "admission_unavailable": (503, False, None),
}
COMMON_HEADERS = ((b"cache-control", b"no-store, private"), (b"x-content-type-options", b"nosniff"))


class _Refuse(Exception):
    def __init__(self, status, code="invalid_request"):
        super().__init__(code)
        self.status = status
        self.code = code


class _Disconnected(Exception):
    pass


def _error_response(code, status=None):
    default_status, retryable, retry = CODES[code]
    body = json.dumps(dict(schema_version=1, kind="error", scope=None,
                           data=dict(code=code, retryable=retryable, retry_after_seconds=retry)),
                      separators=(",", ":")).encode()
    headers = [(b"content-type", b"application/json"), *COMMON_HEADERS,
               (b"content-length", str(len(body)).encode())]
    if retry is not None:
        headers.append((b"retry-after", str(retry).encode()))
    return status or default_status, headers, body


def _forwardable(headers):
    """Only the proof and media type; raw pairs, duplicates preserved for the store to reject."""
    return [(name, value) for name, value in headers
            if name.lower() == b"content-type" or name.lower().startswith(b"x-coco-")]


def _declared_length(headers):
    lengths = [value for name, value in headers if name.lower() == b"content-length"]
    chunked = any(name.lower() == b"transfer-encoding" for name, _ in headers)
    if len(lengths) > 1 or (lengths and chunked):
        raise _Refuse(400)
    if not lengths:
        return None
    if DIGITS.fullmatch(lengths[0]) is None:
        raise _Refuse(400)
    return int(lengths[0])


class CocoReadIngress:
    """ASGI app for bootstrap/sync reads and the feedback write, relative to the mount."""

    def __init__(self, store, *, admit, read_state, read_sync, receive_timeout=RECEIVE_TIMEOUT):
        if not callable(admit) or not callable(read_state) or not callable(read_sync):
            raise TypeError("admit, read_state and read_sync must be callable")
        self.store = store
        self.admit = admit
        self.read_state = read_state
        self.read_sync = read_sync
        self.receive_timeout = receive_timeout

    async def __call__(self, scope, receive, send):
        kind = scope.get("type")
        if kind == "lifespan":
            await self._lifespan(receive, send)
            return
        if kind != "http":
            if kind == "websocket":
                await send({"type": "websocket.close", "code": 1008})
            return
        try:
            response = await self._handle(scope, receive)
        except _Disconnected:
            return  # nothing reached the store; no one to answer
        status, headers, body = response
        await send({"type": "http.response.start", "status": status, "headers": headers})
        await send({"type": "http.response.body", "body": body, "more_body": False})

    async def _lifespan(self, receive, send):
        while True:
            message = await receive()
            if message["type"] == "lifespan.startup":
                await send({"type": "lifespan.startup.complete"})
            elif message["type"] == "lifespan.shutdown":
                await send({"type": "lifespan.shutdown.complete"})
                return

    async def _handle(self, scope, receive):
        try:
            identity = self._admitted(scope)
            route = scope.get("path")
            if route not in LIMITS:
                raise _Refuse(404)
            if scope.get("method") != "POST":
                raise _Refuse(405)
            if scope.get("query_string", b""):
                raise _Refuse(422)
            headers = list(scope.get("headers") or ())
            body = await self._body(receive, LIMITS[route], _declared_length(headers))
        except _Refuse as refusal:
            return _error_response(refusal.code, refusal.status)
        try:
            if route in ("/v1/feedback", "/v1/settings"):
                handler = signed_feedback if route == "/v1/feedback" else signed_settings
                options = ({"language_only": scope.get("coco_feed_language_only") is True}
                           if route == "/v1/settings" else {})
                response_headers, payload = handler(
                    self.store, method="POST", route=route, headers=_forwardable(headers),
                    body=body, routed_identity=identity, outer_verified=True,
                    read_state=self.read_state, **options)
            else:
                response_headers, payload = signed_read(
                    self.store, method="POST", route=route, headers=_forwardable(headers), body=body,
                    routed_identity=identity, outer_verified=True,
                    read_state=self.read_state, read_sync=self.read_sync)
        except Denied as denied:
            return _error_response(denied.code if denied.code in CODES else "unavailable")
        except Exception:  # store, SQLite or port failure: fixed code, no detail
            return _error_response("unavailable")
        headers = [(name.lower().encode("ascii"), value.encode("ascii"))
                   for name, value in response_headers.items() if name.lower() != "cache-control"]
        headers += [*COMMON_HEADERS, (b"content-length", str(len(payload)).encode())]
        return 200, headers, payload

    def _admitted(self, scope):
        try:
            identity = self.admit(scope)
        except Exception:
            raise _Refuse(503, "admission_unavailable") from None
        if identity is None:
            raise _Refuse(401, "unauthenticated")
        if type(identity) is not ScopeIdentity or identity != self.store.identity:
            raise _Refuse(503, "admission_unavailable")
        return identity

    async def _body(self, receive, limit, declared):
        if declared is not None and declared > limit:
            raise _Refuse(413)
        bound = limit if declared is None else declared
        received = bytearray()
        while True:
            try:
                message = await asyncio.wait_for(receive(), self.receive_timeout)
            except asyncio.TimeoutError:
                raise _Refuse(408) from None
            if message.get("type") == "http.disconnect":
                raise _Disconnected()
            if message.get("type") != "http.request":
                raise _Refuse(400)
            received += message.get("body", b"")
            if len(received) > bound:
                raise _Refuse(413 if declared is None else 400)
            if not message.get("more_body", False):
                break
        if declared is not None and len(received) != declared:
            raise _Refuse(400)
        return bytes(received)
