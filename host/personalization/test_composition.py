"""Disposable integration only: binding and consent are test inputs."""
import asyncio
import json
from pathlib import Path
import tempfile
import time
import unittest

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from host.personalization import test_authority, test_pairing
from host.personalization.coco_worker import Denied, ScopeIdentity
from host.personalization.composition import open_service
from host.personalization.pairing import PairingCeremony


class ServiceTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.root.chmod(0o700)
        self.identity = ScopeIdentity('install', 'owner', 'profile', 'scope')
        self.key = Ed25519PrivateKey.generate()
        self.preferences = dict(id='settings', revision='r1', enabled=True, feed_enabled=True,
                                ideas_enabled=True, excluded_categories=[])
        self.ports: dict = dict(verify_binding=lambda *_: True, verify_local=lambda *_: False,
                          admit=lambda _: self.identity, settings=lambda *_: self.preferences)

    def service(self, initialize=False):
        return open_service(self.root, self.identity, self.key, initialize=initialize, **self.ports)

    def read(self, service, client):
        events = []
        async def receive():
            return dict(type='http.request', body=b'{}', more_body=False)
        async def send(event):
            events.append(event)
        scope = dict(type='http', path='/v1/bootstrap', raw_path=b'/v1/bootstrap',
                     method='POST', headers=client.headers(), query_string=b'')
        asyncio.run(service.ingress(scope, receive, send))
        return events[0]['status'], json.loads(events[1]['body'])

    def test_pair_reopen_and_bootstrap(self):
        with self.service(True) as service:
            device = test_pairing.Device()
            ceremony = PairingCeremony.begin(service.store, service.authority,
                endpoint=test_pairing.ENDPOINT, hermes_profile='default', routes=test_pairing.ROUTES,
                enrollment_lifetime_ms=86400000)
            response, code = device.respond(ceremony.invitation_bytes())
            ceremony.receive(response)
            record = device.accept_receipt(ceremony.approve(code))
        client = test_authority.AuthorityTests()
        client.device, client.identity = device.key, self.identity
        client.enrollment = record['enrollmentID']
        client.now = time.time_ns() // 1000000
        with self.service() as service:
            status, body = self.read(service, client)
            self.assertEqual(status, 200, body)
            self.assertEqual(body['data']['settings'], self.preferences)
            self.assertEqual(body['data']['high_watermark'], 0)
            self.preferences = None
            self.assertEqual(self.read(service, client)[0], 503)
        self.ports['admit'] = lambda _: True
        with self.service() as service:
            self.assertEqual(self.read(service, client)[0], 503)

    def test_missing_binding_fails_before_initialization(self):
        self.ports['verify_binding'] = lambda *_: False
        with self.assertRaises(Denied), self.service(True):
            self.fail('unexpected admission')
        self.assertEqual(list(self.root.iterdir()), [])
