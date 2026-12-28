"""Run in a separate interpreter against the pinned Hermes checkout, never the live app."""
import asyncio
import base64
import hashlib
import json
import os
from pathlib import Path
import secrets
import tempfile
import time
from types import SimpleNamespace


def main(home, *, check_feed_language=False):
    os.environ['HERMES_HOME'] = str(home)
    os.environ['HOME'] = str(home)
    os.chdir(home)
    (home / 'config.yaml').write_text('plugins: {enabled: [coco-personalization]}\n')
    import httpx
    from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
    from hermes_cli import web_server
    from hermes_cli.dashboard_auth import clear_providers, register_provider
    from plugins.dashboard_auth.basic import BasicAuthProvider, hash_password
    from host.personalization import feed_instructions, test_authority, test_pairing
    from host.personalization.dashboard_profile import dashboard_profile, principal_id
    from host.personalization.coco_worker import ScopeIdentity, body_hash, key_bytes
    from host.personalization.pairing import PairingCeremony

    password = secrets.token_urlsafe(32)
    provider = BasicAuthProvider(username='fixture', password_hash=hash_password(password),
                                 secret=secrets.token_bytes(32))
    clear_providers()
    register_provider(provider)
    session = provider.complete_password_login(username='fixture', password=password)
    subject = (session.provider, session.issuer, session.org_id, session.user_id)
    identity = ScopeIdentity('install', principal_id(*subject), 'profile', 'scope')
    selected = [identity]
    key = Ed25519PrivateKey.generate()
    root = home / 'profile'
    root.mkdir(mode=0o700)
    app = web_server.app
    app.state.auth_required = True
    app.state.bound_host = '127.0.0.1'
    device = test_pairing.Device()
    client = test_authority.AuthorityTests()
    prefs = dict(id='settings', revision='r1', enabled=True, feed_enabled=True,
                 ideas_enabled=True, excluded_categories=[])

    def opening(initialize, *, local_authority=lambda *_: False):
        return dashboard_profile(root, identity, key, current=lambda: selected[0],
            verify_binding=lambda i, k, r: (i, k, r) == (identity, key_bytes(key.public_key()), root),
            verify_local=local_authority, settings=lambda *_: prefs, initialize=initialize)

    with opening(True) as (service, resolve):
        if check_feed_language:
            from hermes_cli.web_routers.coco_device_enroll import _redeem, _transcript, issue_invitation
            from host.personalization.coco_worker import b64, decode64
            from host.personalization.pairing import proof_transcript, receipt_transcript

            endpoint = test_pairing.ENDPOINT
            args = dict(endpoint=endpoint, profile=identity.profile_id, lifetime_ms=86400000)
            legacy = issue_invitation(service, **args)
            assert json.loads(legacy)['routes'] == ['/v1/bootstrap', '/v1/sync']
            invite = issue_invitation(service, **args, feed_language=True).decode('ascii')
            invitation = json.loads(invite)
            assert invitation['routes'] == ['/v1/bootstrap', '/v1/settings', '/v1/sync']
            transcript = _transcript(invitation)
            key.public_key().verify(decode64(invitation['signature'], 64), transcript)
            digest = hashlib.sha256(transcript).hexdigest()
            public = b64(key_bytes(device.key.public_key()))
            response = dict(kind='coco_pairing_response', version=1, pairing_id=invitation['pairing_id'],
                            device_public_key=public, signature=b64(device.key.sign(proof_transcript(digest, public))))
            packet = json.dumps(dict(version=1, invitation=invite, response=json.dumps(response))).encode()
            profile = SimpleNamespace(profile_id=identity.profile_id, key=key, root=root, identity=identity,
                                      verify_binding=lambda i, k, r: (i, k, r) ==
                                      (identity, key_bytes(key.public_key()), root))
            receipt = _redeem(profile, packet, endpoint=endpoint, admission_current=lambda: True)
            client.enrollment = receipt['enrollment_id']
            key.public_key().verify(decode64(receipt['signature'], 64),
                                    receipt_transcript(digest, public, client.enrollment))
            print('legacy invitation preserved; opt-in language invitation and redeem verified')
        else:
            ceremony = PairingCeremony.begin(service.store, service.authority,
                endpoint=test_pairing.ENDPOINT, hermes_profile='default', routes=test_pairing.ROUTES,
                enrollment_lifetime_ms=86400000)
            response, code = device.respond(ceremony.invitation_bytes())
            ceremony.receive(response)
            record = device.accept_receipt(ceremony.approve(code))
            client.enrollment = record['enrollmentID']
        client.device, client.identity = device.key, identity
        client.now = time.time_ns() // 1000000
    if check_feed_language:
        from hermes_cli.coco_admin import _admin_verify_local

        with opening(False, local_authority=_admin_verify_local) as (service, _):
            feed_instructions.approve_device_language_enrollment(service.store, client.enrollment)
    assert resolve(*subject) is None
    login = [(b'authorization', b'Bearer ' + session.access_token.encode())]
    prefix = '/api/plugins/coco-personalization'
    boot = '/v1/bootstrap'
    proof = client.headers()

    def verify(result, route, headers):
        assert result.status_code == 200, (route, result.status_code)
        assert 'no-store' in result.headers['cache-control']
        nonce = dict((k.lower(), v) for k, v in headers)[b'x-coco-nonce'].decode()
        message = '\n'.join(('COCO-PERSONALIZATION-RESPONSE-V1', 'POST', route,
            client.enrollment, identity.installation_id, identity.scope_id, identity.profile_id,
            nonce, '200', result.headers['x-coco-response-epoch'], body_hash(result.content), ''))
        key.public_key().verify(base64.urlsafe_b64decode(result.headers['x-coco-response-signature'] + '=='),
                                message.encode())
        print(route, '200 signature verified')

    async def exercise():
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app),
                                     base_url='https://127.0.0.1') as http:
            async def post(headers, route=boot, body=b'{}'):
                return await http.post(prefix + route, content=body, headers=headers)
            with opening(False) as (_, resolver):
                app.state.coco_profile_ingress = resolver
                assert resolver(*subject[:3], 'other') is None
                assert (await post(proof)).status_code == 401
                result = await post(login + proof)
                verify(result, boot, proof)
                assert result.json()['data']['settings'] == prefs
                route = '/v1/sync'
                data = dict(mode='snapshot', base_watermark=0, limit=1, cursor=None)
                body = json.dumps(dict(schema_version=1, kind='sync_request',
                                       scope=result.json()['scope'], data=data)).encode()
                signed = client.headers(body, route)
                page = await post(login + signed, route, body)
                verify(page, route, signed)
                assert page.json()['data']['changes'] == []
                assert (await post(login + client.headers(), body=b'x'*65)).status_code == 413
                selected[0] = None
                assert (await post(login + client.headers())).status_code == 403
                selected[0] = identity
            with opening(False) as (_, resolver):
                app.state.coco_profile_ingress = resolver
                replay = await post(login + proof)
                print('replay after reopen', replay.status_code)
                assert replay.status_code in (401, 403, 409)
                fresh = client.headers()
                verify(await post(login + fresh), boot, fresh)
                # Exercise the actual Basic sign-in endpoint with an ephemeral jar.
                http.cookies.clear()
                signed_in = await http.post('/auth/password-login', json={
                    'provider': 'basic', 'username': 'fixture', 'password': password})
                assert signed_in.status_code == 200, signed_in.status_code
                assert (await post(login + client.headers())).status_code == 401
                assert (await post([(b'content-type', b'application/json')])).status_code in (400, 401, 403, 422)
                native = client.headers()
                verify(await post(native), boot, native)
                signed = client.headers(body, route)
                verify(await post(signed, route, body), route, signed)
                print('HTTPS dashboard sign-in plus independent proof passed')
                if check_feed_language:
                    settings_route = '/v1/settings'
                    fields = {k: prefs[k] for k in ('enabled', 'feed_enabled', 'ideas_enabled',
                                                    'excluded_categories')}

                    async def setting(**data):
                        update = dict(schema_version=1, kind='settings_update', scope=result.json()['scope'],
                                      data=dict(fields, request_id=secrets.token_hex(16),
                                                expected_revision=prefs['revision'], **data))
                        raw = json.dumps(update).encode()
                        headers = client.headers(raw, settings_route)
                        return await post(headers, settings_route, raw), headers

                    refused, _ = await setting(feed_instructions='must not persist')
                    assert refused.status_code == 403, refused.status_code
                    capability, headers = await setting(feed_device_language=dict(version=1))
                    verify(capability, settings_route, headers)
                    language = capability.json()['data']['feed_device_language']
                    assert language['tag'] is None
                    committed, headers = await setting(feed_device_language=dict(
                        version=1, expected_revision=language['revision'], tag='nl-NL'))
                    verify(committed, settings_route, headers)
                    assert committed.json()['data']['feed_device_language']['tag'] == 'nl-NL'
            if check_feed_language:
                with opening(False) as (service, _):
                    with service.store.host_operation(service.store.worker_scope()) as db:
                        assert feed_instructions.generation_language(db) == 'nl-NL'
                        assert not feed_instructions.generation_instructions(db)
                print('signed dashboard language reached the scheduled generation reader')
    asyncio.run(exercise())


if __name__ == '__main__':
    if not __debug__:
        raise SystemExit('Assertions required')
    import argparse

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--feed-language", action="store_true")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as directory:
        main(Path(directory).resolve(), check_feed_language=args.feed_language)
