"""Interest-profile discovery: the Feed's primary yield engine.

Synthetic owners only. Interests derive from each owner's own signals,
feedback and evidence body; top interests plan continuous discovery
whether or not a seed record changed; new material on a tracked
interest is specific (never generic-capped for lacking a seed join);
restating the owner's own activity is still rejected; and a different
owner gets a materially different profile, queries and edition.
"""
import unittest
from unittest.mock import patch

from personalization import (feed_algorithm, feed_discovery,
                             feed_semantics, interest_profile,
                             specificity)
from personalization.feed_algorithm import TasteNode, TasteProfile

NOW = 1800000000000
HOUR = 3600000


def record(rid, text, category="notes"):
    return dict(record_id=rid, revision="v1", category=category,
                web=False, text=text, source_time=None)


OWNER_A = [
    record("a1", "Ana lives in Ghent. Ana tracks modular synthesis. "
                 "She is interested in paper animation. "
                 "Drum machines and modular synthesis fill the studio; "
                 "paper animation tests run every weekend."),
    record("a2", "Modular synthesis patch notes and drum machines. "
                 "Paper animation frames for the new loop."),
]
OWNER_B = [
    record("b1", "Ben lives in Toronto. Ben tracks Great Lakes sailing. "
                 "He is interested in timber framing. "
                 "Sailing routes and timber framing joints."),
    record("b2", "Timber framing workshop notes. Great Lakes sailing "
                 "charts for spring."),
]


def interests_for(records, profile=None):
    signals = specificity.extract_signals(records, now_ms=NOW)
    signals = signals + feed_semantics.derived_entity_signals(signals)
    return signals, interest_profile.extract_interests(
        signals, profile,
        evidence_texts=[r["text"] for r in records])


class ExtractionTests(unittest.TestCase):
    def test_interests_extracted_weighted_from_fixture(self):
        _signals, interests = interests_for(OWNER_A)
        labels = [i.label.casefold() for i in interests]
        self.assertTrue(any("modular synthesis" in label
                            for label in labels), labels)
        self.assertTrue(any("paper animation" in label
                            for label in labels), labels)
        self.assertTrue(any("ghent" in label for label in labels), labels)
        weights = [i.weight for i in interests]
        self.assertEqual(weights, sorted(weights, reverse=True))
        self.assertTrue(all(0 < w <= 1 for w in weights))

    def test_feedback_and_recency_shape_weights(self):
        profile = TasteProfile([
            TasteNode("modular synthesis", strength=0.9, confidence=0.9,
                      explicit=True),
            TasteNode("paper animation", strength=0.9, confidence=0.9,
                      age_days=90),
            TasteNode("celebrity gossip", kind="rejected",
                      strength=0.9, confidence=0.9),
        ])
        interests = interest_profile.extract_interests(profile=profile)
        by_label = {i.label: i for i in interests}
        self.assertGreater(by_label["modular synthesis"].weight,
                           by_label["paper animation"].weight)
        self.assertNotIn("celebrity gossip", by_label)
        # Like raises, delete suppresses, next edition.
        profile.like(["paper animation"])
        liked = {i.label: i.weight for i in
                 interest_profile.extract_interests(profile=profile)}
        self.assertGreater(liked["paper animation"],
                           by_label["paper animation"].weight)
        profile.delete(["modular synthesis"])
        after = [i.label for i in
                 interest_profile.extract_interests(profile=profile)]
        self.assertNotIn("modular synthesis", after)

    def test_different_fixture_different_interests(self):
        _s, a = interests_for(OWNER_A)
        _s, b = interests_for(OWNER_B)
        a_labels = {i.label.casefold() for i in a}
        b_labels = {i.label.casefold() for i in b}
        self.assertTrue(any("sailing" in label for label in b_labels))
        self.assertFalse(any("sailing" in label for label in a_labels))
        self.assertFalse(any("modular" in label for label in b_labels))
        self.assertNotEqual(a_labels, b_labels)

    def test_person_deadline_never_interests(self):
        records = [record("x1", "Ana lives in Ghent. Waiting for Marta "
                                "Silva to reply. Licence renewal is due "
                                "2027-01-22. Ana tracks modular synthesis.")]
        _signals, interests = interests_for(records)
        blob = " ".join(i.label for i in interests)
        self.assertNotIn("Marta", blob)
        self.assertNotIn("Licence", blob)


