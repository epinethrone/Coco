"""Composition interest basis + pool freshness (2026-12-20 failure).

Four scheduled runs: interest discovery fired, but composition
candidates were five generic articles (interest/place/entity match
0 at composition), the generic cap ranked one, four died
ranked_out_or_editorial, one died schema_invalid, and a 37-day-old
generic post published as filler. Root causes pinned here:
composition re-extracted interests from the narrow leased slice
instead of the discovery-stage basis; the lease external share was
exactly five; the wire schema destination/image patterns still
allowed only the original four publisher channels after the
registry grew to fourteen; generic+stale had no ban; and a retry
receipt replaced attempt-1 funnel counts with zeros.

Synthetic profiles only; no network, live data or real model.
"""
import json
import unittest
from pathlib import Path

from host.personalization import funnel as funnel_mod
from host.personalization import generation as gen
from host.personalization import generation_pipeline as pipe
from host.personalization import generation_runtime as rt
from host.personalization import publisher_feeds as pf
from host.personalization import test_publisher_feeds as pf_tests
from personalization import feed_algorithm, feed_discovery, interest_profile
from personalization.feed_algorithm import TasteProfile

NOW = pf_tests.NOW
HOUR = pf_tests.HOUR
DAY = 24 * HOUR

EMPTY_MODEL = r'''
import json, sys
req = json.loads(sys.stdin.buffer.read().decode("utf-8"))
print(json.dumps({"items": []} if req["recipe"] == "feed"
                 else {"proposals": []}))
'''


class FunnelMergeTests(unittest.TestCase):
    def test_retry_preserves_attempt_one_discovery(self):
        first = funnel_mod.Funnel()
        first.record_discovery("web", {
            "mode": "discovery", "queries": 12, "seed_queries": 2,
            "candidates": 9, "rejected": {"missing_date": 4},
            "trusted_dating": {"attempted": 10, "dated": 8,
                               "undated": 2}})
        first.record_discovery("publisher", {
            "mode": "discovery", "queries": 9, "candidates": 7,
            "rejected": {"generic_cap": 5}})
        first.record_model_attempt(items=2)
        retry = funnel_mod.Funnel()
        retry.record_model_attempt(items=0, repair=True)
        retry.accepted = retry.published = 0
        merged = funnel_mod.merge_snapshots(
            first.snapshot("empty", "no_output"),
            retry.snapshot("empty", "no_output"))
        self.assertEqual(merged["queries"]["issued"], 21)
        self.assertEqual(merged["discovery"]["candidates"], 16)
        self.assertEqual(
            merged["discovery"]["rejected_by_reason"],
            {"generic_cap": 5, "missing_date": 4})
        self.assertEqual(merged["dating"]["dated"], 8)
        self.assertEqual(merged["model"]["attempts"], 2)
        self.assertEqual(merged["attempts_merged"], 2)
        self.assertEqual(
            merged["empty_reason"]["counts"]["queries_issued"], 21)


class PoolFreshnessTests(unittest.TestCase):
    def candidate(self, **over):
        base = dict(
            headline="Minister gives speech about national plans",
            summary="The minister spoke about national plans and "
                    "future policy in a long address on Monday.",
            url="https://example.org/minister-speech",
            publisher="Example News", published_ms=NOW - 37 * DAY,
            category="programme", topics=("national plans",))
        base.update(over)
        return feed_discovery.DiscoveryCandidate(**base)

    def discover(self, rows, interests=()):
        return feed_discovery.discovery_candidates(
            TasteProfile(), "", lambda q, limit: rows, now_ms=NOW,
            config=feed_discovery.DiscoveryConfig(
                max_queries=4, max_candidates=12, max_per_query=8),
            signals=[type("S", (), {"label": "synthesizer",
                                    "kind": "interest",
                                    "effective": 0.8,
                                    "evidence": ("r1", "v1"),
                                    "detail": {}})()],
            interests=interests)

    def test_generic_stale_never_picked_interest_old_kept(self):
        interest = interest_profile.Interest(
            "synthesizer", 0.9, ("interest",), (("r1", "v1"),))
        old_interest = self.candidate(
            headline="Synthesizer guide for beginners and builders",
            summary="A synthesizer guide covering oscillators, "
                    "filters and first patches for new builders.",
            url="https://example.org/synth-guide",
            published_ms=NOW - 37 * DAY)
        mode, picked, rejected = self.discover(
            [self.candidate(), old_interest], interests=[interest])
        self.assertEqual(mode, "discovery")
        self.assertEqual([c.headline for c in picked],
                         [old_interest.headline])
        self.assertIn("generic_stale", [r for _c, r in rejected])

    def test_second_flavour_per_interest_plans(self):
        interests = [interest_profile.Interest(
            "modular synthesizer", 0.9, ("interest",)),
            interest_profile.Interest(
                "swiftui", 0.8, ("interest",))]
        queries = feed_discovery.plan_interest_queries(
            interests, "Utrecht", limit=12)
        synth = [q for q in queries if "modular synthesizer" in q]
        # primary flavour + second flavour + local EN + local NL
        self.assertGreaterEqual(len(synth), 4)
        self.assertEqual(len(queries), len(set(queries)))

    def test_near_duplicate_only_same_story(self):
        past = ["Synthesizer festival announces spring line-up "
                "The synthesizer festival announced its spring "
                "line-up with modular performances and workshops."]
        same = feed_algorithm.Candidate(
            subject="Synthesizer festival announces spring line-up",
            update="The synthesizer festival announced its spring "
                   "line-up with modular performances and workshops.",
            category="news", topics=("synthesizer",),
            source_ids=("s1",), external=True, publisher="CDM")
        different = feed_algorithm.Candidate(
            subject="Synthesizer makers ship compact desktop module",
            update="A compact desktop synthesizer module ships with "
                   "new filter circuits and MIDI control for "
                   "festival performers this spring.",
            category="news", topics=("synthesizer",),
            source_ids=("s2",), external=True, publisher="CDM",
            interest_match=0.9)
        picked, rejected = feed_algorithm.rerank(
            [same, different], TasteProfile(), edition_size=4,
            past_posts=past)
        self.assertEqual([c.subject for c in picked],
                         [different.subject])
        self.assertEqual([r for _c, r in rejected], ["near_duplicate"])


