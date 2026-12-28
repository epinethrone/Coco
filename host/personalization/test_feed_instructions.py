"""Standing Feed instructions: signed save, CAS, consent fence, prompt input.

Disposable private ScopeStore and synthetic settings only. The signed test
drives the real ingress adapter with a real Ed25519 proof, exactly like
test_ingress; no live data, network or model is touched.
"""
import asyncio
import copy
import json
import secrets
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from jsonschema import Draft202012Validator, FormatChecker

from host.personalization import feed_instructions as fi
from host.personalization import generation_pipeline as pipe
from host.personalization import publication as pub
from host.personalization.coco_worker import (
    HEADERS, Denied, Proof, ScopeIdentity, ScopeStore, b64, body_hash,
    key_bytes, stamp)
from host.personalization.ingress import CocoReadIngress

NOW = 1800000000000
SCHEMA = json.loads((Path(__file__).resolve().parents[2] /
                     "contracts/personalization/v1/schema.json").read_text())
VALIDATOR = Draft202012Validator(SCHEMA, format_checker=FormatChecker())
TEXT = "Make me a feed about Utrecht cycling and Dutch rail. Keep it short."


class FeedInstructionsTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name).resolve()
        root.chmod(0o700)
        self.identity = ScopeIdentity("fixture-install", "fixture-principal",
                                      "fixture-profile", "fixture-scope")
        self.device = Ed25519PrivateKey.generate()
        self.installation = Ed25519PrivateKey.generate()
        self.root = root
        self.store = ScopeStore(root, self.identity, self.installation,
                                verify_binding=lambda *_: True,
                                verify_local=lambda *_: True,
                                invalidate=lambda *_: None,
                                initialize=True, clock=lambda: NOW)
        self.addCleanup(self.store.close)
        with self.store.host_operation(self.store.worker_scope()) as db:
            pub.migrate(db)
        self.settings = dict(id="settings", revision="v1", enabled=True,
                             feed_enabled=True, ideas_enabled=True,
                             excluded_categories=[])

    def envelope(self, text=TEXT, expected="v1", request="fi.req1", **overrides):
        data = dict(request_id=request, expected_revision=expected,
                    enabled=True, feed_enabled=True, ideas_enabled=True,
                    excluded_categories=[], feed_instructions=text)
        data.update(overrides)
        with self.store.host_operation(self.store.worker_scope()) as db:
            scope = self.store.current_scope(db)
        return dict(schema_version=1, kind="settings_update", scope=scope, data=data)

    def apply(self, envelope, settings=None):
        with self.store.host_operation(self.store.worker_scope()) as db:
            scope = self.store.current_scope(db)
            return fi.apply_update(db, scope, settings or self.settings, envelope)

    def saved(self):
        with self.store.host_operation(self.store.worker_scope()) as db:
            return fi.generation_instructions(db)

    def test_save_then_generation_input_carries_text(self):
        merged = self.apply(self.envelope())
        self.assertEqual(merged["feed_instructions"], TEXT)
        self.assertTrue(merged["revision"].startswith("fi."))
        self.assertEqual(self.saved(), TEXT)
        # The exact bytes the model receives carry the standing text.
        plan = SimpleNamespace(surface="feed", evidence=())
        body = json.loads(pipe.build_request(plan, user_instructions=self.saved()))
        self.assertIn(TEXT, body["instructions"])
        self.assertIn("standing Feed instructions", body["instructions"])
        # Recipe rules still lead; owner text never replaces them.
        self.assertTrue(body["instructions"].startswith("Produce a genuinely useful"))
        # Ideas generation is not steered by Feed instructions.
        ideas = json.loads(pipe.build_request(
            SimpleNamespace(surface="ideas", evidence=()), user_instructions=TEXT))
        self.assertNotIn(TEXT, ideas["instructions"])
        # No saved text: prompt is the bare recipe, byte for byte.
        bare = json.loads(pipe.build_request(plan))
        self.assertNotIn("standing Feed instructions", bare["instructions"])

    def test_contract_accepts_update_and_merged_settings(self):
        env = self.envelope()
        self.assertTrue(VALIDATOR.is_valid(env), list(VALIDATOR.iter_errors(env)))
        merged = self.apply(env)
        reply = dict(schema_version=1, kind="personalization_settings",
                     scope=env["scope"], data=merged)
        self.assertTrue(VALIDATOR.is_valid(reply), list(VALIDATOR.iter_errors(reply)))
        # Pre-field payloads stay valid (additive optional field).
        legacy = dict(self.settings)
        reply["data"] = legacy
        self.assertTrue(VALIDATOR.is_valid(reply))

    def test_retry_is_idempotent_and_cas_fences_stale_writers(self):
        first = self.apply(self.envelope())
        # Same request, same text: no-op even with the original CAS base.
        again = self.apply(self.envelope(), settings=first)
        self.assertEqual(again["revision"], first["revision"])
        # Same request id, different text: refused, nothing written.
        with self.assertRaises(Denied) as caught:
            self.apply(self.envelope(text="Different text."), settings=first)
        self.assertEqual(caught.exception.code, "stale_revision")
        self.assertEqual(self.saved(), TEXT)
        # A writer holding a revision that is neither current nor the
        # settings base is fenced.
        with self.assertRaises(Denied) as caught:
            self.apply(self.envelope(text="Other.", expected="fi.unknown",
                                     request="fi.req2"), settings=first)
        self.assertEqual(caught.exception.code, "stale_revision")
        # The current revision is the CAS base for the next save.
        second = self.apply(self.envelope(text="Now about trains only.",
                                          expected=first["revision"],
                                          request="fi.req3"), settings=first)
        self.assertEqual(second["feed_instructions"], "Now about trains only.")
        self.assertEqual(self.saved(), "Now about trains only.")

    def test_consent_flags_are_not_client_writable(self):
        for overrides in (dict(enabled=False), dict(feed_enabled=False),
                          dict(ideas_enabled=False),
                          dict(excluded_categories=["news"])):
            with self.assertRaises(Denied) as caught:
                self.apply(self.envelope(**overrides))
            self.assertEqual(caught.exception.code, "forbidden")
        self.assertEqual(self.saved(), "")
        # Disabled host settings refuse the write outright.
        disabled = dict(self.settings, feed_enabled=False)
        with self.assertRaises(Denied) as caught:
            self.apply(self.envelope(feed_enabled=False), settings=disabled)
        self.assertEqual(caught.exception.code, "forbidden")

    def test_text_bounds(self):
        for bad in ("", "   ", "x" * 4001):
            with self.assertRaises(Denied):
                self.apply(self.envelope(text=bad))
        self.assertEqual(self.saved(), "")
        ok = self.apply(self.envelope(text="  padded text  "))
        self.assertEqual(ok["feed_instructions"], "padded text")

    def enroll(self, device=None):
        return self.store.enroll_verified(
            key_bytes((device or self.device).public_key()),
            ["/v1/bootstrap", "/v1/sync", "/v1/settings"], NOW + 600000)

    def signed(self, enrollment, envelope=None, *, route="/v1/settings", device=None,
               language_only=False):
        def read_state(db, scope):
            return (fi.merged_settings(db, self.settings),
                    pub.high_watermark(db, scope))

        app = CocoReadIngress(self.store, admit=lambda scope: self.identity,
                              read_state=read_state,
                              read_sync=lambda db, scope, req: pub.read_sync(db, scope, req))
        body = json.dumps(envelope).encode() if envelope is not None else b"{}"
        proof = Proof(enrollment, self.identity.installation_id,
                      self.identity.scope_id, self.identity.profile_id,
                      stamp(NOW), b64(secrets.token_bytes(32)), "")
        signature = b64((device or self.device).sign(proof.transcript(route, body_hash(body))))
        values = (proof.enrollment_id, proof.installation_id, proof.scope_id,
                  proof.profile_id, proof.issued_at, proof.nonce, signature)
        headers = [(b"content-type", b"application/json")] + [
            (("x-coco-" + name).encode(), value.encode())
            for name, value in zip(HEADERS, values)]
        headers.append((b"content-length", str(len(body)).encode()))
        messages = []

        async def receive():
            return {"type": "http.request", "body": body, "more_body": False}

        async def send(message):
            messages.append(message)

        asyncio.run(app({"type": "http", "method": "POST", "path": route,
                         "query_string": b"", "headers": headers,
                         "coco_feed_language_only": language_only}, receive, send))
        start = [m for m in messages if m["type"] == "http.response.start"][0]
        payload = b"".join(m.get("body", b"") for m in messages
                           if m["type"] == "http.response.body")
        return start["status"], json.loads(payload)

    def test_signed_settings_route_end_to_end(self):
        enrollment = self.enroll()
        status, reply = self.signed(enrollment, self.envelope())
        self.assertEqual(status, 200)
        self.assertTrue(VALIDATOR.is_valid(reply), list(VALIDATOR.iter_errors(reply)))
        self.assertEqual(reply["kind"], "personalization_settings")
        self.assertEqual(reply["data"]["feed_instructions"], TEXT)
        self.assertEqual(self.saved(), TEXT)
        # Bootstrap merge: settings now carry text + the new CAS revision.
        with self.store.host_operation(self.store.worker_scope()) as db:
            merged = fi.merged_settings(db, self.settings)
        self.assertEqual(merged["feed_instructions"], TEXT)
        self.assertEqual(merged["revision"], reply["data"]["revision"])


    def language_envelope(self, **fields):
        envelope = self.envelope(feed_device_language={"version": 1, **fields})
        del envelope["data"]["feed_instructions"]
        return envelope

    def approve(self, enrollment):
        fi.approve_device_language_enrollment(self.store, enrollment)

    def test_appointment_requires_admin_port(self):
        enrollment = self.enroll()
        denied = patch.object(self.store, "verify_local", return_value=False)
        with denied:
            with self.assertRaises(Denied) as caught:
                fi.approve_device_language_enrollment(self.store, enrollment)
            self.assertEqual(caught.exception.code, "forbidden")
        self.approve(enrollment)
        status, reply = self.signed(enrollment, self.language_envelope())
        self.assertEqual(status, 200)
        self.assertIsNone(reply["data"]["feed_device_language"]["tag"])

    def test_dashboard_settings_cannot_edit_other_feed_preferences(self):
        enrollment = self.enroll()
        self.assertEqual(self.signed(enrollment, self.language_envelope(), language_only=True)[0], 403)
        self.approve(enrollment)
        self.assertEqual(self.signed(enrollment, self.envelope(), language_only=True)[0], 403)
        status, reply = self.signed(enrollment, self.language_envelope(), language_only=True)
        self.assertEqual(status, 200)
        revision = reply["data"]["feed_device_language"]["revision"]
        update = self.language_envelope(expected_revision=revision, tag="nl-NL")
        self.assertEqual(self.signed(enrollment, update, language_only=True)[0], 200)
        self.assertEqual(self.saved(), "")
        with self.store.host_operation(self.store.worker_scope()) as db:
            self.assertEqual(fi.generation_language(db), "nl-NL")

    def test_language_signed_scope_persistence_and_independent_grant(self):
        enrollment = self.enroll()
        with self.assertRaises(StopIteration):
            next(iter(self.store.db.execute("""SELECT 1 FROM sqlite_master WHERE type='table'
                AND name IN ('feed_device_language','feed_instructions')""")))
        second_device = Ed25519PrivateKey.generate()
        other = self.enroll(second_device)
        self.store.grant_verified(source_id="fixture-source", adapter_id="fixture-adapter",
            provider_id="fixture-provider", root_binding_id=None,
            operations=["read"], allowed_sensitivity=["personal"])
        before_scope = self.store.worker_scope()
        immutable_grants = [tuple(row) for row in self.store.db.execute("SELECT * FROM source_grants")]
        # Pairing alone cannot opt in and only the appointed enrollment can read/write.
        with self.assertRaises(StopIteration):
            next(iter(self.store.db.execute("""SELECT 1 FROM sqlite_master WHERE type='table'
                AND name IN ('feed_device_language','feed_instructions')""")))
        self.assertEqual(self.signed(enrollment, self.language_envelope())[0], 403)
        with patch.object(self.store, "verify_local", return_value=False):
            with self.assertRaises(Denied) as denied:
                self.approve(enrollment)
            self.assertEqual(denied.exception.code, "forbidden")
        self.approve(enrollment)
        self.assertEqual(self.signed(other, self.language_envelope(), device=second_device)[0], 403)
        status, reply = self.signed(enrollment, self.language_envelope())
        self.assertEqual(status, 200)
        state = reply["data"]["feed_device_language"]
        self.assertIsNone(state["tag"])
        for bad in ("nl_BE", "nl-NL,x", "nl-NL-x-private", "nl-NL\n", "und", "en-latn-US"):
            status, _ = self.signed(enrollment, self.language_envelope(expected_revision=state["revision"], tag=bad))
            self.assertEqual(status, 422, bad)
        update = self.language_envelope(expected_revision=state["revision"], tag="nl-NL")
        self.assertEqual(self.signed(other, update, device=second_device)[0], 403)
        status, reply = self.signed(enrollment, update)
        self.assertEqual(status, 200)
        self.assertEqual(reply["data"]["feed_device_language"]["tag"], "nl-NL")
        self.assertEqual(self.signed(enrollment, update)[0], 409)
        self.assertEqual(self.store.worker_scope(), before_scope)
        self.assertEqual([tuple(row) for row in self.store.db.execute("SELECT * FROM source_grants")], immutable_grants)
        status, legacy = self.signed(enrollment, self.envelope())
        self.assertEqual(status, 200)
        self.assertNotIn("feed_device_language", legacy["data"])
        status, bootstrap = self.signed(enrollment, route="/v1/bootstrap")
        self.assertEqual(status, 200)
        self.assertNotIn("feed_device_language", bootstrap["data"]["settings"])

        with ScopeStore(self.root, self.identity, self.installation,
                        verify_binding=lambda *_: True, verify_local=lambda *_: True,
                        invalidate=lambda *_: None, initialize=False, clock=lambda: NOW) as reopened:
            with reopened.host_operation(reopened.worker_scope()) as db:
                self.assertEqual(fi.generation_language(db), "nl-NL")
                self.assertEqual(fi.generation_instructions(db), TEXT)
        self.store.revoke_verified(enrollment)
        with self.store.host_operation(self.store.worker_scope()) as db:
            self.assertIsNone(fi.generation_language(db))
        self.approve(other)
        status, reply = self.signed(other, self.language_envelope(), device=second_device)
        self.assertEqual(status, 200)
        self.assertIsNone(reply["data"]["feed_device_language"]["tag"])

    def test_legacy_host_rejects_language_free_probe_and_keeps_settings(self):
        enrollment = self.enroll()
        self.approve(enrollment)
        legacy = copy.deepcopy(SCHEMA)
        del legacy["$defs"]["settings_update"]["properties"]["feed_device_language"]
        del legacy["$defs"]["personalization_settings"]["properties"]["feed_device_language"]
        legacy_validator = Draft202012Validator(legacy, format_checker=FormatChecker())
        probe = self.language_envelope()
        self.assertNotIn("tag", probe["data"]["feed_device_language"])
        with patch("host.personalization.reads._validator", return_value=legacy_validator):
            self.assertEqual(self.signed(enrollment, probe)[0], 422)
            self.assertEqual(self.signed(enrollment, self.envelope())[0], 200)
            self.assertEqual(self.signed(enrollment, route="/v1/bootstrap")[0], 200)
        with self.store.host_operation(self.store.worker_scope()) as db:
            self.assertIsNone(fi.generation_language(db))
            self.assertEqual(fi.generation_instructions(db), TEXT)


if __name__ == "__main__":
    unittest.main()
