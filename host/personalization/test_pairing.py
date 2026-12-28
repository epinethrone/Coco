"""Local offline pairing tests: disposable keys, temp private DB, no host.

The device side below is an independent reimplementation of the exchange in
docs/personalization-pairing.md (it does not import the host transcript
helpers), so a change to the host bytes that the iOS reference would not
produce fails here.
"""
from pathlib import Path
import hashlib
import json
import os
import secrets
import tempfile
import unittest

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey

from host.personalization.coco_worker import (
    ScopeIdentity, ScopeStore, Denied, Proof, HEADERS, body_hash, b64, decode64, key_bytes, stamp,
)
from host.personalization.pairing import (
    LocalPairingAuthority, PairingCeremony, PAIRING_TTL_MS, interactive_pair,
)

ENDPOINT = "https://host.example.test:8443/api/plugins/coco-personalization"
ROUTES = ["/v1/sync", "/v1/bootstrap"]
DAY = 86400000
CROCKFORD = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"


# ---- independent device reference (what iOS must do) ----------------------

def lines(*values):
    return ("\n".join(values) + "\n").encode("utf-8")


def device_invitation_transcript(inv):
    return lines("COCO-PAIRING-INVITATION-V1", inv["pairing_id"], inv["challenge"],
                 inv["installation_id"], inv["principal_id"], inv["profile_id"], inv["scope_id"],
                 str(inv["authorization_epoch"]), inv["installation_public_key"], inv["hermes_profile"],
                 inv["endpoint"], ",".join(inv["routes"]), inv["issued_at"], inv["expires_at"],
                 inv["enrollment_expires_at"])


def device_code(digest, device_key):
    raw = hashlib.sha256(lines("COCO-PAIRING-SAS-V1", digest, device_key)).digest()
    value = int.from_bytes(raw[:8], "big") >> 4  # first 60 bits
    chars = "".join(CROCKFORD[(value >> (5 * (11 - i))) & 31] for i in range(12))
    return f"{chars[0:4]}-{chars[4:8]}-{chars[8:12]}"


class Device:
    """Holds the private key; only public values ever leave this object."""

    def __init__(self, key=None):
        self.key = key or Ed25519PrivateKey.generate()
        self.public = b64(key_bytes(self.key.public_key()))
        self.invitation = None

    def respond(self, invitation_bytes, *, pinned=None):
        inv = json.loads(invitation_bytes)
        self.assert_invitation(inv, pinned)
        self.invitation = inv
        self.digest = hashlib.sha256(device_invitation_transcript(inv)).hexdigest()
        signature = self.key.sign(lines("COCO-PAIRING-PROOF-V1", self.digest, self.public))
        response = {"kind": "coco_pairing_response", "version": 1, "pairing_id": inv["pairing_id"],
                    "device_public_key": self.public, "signature": b64(signature)}
        return json.dumps(response).encode(), device_code(self.digest, self.public)

    @staticmethod
    def assert_invitation(inv, pinned):
        assert inv["kind"] == "coco_pairing_invitation" and inv["version"] == 1
        key = Ed25519PublicKey.from_public_bytes(decode64(inv["installation_public_key"], 32))
        if pinned is not None:
            assert inv["installation_public_key"] == pinned
        key.verify(decode64(inv["signature"], 64), device_invitation_transcript(inv))

    def accept_receipt(self, receipt_bytes):
        receipt = json.loads(receipt_bytes)
        assert set(receipt) == {"kind", "version", "pairing_id", "enrollment_id", "signature"}
        assert receipt["kind"] == "coco_pairing_receipt" and receipt["pairing_id"] == self.invitation["pairing_id"]
        key = Ed25519PublicKey.from_public_bytes(decode64(self.invitation["installation_public_key"], 32))
        key.verify(decode64(receipt["signature"], 64),
                   lines("COCO-PAIRING-RECEIPT-V1", self.digest, self.public, receipt["enrollment_id"]))
        inv = self.invitation
        # Exact PersonalizationEnrollmentRecord minus the two client-only
        # fields that come from the app's current StoredHermesServer.
        return dict(version=1, endpoint=inv["endpoint"], hermesProfile=inv["hermes_profile"],
                    enrollmentID=receipt["enrollment_id"], installationID=inv["installation_id"],
                    principalID=inv["principal_id"], profileID=inv["profile_id"], scopeID=inv["scope_id"],
                    installationPublicKey=inv["installation_public_key"], devicePublicKey=self.public,
                    routes=inv["routes"], expiresAt=inv["enrollment_expires_at"])


class PairingTestCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        self.root.chmod(0o700)
        self.identity = ScopeIdentity("fixture-install", "fixture-principal", "fixture-profile", "fixture-scope")
        self.host = Ed25519PrivateKey.generate()
        self.now = 1800000000000
        self.mono = 1000.0
        self.other_actions = []
        self.authority = LocalPairingAuthority(delegate=self.delegate)
        self.store = ScopeStore(self.root, self.identity, self.host, verify_binding=lambda *_: True,
                                verify_local=self.authority.verify_local, invalidate=self.invalidate,
                                initialize=True, clock=lambda: self.now)
        self.addCleanup(lambda: self.store.close())
        self.store.db.execute("CREATE TABLE fixture_invalidation(old INTEGER,new INTEGER,reason TEXT)")
        self.pinned = b64(key_bytes(self.host.public_key()))

    def delegate(self, db, action, scope, details):
        self.other_actions.append(action)
        return False

    def invalidate(self, db, old, new, reason, grants, enrollments):
        db.execute("INSERT INTO fixture_invalidation VALUES(?,?,?)", (old, new, reason))

    def begin(self, **overrides):
        args = dict(endpoint=ENDPOINT, hermes_profile="default", routes=ROUTES,
                    enrollment_lifetime_ms=30 * DAY, monotonic=lambda: self.mono)
        args.update(overrides)
        return PairingCeremony.begin(self.store, self.authority, **args)

    def enrollments(self):
        return self.store.db.execute("SELECT * FROM enrollments").fetchall()

    def assert_denied(self, code, fn):
        with self.assertRaises(Denied) as caught:
            fn()
        self.assertEqual(caught.exception.code, code)

    def pair(self, device=None):
        device = device or Device()
        ceremony = self.begin()
        response, code = device.respond(ceremony.invitation_bytes(), pinned=self.pinned)
        ceremony.receive(response)
        receipt = ceremony.approve(code)
        return device, ceremony, device.accept_receipt(receipt)