class QueryTests(unittest.TestCase):
    @patch.dict("os.environ", {"COCO_FEED_REGION": "NL"})
    def test_queries_without_any_seed_change(self):
        # No seed queries, no changed record: interests alone plan a
        # discovery candidates in EN + NL without transmitting the place.
        _signals, interests = interests_for(OWNER_A)
        queries = feed_discovery.plan_interest_queries(
            interests, interest_profile.place_label(interests), limit=8)
        self.assertGreaterEqual(len(queries), 4)
        blob = " ".join(queries).casefold()
        self.assertIn("modular synthesis", blob)
        self.assertIn("paper animation", blob)
        self.assertNotIn("ghent", blob)
        self.assertTrue(any("evenementen" in q for q in queries),
                        queries)
        self.assertTrue(any("events" in q for q in queries), queries)
        for query in queries:
            self.assertEqual(
                feed_discovery.category_for_query(query), "programme",
                query)
            self.assertFalse(feed_discovery.subject_is_private(
                feed_discovery.strip_site_scopes(query)), query)

    def test_plan_queries_interest_led_from_profile_alone(self):
        profile = TasteProfile([
            TasteNode("modular synthesis", strength=0.9, confidence=0.9,
                      explicit=True),
            TasteNode("Ghent", kind="place", strength=0.9,
                      confidence=0.9),
            TasteNode("celebrity gossip", kind="rejected",
                      strength=0.9, confidence=0.9),
        ])
        queries = feed_discovery.plan_queries(
            profile, "", feed_discovery.DiscoveryConfig(max_queries=6))
        self.assertTrue(any("modular synthesis" in q for q in queries),
                        queries)
        self.assertFalse(any("gossip" in q for q in queries), queries)

    def test_private_interest_never_queries(self):
        interests = [interest_profile.Interest(
            "bijstand uitkering schulden", 0.9, ("interest",)),
            interest_profile.Interest(
                "modular synthesis", 0.8, ("interest",))]
        queries = feed_discovery.plan_interest_queries(
            interests, "Ghent", limit=6)
        blob = " ".join(queries)
        self.assertNotIn("bijstand", blob)
        self.assertIn("modular synthesis", blob)

    def test_seed_share_is_minority(self):
        _signals, interests = interests_for(OWNER_A)
        seen = []

        def retriever(query, limit):
            seen.append(query)
            return []

        feed_discovery.discovery_candidates(
            TasteProfile(), "", retriever, now_ms=NOW,
            config=feed_discovery.DiscoveryConfig(max_queries=8),
            seed_queries=[f"latest developments: {topic}" for topic in
                          ("open source", "solar panels", "cycling", "swift")],
            interests=interests)
        seeds = [q for q in seen if q.startswith("latest developments:")]
        self.assertTrue(seeds, seen)
        self.assertLessEqual(len(seeds), 3, seen)
        self.assertGreaterEqual(len(seen) - len(seeds), 5, seen)