class SchemaRegistryTests(unittest.TestCase):
    def block_validator(self):
        from jsonschema import Draft202012Validator
        root = Path(__file__).resolve().parents[2]
        schema = json.loads(
            (root / "contracts/personalization/v1/schema.json")
            .read_text())
        return Draft202012Validator(
            {"$ref": "#/$defs/feed_post", "$defs": schema["$defs"]})

    def post(self, destination, image=None):
        block = dict(kind="publisher_article", title="Publisher",
                     subtitle="2027-01-15", destination=destination,
                     source_id="web:abc123")
        if image:
            block["imageURL"] = image
        return dict(
            id="fp.1", revision="r1", edition_id="ed.1",
            category="news", title="A headline with several words",
            body="Body text.", why="Why text.",
            semantic_key="fs.abc", sources=[dict(
                source_id="web:abc123", record_id="rec1",
                revision="v1", grant_id="g1", grant_revision="v1")],
            preview_ids=[], blocks=[block],
            created_at="2027-01-15T08:00:00.000Z",
            expires_at="2027-01-22T08:00:00.000Z",
            relevance=0.9, urgency=0.6, usefulness=0.9,
            offline_display_allowed=True)

    def test_expanded_registry_destinations_and_images_valid(self):
        validator = self.block_validator()
        for destination, image in (
                ("https://www.nu.nl/binnenland/1234567/titel.html",
                 "https://images.nu.nl/m/abc123.jpg"),
                ("https://www.rtvutrecht.nl/nieuws/1234567/titel",
                 "https://i.regiogroei.cloud/hero.jpg"),
                ("https://cdm.link/2027/01/synth-news/",
                 "https://cdm.link/wp-content/uploads/hero.png"),
                ("https://www.ad.nl/utrecht/titel~a1234567/",
                 "https://images.ad.nl/hero.jpg"),
                ("https://tweakers.net/nieuws/123456/titel.html",
                 "https://tweakers.net/i/hero.jpg"),
                ("https://nieuws.ns.nl/dienstregeling-2027/",
                 "https://content.presspage.com/hero.jpg"),
                ("https://www.zorgwijzer.nl/nieuws/premie-2027",
                 "https://www.zorgwijzer.nl/hero.jpg"),
                ("https://9to5mac.com/2027/01/15/iphone-news/",
                 "https://9to5mac.com/wp-content/hero.jpg")):
            errors = list(validator.iter_errors(
                self.post(destination, image)))
            self.assertEqual(errors, [], (destination, errors))

    def test_unknown_publisher_host_still_invalid(self):
        validator = self.block_validator()
        errors = list(validator.iter_errors(
            self.post("https://evil.example.com/story")))
        self.assertTrue(errors)


