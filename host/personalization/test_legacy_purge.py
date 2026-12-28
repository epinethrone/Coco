"""Legacy deterministic/restatement posts: never served, purged, fenced.

Disposable private DB only, fictional IDs. Legacy rows are seeded the
way history made them: published before the guard/evidence existed,
then the cited seed record (or local_rule strategy) lands in the store.
"""
import unittest

from pathlib import Path

from host.personalization import connector_cli
from host.personalization import generation as gen
from host.personalization import generation_pipeline as pipe
from host.personalization import publication as pub
from host.personalization.coco_worker import Denied, stamp
from host.personalization import test_generation, test_publication

SEED_TEXT = "# Pay Acme instalment 43 euro\nDeadline: Pay Acme instalment 43 euro 2027-01-05"


class LegacyPurgeTests(unittest.TestCase):
    def setUp(self):
        self.h = test_publication.PublicationTests("run")
        self.h.setUp()
        self.addCleanup(self.h.doCleanups)

    # --- fixtures -----------------------------------------------------
    def legacy_post(self, pid="post-legacy", edition="edition-a", key="semantic-legacy"):
        post = self.h.post(pid=pid, edition=edition, rev=pid + "-r1", key=key)
        post.update(category="calendar", title="Pay Acme instalment 43 euro due 2027-01-05",
                    body="Deadline: Pay Acme instalment 43 euro 2027-01-05.",
                    why="Pay Acme instalment is due 2027-01-05 in your records.")
        return post

    def seed_evidence(self):
        """The cited seed record arrives in the ledger (as in history)."""
        epoch = self.h.scope()["authorization_epoch"]
        with self.h.store.host_operation(self.h.scope()) as db:
            gen.migrate(db)
            grant = self.h.grant
            db.execute(
                "INSERT INTO evidence_records VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                ("record-a", "record-r1", grant["source_id"], "native-a", grant["id"],
                 grant["revision"], "adapter-a", "provider-a", "calendar", "personal",
                 SEED_TEXT, "0" * 64, None, None, None, None, None,
                 1, self.h.now, epoch, "current"))

    def served_ids(self, mode="snapshot", base=0):
        ids = []
        for page in self.h.drain(mode, base):
            ids += [(c["operation"], c["entity_kind"], c["entity"]["id"])
                    for c in page["data"]["changes"]]
        return ids

    def purge(self, dry_run=False):
        with self.h.store.host_operation(self.h.scope()) as db:
            return pub.purge_legacy_restatements(
                db, self.h.store.current_scope(db), dry_run=dry_run)

    # --- read-side ban --------------------------------------------------
    def test_legacy_restatement_in_store_is_never_served(self):
        legit = self.h.post(pid="post-legit", key="semantic-legit",
                            refs=[self.h.ref(record="record-b")])
        self.h.publish(self.h.feed(posts=[self.legacy_post(), legit]))
        self.seed_evidence()
        for mode in ("snapshot", "history", "delta"):
            ids = self.served_ids(mode)
            self.assertNotIn("post-legacy", [i for _op, _k, i in ids], mode)
            self.assertIn("post-legit", [i for _op, _k, i in ids], mode)
            self.assertIn("edition-a", [i for _op, _k, i in ids], mode)

    def test_edition_of_only_legacy_posts_is_never_served(self):
        self.h.publish(self.h.feed(posts=[self.legacy_post()]))
        self.seed_evidence()
        self.assertEqual(self.served_ids("snapshot"), [])

    def test_local_rule_strategy_is_never_served(self):
        self.h.publish(self.h.feed())
        with self.h.store.host_operation(self.h.scope()) as db:
            db.execute("""CREATE TABLE feed_post_strategy(
                entity_kind TEXT NOT NULL CHECK(entity_kind='feed_post'),
                id TEXT NOT NULL, revision TEXT NOT NULL,
                strategy TEXT NOT NULL CHECK(strategy IN ('publisher','local_rule','local_model')),
                PRIMARY KEY(entity_kind,id),
                FOREIGN KEY(entity_kind,id) REFERENCES publication_artifacts(entity_kind,id)
                    ON DELETE CASCADE)""")
            db.execute("INSERT INTO feed_post_strategy VALUES('feed_post','post-a','post-r1','local_rule')")
        self.assertEqual(self.served_ids("snapshot"), [])

    def test_publish_rejects_restatement_on_write(self):
        self.seed_evidence()
        with self.assertRaisesRegex(Denied, "^invalid_request$"):
            self.h.publish(self.h.feed(posts=[self.legacy_post()]))
        self.assertEqual(self.h.count("publication_artifacts"), 0)
        self.assertEqual(self.h.count("publication_changes"), 0)

    # --- purge + tombstone authority ------------------------------------
    def test_purge_tombstones_propagate_and_never_resurface(self):
        legit = self.h.post(pid="post-legit", edition="edition-b", key="semantic-legit",
                            refs=[self.h.ref(record="record-b")])
        self.h.publish(self.h.feed(posts=[self.legacy_post()]))
        self.h.publish(self.h.feed(key="slot-b:1", posts=[legit],
                                   edition="edition-b", slot="slot-b", rev="edition-b-r1"))
        self.seed_evidence()
        before = self.h.store.db.execute(
            "SELECT next_sequence FROM publication_meta").fetchone()[0] - 1

        dry = self.purge(dry_run=True)
        self.assertEqual(dry["posts"], ["post-legacy"])
        self.assertEqual(dry["editions"], ["edition-a"])
        self.assertFalse(dry["applied"])
        self.assertEqual(self.h.count("publication_hide_fences"), 0)

        result = self.purge()
        self.assertTrue(result["applied"])
        self.assertEqual(result["posts"], ["post-legacy"])
        self.assertEqual(result["editions"], ["edition-a"])

        # A device holding the posts gets authoritative removals by delta.
        delta = self.served_ids("delta", before)
        self.assertIn(("remove", "tombstone", "post-legacy"), delta)
        self.assertIn(("remove", "tombstone", "edition-a"), delta)
        # Snapshot/history never serve them again; the legit post stays.
        for mode in ("snapshot", "history"):
            ids = [i for _op, _k, i in self.served_ids(mode)]
            self.assertNotIn("post-legacy", ids, mode)
            self.assertNotIn("edition-a", ids, mode)
            self.assertIn("post-legit", ids, mode)
        # Delta from zero: the banned upsert is suppressed, only the
        # tombstone rides.
        from_zero = self.served_ids("delta", 0)
        self.assertNotIn(("upsert", "feed_post", "post-legacy"), from_zero)
        self.assertIn(("remove", "tombstone", "post-legacy"), from_zero)
        # Re-publishing the fenced id is refused.
        with self.assertRaisesRegex(Denied, "^stale_revision$"):
            self.h.publish(self.h.feed(key="slot-c:1", posts=[self.legacy_post(edition="edition-c")],
                                       edition="edition-c", slot="slot-c", rev="edition-c-r1"))
        # Idempotent: a second purge allocates no sequences.
        again = self.purge()
        self.assertFalse(again["applied"])
        self.assertEqual(again["posts"], [])

    def test_cli_purge_backs_up_store_first(self):
        self.h.publish(self.h.feed(posts=[self.legacy_post()]))
        self.seed_evidence()
        dry = connector_cli.purge_legacy(self.h.store, self.h.root, dry_run=True)
        self.assertEqual(dry["posts"], ["post-legacy"])
        self.assertNotIn("backup", dry)
        result = connector_cli.purge_legacy(self.h.store, self.h.root)
        self.assertTrue(result["applied"])
        backup = Path(result["backup"]) / "scope-v1.sqlite3"
        self.assertTrue(backup.is_file())
        self.assertEqual(backup.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.served_ids("snapshot"), [])

    def test_tombstoned_post_never_resurfaces(self):
        self.h.publish(self.h.feed())
        replacement = self.h.post(pid="post-b", edition="edition-b", rev="post-b-r1",
                                  key="semantic-b", refs=[self.h.ref(record="record-b")])
        self.h.publish(self.h.feed(
            key="slot-b:1", posts=[replacement], edition="edition-b", slot="slot-b",
            rev="edition-b-r1",
            supersedes=[dict(entity_kind="feed_post", id="post-a")]))
        from_zero = self.served_ids("delta", 0)
        self.assertNotIn(("upsert", "feed_post", "post-a"), from_zero)
        self.assertIn(("remove", "tombstone", "post-a"), from_zero)
        self.assertNotIn("post-a", [i for _op, _k, i in self.served_ids("snapshot")])
        with self.assertRaisesRegex(Denied, "^stale_revision$"):
            self.h.publish(self.h.feed(key="slot-c:1", edition="edition-c",
                                       slot="slot-c", rev="edition-c-r1"))


