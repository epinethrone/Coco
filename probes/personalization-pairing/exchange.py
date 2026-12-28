#!/usr/bin/env python3
"""Disposable end-to-end pairing exchange: host ceremony in Python <-> Swift device.

Synthetic keys and a temporary private ScopeStore only. No host, no network,
no Keychain. The host side is the real host/personalization/pairing.py and
ScopeStore; the device side is the app's pairing core compiled verbatim into
probes/personalization-pairing/probe. This exercises the exact transcripts,
the 60-bit comparison code and the Keychain commit/rollback order
cross-language.

    PY=/path/to/python probes/personalization-pairing/run.sh [scenario]
"""
import json
import os
import base64
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey
from host.personalization.coco_worker import Denied, HEADERS

from host.personalization.coco_worker import (
    ScopeIdentity, ScopeStore, decode64,
)
from host.personalization.pairing import LocalPairingAuthority, PairingCeremony

ENDPOINT = "https://host.example.test:8443/api/plugins/coco-personalization"
ORIGIN = ENDPOINT.split("://", 1)[1]
ROUTES = ["/v1/bootstrap", "/v1/sync"]
DAYS = 30 * 86_400_000
CROCKFORD = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
PROBE = os.environ["COCO_PROBE"]

RESULTS = []


def check(name, ok):
    RESULTS.append((name, bool(ok)))
    print(("PASS " if ok else "FAIL ") + name)


def lines(*values):
    return ("\n".join(values) + "\n").encode("utf-8")


class Host:
    def __init__(self, root, installation_key, now_ms):
        self.identity = ScopeIdentity("fixture-install", "fixture-principal", "fixture-profile", "fixture-scope")
        self.authority = LocalPairingAuthority(delegate=None)
        self.store = ScopeStore(root, self.identity, installation_key,
                                verify_binding=lambda *_: True, verify_local=self.authority.verify_local,
                                invalidate=lambda *_: None, initialize=True,
                                clock=lambda: now_ms)
        self.now = now_ms

    def begin(self, **overrides):
        args = dict(endpoint=ENDPOINT, hermes_profile="fixture-profile", routes=ROUTES,
                    enrollment_lifetime_ms=DAYS, ttl_ms=300000,
                    monotonic=lambda: 1_000.0)
        args.update(overrides)
        return PairingCeremony.begin(self.store, self.authority, **args)


class Device:
    """The device side of the exchange, independently implemented from the doc."""

    def __init__(self, response, invitation_bytes):
        self.public = response['device_public_key']
        self.invitation = json.loads(invitation_bytes)
        transcript = lines("COCO-PAIRING-INVITATION-V1", self.invitation["pairing_id"],
            self.invitation["challenge"], self.invitation["installation_id"], self.invitation["principal_id"],
            self.invitation["profile_id"], self.invitation["scope_id"],
            str(self.invitation["authorization_epoch"]), self.invitation["installation_public_key"],
            self.invitation["hermes_profile"], self.invitation["endpoint"],
            ",".join(self.invitation["routes"]), self.invitation["issued_at"],
            self.invitation["expires_at"], self.invitation["enrollment_expires_at"])
        Ed25519PublicKey.from_public_bytes(decode64(self.invitation["installation_public_key"], 32)).verify(
            decode64(self.invitation["signature"], 64), transcript)
        self.digest = hashlib.sha256(transcript).hexdigest()
        Ed25519PublicKey.from_public_bytes(decode64(self.public, 32)).verify(
            decode64(response['signature'], 64), lines('COCO-PAIRING-PROOF-V1', self.digest, self.public))
        value = int.from_bytes(hashlib.sha256(
            lines("COCO-PAIRING-SAS-V1", self.digest, self.public)).digest()[:8], "big") >> 4
        chars = "".join(CROCKFORD[(value >> (5 * (11 - i))) & 31] for i in range(12))
        self.code = f"{chars[:4]}-{chars[4:8]}-{chars[8:12]}"

    def accept(self, receipt_bytes):
        receipt = json.loads(receipt_bytes)
        assert set(receipt) == {"kind", "version", "pairing_id", "enrollment_id", "signature"}, receipt
        assert receipt["kind"] == "coco_pairing_receipt"
        assert receipt["pairing_id"] == self.invitation["pairing_id"]
        Ed25519PublicKey.from_public_bytes(decode64(self.invitation["installation_public_key"], 32)).verify(
            decode64(receipt["signature"], 64),
            lines("COCO-PAIRING-RECEIPT-V1", self.digest, self.public, receipt["enrollment_id"]))
        self.enrollment_id = receipt["enrollment_id"]
        return dict(version=1, endpoint=self.invitation["endpoint"],
                    hermesProfile=self.invitation["hermes_profile"],
                    enrollmentID=receipt["enrollment_id"],
                    installationID=self.invitation["installation_id"],
                    principalID=self.invitation["principal_id"],
                    profileID=self.invitation["profile_id"],
                    scopeID=self.invitation["scope_id"],
                    installationPublicKey=self.invitation["installation_public_key"],
                    devicePublicKey=self.public, routes=self.invitation["routes"],
                    expiresAt=self.invitation["enrollment_expires_at"])