class HappyPathTests(PairingTestCase):
    def test_local_pairing_enrolls_and_device_can_sign_bootstrap(self):
        device, _, record = self.pair()
        rows = self.enrollments()
        self.assertEqual(len(rows), 1)
        row = rows[0]
        self.assertEqual((row["id"], row["state"], row["public_key"]),
                         (record["enrollmentID"], "active", decode64(device.public, 32)))
        self.assertEqual(row["expires_ms"], self.now + 30 * DAY)
        self.assertEqual(stamp(row["expires_ms"]), record["expiresAt"])
        self.assertEqual(sorted(r[0] for r in self.store.db.execute(
            "SELECT route FROM enrollment_routes WHERE enrollment_id=?", (row["id"],))), sorted(ROUTES))
        self.assertEqual(record["routes"], sorted(ROUTES))
        self.assertEqual((record["installationID"], record["principalID"], record["profileID"],
                          record["scopeID"], record["installationPublicKey"], record["endpoint"]),
                         (*self.identity.__dict__.values(), self.pinned, ENDPOINT))

        # The enrolled key now drives the real ADR-072 signed bootstrap path.
        nonce = b64(secrets.token_bytes(32))
        proof = Proof(record["enrollmentID"], record["installationID"], record["scopeID"],
                      record["profileID"], stamp(self.now), nonce, "")
        sig = b64(device.key.sign(proof.transcript("/v1/bootstrap", body_hash(b"{}"))))
        headers = [(b"content-type", b"application/json")] + [
            (("x-coco-" + n).encode(), v.encode()) for n, v in zip(
                HEADERS, (proof.enrollment_id, proof.installation_id, proof.scope_id, proof.profile_id,
                          proof.issued_at, proof.nonce, sig))]
        admission = self.store.reserve_request(method="POST", route="/v1/bootstrap", headers=headers,
                                               body=b"{}", routed_identity=self.identity, outer_verified=True)
        with self.store.operation(admission, b"{}", None) as db:
            response = self.store.signed_response(db, admission, 200, b'{"ok":true}')
        transcript = lines("COCO-PERSONALIZATION-RESPONSE-V1", "POST", "/v1/bootstrap", record["enrollmentID"],
                           record["installationID"], record["scopeID"], record["profileID"], nonce, "200",
                           response["X-Coco-Response-Epoch"], body_hash(b'{"ok":true}'))
        Ed25519PublicKey.from_public_bytes(decode64(record["installationPublicKey"], 32)).verify(
            decode64(response["X-Coco-Response-Signature"], 64), transcript)

    def test_host_never_reveals_the_code_or_secrets(self):
        device = Device()
        ceremony = self.begin()
        response, code = device.respond(ceremony.invitation_bytes())
        summary = ceremony.receive(response)
        text = json.dumps(summary) + ceremony.invitation_bytes().decode()
        self.assertNotIn(code, text)
        self.assertNotIn(code.replace("-", ""), text)
        self.assertNotIn(json.loads(response)["signature"], json.dumps(summary))
        self.assertEqual(summary["hermes_profile"], "default")
        self.assertEqual(summary["routes"], sorted(ROUTES))
        self.assertEqual(len(summary["device_fingerprint"]), 19)


