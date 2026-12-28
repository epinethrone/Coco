"""Host feedback ledger: learning loop, isolation, deletion, idempotency.

Disposable private ScopeStores and synthetic posts only. No live data,
network, model or settings are touched.
"""
import json
import tempfile
import unittest
from pathlib import Path

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

from host.personalization import feedback as fb
from host.personalization import generation_pipeline as pipe
from host.personalization import publication as pub
from host.personalization.coco_worker import ScopeIdentity, ScopeStore, Denied, stamp
from personalization import feed_algorithm
from personalization.specificity import Signal

NOW = 1800000000000


class FeedbackTests(unittest.TestCase):
    def make_store(self, profile="fixture-profile"):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name).resolve() / "scope"
        root.mkdir(mode=0o700)
        identity = ScopeIdentity("fixture-install", "fixture-principal",
                                 profile, "fixture-scope-" + profile)
        store = ScopeStore(root, identity, Ed25519PrivateKey.generate(),
                           verify_binding=lambda *_: True,
                           verify_local=lambda *_: True,
                           invalidate=lambda *_: None,
                           initialize=True, clock=lambda: NOW)
        self.addCleanup(store.close)
        with store.host_operation(store.worker_scope()) as db:
            pub.migrate(db)
        return store

    def setUp(self):
        self.store = self.make_store()
        self.scope = self.store.worker_scope()
        self.add_post("fp.garden", "Community garden grant opens Monday",
                      "opportunity", "src-garden", "rec-garden")
        self.add_post("fp.violin", "Violin workshop places announced",
                      "news", "src-music", "rec-music")
        self.add_post("fp.chess", "Chess club ladder results published",
                      "news", "src-chess", "rec-chess")

    def add_post(self, post_id, title, category, source_id, record_id, store=None):
        store = store or self.store
        scope = store.worker_scope()
        entity = dict(id=post_id, revision="rev-" + post_id, edition_id="ed.1",
                      category=category, title=title, body="Synthetic body.",
                      why="Synthetic.", semantic_key="fs." + post_id,
                      sources=[dict(source_id=source_id, record_id=record_id)],
                      preview_ids=[], created_at=stamp(NOW), expires_at=None,
                      relevance=0.5, urgency=0.5, usefulness=0.5,
                      offline_display_allowed=False)
        with store.host_operation(scope) as db:
            meta = pub._meta(db)
            start, _end = pub._allocate(db, meta, 1)
            db.execute("INSERT INTO publication_changes VALUES(?,?,?,?,'upsert',"
                       "'feed_post',?,?,NULL,NULL,?)",
                       (start, "tx-" + post_id, start, start, post_id,
                        entity["revision"], scope["authorization_epoch"]))
            db.execute("INSERT INTO publication_revisions VALUES('feed_post',?,?,?,?)",
                       (post_id, entity["revision"], json.dumps(entity), start))
            db.execute("INSERT INTO publication_artifacts VALUES('feed_post',?,?,'feed',?)",
                       (post_id, entity["revision"], start))

    def envelope(self, event, post_id, action, previous=None, store=None, **extra):
        store = store or self.store
        with store.host_operation(store.worker_scope()) as db:
            scope = store.current_scope(db)
        data = dict(event_id=event, artifact_kind="feed_post", artifact_id=post_id,
                    revision="rev-" + post_id, occurred_at=stamp(NOW),
                    action=action, previous_feedback_revision=previous)
        data.update(extra)
        return dict(schema_version=1, kind="feedback", scope=scope, data=data)

    def apply(self, envelope, store=None):
        store = store or self.store
        with store.host_operation(store.worker_scope()) as db:
            return fb.apply_feedback(db, store.current_scope(db), envelope)

    def profile(self, store=None):
        store = store or self.store
        with store.host_operation(store.worker_scope()) as db:
            return fb.taste_profile(db, store.current_scope(db), now_ms=NOW)

    def candidate(self, title, category="news"):
        return feed_algorithm.Candidate(
            subject=title, update="A new development.", category=category,
            topics=(title, category), source_ids=("src",), actionability=0.6,
            urgency=0.6, informative=0.7, source_quality=0.7)

    def test_like_boosts_next_composition(self):
        garden = self.candidate("Community garden grant opens Monday", "opportunity")
        before, _ = feed_algorithm.score(garden, self.profile())
        ack = self.apply(self.envelope("ev-like", "fp.garden", "like"))
        self.assertTrue(ack["data"]["applied"])
        after_like, _ = feed_algorithm.score(garden, self.profile())
        self.assertGreater(after_like, before)
        # Opening the composer (discuss) is a weak signal, so a
        # discuss-only profile is strictly weaker than a like-only profile.
        weak = feed_algorithm.TasteProfile()
        weak.weak_engage(["Community garden grant opens Monday"])
        liked = feed_algorithm.TasteProfile()
        liked.like(["Community garden grant opens Monday"])
        self.assertLess(weak.match(["Community garden grant opens Monday"]),
                        liked.match(["Community garden grant opens Monday"]))
        # Composition ordering itself flips toward the liked topic.
        items = [dict(semanticSubject="Violin workshop places announced",
                      semanticUpdate="places", category="news",
                      title="Violin workshop places announced",
                      sources=[dict(id="s1")], action=None),
                 dict(semanticSubject="Community garden grant opens Monday",
                      semanticUpdate="opens", category="opportunity",
                      title="Community garden grant opens Monday",
                      sources=[dict(id="s2")], action=None)]
        ordered = pipe._rank_items(items, self.profile())
        self.assertEqual(ordered[0]["semanticSubject"],
                         "Community garden grant opens Monday")

    def test_delete_suppresses_and_restore_removes_influence(self):
        chess = self.candidate("Chess club ladder results published")
        before, _ = feed_algorithm.score(chess, self.profile())
        ack = self.apply(self.envelope("ev-dismiss", "fp.chess", "dismiss"))
        after, _ = feed_algorithm.score(chess, self.profile())
        self.assertLess(after, before)
        self.apply(self.envelope("ev-restore", "fp.chess", "restore",
                                 previous=ack["data"]["feedback_revision"]))
        restored, _ = feed_algorithm.score(chess, self.profile())
        self.assertAlmostEqual(restored, before)

    def test_idempotent_replay_and_cas_and_unknown_field(self):
        env = self.envelope("ev-1", "fp.garden", "like")
        first = self.apply(env)
        replay = self.apply(env)
        self.assertTrue(first["data"]["applied"])
        self.assertFalse(replay["data"]["applied"])
        self.assertEqual(replay["data"]["feedback_revision"],
                         first["data"]["feedback_revision"])
        with self.assertRaises(Denied):  # same event, different payload
            self.apply(self.envelope("ev-1", "fp.garden", "dislike"))
        with self.assertRaises(Denied):  # CAS: stale previous revision
            self.apply(self.envelope("ev-2", "fp.garden", "discuss", previous=None))
        with self.assertRaises(Denied):  # unknown field fails closed
            self.apply(self.envelope("ev-3", "fp.violin", "like", surprise=True))
        with self.assertRaises(Denied):  # stale artifact revision
            bad = self.envelope("ev-4", "fp.violin", "like")
            bad["data"]["revision"] = "rev-old"
            self.apply(bad)

    def test_profile_isolation(self):
        other = self.make_store("other-profile")
        self.add_post("fp.garden", "Community garden grant opens Monday",
                      "opportunity", "src-garden", "rec-garden", store=other)
        self.apply(self.envelope("ev-like", "fp.garden", "like"))
        garden = self.candidate("Community garden grant opens Monday", "opportunity")
        mine, _ = feed_algorithm.score(garden, self.profile())
        theirs, _ = feed_algorithm.score(garden, self.profile(store=other))
        neutral, _ = feed_algorithm.score(garden, feed_algorithm.TasteProfile())
        self.assertGreater(mine, neutral)
        self.assertAlmostEqual(theirs, neutral)
        # A scope from one store is refused by the other.
        with other.host_operation(other.worker_scope()) as db:
            with self.assertRaises(Denied):
                fb.apply_feedback(db, other.current_scope(db),
                                  self.envelope("ev-x", "fp.garden", "like"))

    def test_source_deletion_removes_influence(self):
        garden = self.candidate("Community garden grant opens Monday", "opportunity")
        neutral, _ = feed_algorithm.score(garden, feed_algorithm.TasteProfile())
        self.apply(self.envelope("ev-like", "fp.garden", "like"))
        boosted, _ = feed_algorithm.score(garden, self.profile())
        self.assertGreater(boosted, neutral)
        with self.store.host_operation(self.store.worker_scope()) as db:
            pub.retract_records(db, self.store.current_scope(db),
                                {("src-garden", "rec-garden")})
            rows = db.execute("SELECT count(*) FROM feedback_state").fetchone()[0]
        self.assertEqual(rows, 0)
        after, _ = feed_algorithm.score(garden, self.profile())
        self.assertAlmostEqual(after, neutral)

    def test_explicit_feedback_deletion(self):
        self.apply(self.envelope("ev-like", "fp.violin", "like"))
        with self.store.host_operation(self.store.worker_scope()) as db:
            fb.delete_feedback(db, self.store.current_scope(db),
                               "feed_post", "fp.violin")
        self.assertEqual(self.profile().nodes, [])

    # -- Phase 10: feedback associations and meanings ---------------------
    def test_associations_recorded_and_read(self):
        # The meaningful associations are stored, not the
        # headline alone.
        item = dict(semanticSubject="Harborlight 2.4 released",
                    semanticUpdate="new version", publisher="harborlight",
                    action=dict(kind="plan"), _strategy="publisher",
                    _matched=[Signal("ensemble audition", "project",
                                     detail=dict(name="ensemble audition")),
                              Signal("allotment costs", "need")])
        with self.store.host_operation(self.store.worker_scope()) as db:
            fb.record_associations(db, "feed_post", "fp.test", item)
            a = fb.associations(db, "feed_post", "fp.test")
        self.assertEqual(a["subject"], "Harborlight 2.4 released")
        self.assertEqual(a["need"], "allotment costs")
        self.assertEqual(a["strategy"], "publisher")
        self.assertEqual(a["action_type"], "plan")
        self.assertIn("ensemble audition", a["entities"])

    def test_feedback_meaning_discuss_is_weak(self):
        # Opening the composer is a weak signal, weaker than a
        # like or love.
        self.assertEqual(fb.feedback_meaning("discuss")[1], 0.35)
        self.assertEqual(fb.feedback_meaning("like")[1], 1.0)
        self.assertEqual(fb.feedback_meaning("love")[1], 2.0)
        self.assertEqual(fb.feedback_meaning("dislike")[1], -1.0)

    def test_taste_profile_learns_need_and_entities(self):
        # Liking a post also teaches the underlying need and
        # entities, not just the headline.
        item = dict(semanticSubject="Community garden grant opens Monday",
                    semanticUpdate="opens", publisher="", action=None,
                    _strategy="publisher",
                    _matched=[Signal("allotment costs", "need"),
                              Signal("Utrecht", "place",
                                     detail=dict(name="Utrecht"))])
        with self.store.host_operation(self.store.worker_scope()) as db:
            fb.record_associations(db, "feed_post", "fp.garden", item)
        self.apply(self.envelope("ev-like", "fp.garden", "like"))
        labels = {n.label for n in self.profile().nodes}
        self.assertIn("allotment costs", labels)
        self.assertIn("Utrecht", labels)


if __name__ == "__main__":
    unittest.main()
