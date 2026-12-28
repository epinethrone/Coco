import json
import unittest
from host.personalization import test_authority as fixtures
from host.personalization.coco_worker import Denied, body_hash, decode64, stamp
from host.personalization.reads import signed_read


class ReadTests(unittest.TestCase):
    def setUp(self):
        self.f = fixtures.AuthorityTests()
        self.addCleanup(self.f.doCleanups)
        self.f.setUp()
        self.settings = dict(id='settings', revision='v1', enabled=True, feed_enabled=True,
                             ideas_enabled=True, excluded_categories=[])
        self.calls = 0
        self.query: dict = dict(schema_version=1, kind='sync_request', scope=self.f.scope(),
                          data=dict(mode='delta', base_watermark=0, cursor=None, limit=1))

    def state(self, db, scope):
        self.assertTrue(db.in_transaction)
        self.assertEqual(scope, self.f.scope())
        self.calls += 1
        return self.settings, 0

    def page(self, db, scope, request):
        self.assertTrue(db.in_transaction)
        self.assertEqual(request, self.query)
        return dict(schema_version=1, kind='sync_page', scope=scope,
                    data=dict(mode='delta', base_watermark=0, end_watermark=0, cursor=None,
                              snapshot_id=None, has_more=False, changes=[], generated_at=stamp(self.f.now),
                              lease_expires_at=stamp(self.f.now+900000), complete_watermark=0, pinned_watermark=0))

    def read(self, body=b'{}', **kwargs):
        route = '/v1/bootstrap' if body == b'{}' else '/v1/sync'
        opts = dict(headers=self.f.headers(body, route), routed_identity=self.f.identity,
                    outer_verified=True, read_state=self.state, read_sync=self.page)
        opts.update(kwargs)
        return signed_read(self.f.store, method='POST', route=route, body=body, **opts)

    def test_signed_bootstrap(self):
        f = self.f
        headers = f.headers()
        h, raw = self.read(headers=headers)
        scope = f.scope()
        self.assertEqual(json.loads(raw)['scope'], scope)
        self.assertEqual(h['Cache-Control'], 'no-store, private')
        msg = '\n'.join(['COCO-PERSONALIZATION-RESPONSE-V1', 'POST', '/v1/bootstrap', f.enrollment,
                         f.identity.installation_id, f.identity.scope_id, f.identity.profile_id,
                         dict(headers)[b'x-coco-nonce'].decode(), '200', str(scope['authorization_epoch']),
                         body_hash(raw), '']).encode()
        f.host.public_key().verify(decode64(h['X-Coco-Response-Signature'], 64), msg)
        f.reopen()
        with self.assertRaises(Denied):
            self.read(headers=headers)
        self.assertEqual(self.calls, 1)

    def test_lease_capped_at_enrollment(self):
        _, raw = self.read(json.dumps(self.query).encode())
        self.assertEqual(json.loads(raw)['data']['lease_expires_at'], stamp(self.f.now+600000))

    def test_refuse_before_read(self):
        with self.assertRaises(Denied):
            self.read(outer_verified=False)
        raw = json.dumps(self.query).encode()
        for bad in (b'{"schema_version":1,' + raw[1:], raw.replace(b'"limit": 1', b'"limit": true'),
                    raw.replace(b'"limit": 1', b'"limit": 1.0'), b'\xff', b'['*26+b']'*26):
            with self.assertRaises(Denied):
                self.read(bad)
        self.query['scope']['authorization_epoch'] += 1
        with self.assertRaises(Denied):
            self.read(json.dumps(self.query).encode())
        self.assertEqual(self.calls, 0)

    def test_wrong_owner_and_disabled(self):
        def wrong(*args):
            page = self.page(*args)
            page['scope']['profile_id'] = 'another'
            return page
        raw = json.dumps(self.query).encode()
        with self.assertRaises(Denied):
            self.read(raw, read_sync=wrong)
        self.settings['enabled'] = False
        with self.assertRaises(Denied):
            self.read(raw, read_sync=lambda *_: self.fail('disabled read'))