class ApprovalTests(PairingTestCase):
    def test_wrong_code_denies_and_burns_ceremony(self):
        device = Device()
        ceremony = self.begin()
        response, code = device.respond(ceremony.invitation_bytes())
        ceremony.receive(response)
        wrong = ("0" if code[0] != "0" else "1") + code[1:]
        self.assert_denied("forbidden", lambda: ceremony.approve(wrong))
        self.assert_denied("forbidden", lambda: ceremony.approve(code))
        self.assertEqual(self.enrollments(), [])
        self.begin().cancel()  # authority released for a fresh attempt

    def test_code_normalization_accepts_human_typing(self):
        device = Device()
        ceremony = self.begin()
        response, code = device.respond(ceremony.invitation_bytes())
        ceremony.receive(response)
        typed = " " + code.lower().replace("0", "o").replace("1", "l").replace("-", " ") + "\n"
        device.accept_receipt(ceremony.approve(typed))
        self.assertEqual(len(self.enrollments()), 1)

    def test_substituted_device_key_cannot_match_the_owner_code(self):
        owner, attacker = Device(), Device()
        ceremony = self.begin()
        invitation = ceremony.invitation_bytes()
        _, owner_code = owner.respond(invitation)
        forged, _ = attacker.respond(invitation)  # races the owner over the untrusted channel
        ceremony.receive(forged)
        self.assert_denied("forbidden", lambda: ceremony.approve(owner_code))
        self.assertEqual(self.enrollments(), [])

    def test_substituted_invitation_key_cannot_match(self):
        fake_host = Ed25519PrivateKey.generate()
        ceremony = self.begin()
        inv = json.loads(ceremony.invitation_bytes())
        inv["installation_public_key"] = b64(key_bytes(fake_host.public_key()))
        inv["signature"] = b64(fake_host.sign(device_invitation_transcript(inv)))
        device = Device()
        with self.assertRaises(AssertionError):
            device.respond(json.dumps(inv).encode(), pinned=self.pinned)
        response, code = device.respond(json.dumps(inv).encode())  # unpinned phone signs fake digest
        self.assert_denied("unauthenticated", lambda: ceremony.receive(response))
        self.assertEqual(self.enrollments(), [])

    def test_tampered_or_unsigned_response_is_rejected(self):
        for mutate in (
            lambda m: m.update(signature=b64(bytes(64))),
            lambda m: m.update(device_public_key=b64(key_bytes(Ed25519PrivateKey.generate().public_key()))),
            lambda m: m.update(pairing_id=secrets.token_hex(16)),
            lambda m: m.update(device_public_key=self.pinned),
        ):
            ceremony = self.begin()
            response, _ = Device().respond(ceremony.invitation_bytes())
            msg = json.loads(response)
            mutate(msg)
            with self.assertRaises(Denied):
                ceremony.receive(json.dumps(msg).encode())
            self.assert_denied("forbidden", lambda: ceremony.approve("0000-0000-0000"))
        self.assertEqual(self.enrollments(), [])

    def test_one_ceremony_at_a_time(self):
        self.begin()
        self.assert_denied("rate_limited", lambda: self.begin())

    def test_strict_response_json(self):
        bad = [
            lambda raw, m: raw[:-1] + b',"pairing_id":"' + m["pairing_id"].encode() + b'"}',  # duplicate key
            lambda raw, m: json.dumps(dict(m, extra=1)).encode(),
            lambda raw, m: json.dumps(dict(m, version=True)).encode(),
            lambda raw, m: json.dumps(dict(m, version=1.0)).encode(),
            lambda raw, m: json.dumps(dict(m, kind="coco_pairing_receipt")).encode(),
            lambda raw, m: raw[:-1] + b" " * 5000 + b"}",
            lambda raw, m: b"\xff" + raw,
            lambda raw, m: b"",
            lambda raw, m: raw,  # control: must be accepted
        ]
        for index, mutate in enumerate(bad):
            ceremony = self.begin()
            raw, _ = Device().respond(ceremony.invitation_bytes())
            candidate = mutate(raw, json.loads(raw))
            if index == len(bad) - 1:
                ceremony.receive(candidate)
                ceremony.cancel()
                continue
            with self.subTest(index=index), self.assertRaises(Denied):
                ceremony.receive(candidate)

    def test_installation_key_cannot_be_enrolled_as_device(self):
        ceremony = self.begin()
        host_as_device = Device(self.host)  # even a holder of the host key cannot alias it
        raw, _ = host_as_device.respond(ceremony.invitation_bytes())
        self.assert_denied("forbidden", lambda: ceremony.receive(raw))

    def test_response_for_old_ceremony_is_not_replayable(self):
        device = Device()
        first = self.begin()
        response, code = device.respond(first.invitation_bytes())
        first.cancel()
        second = self.begin()
        self.assert_denied("forbidden", lambda: second.receive(response))
        self.assertEqual(self.enrollments(), [])

    def test_completed_ceremony_cannot_enroll_again(self):
        device, ceremony, _ = self.pair()
        self.assert_denied("forbidden", lambda: ceremony.approve("0000-0000-0000"))
        self.assert_denied("forbidden", lambda: ceremony.receive(b"{}"))
        self.assertEqual(len(self.enrollments()), 1)
        # Same device key in a fresh ceremony: the store refuses key reuse,
        # and the consumed ticket is not reusable afterwards.
        again = self.begin()
        response, code = device.respond(again.invitation_bytes())
        again.receive(response)
        self.assert_denied("forbidden", lambda: again.approve(code))
        self.assertEqual(len(self.enrollments()), 1)
        self.assertFalse(self.authority.verify_local(
            self.store.db, "enroll", self.store.worker_scope(), (decode64(device.public, 32), tuple(sorted(ROUTES)), 1)))

    def test_second_device_rotates_epoch_and_receipt_still_binds(self):
        self.pair()
        _, _, record = self.pair(Device())
        self.assertEqual(len(self.enrollments()), 2)
        self.assertEqual(self.store.worker_scope()["authorization_epoch"], 2)
        self.assertIn(record["enrollmentID"], [r["id"] for r in self.enrollments()])


