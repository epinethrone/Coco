"""G2 actual repository tests: private disposable DB, no installed auth claim."""
from pathlib import Path
from dataclasses import replace
from types import MappingProxyType
import json
from jsonschema import Draft202012Validator, FormatChecker
import tempfile
import unittest

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

from host.personalization.coco_worker import (
    ScopeIdentity, ScopeStore, Denied, Proof, body_hash, b64, key_bytes,
    stamp, decode64, HEADERS, MAX_REQUEST,
)


class AuthorityTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        self.root.chmod(0o700)
        self.identity = ScopeIdentity("fixture-install", "fixture-principal", "fixture-profile", "fixture-scope")
        self.host = Ed25519PrivateKey.generate()
        self.device = Ed25519PrivateKey.generate()
        self.now = 1800000000000
        self.admin = True
        self.local_receipts = []
        self.fail_invalidation = False
        self.store = self.open(initialize=True)
        self.addCleanup(lambda: self.store.close())
        # Test-only sink on same DB. G3 must use real changes/tombstones.
        self.store.db.execute("CREATE TABLE fixture_invalidation(old INTEGER,new INTEGER,reason TEXT)")
        self.enrollment = self.store.enroll_verified(key_bytes(self.device.public_key()),
                                                     ["/v1/bootstrap", "/v1/sync"], self.now+600000)

    def open(self, initialize=False, identity=None, host=None):
        return ScopeStore(self.root, identity or self.identity, host or self.host,
            verify_binding=lambda *_: True, verify_local=self.verify_local,
            invalidate=self.invalidate, initialize=initialize, clock=lambda: self.now)

    def verify_local(self, db, action, scope, details):
        self.assertTrue(db.in_transaction)
        self.assertEqual(scope["scope_id"],self.identity.scope_id)
        self.local_receipts.append(action)
        return self.admin

    def invalidate(self, db, old, new, reason, grants, enrollments):
        db.execute("INSERT INTO fixture_invalidation VALUES(?,?,?)", (old,new,reason))
        if self.fail_invalidation:
            raise RuntimeError("fixture_abort")

    def reopen(self):
        self.store.close()
        self.store = self.open()

    def scope(self):
        return dict(installation_id=self.identity.installation_id, principal_id=self.identity.principal_id,
                    profile_id=self.identity.profile_id, scope_id=self.identity.scope_id,
                    authorization_epoch=self.store.db.execute("SELECT authorization_epoch FROM scope").fetchone()[0])

    def headers(self, body=b"{}", route="/v1/bootstrap", key=None, identity=None, nonce=None,
                issued=None, enrollment=None):
        ident = identity or self.identity
        key = key or self.device
        proof = Proof(enrollment or self.enrollment, ident.installation_id, ident.scope_id,
                      ident.profile_id, stamp(self.now if issued is None else issued),
                      nonce or b64(__import__("secrets").token_bytes(32)), "")
        sig = b64(key.sign(proof.transcript(route, body_hash(body))))
        values = (proof.enrollment_id, proof.installation_id, proof.scope_id, proof.profile_id,
                  proof.issued_at, proof.nonce, sig)
        return [(b"content-type", b"application/json")] + [
            (("x-coco-"+name).encode(), value.encode()) for name, value in zip(HEADERS,values)]

    def reserve(self, headers=None, body=b"{}", route="/v1/bootstrap", outer=True, routed=None):
        return self.store.reserve_request(method="POST", route=route,
            headers=headers if headers is not None else self.headers(body,route),
            body=body, routed_identity=routed or self.identity, outer_verified=outer)

    def assert_denied(self, code, fn):
        with self.assertRaisesRegex(Denied, "^"+code+"$"):
            fn()

    def test_exact_signed_response_and_body(self):
        admission = self.reserve()
        payload = '{"fixture":"café"}\n'.encode()
        with self.store.operation(admission,b"{}",None) as db:
            headers = self.store.signed_response(db,admission,200,payload)
        message = ("\n".join(("COCO-PERSONALIZATION-RESPONSE-V1","POST","/v1/bootstrap",
            self.enrollment,self.identity.installation_id,self.identity.scope_id,self.identity.profile_id,
            admission.nonce,"200","1",body_hash(payload)))+"\n").encode()
        self.host.public_key().verify(decode64(headers["X-Coco-Response-Signature"],64),message)
        self.assertIn("no-store",headers["Cache-Control"])
        with self.assertRaises(InvalidSignature):
            self.host.public_key().verify(decode64(headers["X-Coco-Response-Signature"],64),message+b"x")

    def test_nonce_survives_reopen_and_operation_rollback(self):
        headers = self.headers()
        admission = self.reserve(headers)
        with self.assertRaises(RuntimeError):
            with self.store.operation(admission,b"{}",None) as db:
                db.execute("INSERT INTO fixture_invalidation VALUES(1,2,'rollback')")
                raise RuntimeError("fixture_abort")
        self.reopen()
        self.assertEqual(self.store.db.execute("SELECT COUNT(*) FROM fixture_invalidation").fetchone()[0],0)
        self.assert_denied("replay_detected", lambda:self.reserve(headers))
        with self.assertRaisesRegex(Denied,"replay_detected"):
            with self.store.operation(admission,b"{}",None):
                self.fail("reserved proof reused after rollback")

    def test_nonce_consumed_even_on_forbidden_route_and_bad_bootstrap(self):
        for route,body,code in (("/v1/feedback",b"{}","forbidden"),
                                ("/v1/bootstrap",b"{ }","invalid_request"),
                                ("/v1/validate-idea",b"{}","admission_unavailable")):
            headers = self.headers(body,route)
            self.assert_denied(code,lambda:self.reserve(headers,body,route))
            self.assert_denied("replay_detected",lambda:self.reserve(headers,body,route))

    def test_no_outer_no_scope_no_key_no_tamper_no_duplicate(self):
        headers = self.headers()
        self.assert_denied("admission_unavailable",lambda:self.reserve(headers,outer=False))
        other = ScopeIdentity("fixture-install","fixture-principal","other-profile","other-scope")
        self.assert_denied("admission_unavailable",lambda:self.reserve(headers,routed=other))
        self.assert_denied("forbidden",lambda:self.reserve(self.headers(identity=other)))
        self.assert_denied("unauthenticated",lambda:self.reserve(self.headers(key=Ed25519PrivateKey.generate())))
        self.assert_denied("unauthenticated",lambda:self.reserve(headers,b"{ }"))
        self.assert_denied("unauthenticated",lambda:self.reserve(headers+[headers[1]]))
        self.assert_denied("invalid_request",lambda:self.reserve(headers,b"x"*(MAX_REQUEST+1)))

    def test_timestamp_and_replay_retention(self):
        self.assert_denied("unauthenticated",lambda:self.reserve(self.headers(issued=self.now-60001)))
        self.assert_denied("unauthenticated",lambda:self.reserve(self.headers(issued=self.now+60001)))
        # Signed future edge remains within window at the 120s retention boundary.
        h = self.headers(issued=self.now+60000)
        self.reserve(h)
        self.now += 120000
        self.assert_denied("replay_detected",lambda:self.reserve(h))
        self.now += 1
        self.assert_denied("unauthenticated",lambda:self.reserve(h))

    def test_key_rotation_not_epoch_and_old_admission_rejected(self):
        old = self.reserve()
        epoch = self.scope()["authorization_epoch"]
        key = Ed25519PrivateKey.generate()
        self.store.rotate_verified(self.enrollment,key_bytes(key.public_key()),self.now+600000)
        self.assertEqual(self.scope()["authorization_epoch"],epoch)
        self.assert_denied("unauthenticated",lambda:self.reserve())
        with self.assertRaisesRegex(Denied,"unauthenticated"):
            with self.store.operation(old,b"{}",None):
                self.fail("stale key accepted")
        self.assert_denied("forbidden",lambda:self.store.rotate_verified(
            self.enrollment,key_bytes(self.device.public_key()),self.now+600000))
        self.device = key
        self.reserve()

    def test_rotation_rechecks_clock_after_verification(self):
        self.now += 599999
        old_key = key_bytes(self.device.public_key())
        replacement = key_bytes(Ed25519PrivateKey.generate().public_key())
        verify = self.store.verify_local

        def delayed(*args):
            result = verify(*args)
            self.now += 2
            return result

        self.store.verify_local = delayed
        self.assert_denied("stale_epoch", lambda: self.store.rotate_verified(
            self.enrollment, replacement, self.now + 600000))
        self.reopen()
        row = self.store._enrollment(self.enrollment)
        self.assertEqual(row["public_key"], old_key)
        self.assertEqual(row["state"], "expired")
        self.assertEqual(self.scope()["authorization_epoch"], 2)
        self.assertIsNone(self.store.db.execute(
            "SELECT 1 FROM used_device_keys WHERE public_key=?", (replacement,)).fetchone())

    def test_rotation_expiry_observation_survives_failed_invalidation(self):
        self.now += 599999
        replacement = key_bytes(Ed25519PrivateKey.generate().public_key())
        verify = self.store.verify_local

        def delayed(*args):
            result = verify(*args)
            self.now += 2
            return result

        self.store.verify_local = delayed
        self.fail_invalidation = True
        with self.assertRaisesRegex(RuntimeError, "fixture_abort"):
            self.store.rotate_verified(self.enrollment, replacement, self.now + 600000)
        self.reopen()
        self.now -= 2
        self.assert_denied("admission_unavailable", lambda: self.store.fence())
        self.fail_invalidation = False
        self.now += 2
        self.store.fence()
        self.assertEqual(self.store._enrollment(self.enrollment)["state"], "expired")

    def test_rotation_denies_backward_clock_and_allows_in_window_renewal(self):
        replacement = key_bytes(Ed25519PrivateKey.generate().public_key())
        old = self.store._enrollment(self.enrollment)
        verify = self.store.verify_local

        def backwards(*args):
            result = verify(*args)
            self.now -= 1
            return result

        self.store.verify_local = backwards
        self.assert_denied("admission_unavailable", lambda: self.store.rotate_verified(
            self.enrollment, replacement, self.now + 600000))
        self.reopen()
        self.assertEqual(tuple(self.store._enrollment(self.enrollment)), tuple(old))
        self.now += 1
        self.store.rotate_verified(self.enrollment, replacement, self.now + 600000)
        self.assertEqual(self.store._enrollment(self.enrollment)["public_key"], replacement)
        self.assertEqual(self.scope()["authorization_epoch"], 1)

    def test_revocation_epoch_and_old_request_replay_blocked(self):
        old = self.reserve()
        self.store.revoke_verified(self.enrollment)
        self.reopen()
        self.assertEqual(self.scope()["authorization_epoch"],2)
        with self.assertRaisesRegex(Denied,"stale_epoch"):
            with self.store.operation(old,b"{}",None):
                self.fail("old epoch accepted")
        self.assert_denied("unauthenticated",lambda:self.reserve())

    def test_clock_fence_persists_on_expiry_and_failed_invalidator(self):
        self.now += 600001
        self.fail_invalidation = True
        with self.assertRaisesRegex(RuntimeError,"fixture_abort"):
            self.store.fence()
        self.reopen()
        self.now -= 600000
        self.assert_denied("admission_unavailable",lambda:self.reserve())
        self.fail_invalidation = False
        self.now += 600000
        self.assert_denied("unauthenticated",lambda:self.reserve())
        self.assertEqual(self.scope()["authorization_epoch"],2)

    def test_grant_regrant_and_exact_current_revision(self):
        self.admin = False
        args=dict(source_id="source",adapter_id="adapter",provider_id="provider",
                  root_binding_id="root",operations=["read","index"],allowed_sensitivity=["personal"])
        self.assert_denied("forbidden",lambda:self.store.grant_verified(**args))
        self.admin = True
        grant = self.store.grant_verified(**args)
        scope = self.scope()
        body=b'{"fixture":true}'
        admission=self.reserve(body=body,route="/v1/sync")
        with self.store.operation(admission,body,scope) as db:
            result = self.store.require_grant(db,scope,grant["id"],grant["revision"],
                source_id="source",adapter_id="adapter",provider_id="provider",
                root_binding_id="root",operation="read",sensitivity="personal")
            self.assertEqual(result,grant)
            self.assert_denied("forbidden",lambda:self.store.require_grant(db,scope,grant["id"],grant["revision"],
                source_id="source",adapter_id="adapter",provider_id="provider",
                root_binding_id="foreign",operation="read",sensitivity="personal"))
        self.store.revoke_grant_verified(grant["id"],grant["revision"])
        replacement=self.store.grant_verified(**args)
        self.assertNotEqual(grant["id"],replacement["id"])
        schema=json.loads((Path(__file__).resolve().parents[2]/"contracts/personalization/v1/schema.json").read_text())
        for name,value in (("grant",replacement),("scope",self.scope())):
            Draft202012Validator({"$defs":schema["$defs"],"$ref":"#/$defs/"+name},
                format_checker=FormatChecker()).validate(value)
        self.assertGreater(replacement["authorization_epoch"],grant["authorization_epoch"])
        self.assertEqual(self.store.db.execute("SELECT COUNT(*) FROM source_grants WHERE state='active'").fetchone()[0],1)

    def test_grant_change_and_invalidator_rollback_are_atomic(self):
        self.fail_invalidation=True
        with self.assertRaisesRegex(RuntimeError,"fixture_abort"):
            self.store.grant_verified(source_id="source",adapter_id="adapter",provider_id="provider",
                root_binding_id=None,operations=["read"],allowed_sensitivity=["ordinary"])
        self.assertEqual(self.store.db.execute("SELECT COUNT(*) FROM source_grants").fetchone()[0],0)
        self.assertEqual(self.store.db.execute("SELECT COUNT(*) FROM fixture_invalidation").fetchone()[0],0)
        self.assertEqual(self.scope()["authorization_epoch"],1)

    def test_private_database_and_scope_binding(self):
        path=self.root/"scope-v1.sqlite3"
        self.assertEqual(path.stat().st_mode & 0o777,0o600)
        with self.assertRaisesRegex(Denied,"forbidden"):
            self.open(identity=ScopeIdentity("fixture-install","foreign-principal","fixture-profile","fixture-scope"))
        with self.assertRaisesRegex(Denied,"forbidden"):
            self.open(host=Ed25519PrivateKey.generate())
        self.store.close()
        path.chmod(0o644)
        with self.assertRaisesRegex(Denied,"admission_unavailable"):
            self.open()
        path.chmod(0o600)
        self.store=self.open()

    def test_scope_body_epoch_and_bytes_fenced(self):
        body=b'{"fixture":true}'
        admission=self.reserve(body=body,route="/v1/sync")
        with self.assertRaisesRegex(Denied,"invalid_request"):
            with self.store.operation(admission,body+b" ",self.scope()):
                self.fail("different bytes")
        admission=self.reserve(body=body,route="/v1/sync")
        claim=dict(self.scope(),authorization_epoch=True)
        with self.assertRaisesRegex(Denied,"stale_epoch"):
            with self.store.operation(admission,body,claim):
                self.fail("bool epoch")

    def test_reserved_proof_is_bound_to_route_body_and_one_use(self):
        admission=self.reserve()
        forged=replace(admission,route="/v1/sync")
        with self.assertRaisesRegex(Denied,"unauthenticated"):
            with self.store.operation(forged,b"{}",self.scope()):
                self.fail("route switched")
        with self.store.operation(admission,b"{}",None):
            pass
        self.reopen()
        with self.assertRaisesRegex(Denied,"replay_detected"):
            with self.store.operation(admission,b"{}",None):
                self.fail("operation repeated")
        from host.personalization.transaction import worker_write
        with worker_write(self.store.db) as db:
            self.assert_denied("forbidden",lambda:self.store.signed_response(db,admission,200,b"{}"))

    def test_expiry_seen_mid_operation_is_fenced_even_after_rollback(self):
        admission=self.reserve()
        with self.assertRaises(Denied):
            with self.store.operation(admission,b"{}",None) as db:
                db.execute("INSERT INTO fixture_invalidation VALUES(1,2,'rollback')")
                self.now+=600001
        self.reopen()
        self.assertEqual(self.scope()["authorization_epoch"],2)
        self.assertEqual(self.store.db.execute("SELECT COUNT(*) FROM fixture_invalidation WHERE reason='rollback'").fetchone()[0],0)
        self.now-=600000
        self.assert_denied("admission_unavailable",lambda:self.reserve())

    def test_collector_callback_live_registry_and_epoch(self):
        grant=self.store.grant_verified(source_id="source",adapter_id="adapter",provider_id="provider",
            root_binding_id="root",operations=["read","index"],allowed_sensitivity=["personal"])
        scope=self.store.worker_scope()
        g=dict(grant,operations=tuple(grant["operations"]),allowed_sensitivity=tuple(grant["allowed_sensitivity"]))
        def registry(db, resolved_scope, resolved_grant, operation, key, sensitivity):
            self.assertTrue(db.in_transaction)
            self.assertEqual(resolved_scope,scope)
            self.assertEqual(resolved_grant,grant)
            return key is None or key=="allowed-native-key"
        def authorize(key,sensitivity):
            return self.store.collector_authorized(MappingProxyType(scope),MappingProxyType(g),
                "read",key,sensitivity,registry_check=registry)
        self.assertTrue(authorize(None,None))
        self.assertTrue(authorize("allowed-native-key","personal"))
        self.assertFalse(authorize("foreign-native-key","personal"))
        self.assertFalse(authorize("allowed-native-key","restricted"))
        self.assertFalse(authorize("allowed-native-key",None))
        self.store.revoke_grant_verified(grant["id"],grant["revision"])
        self.assertFalse(authorize("allowed-native-key","personal"))

    def test_host_operation_for_same_connection_receipt_and_publish(self):
        scope=self.store.worker_scope()
        with self.assertRaises(RuntimeError):
            with self.store.host_operation(scope) as db:
                self.assertIs(db,self.store.db)
                self.assertEqual(self.store.current_scope(db),scope)
                db.execute("INSERT INTO fixture_invalidation VALUES(1,2,'rollback')")
                raise RuntimeError("fixture_abort")
        self.assertEqual(self.store.db.execute("SELECT COUNT(*) FROM fixture_invalidation").fetchone()[0],0)
        self.store.grant_verified(source_id="source",adapter_id="adapter",provider_id="provider",
            root_binding_id=None,operations=["read"],allowed_sensitivity=["ordinary"])
        with self.assertRaisesRegex(Denied,"stale_epoch"):
            with self.store.host_operation(scope):
                self.fail("stale worker operation")

    def test_worker_scope_denial_fences_observed_expiry_before_restart(self):
        later=self.now+600001
        samples=iter([self.now,later,later])
        self.store.clock=lambda:next(samples)
        self.assert_denied("stale_epoch",self.store.worker_scope)
        self.reopen()
        # A backwards wall clock cannot restore the authority after denial.
        self.assert_denied("admission_unavailable",self.store.worker_scope)
        self.now=later
        self.assertEqual(self.store.worker_scope()["authorization_epoch"],2)


if __name__ == "__main__":
    unittest.main()