class EditionReplacementTests(unittest.TestCase):
    def setUp(self):
        self.g = test_generation.GenerationTests("run")
        self.g.setUp()
        self.addCleanup(self.g.doCleanups)

    def test_new_edition_supersedes_previous_edition_posts(self):
        g = self.g
        g.collect(("n1",))
        # A prior edition from an earlier slot, still live in the store.
        with g.store.host_operation(g.store.worker_scope()) as db:
            scope = g.store.current_scope(db)
            record = db.execute(
                "SELECT id,revision,source_id,grant_id,grant_revision "
                "FROM evidence_records").fetchone()
            ref = dict(record_id=record[0], revision=record[1], source_id=record[2],
                       grant_id=record[3], grant_revision=record[4])
            generation = dict(inference_mode="local", provider_id="fixture-provider",
                              model_id="fixture-model", generation_run_id="run-old")
            # Legacy restatement of the cited note, as pre-guard runs made.
            old_post = dict(id="post-old", revision="post-old-r1", edition_id="edition-old",
                            category="briefing", title="Bench order",
                            body="Two workbenches arrive Tuesday for the workshop.",
                            why="It was the previous edition.", semantic_key="semantic-old",
                            sources=[ref], preview_ids=[], created_at=stamp(g.now),
                            expires_at=None, relevance=0.5, urgency=0.5, usefulness=0.5,
                            offline_display_allowed=False)
            old_edition = dict(id="edition-old", revision="edition-old-r1", slot_key="slot-old",
                               kind="manual", timezone="Europe/Amsterdam",
                               created_at=stamp(g.now), source_watermark=0,
                               post_ids=["post-old"], **generation)
            # Seed history: the legacy post entered before the cited
            # record/guard existed, so publish with the record absent,
            # then restore it exactly.
            saved = db.execute("SELECT * FROM evidence_records").fetchall()
            db.execute("DELETE FROM evidence_records")
            legit_post = dict(old_post, id="post-legit-old", revision="post-legit-r1",
                              title="Garden centre opens Saturday workshops",
                              body=("A nearby garden centre now runs Saturday "
                                    "joinery workshops with loaner tools and "
                                    "evening classes for beginners."),
                              semantic_key="semantic-legit-old")
            old_edition["post_ids"] = ["post-old", "post-legit-old"]
            pub.publish(db, scope,
                        dict(surface="feed", idempotency_key="slot-old:1",
                             generation=generation, edition=old_edition,
                             posts=[old_post, legit_post], supersedes=[]),
                        verify_generation=lambda *_: True,
                        verify_evidence=lambda *_: True)
            for row in saved:
                db.execute("INSERT INTO evidence_records VALUES(%s)"
                           % ",".join("?" * len(row)), tuple(row))
            watermark = pub.high_watermark(db, scope)
            job = gen.enqueue(db, scope, "feed", "slot-new")
            plan = gen.lease(db, scope, job["id"])
            evidence, = plan.evidence
            item = dict(semanticSubject="Workshop booking", semanticUpdate="starts Friday",
                        category="briefing", title="Workshop booking opens a Friday slot",
                        bodyMarkdown=("The workshop booking starts Friday, and the "
                                      "neighbouring studio now offers overflow benches "
                                      "for weekend overflow classes nearby."),
                        why="The workshop blocks your Friday afternoon.",
                        previews=[],
                        sources=[dict(id=evidence["record_id"],
                                      revision=evidence["revision"])])
            composition = pipe.compose_feed(db, plan, dict(items=[item]), now=g.now,
                                            edition_kind="manual", timezone="UTC")
            self.assertIsNotNone(composition.publication)
            # The next published edition retires live legacy posts
            # authoritatively; legit posts from other slots stay in
            # the stream (additive across slots by design).
            self.assertEqual(composition.publication["supersedes"],
                             [dict(entity_kind="feed_post", id="post-old")])
            pub.publish(db, scope, composition.publication,
                        verify_generation=lambda *_: True,
                        verify_evidence=lambda *_: True)
            page = pub.read_sync(db, scope, dict(mode="delta", cursor=None,
                                                 base_watermark=watermark, limit=50))
            changes = [(c["operation"], c["entity_kind"], c["entity"]["id"])
                       for c in page["data"]["changes"]]
            self.assertIn(("remove", "tombstone", "post-old"), changes)
            snapshot = pub.read_sync(db, scope, dict(mode="snapshot", cursor=None,
                                                     base_watermark=0, limit=50))
            served = [c["entity"]["id"] for c in snapshot["data"]["changes"]]
            self.assertNotIn("post-old", served)
            self.assertIn("post-legit-old", served)