class ExpiryAndScopeTests(PairingTestCase):
    def test_wall_clock_expiry(self):
        ceremony = self.begin()
        response, code = Device().respond(ceremony.invitation_bytes())
        self.now += PAIRING_TTL_MS
        self.assert_denied("unauthenticated", lambda: ceremony.receive(response))
        self.assert_denied("forbidden", lambda: ceremony.approve(code))

    def test_monotonic_expiry_resists_wall_clock_rollback(self):
        ceremony = self.begin()
        response, code = Device().respond(ceremony.invitation_bytes())
        ceremony.receive(response)
        self.mono += PAIRING_TTL_MS / 1000.0
        self.assert_denied("unauthenticated", lambda: ceremony.approve(code))
        self.assertEqual(self.enrollments(), [])

    def test_clock_regression_denies(self):
        ceremony = self.begin()
        response, _ = Device().respond(ceremony.invitation_bytes())
        self.now -= 1
        self.assert_denied("admission_unavailable", lambda: ceremony.receive(response))

    def test_epoch_change_between_invitation_and_approval_denies(self):
        _, _, first = self.pair()
        ceremony = self.begin()
        response, code = Device().respond(ceremony.invitation_bytes())
        ceremony.receive(response)
        # Another authority change (here: revoke) lands mid-ceremony.
        self.authority._delegate = lambda *a: True
        self.store.revoke_verified(first["enrollmentID"])
        self.authority._delegate = self.delegate
        self.assert_denied("forbidden", lambda: ceremony.approve(code))
        self.assertEqual([r["state"] for r in self.enrollments()], ["revoked"])

    def test_invitation_matches_store_and_lifetime_bounds(self):
        inv = json.loads(self.begin().invitation_bytes())
        self.assertEqual(set(inv), {
            "kind", "version", "pairing_id", "challenge", "installation_id", "principal_id", "profile_id",
            "scope_id", "authorization_epoch", "installation_public_key", "hermes_profile", "endpoint",
            "routes", "issued_at", "expires_at", "enrollment_expires_at", "signature"})
        self.assertEqual(inv["expires_at"], stamp(self.now + PAIRING_TTL_MS))
        self.assertEqual(inv["issued_at"], stamp(self.now))
        self.assertEqual(len(decode64(inv["challenge"], 32)), 32)
        self.assertRegex(inv["pairing_id"], r"\A[0-9a-f]{32}\Z")

    def test_rejected_parameters(self):
        self.authority._release()
        bad = [
            dict(endpoint="http://host.example.test/api/plugins/coco-personalization"),
            dict(endpoint="https://host.example.test/api/plugins/coco-personalization/"),
            dict(endpoint="https://user@host.example.test/api"),
            dict(endpoint="https://host.example.test/api?x=1"),
            dict(endpoint="https://host.example.test/api#f"),
            dict(endpoint="https://host.example.test/a/../b"),
            dict(endpoint="https://host.example.test/a%2Fb"),
            dict(endpoint="https://host.example.test/a\nb"),
            dict(endpoint="https:///nohost"),
            dict(routes=["/v1/bootstrap"]),
            dict(routes=["/v1/bootstrap", "/v1/sync", "/v1/confirm-idea"]),
            dict(routes=["/v1/bootstrap", "/v1/sync", "/v1/sync"]),
            dict(enrollment_lifetime_ms=90 * DAY + 1),
            dict(enrollment_lifetime_ms=0),
            dict(hermes_profile="bad\nprofile"),
            dict(hermes_profile=""),
            dict(ttl_ms=PAIRING_TTL_MS + 1),
        ]
        for overrides in bad:
            with self.subTest(overrides=overrides):
                self.assert_denied("invalid_request", lambda: self.begin(**overrides))
        self.begin(enrollment_lifetime_ms=90 * DAY).cancel()

    def test_store_without_this_authority_is_refused(self):
        other = LocalPairingAuthority()
        self.assert_denied("admission_unavailable", lambda: PairingCeremony.begin(
            self.store, other, endpoint=ENDPOINT, hermes_profile="default", routes=ROUTES,
            enrollment_lifetime_ms=DAY))
        with self.assertRaises(Denied):
            PairingCeremony(object(), self.store, self.authority, endpoint=ENDPOINT, hermes_profile="default",
                            routes=ROUTES, enrollment_lifetime_ms=DAY, ttl_ms=1000, monotonic=lambda: 0)