class RealisticPoolEndToEndTests(unittest.TestCase):
    """The live shape: filler local records, interest support buried
    in the full pool, generic + interest articles competing."""

    def setUp(self):
        self.fixture = pf_tests.PublisherFeedTests()
        self.addCleanup(self.fixture.doCleanups)
        self.fixture.setUp()
        self.store = self.fixture.store
        self._notes()
        self._feeds()
        self.script = self._empty_model()

    def _notes(self):
        notes = {
            "n2": "# Profile\nLives in Utrecht. Interested in "
                  "modular synthesizer building and SwiftUI apps. "
                  "Tracks modular synthesizer releases.",
            "n3": "# Studio log\nThe modular synthesizer rack gained "
                  "a new filter module. Practising modular "
                  "synthesizer patches every weekend in Utrecht.",
            "n4": "# App log\nSwiftUI feed work continues. The "
                  "SwiftUI list performance improved after the "
                  "layout fix. SwiftUI previews are green.",
        }
        # Filler: many recent-looking records that would fill the
        # narrow lease slice ahead of the interest support above.
        for index in range(11):
            notes["f%d" % index] = (
                "# Errand %d\nGroceries, laundry and a parcel "
                "collection near the station. Nothing else "
                "happened today at all." % index)
        keys = ["n1"]
        for key, text in notes.items():
            path = self.fixture.vault / "notes" / (key + ".md")
            path.write_text(text)
            path.chmod(0o600)
            keys.append(key)
        bound = pipe.bind_root(
            self.store,
            self.fixture.current_grant(self.fixture.local_grant["id"]),
            str(self.fixture.vault), "document",
            admin_allowed=lambda *_: True, verify_local=lambda *_: True)
        pipe.collect_documents(
            self.store,
            self.fixture.current_grant(self.fixture.local_grant["id"]),
            bound, "notes", tuple(keys),
            resolve_path=lambda key: "notes/%s.md" % key[1])

    def _feeds(self):
        rss = pf_tests.rss
        self.fixture.feeds = {
            pf.CHANNELS["Music technology"][0]: rss([
                ("New modular synthesizer module adds stereo filter",
                 "https://cdm.link/2027/01/modular-synth-module/",
                 "A modular synthesizer module with a stereo "
                 "filter and hands-on controls ships this month "
                 "for eurorack systems.", NOW - 3 * HOUR),
                ("Electronic music festival opens synthesizer "
                 "workshop bookings",
                 "https://cdm.link/2027/01/synth-workshops/",
                 "Synthesizer workshops at the electronic music "
                 "festival cover modular patching and live "
                 "performance.", NOW - 6 * HOUR)]),
            pf.CHANNELS["iOS development"][0]: rss([
                ("SwiftUI list performance guide for large feeds",
                 "https://www.avanderlee.com/swiftui/list-guide/",
                 "SwiftUI list performance improves with stable "
                 "identity and lazy stacks in large feeds.",
                 NOW - 4 * HOUR)]),
            pf.CHANNELS["Utrecht local"][0]: rss([
                ("Utrecht bibliotheek opent nieuwe werkplekken",
                 "https://www.rtvutrecht.nl/nieuws/1234567/"
                 "bibliotheek-werkplekken",
                 "De bibliotheek in Utrecht opent nieuwe "
                 "werkplekken voor inwoners van de stad en "
                 "organiseert workshops.", NOW - 2 * HOUR)]),
            pf.CHANNELS["Netherlands news"][0]: rss([
                ("Kabinet presenteert plannen voor volgend jaar",
                 "https://www.nu.nl/politiek/1234567/kabinet.html",
                 "Het kabinet presenteert plannen voor volgend "
                 "jaar tijdens een persconferentie in Den Haag.",
                 NOW - 1 * HOUR),
                ("Weerbericht voorspelt regen in het weekend",
                 "https://www.nu.nl/weer/1234568/regen.html",
                 "Het weerbericht voorspelt regen en wind in "
                 "het hele land tijdens het weekend.",
                 NOW - 90 * 60 * 1000)]),
        }

    def _empty_model(self):
        script = self.fixture.programs / "empty_model.py"
        script.write_text(EMPTY_MODEL)
        script.chmod(0o600)
        digests = [rt.program_digest(self.fixture.python)[0],
                   rt.program_digest(str(script))[0]]
        with self.store.host_operation(self.store.worker_scope()) as db:
            gen.register_runtime(
                db, self.store.current_scope(db),
                provider_id="fixture-local", model_id="fixture-model",
                program_digests=digests, verify_local=lambda *_: True)
        return str(script)

    def test_multiple_interest_posts_publish_generic_capped(self):
        result = pipe.run_surface(
            self.store, "feed", "basis-pool",
            program_paths=[self.fixture.python, self.script],
            verify_isolation=lambda runtime: True,
            sandbox=pf_tests.SANDBOX, timezone="Europe/Amsterdam",
            max_items=8,
            publisher=dict(
                grant=self.fixture.current_grant(
                    self.fixture.grant["id"]),
                topics=None, load=self.fixture.load))
        self.assertEqual(result["outcome"], "published", result)
        articles = self.fixture.articles()
        titles = [p["title"] for p in articles]
        interest_titles = [t for t in titles if any(
            word in t.casefold() for word in
            ("synthesizer", "swiftui", "utrecht"))]
        # Multiple interest-led dated posts, not one generic filler.
        self.assertGreaterEqual(len(interest_titles), 3, titles)
        generic = [t for t in titles if t not in interest_titles]
        self.assertLessEqual(len(generic), 1, titles)
        for post in articles:
            block = post["blocks"][0]
            self.assertTrue(block["destination"].startswith("https://"))
            self.assertTrue(post["sources"])
        funnel = result["funnel"]
        self.assertGreaterEqual(funnel["published"], 3, funnel)
        self.assertNotIn(
            "schema_invalid",
            funnel["guard"]["rejected_by_reason"], funnel)


if __name__ == "__main__":
    unittest.main()