class SpecificityTests(unittest.TestCase):
    def test_interest_article_specific_and_publishable(self):
        signals, interests = interests_for(OWNER_A)
        assessed = specificity.assess(
            "New modular synthesis oscillator ships with patch memory",
            signals + [i.signal() for i in interests], now_ms=NOW)
        self.assertFalse(assessed["generic"])
        self.assertGreater(assessed["interest_match"], 0)
        why = specificity.build_why(
            assessed["matched"], publisher="Example Music",
            age_hours=3, now_ms=NOW,
            change="New modular synthesis oscillator ships")
        self.assertIn("modular synthesis", why.casefold())
        self.assertNotIn(
            specificity.classify_why(why),
            ("generic", "sensitive", "unsupported"))

    def test_interest_articles_not_generic_capped(self):
        # Three fresh articles on tracked interests, no place/entity/
        # deadline join: all three may publish; the generic cap is
        # only for articles matching nothing the owner tracks.
        _signals, interests = interests_for(OWNER_A)
        profile = TasteProfile([
            TasteNode(i.label, kind="interest", strength=i.weight,
                      confidence=0.9) for i in interests])
        pool = []
        for index, (title, label, category) in enumerate((
                ("Modular synthesis oscillator adds patch memory",
                 "modular synthesis", "release"),
                ("Paper animation festival opens submissions",
                 "paper animation", "event"),
                ("Modular synthesis workshop series announced",
                 "modular synthesis", "programme"),
                ("Celebrity gossip roundup of the week", "", "news"))):
            cand = feed_algorithm.Candidate(
                title, "Fresh external material with concrete detail.",
                category=category, topics=(label or title,),
                source_ids=("web.%d" % index,), external=True,
                publisher="Example %d" % index, age_hours=2,
                actionability=0.6, informative=0.7, source_quality=0.7,
                interest_match=0.8 if label else 0.0,
                interest_label=label,
                generic_publisher=not label)
            pool.append(cand)
        picked, rejected = feed_algorithm.rerank(
            pool, profile, edition_size=4)
        titles = [c.subject for c in picked]
        self.assertEqual(len([t for t in titles
                              if "gossip" not in t.casefold()]), 3,
                         (titles, rejected))
        self.assertFalse(any(
            reason == "generic_cap" and "gossip" not in c.subject
            for c, reason in rejected))

    def test_discovery_picks_interest_article_without_seed(self):
        signals, interests = interests_for(OWNER_A)

        def retriever(query, limit):
            return [feed_discovery.DiscoveryCandidate(
                "Paper animation technique guide for seamless loops",
                "Animators share a frame-registration technique for "
                "paper animation loops, with a community workshop.",
                "https://example.org/paper-animation-guide",
                "Example Arts", NOW - 3 * HOUR, category="programme",
                topics=("paper animation",))]

        mode, picked, _rejected = feed_discovery.discovery_candidates(
            TasteProfile(), "", retriever, now_ms=NOW, signals=signals,
            interests=interests)
        self.assertEqual(mode, "discovery")
        self.assertEqual(len(picked), 1)
        self.assertEqual(picked[0].publisher, "Example Arts")

    def test_novelty_vs_published_history_respected(self):
        _signals, interests = interests_for(OWNER_A)
        past = ["Paper animation technique guide for seamless loops "
                "Animators share a frame-registration technique for "
                "paper animation loops, with a community workshop."]

        def retriever(query, limit):
            return [feed_discovery.DiscoveryCandidate(
                "Paper animation technique guide for seamless loops",
                "Animators share a frame-registration technique for "
                "paper animation loops, with a community workshop.",
                "https://example.org/paper-animation-guide",
                "Example Arts", NOW - 3 * HOUR, category="programme",
                topics=("paper animation",))]

        _mode, picked, rejected = feed_discovery.discovery_candidates(
            TasteProfile(), "", retriever, now_ms=NOW,
            interests=interests, past_posts=past)
        self.assertEqual(picked, [])
        self.assertTrue(any(reason == "near_duplicate"
                            for _c, reason in rejected), rejected)


class RestatementTests(unittest.TestCase):
    def test_own_activity_restated_still_rejected(self):
        diary = record(
            "d1", "Paper animation loop finished today. The paper "
                  "orbit loop was completed and filed.",
            category="vault")
        self.assertTrue(feed_semantics.is_restatement(
            "Paper animation loop finished",
            "Your paper orbit loop was completed and filed today.",
            [diary]))
        self.assertTrue(feed_semantics.is_internal_digest(
            "Paper animation loop finished",
            "Your paper orbit loop was completed and filed today.",
            [diary]))

    def test_external_material_on_internal_topic_publishable(self):
        # Same internal topic, new external content: not a restatement,
        # not a digest. The topic was never the problem.
        diary = record(
            "d1", "Paper animation loop finished today.",
            category="vault")
        self.assertFalse(feed_semantics.is_restatement(
            "Paper animation technique guide for seamless loops",
            "Animators share a frame-registration technique and a "
            "community workshop series for paper animation.",
            [diary], external=True))
        self.assertFalse(feed_semantics.is_internal_digest(
            "Paper animation technique guide for seamless loops",
            "Animators share a frame-registration technique.",
            [diary], external=True))


class ChannelSelectionTests(unittest.TestCase):
    REGISTRY = {
        "synth-channel": ("modular synthesis", "synthesizer"),
        "sailing-channel": ("sailing", "harbour"),
        "animation-channel": ("paper animation", "animation"),
    }

    def test_channels_selected_by_interest_ranked(self):
        _s, a = interests_for(OWNER_A)
        _s, b = interests_for(OWNER_B)
        a_channels = interest_profile.select_registry_by_interest(
            self.REGISTRY, a)
        b_channels = interest_profile.select_registry_by_interest(
            self.REGISTRY, b)
        self.assertIn("synth-channel", a_channels)
        self.assertIn("animation-channel", a_channels)
        self.assertNotIn("sailing-channel", a_channels)
        self.assertIn("sailing-channel", b_channels)
        self.assertNotIn("synth-channel", b_channels)

    def test_no_interest_no_channel(self):
        self.assertEqual(
            interest_profile.select_registry_by_interest(
                self.REGISTRY, []), [])


if __name__ == "__main__":
    unittest.main()
