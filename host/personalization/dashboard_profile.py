"""Bind one dashboard subject to one explicitly selected Coco profile."""
from contextlib import contextmanager
import hashlib
import json

from .coco_worker import ScopeIdentity, require
from .composition import open_service


def principal_id(provider, issuer, organization, user):
    fields = (provider, issuer, organization, user)
    require(all(type(s) is str and len(s) <= 1024 for s in fields) and provider and user,
            'admission_unavailable')
    payload = json.dumps(fields, ensure_ascii=True, separators=(',', ':')).encode()
    return hashlib.sha256(b'coco-dashboard-subject-v1\0' + payload).hexdigest()


@contextmanager
def dashboard_profile(root, identity, installation_key, *, current, verify_binding,
                      verify_local, settings, initialize=False):
    """current() must resolve the host selection without reading request parameters.

    Return a single-use dispatch closure, not a global authorization bit. Check
    selection again after receiving the body and before any data leaves the store.
    A selected binding must be replaced, not mutated, on authority rotation.
    """
    def selected():
        value = current()
        return type(value) is ScopeIdentity and value == identity

    require(type(identity) is ScopeIdentity and selected(), 'admission_unavailable')
    marker = object()
    active = True

    def admit(scope):
        if active and scope.pop('coco.admission', None) is marker and selected():
            return identity
        return None

    def preferences(db, scope):
        require(active and selected(), 'forbidden')
        return settings(db, scope)

    with open_service(root, identity, installation_key, verify_binding=verify_binding,
                      verify_local=verify_local, admit=admit, settings=preferences,
                      initialize=initialize) as service:
        def resolve(provider, issuer, organization, user):
            if not active or principal_id(provider, issuer, organization, user) != identity.principal_id:
                return None
            if not selected():
                return None
            used = False

            async def dispatch(scope, receive, send):
                nonlocal used
                request = dict(scope)
                request.pop('coco.admission', None)
                if not used:
                    used = True
                    request['coco.admission'] = marker
                await service.ingress(request, receive, send)
            return dispatch

        try:
            yield service, resolve
        finally:
            active = False