class InternalDigestPurgeTests(unittest.TestCase):
    """Internal digests: never served, refused on write, purgeable."""

    DIARY_TEXT = ("# Curator log 2026-11-24\nThree new communication "
                  "rules were enforced, the job search timeline moved, "
                  "and a repayment line was added after a declined "
                  "payment.")

    def setUp(self):
        self.h = test_publication.PublicationTests("run")
        self.h.setUp()
        self.addCleanup(self.h.doCleanups)

    def digest_post(self, pid="post-digest", edition="edition-a",
                    key="semantic-digest"):
        post = self.h.post(pid=pid, edition=edition, rev=pid + "-r1",
                           key=key)
        post.update(category="briefing",
                    title="Curator log: rules, job search, repayment",
                    body=("Professional communication protocols now "
                          "apply, meeting preferences are tracked, and "
                          "the application timeline shifted after the "
                          "internship phase."),
                    why="Your curator log recorded these changes.")
        return post

    def seed_diary(self):
        epoch = self.h.scope()["authorization_epoch"]
        with self.h.store.host_operation(self.h.scope()) as db:
            gen.migrate(db)
            grant = self.h.grant
            db.execute(
                "INSERT INTO evidence_records VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                ("record-a", "record-r1", grant["source_id"], "native-a",
                 grant["id"], grant["revision"], "adapter-a",
                 "provider-a", "vault", "personal", self.DIARY_TEXT,
                 "0" * 64, None, None, None, None, None,
                 1, self.h.now, epoch, "current"))

    def served_ids(self, mode="snapshot", base=0):
        ids = []
        for page in self.h.drain(mode, base):
            ids += [(c["operation"], c["entity_kind"], c["entity"]["id"])
                    for c in page["data"]["changes"]]
        return ids

    def test_digest_never_served_and_purged_with_tombstone(self):
        legit = self.h.post(pid="post-legit", edition="edition-b",
                            key="semantic-legit",
                            refs=[self.h.ref(record="record-b")])
        self.h.publish(self.h.feed(posts=[self.digest_post()]))
        self.h.publish(self.h.feed(key="slot-b:1", posts=[legit],
                                   edition="edition-b", slot="slot-b",
                                   rev="edition-b-r1"))
        self.seed_diary()
        for mode in ("snapshot", "history", "delta"):
            ids = [i for _op, _k, i in self.served_ids(mode)]
            self.assertNotIn("post-digest", ids, mode)
            self.assertIn("post-legit", ids, mode)
        with self.h.store.host_operation(self.h.scope()) as db:
            dry = pub.purge_legacy_restatements(
                db, self.h.store.current_scope(db), dry_run=True)
        self.assertEqual(dry["posts"], ["post-digest"])
        self.assertEqual(dry["editions"], ["edition-a"])
        self.assertFalse(dry["applied"])
        with self.h.store.host_operation(self.h.scope()) as db:
            result = pub.purge_legacy_restatements(
                db, self.h.store.current_scope(db))
        self.assertTrue(result["applied"])
        delta = self.served_ids("delta", 0)
        self.assertIn(("remove", "tombstone", "post-digest"), delta)
        self.assertNotIn(("upsert", "feed_post", "post-digest"), delta)

    def test_publish_rejects_digest_on_write(self):
        self.seed_diary()
        with self.assertRaisesRegex(Denied, "^invalid_request$"):
            self.h.publish(self.h.feed(posts=[self.digest_post()]))
        self.assertEqual(self.h.count("publication_artifacts"), 0)


