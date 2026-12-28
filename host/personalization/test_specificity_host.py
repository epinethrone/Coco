"""Host specificity wiring: article why/caps, why cap, channel selection.

Synthetic owners only; no network. Registry entries are data — these
tests prove a channel is selected only by signal match or explicit
subscription, and that a generic article is flagged, honestly explained
and capped rather than dressed up as personal.
"""
import json
import sqlite3
import unittest
from pathlib import Path

from host.personalization import generation as gen
from host.personalization import generation_pipeline as pipe
from host.personalization import publisher_feeds as pf
from host.personalization.coco_worker import stamp
from personalization import specificity

NOW = 1800000000000
HOUR = 3600000


def plan_with(article_title, article_body, local_text):
    date = stamp(NOW - 5 * HOUR)
    url = "https://developer.apple.com/news/?id=abc123"
    records = [
        dict(web=False, category="vault", record_id="local1",
             revision="v1", source_time=None, text=local_text),
        dict(web=True, category="news", record_id="web1", revision="v1",
             source_id="web.web1", source_time=date,
             text=article_title + "\n\n" + article_body
             + "\n\nSource: Apple Developer — " + url
             + "\nPublished: " + date),
    ]

    class Plan:
        evidence = records
    return Plan()


class ArticleSpecificityTests(unittest.TestCase):
    def test_release_benchmark_rejects_false_personalization_and_obsolete_news(self):
        title = "Harborlight editor gains offline sync"
        body = "The Harborlight editor now syncs projects offline. Migration notes describe the changes."
        scenario = (
            ("actionable", "# Harborlight\nBen tracks Harborlight releases for the co-op.", NOW, "personal"),
            ("other_owner", "# Harbor Clinic\nAna lives in Lisbon and works night shifts.", NOW, "generic"),
            ("obsolete", "# Harborlight\nBen tracks Harborlight releases for the co-op.",
             NOW + 60 * 24 * HOUR, "absent"),
        )
        for case, context, now, expected in scenario:
            with self.subTest(case=case):
                posts = list(pf.article_items(plan_with(title, body, context), now))
                result = "absent" if not posts else "generic" if posts[0]["_generic_publisher"] else "personal"
                self.assertEqual(result, expected)
                if posts:
                    # A personal explanation cites the
                    # personal record it depends on alongside the
                    # publisher record, so withdrawal retracts it; a
                    # generic item cites only the publisher.
                    expected_sources = [dict(id="web1", revision="v1")]
                    if result == "personal":
                        expected_sources.append(
                            dict(id="local1", revision="v1"))
                    self.assertEqual(posts[0]["sources"], expected_sources)
                    # A matched entity keeps "review"; a generic
                    # item is "discuss", never a blanket "review".
                    self.assertEqual(
                        posts[0]["action"]["kind"],
                        "review" if result == "personal" else "discuss")

    def test_article_why_names_matched_entity_and_freshness(self):
        plan = plan_with(
            "Harborlight editor gains offline sync",
            "The Harborlight editor now syncs projects offline. "
            "Migration notes list the changes projects must make.",
            "# Harborlight\nBen lives in Toronto and tracks "
            "Harborlight releases for the co-op.")
        items = list(pf.article_items(plan, NOW))
        self.assertEqual(len(items), 1)
        item = items[0]
        self.assertFalse(item["_generic_publisher"])
        self.assertIn("Harborlight", item["why"])
        self.assertIn("5 hours ago", item["why"])
        self.assertNotIn("source selected for", item["why"])
        self.assertLessEqual(len(item["why"]), specificity.WHY_MAX)

    def test_generic_article_flagged_and_honestly_explained(self):
        plan = plan_with(
            "New beta tightens compiler checks",
            "The new beta tightens concurrency checking for shared "
            "state. Migration notes list the source changes.",
            "# Bench order\nTwo workbenches arrive Tuesday.")
        items = list(pf.article_items(plan, NOW))
        self.assertEqual(len(items), 1)
        item = items[0]
        self.assertTrue(item["_generic_publisher"])
        self.assertIn("no closer match", item["why"])
        self.assertLessEqual(len(item["why"]), specificity.WHY_MAX)

    def test_interest_article_specific_without_seed_join(self):
        # The article itself names a tracked topic, even without a
        # place/entity/deadline join. The channel alone is not evidence.
        plan = plan_with(
            "New beta tightens compiler checks",
            "The iOS development beta tightens concurrency checking for shared "
            "state. Migration notes list the source changes.",
            "Ana tracks Swift development. She is interested in "
            "iOS development and Swift development tooling.")
        items = list(pf.article_items(plan, NOW))
        self.assertEqual(len(items), 1)
        item = items[0]
        self.assertFalse(item["_generic_publisher"], item)
        self.assertGreater(item["_interest_match"], 0)
        self.assertIn(item["_interest_label"].casefold(),
                      item["why"].casefold())
        # Personal dependency cited alongside the publisher record.
        self.assertIn(dict(id="local1", revision="v1"), item["sources"])

    def test_channel_selection_is_signal_driven(self):
        signals = specificity.extract_signals(
            [dict(record_id="r1", revision="v1", category="vault",
                  web=False,
                  text="Ana tracks home automation and Zigbee sensors.")],
            now_ms=NOW)
        selected = pf.select_channels(signals)
        self.assertIn("Home automation", selected)
        self.assertNotIn("Music production", selected)
        # No signals and no subscription: nothing is a default.
        self.assertEqual(pf.select_channels([]), [])
        self.assertEqual(
            pf.select_channels([], subscribed=("Music production",)),
            ["Music production"])


