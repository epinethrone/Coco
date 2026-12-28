"""Internal Coco read operations. Not a public route or a source of outer admission."""
import json
from functools import lru_cache
from pathlib import Path

from jsonschema import Draft202012Validator, FormatChecker

from .coco_worker import Denied, MAX_REQUEST, require, stamp, timestamp_ms


@lru_cache(maxsize=1)
def _validator():
    path = Path(__file__).resolve().parents[2] / 'contracts/personalization/v1/schema.json'
    schema = json.loads(path.read_bytes())
    Draft202012Validator.check_schema(schema)
    return Draft202012Validator(schema, format_checker=FormatChecker())


def _unique(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result)
        result[key] = value
    return result


def _reject(value):
    raise Denied('invalid_request')


def _check(value, depth=0):
    if isinstance(value, (list, dict)):
        require(depth < 24)
        if isinstance(value, dict):
            for k, v in value.items():
                _check(k, depth + 1)
                _check(v, depth + 1)
        else:
            for item in value:
                _check(item, depth + 1)
    elif isinstance(value, str):
        require(all(c in '\t\n' or (ord(c) >= 32 and not 127 <= ord(c) <= 159
                                    and not 0xd800 <= ord(c) <= 0xdfff) for c in value))


def _sync_request(body):
    try:
        value = json.loads(body.decode('utf-8'), object_pairs_hook=_unique,
                           parse_constant=_reject, parse_float=_reject)
    except (ValueError, RecursionError):
        raise Denied('invalid_request') from None
    _check(value)
    require(type(value) is dict and value.get('kind') == 'sync_request')
    require(_validator().is_valid(value))
    return value


def signed_read(store, *, method, route, headers, body, routed_identity, outer_verified,
                read_state, read_sync):
    """Called only behind verified profile ingress, with original raw headers.

    read_state(db, scope) returns (current settings, high watermark). read_sync
    performs visibility checks in that same transaction and returns a sync_page
    envelope. No defaults, fallback, model calls or generation on a read.
    Denied is an internal refusal, never serialize exceptions to the caller.
    """
    require(route in ('/v1/bootstrap', '/v1/sync'))
    admission = store.reserve_request(method=method, route=route, headers=headers,
                                      body=body, routed_identity=routed_identity,
                                      outer_verified=outer_verified)
    request = None if route == '/v1/bootstrap' else _sync_request(body)
    claimed = None if request is None else request['scope']
    with store.operation(admission, body, claimed) as db:
        scope = store.current_scope(db)
        settings, high = read_state(db, scope.copy())
        now = db.execute('SELECT observed_ms FROM scope WHERE singleton=1').fetchone()[0]
        expiry = db.execute('SELECT expires_ms FROM enrollments WHERE id=?',
                            (admission.enrollment_id,)).fetchone()[0]
        grant = db.execute("SELECT min(expires_ms) FROM source_grants WHERE state='active'").fetchone()[0]
        until = min(now + 900000, expiry, grant if grant is not None else expiry)
        require(until > now, 'stale_epoch')
        if request is None:
            result = dict(schema_version=1, kind='bootstrap', scope=scope,
                          data=dict(supported_versions=[1], high_watermark=high,
                                    lease_expires_at=stamp(until), enabled=settings['enabled'],
                                    settings=settings))
        else:
            require(settings['enabled'] is True, 'forbidden')
            query = request['data'].copy()
            result = read_sync(db, scope.copy(), request)
            require(result.get('kind') == 'sync_page' and result.get('scope') == scope, 'forbidden')
            page = result['data']
            require(page['mode'] == query['mode'] and page['base_watermark'] == query['base_watermark'])
            require(len(page['changes']) <= query['limit'] and page['pinned_watermark'] <= high)
            require(page['has_more'] == (page['cursor'] is not None))
            require(timestamp_ms(page['generated_at']) <= now)
            lease = min(until, timestamp_ms(page['lease_expires_at']))
            require(lease > now, 'stale_epoch')
            page['lease_expires_at'] = stamp(lease)
        _check(result)
        require(_validator().is_valid(result), 'admission_unavailable')
        payload = json.dumps(result, ensure_ascii=False, allow_nan=False, separators=(',', ':')).encode()
        require(len(payload) <= MAX_REQUEST)
        response_headers = store.signed_response(db, admission, 200, payload)
        response_headers['Content-Type'] = 'application/json'
    return response_headers, payload