class HeroBackfillMaintenanceTests(unittest.TestCase):
    """Old publisher posts gain hero / honest expiry backwards."""

    URL = "https://www.musicradar.com/music-tech/studio-plugin-update"
    IMAGE = "https://cdn.mos.cms.futurecdn.net/studio-hero-1920-80.jpg"
    URL2 = "https://www.swift.org/blog/whats-new/"
    # Published evidence so the post is not a restatement/digest.
    NEWS_TEXT = ("Studio plugin update\n\nA studio plugin gained a "
                 "new engine.\n\nSource: MusicRadar \u2014 " + URL +
                 "\nPublished: 2027-01-10T08:00:00.000Z")

    def setUp(self):
        self.h = test_publication.PublicationTests("run")
        self.h.setUp()
        self.addCleanup(self.h.doCleanups)

    def publisher_post(self, pid, edition, key, url, title):
        post = self.h.post(pid=pid, edition=edition, rev=pid + "-r1",
                           key=key)
        post.update(category="news", title=title,
                    body="A studio plugin gained a new engine.",
                    why="From MusicRadar, a source you follow.",
                    artwork="music",
                    blocks=[dict(kind="publisher_article",
                                 title="MusicRadar",
                                 subtitle="2027-01-10",
                                 destination=url)])
        return post

    def seed_news(self):
        epoch = self.h.scope()["authorization_epoch"]
        with self.h.store.host_operation(self.h.scope()) as db:
            gen.migrate(db)
            grant = self.h.grant
            db.execute(
                "INSERT INTO evidence_records VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                ("record-a", "record-r1", grant["source_id"], "native-a",
                 grant["id"], grant["revision"], "adapter-a",
                 "provider-a", "news", "ordinary", self.NEWS_TEXT,
                 "0" * 64, None, None, None, None, None,
                 1, self.h.now, epoch, "current"))

    def backfill(self, images, dry_run=False):
        with self.h.store.host_operation(self.h.scope()) as db:
            return pub.backfill_hero_images(
                db, self.h.store.current_scope(db), images,
                dry_run=dry_run)

    def live_payload(self, pid):
        import json as _json
        row = self.h.store.db.execute(
            """SELECT r.payload FROM publication_artifacts a
               JOIN publication_revisions r
                 ON r.entity_kind=a.entity_kind AND r.id=a.id
                AND r.revision=a.revision
               WHERE a.entity_kind='feed_post' AND a.id=?""",
            (pid,)).fetchone()
        return _json.loads(row[0]) if row else None

    def test_hero_and_ageing_applied_backwards_idempotently(self):
        hero_post = self.publisher_post(
            "post-hero", "edition-a", "semantic-hero", self.URL,
            "Studio plugin update")
        aged_post = self.publisher_post(
            "post-aged", "edition-b", "semantic-aged", self.URL2,
            "What is new in Swift")
        heroed_post = self.publisher_post(
            "post-heroed", "edition-c", "semantic-heroed", self.URL,
            "Studio plugin update, already illustrated")
        heroed_post["blocks"][0]["imageURL"] = self.IMAGE
        self.h.publish(self.h.feed(posts=[hero_post]))
        self.h.publish(self.h.feed(key="slot-b:1", posts=[aged_post],
                                   edition="edition-b", slot="slot-b",
                                   rev="edition-b-r1"))
        self.h.publish(self.h.feed(key="slot-c:1", posts=[heroed_post],
                                   edition="edition-c", slot="slot-c",
                                   rev="edition-c-r1"))
        self.seed_news()
        dry = self.backfill({self.URL: self.IMAGE, self.URL2: ""},
                            dry_run=True)
        self.assertEqual(dry["hero"], ["post-hero"])
        self.assertEqual(dry["aged"],
                         ["post-aged", "post-hero", "post-heroed"])
        self.assertEqual(dry["no_image"], ["post-aged"])
        self.assertFalse(dry["applied"])
        self.assertNotIn("imageURL",
                         self.live_payload("post-hero")["blocks"][0])

        result = self.backfill({self.URL: self.IMAGE, self.URL2: ""})
        self.assertTrue(result["applied"])
        hero = self.live_payload("post-hero")
        self.assertEqual(hero["blocks"][0]["imageURL"], self.IMAGE)
        self.assertEqual(hero["id"], "post-hero")
        self.assertEqual(hero["edition_id"], "edition-a")
        self.assertEqual(hero["created_at"], hero_post["created_at"])
        self.assertIsNotNone(hero["expires_at"])
        heroed = self.live_payload("post-heroed")
        self.assertEqual(heroed["blocks"][0]["imageURL"], self.IMAGE)
        self.assertIsNotNone(heroed["expires_at"])
        aged = self.live_payload("post-aged")
        self.assertNotIn("imageURL", aged["blocks"][0])
        self.assertIsNotNone(aged["expires_at"])
        # Delta sync carries the revised posts to devices holding them.
        ids = []
        for page in self.h.drain("delta", 0):
            ids += [(c["operation"], c["entity"]["id"])
                    for c in page["data"]["changes"]
                    if c["entity_kind"] == "feed_post"]
        self.assertIn(("upsert", "post-hero"), ids)
        # Idempotent: nothing left to change.
        again = self.backfill({self.URL: self.IMAGE, self.URL2: ""})
        self.assertFalse(again["applied"])
        self.assertEqual(again["hero"], [])
        self.assertEqual(again["no_image"], [])

if __name__ == "__main__":
    unittest.main()