class RankingCapTests(unittest.TestCase):
    def item(self, title, publisher="", generic=False):
        return dict(semanticSubject=title, semanticUpdate="update",
                    category="news" if publisher else "vault",
                    title=title, bodyMarkdown="A substantive update here.",
                    why="A specific reason.", publisher=publisher,
                    sources=[dict(id=title[:8])], previews=[],
                    _generic_publisher=generic)

    def test_generic_cap_stays_cut_kind_cap_reappended(self):
        items = [
            self.item("Generic article one here", "Pub A", generic=True),
            self.item("Generic article two here", "Pub B", generic=True),
            self.item("Generic article three here", "Pub C", generic=True),
            self.item("Local note about the workshop"),
        ]
        ranked = pipe._rank_items(items)
        titles = [i["title"] for i in ranked]
        generic = [t for t in titles if t.startswith("Generic")]
        self.assertLessEqual(len(generic), 1)
        self.assertIn("Local note about the workshop", titles)


class WhyCapTests(unittest.TestCase):
    def test_why_cap_host_and_schema_and_token_cap_preserved(self):
        self.assertEqual(pipe.FEED_LIMITS["why"], 280)
        root = Path(__file__).resolve().parents[2]
        schema = json.loads(
            (root / "contracts/personalization/v1/schema.json").read_text())
        why = schema["$defs"]["feed_post"]["properties"]["why"]
        self.assertEqual(why["maxLength"], 280)
        plan = gen.RunPlan(
            "job", "run", "token", "feed", "slot", "key", 1,
            dict(provider_id="p", model_id="m"), evidence=(
                dict(record_id="r1", revision="v1", category="notes",
                     web=False, text="# Bench order\nTuesday.",
                     source_time=None),))
        request = json.loads(pipe.build_request(plan))
        self.assertEqual(request["max_output_tokens"], 1800)


class HeroBackfillTests(unittest.TestCase):
    """Same post ID gains its hero; repeats otherwise stay suppressed."""

    URL = "https://www.musicradar.com/news/studio-plugin-update"
    IMAGE = "https://cdn.mos.cms.futurecdn.net/studio-hero-1200-80.jpg"

    def db_with_post(self, blocks):
        db = sqlite3.connect(":memory:")
        db.execute("CREATE TABLE publication_claims"
                   "(claim_key TEXT, entity_kind TEXT, id TEXT)")
        db.execute("CREATE TABLE publication_artifacts"
                   "(entity_kind TEXT, id TEXT, revision TEXT)")
        db.execute("CREATE TABLE publication_revisions"
                   "(entity_kind TEXT, id TEXT, revision TEXT,"
                   " payload TEXT)")
        key = "fs." + pipe._semantic("Studio plugin update",
                                     "Summary text.", "")
        payload = dict(id="fp.1", semantic_key=key, blocks=blocks)
        db.execute("INSERT INTO publication_claims VALUES(?,?,?)",
                   ("feed:semantic:" + key, "feed_post", "fp.1"))
        db.execute("INSERT INTO publication_artifacts VALUES(?,?,?)",
                   ("feed_post", "fp.1", "rev1"))
        db.execute("INSERT INTO publication_revisions VALUES(?,?,?,?)",
                   ("feed_post", "fp.1", "rev1", json.dumps(payload)))
        return db

    def item(self, image=True):
        block = dict(kind="publisher_article", title="MusicRadar",
                     destination=self.URL)
        if image:
            block["imageURL"] = self.IMAGE
        return dict(semanticSubject="Studio plugin update",
                    semanticUpdate="Summary text.",
                    title="Studio plugin update",
                    bodyMarkdown="Summary text.", blocks=[block])

    def test_backfill_matches_post_without_hero(self):
        db = self.db_with_post([dict(
            kind="publisher_article", title="MusicRadar",
            destination=self.URL)])
        found = pipe._hero_backfill(db, self.item())
        self.assertIsNotNone(found)
        self.assertEqual(found[0], "fp.1")

    def test_no_backfill_when_hero_present_or_destination_differs(self):
        db = self.db_with_post([dict(
            kind="publisher_article", title="MusicRadar",
            destination=self.URL, imageURL=self.IMAGE)])
        self.assertIsNone(pipe._hero_backfill(db, self.item()))
        db = self.db_with_post([dict(
            kind="publisher_article", title="MusicRadar",
            destination="https://www.musicradar.com/news/other")])
        self.assertIsNone(pipe._hero_backfill(db, self.item()))
        # No image on the re-fetched article: ordinary repeat.
        db = self.db_with_post([dict(
            kind="publisher_article", title="MusicRadar",
            destination=self.URL)])
        self.assertIsNone(pipe._hero_backfill(db, self.item(image=False)))




class SeedJoinTests(unittest.TestCase):
    def test_deadline_seed_joins_entity_article_only_in_disclosure(self):
        # The seed is a calendar-style deadline naming an organisation;
        # the body states only the external development. The disclosure
        # explains the match and the seed remains a cited dependency.
        posts = list(pf.article_items(plan_with(
            "Acme lowers late fees for instalment customers",
            "Acme announced lower late fees and a hardship pause "
            "option for instalment customers this week.",
            "# Pay Acme instalment\n"
            "Acme instalment is due 2027-01-20."), NOW))
        self.assertEqual(len(posts), 1)
        post = posts[0]
        self.assertFalse(post["_generic_publisher"])
        self.assertIn("Acme instalment", post["why"])
        self.assertNotIn("connects to Acme instalment", post["bodyMarkdown"])
        self.assertIn("hardship pause", post["bodyMarkdown"])
        self.assertNotIn("Pay Acme", post["title"])
        self.assertEqual({src["id"] for src in post["sources"]},
                         {"web1", "local1"})


if __name__ == "__main__":
    unittest.main()