import hashlib


def exchange(root, kind):
    host = Host(root, Ed25519PrivateKey.generate(), int(time.time() * 1000))
    ceremony = host.begin()
    invitation = ceremony.invitation_bytes()
    proc = subprocess.Popen([PROBE, 'device', ORIGIN.split('/')[0], 'fixture-install', 'fixture-profile'],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    def send(line):
        print(line, file=proc.stdin, flush=True)
    def read(tag):
        assert proc.stdout is not None
        line = proc.stdout.readline().strip()
        if not line.startswith(tag + ' '):
            raise RuntimeError('missing ' + tag)
        return line[len(tag)+1:]
    def timeout(*_):
        raise TimeoutError('device exchange timed out')
    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(5)
    try:
        send(invitation.decode())
        raw = read('RESPONSE')
        device = Device(json.loads(raw), invitation)
        code = read('CODE')
        check('independent code and possession proof', device.code == code)
        ceremony.receive(raw.encode())
        def count():
            return host.store.db.execute('SELECT count(*) FROM enrollments').fetchone()[0]
        if kind in ('wrong-code', 'cancel'):
            if kind == 'wrong-code':
                for attempt in [('1' if code[0] == '0' else '0') + code[1:], code]:
                    try:
                        ceremony.approve(attempt)
                    except Denied:
                        continue
                    raise AssertionError('wrong code or reused ceremony accepted')
            send('CANCEL')
            check('cancelled without enrollment', 'late_receipt_refused=true vault=0' in read('CANCELLED') and count()==0)
        else:
            receipt = ceremony.approve(code)
            device.accept(receipt)
            row = host.store.db.execute('SELECT id, state, public_key FROM enrollments').fetchone()
            check('enrolled once with exact key', count()==1 and tuple(row)==(device.enrollment_id,'active',decode64(device.public,32)))
            check('exact read routes', sorted(r[0] for r in host.store.db.execute('SELECT route FROM enrollment_routes'))==sorted(ROUTES))
            if kind == 'tampered-receipt':
                send('RECEIPT ' + json.dumps(dict(json.loads(receipt), enrollment_id='enr-tampered')))
                check('tampered receipt not stored', read('ERROR')=='signature' and read('VAULT')=='0')
            else:
                send('RECEIPT ' + receipt.decode())
                record = json.loads(read('RECORD'))
                check('device committed matching enrollment', record['enrollmentID']==device.enrollment_id and read('VAULT')=='2')
                request = json.loads(read('REQUEST'))
                headers = [(n.lower().encode(), v.encode()) for n,v in request['headers']]
                check('exact proof headers and content type', sorted(n for n,v in headers)==sorted([b'content-type']+[b'x-coco-'+name.encode() for name in HEADERS]))
                check('nonce bound', dict(headers)[b'x-coco-nonce'].decode()==request['nonce'] and len(decode64(request['nonce'],32))==32)
                admission = host.store.reserve_request(method='POST', route='/v1/bootstrap', headers=headers,
                    body=b'{}', routed_identity=host.identity, outer_verified=True)
                body = b'{"ok":true}'
                with host.store.operation(admission, b'{}', None) as db:
                    signed = host.store.signed_response(db, admission, 200, body)
                send('REPLY ' + json.dumps(dict(body=base64.b64encode(body).decode(),cache_control=signed['Cache-Control'],
                    epoch=signed['X-Coco-Response-Epoch'],signature=signed['X-Coco-Response-Signature'])))
                check('verified reply and rejected tampering', read('VERIFIED')=='epoch='+signed['X-Coco-Response-Epoch']+' tampered_rejected=true')
        check('clean exit', proc.wait(timeout=2)==0)
    finally:
        signal.alarm(0)
        if proc.poll() is None:
            proc.kill()
        proc.wait()
        host.store.close()


if __name__ == '__main__':
    for kind in ('happy','wrong-code','tampered-receipt','cancel'):
        print(kind)
        with tempfile.TemporaryDirectory() as path:
            exchange(Path(path).resolve(), kind)
    sys.exit(0 if all(ok for _,ok in RESULTS) else 1)
