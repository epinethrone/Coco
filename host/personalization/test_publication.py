"""Durable Feed/Ideas publication and SyncPage reader on the real ScopeStore.

Disposable private DB only. Generation/evidence ports are synthetic test
callbacks, not proof of real inference, record ledgers or installed G3.
"""
from pathlib import Path
import json
import secrets
import tempfile
import unittest

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from jsonschema import Draft202012Validator, FormatChecker

from host.personalization import publication as pub
from host.personalization.coco_worker import (
    ScopeIdentity, ScopeStore, Denied, Proof, HEADERS, b64, body_hash, key_bytes, stamp,
)

SCHEMA = json.loads((Path(__file__).resolve().parents[2] /
                     "contracts/personalization/v1/schema.json").read_text())
VALIDATOR = Draft202012Validator(SCHEMA, format_checker=FormatChecker())


class PublicationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        self.root.chmod(0o700)
        self.identity = ScopeIdentity("fixture-install", "fixture-principal",
                                      "fixture-profile", "fixture-scope")
        self.host = Ed25519PrivateKey.generate()
        self.device = Ed25519PrivateKey.generate()
        self.now = 1800000000000
        self.wire_invalidator = True
        self.generation_ok = True
        self.evidence_ok = True
        self.port_calls = []
        self.store = ScopeStore(self.root, self.identity, self.host,
            verify_binding=lambda *_: True, verify_local=lambda *_: True,
            invalidate=self.invalidate, initialize=True, clock=lambda: self.now)
        self.addCleanup(lambda: self.store.close())
        with self.store.host_operation(self.store.worker_scope()) as db:
            pub.migrate(db)
        self.enrollment = self.store.enroll_verified(
            key_bytes(self.device.public_key()), ["/v1/bootstrap", "/v1/sync"], self.now + 600000)
        self.grant = self.store.grant_verified(source_id="source-a", adapter_id="adapter-a",
            provider_id="provider-a", root_binding_id=None, operations=["read", "synthesize"],
            allowed_sensitivity=["ordinary"])

    # --- fixtures -----------------------------------------------------
    def invalidate(self, db, old, new, reason, grants, enrollments):
        if self.wire_invalidator:
            pub.invalidate(db, old, new, reason, grants, enrollments)

    def verify_generation(self, db, scope, surface, generation, key):
        self.assertTrue(db.in_transaction)
        self.port_calls.append(("generation", surface, key))
        if self.generation_ok == "raise":
            raise RuntimeError("fixture_abort")
        return self.generation_ok

    def verify_evidence(self, db, scope, ref):
        self.assertTrue(db.in_transaction)
        self.port_calls.append(("evidence", ref["record_id"]))
        return self.evidence_ok

    def scope(self):
        return self.store.worker_scope()

    def ref(self, grant=None, record="record-a"):
        grant = grant or self.grant
        return dict(source_id=grant["source_id"], record_id=record, revision="record-r1",
                    grant_id=grant["id"], grant_revision=grant["revision"])

    def generation(self, run="run-a"):
        return dict(inference_mode="local", provider_id="fixture-provider",
                    model_id="fixture-model", generation_run_id=run)

    def post(self, pid="post-a", edition="edition-a", rev="post-r1", key="semantic-a", refs=None):
        return dict(id=pid, revision=rev, edition_id=edition, category="future_source_kind",
                    title="Workshop planning", body="Two benches are available.", why="A confirmed note.",
                    semantic_key=key, sources=refs or [self.ref()], preview_ids=[],
                    created_at=stamp(self.now), expires_at=None, relevance=0.9, urgency=0.5,
                    usefulness=0.8, offline_display_allowed=True)

    def feed(self, key="slot-a:1", posts=None, edition="edition-a", slot="slot-a",
             rev="edition-r1", supersedes=()):
        posts = posts if posts is not None else [self.post(edition=edition)]
        ed = dict(id=edition, revision=rev, slot_key=slot, kind="morning", timezone="Europe/Amsterdam",
                  created_at=stamp(self.now), source_watermark=0, post_ids=[p["id"] for p in posts],
                  **self.generation())
        return dict(surface="feed", idempotency_key=key, generation=self.generation(),
                    edition=ed, posts=posts, supersedes=list(supersedes))

    def idea(self, iid="idea-a", key="semantic-i", rev="idea-r1"):
        return dict(id=iid, revision=rev, category="future_source_kind", title="Workshop",
                    summary="Plan a workshop.", detail="Prepare a checklist.",
                    suitability="The note is relevant.", outcome="A checklist.", semantic_key=key,
                    sources=[self.ref()], preview_ids=[],
                    deliverables=[dict(title="Checklist", description="Supplies.")],
                    requirements=[], missing_information=[], readiness="ready",
                    readiness_reason="requirements_met", created_at=stamp(self.now), expires_at=None,
                    relevance=0.7, urgency=0.2, usefulness=0.9, execution_offer=dict(mode="user_authored"),
                    offline_display_allowed=False, **self.generation())

    def ideas(self, key="ideas:1", proposals=None, supersedes=()):
        return dict(surface="ideas", idempotency_key=key, generation=self.generation(),
                    proposals=proposals or [self.idea()], supersedes=list(supersedes))

    def publish(self, publication):
        with self.store.host_operation(self.scope()) as db:
            return pub.publish(db, self.store.current_scope(db), publication,
                               verify_generation=self.verify_generation,
                               verify_evidence=self.verify_evidence)

    def sync(self, mode="delta", base=0, limit=50, cursor=None, scope=None):
        request = dict(mode=mode, cursor=cursor, base_watermark=base, limit=limit)
        with self.store.host_operation(self.scope()) as db:
            before = db.total_changes
            page = pub.read_sync(db, scope or self.store.current_scope(db), request)
            self.assertEqual(db.total_changes, before, "read_sync must not write")
        VALIDATOR.validate(page)
        return page

    def drain(self, mode="delta", base=0, limit=50):
        pages = [self.sync(mode, base, limit)]
        while pages[-1]["data"]["has_more"]:
            last = pages[-1]["data"]
            pages.append(self.sync(mode, last["end_watermark"], limit, last["cursor"]))
        return pages

    def count(self, table):
        return self.store.db.execute(f"SELECT COUNT(*) FROM {table}").fetchone()[0]

    def assert_denied(self, code, fn):
        with self.assertRaisesRegex(Denied, "^" + code + "$"):
            fn()

    def assert_page_invariants(self, pages):
        complete = 0
        for page in pages:
            d = page["data"]
            self.assertTrue(d["base_watermark"] <= d["end_watermark"] <= d["pinned_watermark"])
            self.assertTrue(0 <= d["complete_watermark"] <= d["end_watermark"])
            self.assertGreaterEqual(d["complete_watermark"], complete)
            complete = d["complete_watermark"]
            seqs = [c["sequence"] for c in d["changes"]]
            self.assertEqual(seqs, sorted(set(seqs)))
            for c in d["changes"]:
                self.assertTrue(d["base_watermark"] < c["sequence"] <= d["end_watermark"])
                self.assertGreaterEqual(c["transaction_end_sequence"], c["sequence"])
        last = pages[-1]["data"]
        self.assertFalse(last["has_more"])
        self.assertIsNone(last["cursor"])
        self.assertEqual(last["end_watermark"], last["complete_watermark"])
        self.assertEqual(last["end_watermark"], last["pinned_watermark"])

    # --- publication --------------------------------------------------
    def test_feed_publication_commits_one_ordered_transaction_with_receipt_and_outbox(self):
        receipt = self.publish(self.feed())
        self.assertTrue(receipt["applied"])
        rows = self.store.db.execute(
            "SELECT sequence,transaction_id,transaction_end,entity_kind FROM publication_changes "
            "ORDER BY sequence").fetchall()
        self.assertEqual([r["entity_kind"] for r in rows], ["feed_edition", "feed_post"])
        self.assertEqual({r["transaction_id"] for r in rows}, {receipt["transaction_id"]})
        self.assertEqual({r["transaction_end"] for r in rows}, {rows[-1]["sequence"]})
        self.assertEqual(receipt["transaction_end_sequence"], rows[-1]["sequence"])
        self.assertEqual(self.count("publication_receipts"), 1)
        self.assertEqual(self.count("publication_outbox"), 1)
        self.assertIn(("generation", "feed", "slot-a:1"), self.port_calls)
        page = self.sync()
        self.assertEqual([c["entity_kind"] for c in page["data"]["changes"]], ["feed_edition", "feed_post"])
        self.assertEqual(page["data"]["changes"][1]["entity"], self.feed()["posts"][0])
        self.assertEqual(page["scope"], self.scope())
        self.assert_page_invariants([page])

    def test_signed_snapshot_across_both_surfaces_then_revoke(self):
        from host.personalization.reads import signed_read
        from host.personalization.test_authority import AuthorityTests

        self.publish(self.feed())
        self.publish(self.ideas())
        settings = dict(id='settings', revision='v1', enabled=True, feed_enabled=True,
                        ideas_enabled=True, excluded_categories=[])

        client = AuthorityTests()
        client.device, client.identity = self.device, self.identity
        client.enrollment, client.now = self.enrollment, self.now

        def read(route, body):
            headers, raw = signed_read(self.store, method='POST', route=route, body=body,
                headers=client.headers(body, route), routed_identity=self.identity,
                outer_verified=True, read_state=lambda db, scope: (settings, pub.high_watermark(db, scope)),
                read_sync=pub.read_sync)
            self.assertIn('X-Coco-Response-Signature', headers)
            return json.loads(raw)

        bootstrap = read('/v1/bootstrap', b'{}')
        query = dict(mode='snapshot', base_watermark=0, cursor=None, limit=1)
        seen = []
        for _ in range(4):
            body = json.dumps(dict(schema_version=1, kind='sync_request', scope=bootstrap['scope'],
                                   data=query)).encode()
            page = read('/v1/sync', body)['data']
            seen.extend(c['entity']['id'] for c in page['changes'])
            if not page['has_more']:
                break
            query.update(cursor=page['cursor'], base_watermark=page['end_watermark'])
        self.assertFalse(page['has_more'])
        self.assertEqual(page['complete_watermark'], bootstrap['data']['high_watermark'])
        self.assertCountEqual(seen, ['edition-a', 'post-a', 'idea-a'])
        self.store.revoke_grant_verified(self.grant['id'], self.grant['revision'])
        with self.assertRaisesRegex(Denied, 'stale_epoch'):
            read('/v1/sync', body)

    def test_ideas_publication_round_trips(self):
        self.publish(self.ideas())
        page = self.sync()
        self.assertEqual([c["entity"] for c in page["data"]["changes"]], [self.idea()])

    def test_idempotent_replay_and_conflicting_key(self):
        first = self.publish(self.feed())
        replay = self.publish(self.feed())
        self.assertFalse(replay["applied"])
        self.assertEqual(replay["transaction_id"], first["transaction_id"])
        self.assertEqual(self.count("publication_changes"), 2)
        changed = self.feed()
        changed["posts"][0]["title"] = "Other"
        self.assert_denied("stale_revision", lambda: self.publish(changed))

    def test_any_port_failure_rolls_back_everything(self):
        sequence = self.store.db.execute("SELECT next_sequence FROM publication_meta").fetchone()[0]
        for setting in (False, "raise"):
            self.generation_ok = setting
            with self.assertRaises((Denied, RuntimeError)):
                self.publish(self.feed())
        self.generation_ok = True
        self.evidence_ok = False
        self.assert_denied("forbidden", lambda: self.publish(self.feed()))
        for table in ("publication_changes", "publication_receipts", "publication_outbox",
                      "publication_artifacts", "publication_revisions", "publication_claims"):
            self.assertEqual(self.count(table), 0, table)
        self.assertEqual(self.store.db.execute("SELECT next_sequence FROM publication_meta").fetchone()[0],
                         sequence)
        # Failed run does not consume the slot.
        self.evidence_ok = True
        self.assertTrue(self.publish(self.feed())["applied"])

    def test_grant_fences_at_publication(self):
        stale = dict(self.grant, revision="not-current")
        self.assert_denied("forbidden", lambda: self.publish(self.feed(posts=[self.post(refs=[self.ref(stale)])])))
        no_synth = self.store.grant_verified(source_id="source-b", adapter_id="adapter-a",
            provider_id="provider-a", root_binding_id=None, operations=["read"],
            allowed_sensitivity=["ordinary"])
        self.assert_denied("forbidden", lambda: self.publish(self.feed(posts=[self.post(refs=[self.ref(no_synth)])])))
        self.store.revoke_grant_verified(self.grant["id"], self.grant["revision"])
        self.assert_denied("forbidden", lambda: self.publish(self.feed()))

    def test_expired_grant_fences_publication(self):
        expiring = self.store.grant_verified(source_id="source-c", adapter_id="adapter-a",
            provider_id="provider-a", root_binding_id=None, operations=["synthesize"],
            allowed_sensitivity=["ordinary"], expires_ms=self.now + 1000)
        self.now += 1000
        self.assert_denied("forbidden", lambda: self.publish(self.feed(posts=[self.post(refs=[self.ref(expiring)])])))

    def test_rejects_invalid_or_unverifiable_artifacts(self):
        cases = []
        bad = self.feed(); bad["generation"]["inference_mode"] = "deterministic"; cases.append(bad)
        bad = self.feed(); bad["edition"]["generation_run_id"] = "other-run"; cases.append(bad)
        bad = self.feed(); bad["edition"]["post_ids"] = ["post-x"]; cases.append(bad)
        bad = self.feed(); bad["posts"][0]["preview_ids"] = ["preview-a"]; cases.append(bad)
        bad = self.feed(); bad["posts"][0]["title"] = "bad\u202etitle"; cases.append(bad)
        bad = self.feed(); bad["posts"][0]["relevance"] = True; cases.append(bad)
        bad = self.feed(); bad["unexpected"] = 1; cases.append(bad)
        bad = self.feed(); bad["posts"][0]["expires_at"] = stamp(self.now); cases.append(bad)
        bad = self.feed(posts=[self.post(), self.post(pid="post-b", key="semantic-a")]); cases.append(bad)
        bad = self.ideas(); bad["proposals"][0]["requirements"] = [dict(
            capability_id="c", revision="r", operation_id="o", connection_id="c", connection_revision="r",
            capability_grant_id="g", capability_grant_revision="r")]; cases.append(bad)
        bad = self.ideas(); bad["proposals"][0]["execution_offer"] = dict(
            mode="reviewed_template", template_id="t", template_revision="r"); cases.append(bad)
        for case in cases:
            with self.subTest(case=json.dumps(case)[:120]):
                self.assert_denied("invalid_request", lambda: self.publish(case))
        self.assertEqual(self.count("publication_changes"), 0)

    def test_offline_display_requires_ordinary_only_grants(self):
        personal = self.store.grant_verified(source_id="source-p", adapter_id="adapter-a",
            provider_id="provider-a", root_binding_id=None, operations=["synthesize"],
            allowed_sensitivity=["ordinary", "personal"])
        post = self.post(refs=[self.ref(personal)])
        self.assert_denied("invalid_request", lambda: self.publish(self.feed(posts=[post])))
        post["offline_display_allowed"] = False
        self.assertTrue(self.publish(self.feed(posts=[post]))["applied"])

    def test_semantic_claim_and_no_resurrection(self):
        self.publish(self.feed())
        dup = self.feed(key="slot-b:1", edition="edition-b", slot="slot-b",
                        posts=[self.post(pid="post-b", edition="edition-b")])
        self.assert_denied("stale_revision", lambda: self.publish(dup))
        superseding = self.feed(key="slot-a:2", edition="edition-a", rev="edition-r2",
                                posts=[self.post(pid="post-b", key="semantic-a")],
                                supersedes=[dict(entity_kind="feed_post", id="post-a")])
        self.assertTrue(self.publish(superseding)["applied"])
        again = self.feed(key="slot-a:3", edition="edition-a", rev="edition-r3",
                          posts=[self.post(pid="post-a", rev="post-r9", key="semantic-z")])
        self.assert_denied("stale_revision", lambda: self.publish(again))
        self.assertEqual(self.store.db.execute(
            "SELECT COUNT(*) FROM publication_revisions WHERE id='post-a'").fetchone()[0], 0)
        pages = self.drain()
        changes = [c for p in pages for c in p["data"]["changes"]]
        self.assertNotIn("post-a", [c["entity"]["id"] for c in changes if c["operation"] == "upsert"])
        self.assertIn(("feed_post", "post-a", "superseded"),
                      [(c["entity"]["entity_kind"], c["entity"]["id"], c["entity"]["reason"])
                       for c in changes if c["operation"] == "remove"])
        self.assert_page_invariants(pages)

    # --- revocation ---------------------------------------------------
    def test_revocation_tombstones_dependents_in_same_transaction(self):
        other = self.store.grant_verified(source_id="source-b", adapter_id="adapter-a",
            provider_id="provider-a", root_binding_id=None, operations=["synthesize"],
            allowed_sensitivity=["ordinary"])
        self.grant = self.current_grant(self.grant["id"])
        self.publish(self.feed(posts=[self.post(), self.post(pid="post-b", key="semantic-b",
                                                              refs=[self.ref(other)])]))
        self.publish(self.ideas())
        self.store.revoke_grant_verified(self.grant["id"], self.grant["revision"])
        fences = {(r["entity_kind"], r["id"], r["reason"]) for r in self.store.db.execute(
            "SELECT entity_kind,id,reason FROM publication_hide_fences")}
        self.assertEqual(fences, {("feed_post", "post-a", "revoked"), ("idea_proposal", "idea-a", "revoked")})
        self.assertEqual(self.count("publication_outbox"), 3)
        # The edition still has an authorized post and remains.
        snap = self.drain("snapshot")
        ids = [c["entity"]["id"] for p in snap for c in p["data"]["changes"]]
        self.assertEqual(sorted(ids), ["edition-a", "post-b"])
        self.assert_page_invariants(snap)
        # A pre-rotation transaction boundary (end of the feed transaction)
        # requires reset; a post-rotation delta is fine.
        feed_end = self.store.db.execute(
            "SELECT end_sequence FROM publication_receipts WHERE surface='feed'").fetchone()[0]
        self.assert_denied("reset_required", lambda: self.sync(base=feed_end))
        self.sync(base=snap[-1]["data"]["end_watermark"])

    def test_revocation_purges_unauthorized_historical_revision_only(self):
        other = self.store.grant_verified(source_id="source-b", adapter_id="adapter-a",
            provider_id="provider-a", root_binding_id=None, operations=["synthesize"],
            allowed_sensitivity=["ordinary"])
        self.grant = self.current_grant(self.grant["id"])
        self.publish(self.feed())
        self.publish(self.feed(key="slot-a:2", rev="edition-r2",
                               posts=[self.post(rev="post-r2", refs=[self.ref(other)])]))
        self.store.revoke_grant_verified(self.grant["id"], self.grant["revision"])
        revisions = [r[0] for r in self.store.db.execute(
            "SELECT revision FROM publication_revisions WHERE id='post-a'")]
        self.assertEqual(revisions, ["post-r2"])
        self.assertEqual(self.count("publication_hide_fences"), 0)
        snap = self.drain("snapshot")
        self.assertEqual(sorted((c["entity"]["id"], c["entity"]["revision"]) for p in snap
                                for c in p["data"]["changes"]),
                         [("edition-a", "edition-r2"), ("post-a", "post-r2")])

    def current_grant(self, gid):
        row = self.store.db.execute("SELECT * FROM source_grants WHERE id=?", (gid,)).fetchone()
        return self.store._grant_wire(row)

    def test_edition_without_authorized_posts_is_tombstoned(self):
        self.publish(self.feed())
        self.store.revoke_grant_verified(self.grant["id"], self.grant["revision"])
        kinds = {r[0] for r in self.store.db.execute("SELECT entity_kind FROM publication_hide_fences")}
        self.assertEqual(kinds, {"feed_post", "feed_edition"})
        self.assertEqual(self.count("publication_claims"), 0)

    def test_delivery_rechecks_entitlement_without_invalidator(self):
        self.publish(self.feed())
        self.wire_invalidator = False
        self.store.revoke_grant_verified(self.grant["id"], self.grant["revision"])
        page = self.sync()
        self.assertEqual([c["entity_kind"] for c in page["data"]["changes"]], ["feed_edition"])
        snap = self.drain("snapshot")
        self.assertEqual([c["entity_kind"] for p in snap for c in p["data"]["changes"]], ["feed_edition"])

    # --- sync reader --------------------------------------------------
    def test_pagination_is_transaction_aware_and_cursor_bound(self):
        self.publish(self.feed(posts=[self.post(), self.post(pid="post-b", key="semantic-b"),
                                      self.post(pid="post-c", key="semantic-c")]))
        self.publish(self.ideas())
        pages = self.drain(limit=1)
        self.assertEqual(len(pages), 5)
        self.assertEqual(pages[0]["data"]["complete_watermark"], 0)
        self.assertEqual(pages[3]["data"]["complete_watermark"], 4)
        self.assert_page_invariants(pages)
        first = pages[0]["data"]
        tampered = first["cursor"][:-2] + ("AA" if first["cursor"][-2:] != "AA" else "BB")
        self.assert_denied("reset_required", lambda: self.sync(base=first["end_watermark"], limit=1, cursor=tampered))
        self.assert_denied("reset_required", lambda: self.sync(base=first["end_watermark"], limit=2, cursor=first["cursor"]))
        self.assert_denied("reset_required", lambda: self.sync("snapshot", first["end_watermark"], 1, first["cursor"]))
        self.assert_denied("reset_required", lambda: self.sync(base=0, limit=1, cursor=first["cursor"]))
        self.now += 300001
        self.assert_denied("reset_required", lambda: self.sync(base=first["end_watermark"], limit=1, cursor=first["cursor"]))

    def test_pinned_watermark_excludes_later_commits(self):
        self.publish(self.feed(posts=[self.post(), self.post(pid="post-b", key="semantic-b")]))
        page = self.sync(limit=1)
        pinned = page["data"]["pinned_watermark"]
        self.publish(self.ideas())
        rest = self.sync(base=page["data"]["end_watermark"], limit=1, cursor=page["data"]["cursor"])
        while rest["data"]["has_more"]:
            rest = self.sync(base=rest["data"]["end_watermark"], limit=1, cursor=rest["data"]["cursor"])
        self.assertEqual(rest["data"]["pinned_watermark"], pinned)
        self.assertEqual(self.sync(base=pinned)["data"]["changes"][0]["entity_kind"], "idea_proposal")

    def test_cursor_invalid_after_epoch_change(self):
        self.publish(self.feed(posts=[self.post(), self.post(pid="post-b", key="semantic-b")]))
        page = self.sync(limit=1)["data"]
        self.store.grant_verified(source_id="source-z", adapter_id="adapter-a", provider_id="provider-a",
            root_binding_id=None, operations=["read"], allowed_sensitivity=["ordinary"])
        self.assert_denied("reset_required", lambda: self.sync(base=page["end_watermark"], limit=1, cursor=page["cursor"]))

    def test_snapshot_pins_and_hides_later_removals(self):
        self.publish(self.feed(posts=[self.post(), self.post(pid="post-b", key="semantic-b")]))
        first = self.sync("snapshot", limit=1)
        self.assertIsNotNone(first["data"]["snapshot_id"])
        self.publish(self.feed(key="slot-a:2", rev="edition-r2", posts=[self.post(pid="post-b", key="semantic-b",
                     rev="post-r2")], supersedes=[dict(entity_kind="feed_post", id="post-a")]))
        pages = [first]
        while pages[-1]["data"]["has_more"]:
            d = pages[-1]["data"]
            pages.append(self.sync("snapshot", d["end_watermark"], 1, d["cursor"]))
        delivered = [(c["entity"]["id"], c["entity"]["revision"]) for p in pages for c in p["data"]["changes"]]
        # post-a removed after pin stays hidden; post-b is delivered at its pinned revision.
        self.assertNotIn("post-a", [i for i, _ in delivered])
        self.assertIn(("post-b", "post-r1"), delivered)
        self.assertEqual({p["data"]["snapshot_id"] for p in pages}, {first["data"]["snapshot_id"]})
        self.assert_page_invariants(pages)

    def test_request_validation_and_scope_fences(self):
        self.publish(self.feed())
        for request in (dict(mode="delta", cursor=None, base_watermark=0, limit=True),
                        dict(mode="delta", cursor=None, base_watermark=0, limit=51),
                        dict(mode="delta", cursor=None, base_watermark=0, limit=1, extra=1),
                        dict(mode="live", cursor=None, base_watermark=0, limit=1),
                        dict(mode="snapshot", cursor=None, base_watermark=1, limit=1),
                        dict(mode="delta", cursor="", base_watermark=0, limit=1)):
            with self.subTest(request=request):
                with self.store.host_operation(self.scope()) as db:
                    self.assert_denied("invalid_request",
                                       lambda: pub.read_sync(db, self.store.current_scope(db), request))
        self.assert_denied("reset_required", lambda: self.sync(base=99))
        self.assert_denied("reset_required", lambda: self.sync(base=1))  # inside a transaction
        stale = dict(self.scope(), authorization_epoch=self.scope()["authorization_epoch"] - 1)
        self.assert_denied("stale_epoch", lambda: self.sync(scope=stale))
        self.assert_denied("forbidden", lambda: pub.read_sync(
            self.store.db, self.scope(), dict(mode="delta", cursor=None, base_watermark=0, limit=1)))

    def test_ports_cannot_commit_inside_publication(self):
        def committing(db, *_):
            db.commit()
            return True
        with self.assertRaises(Exception):
            with self.store.host_operation(self.scope()) as db:
                pub.publish(db, self.store.current_scope(db), self.feed(),
                            verify_generation=committing, verify_evidence=self.verify_evidence)
        self.assertEqual(self.count("publication_changes"), 0)

    def test_read_sync_through_authenticated_operation(self):
        self.publish(self.feed())
        body = json.dumps(dict(mode="delta", cursor=None, base_watermark=0, limit=50)).encode()
        proof = Proof(self.enrollment, self.identity.installation_id, self.identity.scope_id,
                      self.identity.profile_id, stamp(self.now), b64(secrets.token_bytes(32)), "")
        sig = b64(self.device.sign(proof.transcript("/v1/sync", body_hash(body))))
        values = (proof.enrollment_id, proof.installation_id, proof.scope_id, proof.profile_id,
                  proof.issued_at, proof.nonce, sig)
        headers = [(b"content-type", b"application/json")] + [
            (("x-coco-" + n).encode(), v.encode()) for n, v in zip(HEADERS, values)]
        admission = self.store.reserve_request(method="POST", route="/v1/sync", headers=headers,
            body=body, routed_identity=self.identity, outer_verified=True)
        with self.store.operation(admission, body, self.scope()) as db:
            page = pub.read_sync(db, self.store.current_scope(db), json.loads(body))
            response = json.dumps(page, separators=(",", ":"), ensure_ascii=False).encode()
            signed = self.store.signed_response(db, admission, 200, response)
        VALIDATOR.validate(page)
        self.assertEqual(len(page["data"]["changes"]), 2)
        self.assertIn("no-store", signed["Cache-Control"])

    def test_accepts_canonical_sync_request_envelope_and_reports_high_watermark(self):
        receipt = self.publish(self.feed())
        with self.store.host_operation(self.scope()) as db:
            scope = self.store.current_scope(db)
            self.assertEqual(pub.high_watermark(db, scope), receipt["transaction_end_sequence"])
            data = dict(mode="delta", cursor=None, base_watermark=0, limit=50)
            envelope = dict(schema_version=1, kind="sync_request", scope=dict(scope), data=data)
            page = pub.read_sync(db, scope, envelope)
            self.assertEqual(page, pub.read_sync(db, scope, data))
            foreign = dict(envelope, scope=dict(scope, profile_id="other-profile"))
            self.assert_denied("stale_epoch", lambda: pub.read_sync(db, scope, foreign))
            for bad in (dict(envelope, schema_version=2), dict(envelope, kind="sync_page"),
                        dict(envelope, extra=1)):
                self.assert_denied("invalid_request", lambda: pub.read_sync(db, scope, bad))
        VALIDATOR.validate(page)

    def test_read_requires_migrated_schema(self):
        other = Path(tempfile.mkdtemp(dir=self.tmp.name)).resolve()
        other.chmod(0o700)
        store = ScopeStore(other, self.identity, self.host, verify_binding=lambda *_: True,
                           verify_local=lambda *_: True, invalidate=pub.invalidate,
                           initialize=True, clock=lambda: self.now)
        self.addCleanup(store.close)
        with store.host_operation(store.worker_scope()) as db:
            self.assert_denied("unavailable", lambda: pub.read_sync(
                db, store.current_scope(db), dict(mode="delta", cursor=None, base_watermark=0, limit=1)))
            pub.migrate(db)
            self.assert_denied("unavailable", lambda: pub.migrate(db))


if __name__ == "__main__":
    unittest.main()
