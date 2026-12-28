"""Disposable ASGI exercise of the Coco read ingress adapter.

Every request below is a real Ed25519-signed ADR-072 proof against a real
private ScopeStore + publication ledger in a temporary directory. The ASGI
driver is a minimal in-process server; it is not the installed Hermes gateway,
the plugin-host child or a mounted route. The injected admission callable is a
test double standing in for the trusted native admission.
"""
from pathlib import Path
import asyncio
import json
import secrets
import sqlite3
import tempfile
import unittest

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from jsonschema import Draft202012Validator, FormatChecker

from host.personalization import publication as pub
from host.personalization.coco_worker import (
    HEADERS, MAX_REQUEST, Proof, ScopeIdentity, ScopeStore, b64, body_hash, decode64, key_bytes, stamp,
)
from host.personalization.ingress import BOOTSTRAP_LIMIT, CocoReadIngress

SCHEMA = json.loads((Path(__file__).resolve().parents[2] /
                     "contracts/personalization/v1/schema.json").read_text())
VALIDATOR = Draft202012Validator(SCHEMA, format_checker=FormatChecker())
SECRET_HEADERS = [(b"authorization", b"Bearer gateway-secret-A"), (b"cookie", b"session=gateway-secret-B"),
                  (b"x-hermes-gateway-ticket", b"gateway-secret-C"),
                  (b"x-hermes-session-token", b"gateway-secret-D"),
                  (b"proxy-authorization", b"Basic gateway-secret-E")]


class RecordingStore:
    """Delegates to the real ScopeStore; records exactly what ingress hands it."""
    def __init__(self, store):
        self._store = store
        self.reserved = []

    def reserve_request(self, **kwargs):
        self.reserved.append(kwargs)
        return self._store.reserve_request(**kwargs)

    def __getattr__(self, name):
        return getattr(self._store, name)


class Exchange:
    def __init__(self):
        self.messages = []
        self.receives = 0

    @property
    def start(self):
        starts = [m for m in self.messages if m["type"] == "http.response.start"]
        return starts[0] if starts else None

    @property
    def status(self):
        return self.start["status"]

    @property
    def headers(self):
        return self.start["headers"]

    def header(self, name):
        values = [v for k, v in self.headers if k == name]
        assert len(values) <= 1, values
        return values[0].decode("latin-1") if values else None

    @property
    def body(self):
        return b"".join(m.get("body", b"") for m in self.messages if m["type"] == "http.response.body")


class IngressTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        self.root.chmod(0o700)
        self.identity = ScopeIdentity("fixture-install", "fixture-principal", "fixture-profile", "fixture-scope")
        self.host = Ed25519PrivateKey.generate()
        self.device = Ed25519PrivateKey.generate()
        self.now = 1800000000000
        self.real = ScopeStore(self.root, self.identity, self.host, verify_binding=lambda *_: True,
                               verify_local=lambda *_: True, invalidate=pub.invalidate,
                               initialize=True, clock=lambda: self.now)
        self.addCleanup(lambda: self.real.close())
        with self.real.host_operation(self.real.worker_scope()) as db:
            pub.migrate(db)
        self.enrollment = self.real.enroll_verified(key_bytes(self.device.public_key()),
                                                    ["/v1/bootstrap", "/v1/sync"], self.now + 600000)
        self.store = RecordingStore(self.real)
        self.settings = dict(id="settings", revision="v1", enabled=True, feed_enabled=True,
                             ideas_enabled=True, excluded_categories=[])
        self.admitted = self.identity
        self.admit_calls = []
        self.reads = 0
        self.app = CocoReadIngress(self.store, admit=self.admit, read_state=self.read_state,
                                   read_sync=self.read_sync)

    # --- injected ports ------------------------------------------------------
    def admit(self, scope):
        self.admit_calls.append(scope)
        if isinstance(self.admitted, Exception):
            raise self.admitted
        return self.admitted

    def read_state(self, db, scope):
        self.reads += 1
        return self.settings, pub.high_watermark(db, scope)

    def read_sync(self, db, scope, request):
        return pub.read_sync(db, scope, request)

    # --- helpers --------------------------------------------------------------
    def scope_wire(self):
        return self.real.worker_scope()

    def signed(self, body, route, *, key=None, identity=None, nonce=None):
        ident = identity or self.identity
        proof = Proof(self.enrollment, ident.installation_id, ident.scope_id, ident.profile_id,
                      stamp(self.now), nonce or b64(secrets.token_bytes(32)), "")
        signature = b64((key or self.device).sign(proof.transcript(route, body_hash(body))))
        values = (proof.enrollment_id, proof.installation_id, proof.scope_id, proof.profile_id,
                  proof.issued_at, proof.nonce, signature)
        return [(b"content-type", b"application/json")] + [
            (("x-coco-" + name).encode(), value.encode()) for name, value in zip(HEADERS, values)]

    def sync_body(self, mode="snapshot", base=0, cursor=None, limit=50, scope=None):
        return json.dumps(dict(schema_version=1, kind="sync_request", scope=scope or self.scope_wire(),
                               data=dict(mode=mode, base_watermark=base, cursor=cursor, limit=limit))).encode()

    def call(self, route, body=b"{}", *, headers=None, chunks=None, method="POST", query=b"",
             length=True, extra=(), state=None, scope_type="http", receive=None):
        if headers is None:
            headers = self.signed(body, route)
        headers = list(headers) + list(extra)
        if length:
            headers.append((b"content-length", str(len(body)).encode()))
        scope = dict(type=scope_type, asgi=dict(version="3.0"), http_version="1.1", method=method,
                     scheme="http", path=route, raw_path=route.encode(), query_string=query,
                     root_path="", headers=headers, client=("127.0.0.1", 1), server=("plugin-host", 80))
        if state is not None:
            scope["state"] = state
        parts = list(chunks) if chunks is not None else [body]
        exchange = Exchange()

        async def default_receive():
            exchange.receives += 1
            if parts:
                chunk = parts.pop(0)
                return dict(type="http.request", body=chunk, more_body=bool(parts))
            return dict(type="http.disconnect")

        async def send(message):
            exchange.messages.append(message)

        asyncio.run(self.app(scope, receive or default_receive, send))
        return exchange

    def assert_error(self, exchange, status, code):
        self.assertEqual(exchange.status, status, exchange.body)
        self.assertEqual(exchange.header(b"cache-control"), "no-store, private")
        self.assertEqual(exchange.header(b"content-type"), "application/json")
        self.assertEqual(exchange.header(b"x-content-type-options"), "nosniff")
        self.assertIsNone(exchange.header(b"x-coco-response-signature"))
        self.assertEqual(int(exchange.header(b"content-length")), len(exchange.body))
        envelope = json.loads(exchange.body)
        VALIDATOR.validate(envelope)
        self.assertEqual(envelope["kind"], "error")
        self.assertIsNone(envelope["scope"])
        self.assertEqual(envelope["data"]["code"], code)
        retry = envelope["data"]["retry_after_seconds"]
        self.assertEqual(exchange.header(b"retry-after"), None if retry is None else str(retry))
        for _, secret in SECRET_HEADERS:
            self.assertNotIn(secret, exchange.body)
        return envelope

    def verify_signed(self, exchange, route, headers, status=200):
        nonce = dict(headers)[b"x-coco-nonce"].decode()
        epoch = exchange.header(b"x-coco-response-epoch")
        message = "\n".join(("COCO-PERSONALIZATION-RESPONSE-V1", "POST", route, self.enrollment,
                             self.identity.installation_id, self.identity.scope_id, self.identity.profile_id,
                             nonce, f"{status:03d}", epoch, body_hash(exchange.body), "")).encode()
        self.host.public_key().verify(decode64(exchange.header(b"x-coco-response-signature"), 64), message)

    def nonces(self):
        return self.real.db.execute("SELECT COUNT(*) FROM nonces").fetchone()[0]

    # --- happy path --------------------------------------------------------------
    def test_signed_bootstrap_and_snapshot_end_to_end(self):
        headers = self.signed(b"{}", "/v1/bootstrap")
        boot = self.call("/v1/bootstrap", headers=headers)
        self.assertEqual(boot.status, 200)
        self.assertEqual(boot.header(b"cache-control"), "no-store, private")
        self.assertEqual(boot.header(b"content-type"), "application/json")
        self.assertEqual(int(boot.header(b"content-length")), len(boot.body))
        self.verify_signed(boot, "/v1/bootstrap", headers)
        envelope = json.loads(boot.body)
        VALIDATOR.validate(envelope)
        self.assertEqual(envelope["kind"], "bootstrap")
        self.assertEqual(envelope["scope"], self.scope_wire())

        body = self.sync_body()
        headers = self.signed(body, "/v1/sync")
        page = self.call("/v1/sync", body, headers=headers, chunks=[body[:7], body[7:20], body[20:]])
        self.assertEqual(page.status, 200)
        self.verify_signed(page, "/v1/sync", headers)
        page = json.loads(page.body)
        VALIDATOR.validate(page)
        self.assertEqual(page["kind"], "sync_page")
        self.assertFalse(page["data"]["has_more"])
        self.assertEqual(self.reads, 2)

    def test_chunked_body_without_content_length(self):
        body = self.sync_body()
        page = self.call("/v1/sync", body, length=False, chunks=[body[:10], body[10:]])
        self.assertEqual(page.status, 200, page.body)

    # --- admission ------------------------------------------------------------------
    def test_generic_plugin_boolean_is_not_admission(self):
        self.admitted = None
        exchange = self.call("/v1/bootstrap", state=dict(hosted_http_authenticated=True))
        self.assert_error(exchange, 401, "unauthenticated")
        self.assertEqual(exchange.receives, 0)
        self.assertEqual(self.store.reserved, [])
        self.assertEqual(self.nonces(), 0)

    def test_admission_receives_scope_and_must_name_store_identity(self):
        self.call("/v1/bootstrap")
        self.assertEqual(len(self.admit_calls), 1)
        self.assertEqual(self.admit_calls[0]["path"], "/v1/bootstrap")
        for wrong in (ScopeIdentity("fixture-install", "fixture-principal", "other-profile", "fixture-scope"),
                      True, "fixture-scope", dict(scope_id="fixture-scope")):
            self.admitted = wrong
            exchange = self.call("/v1/bootstrap")
            self.assert_error(exchange, 503, "admission_unavailable")
            self.assertEqual(exchange.receives, 0)
        self.assertEqual(len(self.store.reserved), 1)

    def test_admission_failure_is_generic(self):
        self.admitted = RuntimeError("/private/path/secret.sqlite3")
        exchange = self.assert_error(self.call("/v1/bootstrap"), 503, "admission_unavailable")
        self.assertNotIn("secret", json.dumps(exchange))
        self.assertEqual(self.store.reserved, [])

    def test_client_identity_headers_do_not_select_scope(self):
        other = ScopeIdentity("fixture-install", "fixture-principal", "other-profile", "other-scope")
        headers = self.signed(b"{}", "/v1/bootstrap", identity=other)
        self.assert_error(self.call("/v1/bootstrap", headers=headers), 403, "forbidden")
        self.assertEqual(self.store.reserved[0]["routed_identity"], self.identity)
        self.assertIs(self.store.reserved[0]["outer_verified"], True)
        self.assertEqual(self.reads, 0)

    # --- body limit before buffering ---------------------------------------------------
    def test_declared_oversize_refused_before_any_receive(self):
        body = b"x" * (MAX_REQUEST + 1)
        exchange = self.call("/v1/sync", body)
        self.assert_error(exchange, 413, "invalid_request")
        self.assertEqual(exchange.receives, 0)
        self.assertEqual(self.store.reserved, [])
        exchange = self.call("/v1/bootstrap", b"{" + b" " * BOOTSTRAP_LIMIT + b"}")
        self.assert_error(exchange, 413, "invalid_request")
        self.assertEqual(exchange.receives, 0)

    def test_streamed_oversize_stops_reading_at_limit(self):
        chunk = b"x" * (64 * 1024)
        chunks = [chunk] * 20  # 1.25 MiB offered, cap is 512 KiB
        exchange = self.call("/v1/sync", b"", length=False, chunks=chunks)
        self.assert_error(exchange, 413, "invalid_request")
        self.assertEqual(exchange.receives, MAX_REQUEST // len(chunk) + 1)
        self.assertEqual(self.store.reserved, [])

    def test_understated_content_length_is_refused(self):
        body = self.sync_body()
        headers = self.signed(body, "/v1/sync") + [(b"content-length", b"10")]
        exchange = self.call("/v1/sync", body, headers=headers, length=False)
        self.assert_error(exchange, 400, "invalid_request")
        self.assertLessEqual(exchange.receives, 1)
        self.assertEqual(self.store.reserved, [])

    def test_overstated_content_length_is_refused(self):
        body = self.sync_body()
        headers = self.signed(body, "/v1/sync") + [(b"content-length", str(len(body) + 5).encode())]
        exchange = self.call("/v1/sync", body, headers=headers, length=False)
        self.assert_error(exchange, 400, "invalid_request")
        self.assertEqual(self.store.reserved, [])

    def test_malformed_length_framing_is_refused(self):
        body = b"{}"
        for extra in ([(b"content-length", b"2"), (b"content-length", b"2")],
                      [(b"content-length", b"+2")], [(b"content-length", b"0x2")],
                      [(b"content-length", b"2"), (b"transfer-encoding", b"chunked")]):
            exchange = self.call("/v1/bootstrap", body, length=False, extra=extra)
            self.assert_error(exchange, 400, "invalid_request")
            self.assertEqual(exchange.receives, 0)
        self.assertEqual(self.store.reserved, [])

    def test_client_disconnect_sends_nothing(self):
        body = self.sync_body()
        events = [dict(type="http.request", body=body[:5], more_body=True), dict(type="http.disconnect")]

        async def receive():
            return events.pop(0)
        exchange = self.call("/v1/sync", body, length=False, receive=receive)
        self.assertEqual(exchange.messages, [])
        self.assertEqual(self.store.reserved, [])
        self.assertEqual(self.nonces(), 0)

    def test_stalled_body_times_out(self):
        self.app = CocoReadIngress(self.store, admit=self.admit, read_state=self.read_state,
                                   read_sync=self.read_sync, receive_timeout=0.05)

        async def receive():
            await asyncio.sleep(5)
        exchange = self.call("/v1/sync", self.sync_body(), receive=receive)
        self.assert_error(exchange, 408, "invalid_request")
        self.assertEqual(self.store.reserved, [])

    # --- credentials -----------------------------------------------------------------
    def test_gateway_credentials_never_forwarded_or_echoed(self):
        headers = self.signed(b"{}", "/v1/bootstrap")
        exchange = self.call("/v1/bootstrap", headers=headers, extra=SECRET_HEADERS)
        self.assertEqual(exchange.status, 200)
        forwarded = self.store.reserved[0]["headers"]
        names = {name for name, _ in forwarded}
        self.assertEqual(names, {b"content-type"} | {("x-coco-" + h).encode() for h in HEADERS})
        flat = repr(forwarded).encode() + exchange.body + repr(exchange.headers).encode()
        for _, secret in SECRET_HEADERS:
            self.assertNotIn(secret, flat)
        # The injected admission is trusted host code and sees the raw scope;
        # it is the only consumer allowed to see gateway credentials.
        self.assertIn(SECRET_HEADERS[0], self.admit_calls[0]["headers"])

    def test_duplicate_proof_headers_survive_to_store_and_fail(self):
        headers = self.signed(b"{}", "/v1/bootstrap")
        headers.append((b"x-coco-nonce", b"A" * 43))
        self.assert_error(self.call("/v1/bootstrap", headers=headers), 401, "unauthenticated")

    # --- routing / method / query ---------------------------------------------------
    def test_route_method_query_and_scope_type(self):
        self.assert_error(self.call("/v1/unknown"), 404, "invalid_request")
        self.assert_error(self.call("/v1/sync/"), 404, "invalid_request")
        self.assert_error(self.call("/v1/bootstrap", method="GET"), 405, "invalid_request")
        self.assert_error(self.call("/v1/bootstrap", query=b"token=gateway-secret"), 422, "invalid_request")
        self.assertEqual(self.store.reserved, [])
        # /v1/feedback is a real route since the feedback ledger landed, but this
        # enrollment only admits bootstrap/sync, so a signed feedback request
        # must be refused as forbidden, never routed or applied.
        self.assert_error(self.call("/v1/feedback"), 403, "forbidden")
        self.assertEqual([r["route"] for r in self.store.reserved], ["/v1/feedback"])
        exchange = self.call("/v1/bootstrap", scope_type="websocket")
        self.assertEqual(exchange.messages, [dict(type="websocket.close", code=1008)])

    # --- error mapping, no store ------------------------------------------------------
    def test_replay_and_bad_signature_map_to_fixed_codes(self):
        headers = self.signed(b"{}", "/v1/bootstrap")
        self.assertEqual(self.call("/v1/bootstrap", headers=headers).status, 200)
        self.assert_error(self.call("/v1/bootstrap", headers=headers), 409, "replay_detected")
        forged = self.signed(b"{}", "/v1/bootstrap", key=Ed25519PrivateKey.generate())
        self.assert_error(self.call("/v1/bootstrap", headers=forged), 401, "unauthenticated")
        tampered = self.signed(b"{}", "/v1/bootstrap")
        self.assert_error(self.call("/v1/bootstrap", b"{ }", headers=tampered), 401, "unauthenticated")

    def test_stale_epoch_and_malformed_body(self):
        scope = self.scope_wire()
        scope["authorization_epoch"] += 1
        self.assert_error(self.call("/v1/sync", self.sync_body(scope=scope)), 409, "stale_epoch")
        self.assert_error(self.call("/v1/sync", self.sync_body().replace(b'"limit": 50', b'"limit": 5.0')),
                          422, "invalid_request")
        self.assertEqual(self.reads, 0)

    def test_disabled_settings_forbidden(self):
        self.settings["enabled"] = False
        self.assert_error(self.call("/v1/sync", self.sync_body()), 403, "forbidden")

    def test_rate_limit_carries_bounded_retry_after(self):
        envelope = self.assert_error(self._denied("rate_limited"), 429, "rate_limited")
        self.assertTrue(envelope["data"]["retryable"])
        self.assertTrue(1 <= envelope["data"]["retry_after_seconds"] <= 3600)

    def _denied(self, code):
        from host.personalization.coco_worker import Denied

        def fail(db, scope):
            raise Denied(code)
        self.app = CocoReadIngress(self.store, admit=self.admit, read_state=fail, read_sync=self.read_sync)
        return self.call("/v1/bootstrap")

    def test_store_and_unknown_failures_are_generic_503(self):
        def boom(db, scope):
            raise sqlite3.OperationalError("database /private/scope-v1.sqlite3 is locked")
        self.app = CocoReadIngress(self.store, admit=self.admit, read_state=boom, read_sync=self.read_sync)
        exchange = self.call("/v1/bootstrap")
        envelope = self.assert_error(exchange, 503, "unavailable")
        self.assertNotIn(b"sqlite3", exchange.body)
        self.assertTrue(envelope["data"]["retryable"])
        unknown = self.assert_error(self._denied("fixture_unknown_code"), 503, "unavailable")
        self.assertTrue(unknown["data"]["retryable"])

    def test_every_canonical_code_maps(self):
        expected = dict(unauthenticated=401, forbidden=403, stale_epoch=409, stale_revision=409,
                        reset_required=409, invalid_request=422, unsupported_schema=426, rate_limited=429,
                        unavailable=503, reconfirmation_required=409, replay_detected=409,
                        admission_unavailable=503)
        self.assertEqual(set(expected), set(SCHEMA["$defs"]["error"]["properties"]["code"]["enum"]))
        for code, status in expected.items():
            self.assert_error(self._denied(code), status, code)


if __name__ == "__main__":
    unittest.main()
