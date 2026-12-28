"""One profile, one authority and one publication ledger. No automatic mounting."""
from contextlib import contextmanager
from dataclasses import dataclass
import os
import subprocess

from . import feed_instructions, feedback, generation, publication
from .coco_worker import ScopeStore, require
from .ingress import CocoReadIngress
from .pairing import LocalPairingAuthority, PairingCeremony, interactive_pair


def terminal_qr(payload, stream, encoder):
    """Use a trusted absolute qrencode path. No payload in argv or on disk."""
    require(stream.isatty() and os.path.isabs(encoder), 'admission_unavailable')
    result = subprocess.run([encoder, '-t', 'UTF8', '-l', 'M', '-m', '4', '-o', '-'],
                            input=payload, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                            timeout=5, check=True, env={'LANG': 'en_US.UTF-8'})
    image = result.stdout.decode('utf-8')
    size = os.get_terminal_size(stream.fileno())
    rows = image.splitlines()
    require(rows and max(map(len, rows)) < size.columns and len(rows)+3 < size.lines,
            'admission_unavailable')
    stream.write(image + '\n')
    stream.flush()


@dataclass(frozen=True)
class Service:
    store: ScopeStore
    authority: LocalPairingAuthority
    ingress: CocoReadIngress

    def pair(self, *, endpoint, profile, lifetime_ms, tty_in, tty_out, encoder):
        ceremony = PairingCeremony.begin(self.store, self.authority, endpoint=endpoint,
            hermes_profile=profile, routes=['/v1/bootstrap', '/v1/sync', '/v1/feedback', '/v1/settings'],
            enrollment_lifetime_ms=lifetime_ms)
        return interactive_pair(ceremony, tty_in, tty_out,
                                show=lambda data: terminal_qr(data, tty_out, encoder))


@contextmanager
def open_service(root, identity, installation_key, *, verify_binding, verify_local,
                 admit, settings, initialize=False):
    """Only a trusted profile owner can supply the native admission and consent ports.

    Settings must be read from this DB under the same epoch. Never treat a
    missing preference as consent. Opening an existing store never migrates it.
    """
    require(all(callable(port) for port in (verify_binding, verify_local, admit, settings)),
            'admission_unavailable')
    authority = LocalPairingAuthority(delegate=verify_local)
    with ScopeStore(root, identity, installation_key, verify_binding=verify_binding,
                    verify_local=authority.verify_local, invalidate=generation.invalidate,
                    initialize=initialize) as store:
        with store.host_operation(store.worker_scope()) as db:
            if initialize:
                publication.migrate(db)
                generation.migrate(db)
                feedback.migrate(db)
                feed_instructions.migrate(db)
            publication.high_watermark(db, store.current_scope(db))
            row = db.execute('SELECT schema_version FROM generation_meta WHERE singleton=1').fetchone()
            require(row and row[0] == generation.SCHEMA_VERSION, 'admission_unavailable')

        def state(db, scope):
            value = settings(db, scope.copy())
            require(type(value) is dict, 'admission_unavailable')
            # Saved Feed instructions (customize pill) ride in settings:
            # bootstrap carries them and their revision is the CAS base
            # for the next settings_update.
            value = feed_instructions.merged_settings(db, value)
            return value, publication.high_watermark(db, scope)

        def sync(db, scope, request):
            preferences, _ = state(db, scope)
            require(preferences.get('enabled') is True, 'forbidden')
            page = publication.read_sync(db, scope, request)
            for change in page['data']['changes']:
                entity = change.get('entity')
                if entity is None:
                    continue
                kind = change['entity_kind']
                flag = 'ideas_enabled' if kind == 'idea_proposal' else 'feed_enabled'
                require(preferences.get(flag) is True, 'forbidden')
                require(entity.get('category') not in preferences['excluded_categories'], 'forbidden')
            return page

        yield Service(store, authority, CocoReadIngress(store, admit=admit,
                                                       read_state=state, read_sync=sync))