class AuthorityPortTests(PairingTestCase):
    def test_other_actions_go_to_delegate_and_default_deny(self):
        self.assertFalse(self.authority.verify_local(self.store.db, "revoke", {}, ("x",)))
        self.assertEqual(self.other_actions, ["revoke"])
        bare = LocalPairingAuthority()
        for action in ("rotate", "revoke", "source_grant", "source_revoke", "enroll"):
            self.assertFalse(bare.verify_local(self.store.db, action, {}, ()))

    def test_direct_enroll_without_ceremony_is_denied(self):
        key = key_bytes(Ed25519PrivateKey.generate().public_key())
        self.assert_denied("forbidden", lambda: self.store.enroll_verified(key, ROUTES, self.now + DAY))
        self.assertEqual(self.enrollments(), [])

    def test_ticket_mismatch_burns_ticket(self):
        ceremony = self.begin()
        device = Device()
        response, code = device.respond(ceremony.invitation_bytes())
        ceremony.receive(response)
        real = self.store.enroll_verified
        # A compromised caller swaps key/routes/expiry after approval.
        swaps = iter([
            lambda k, r, e: real(key_bytes(Ed25519PrivateKey.generate().public_key()), r, e),
        ])
        self.store.enroll_verified = lambda k, r, e: next(swaps)(k, r, e)
        self.assert_denied("forbidden", lambda: ceremony.approve(code))
        del self.store.enroll_verified
        self.assert_denied("forbidden", lambda: self.store.enroll_verified(decode64(device.public, 32), ROUTES,
                                                                           self.now + 30 * DAY))
        self.assertEqual(self.enrollments(), [])

    def test_wrong_routes_or_expiry_in_transaction_denied(self):
        for change in (lambda k, r, e: (k, ["/v1/bootstrap", "/v1/sync", "/v1/settings"], e),
                       lambda k, r, e: (k, r, e - 1)):
            ceremony = self.begin()
            response, code = Device().respond(ceremony.invitation_bytes())
            ceremony.receive(response)
            real = self.store.enroll_verified
            self.store.enroll_verified = lambda k, r, e, real=real, change=change: real(*change(k, r, e))
            self.assert_denied("forbidden", lambda: ceremony.approve(code))
            del self.store.enroll_verified
        self.assertEqual(self.enrollments(), [])


class TerminalTests(PairingTestCase):
    def test_requires_tty_streams(self):
        import io
        ceremony = self.begin()
        self.assert_denied("admission_unavailable", lambda: interactive_pair(
            ceremony, io.StringIO("x\n"), io.StringIO(), show=lambda b: None))
        self.begin().cancel()  # ceremony ended and released

    def test_pty_ceremony_end_to_end_and_cancel(self):
        import pty
        for cancel in (False, True):
            master, slave = pty.openpty()
            tty_in = os.fdopen(os.dup(slave), "r")
            tty_out = os.fdopen(os.dup(slave), "w")
            try:
                device = Device()
                shown = []

                def show(raw):
                    shown.append(raw)
                    if len(shown) == 1:  # admin scans, device answers, admin types its code
                        response, code = device.respond(raw, pinned=self.pinned)
                        os.write(master, response + b"\n" + (b"\n" if cancel else code.encode() + b"\n"))

                ceremony = self.begin()
                if cancel:
                    self.assert_denied("forbidden", lambda: interactive_pair(ceremony, tty_in, tty_out, show=show))
                    self.assertEqual(len(self.enrollments()), 1)  # only the first, approved run
                else:
                    receipt = interactive_pair(ceremony, tty_in, tty_out, show=show)
                    self.assertEqual(shown[-1], receipt)
                    device.accept_receipt(receipt)
                    self.assertEqual(len(self.enrollments()), 1)
            finally:
                tty_in.close()
                tty_out.close()
                os.close(slave)
                os.close(master)
        self.begin().cancel()


if __name__ == "__main__":
    unittest.main()
