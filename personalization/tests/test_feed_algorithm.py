"""Synthetic-profile evaluation of the feed algorithm.

Fictional profiles only. These tests are the algorithm's acceptance gate:
different people get materially different editions, like boosts, delete
suppresses, repeats and unsourced external claims never publish, and
diversity caps hold.
"""
import unittest

from personalization.feed_algorithm import (Candidate, TasteNode, TasteProfile,
                                            editorial_reject,
                                            material_state, material_trigger,
                                            meaningful_change, rerank, score, suppression_key, event_trigger_kind, expiration_ms)


def gardener():
    return TasteProfile([
        TasteNode("community gardening", strength=0.9, confidence=0.9, explicit=True),
        TasteNode("part-time community jobs", kind="need", strength=0.8, confidence=0.8),
        TasteNode("allotment costs", kind="project", strength=0.6, confidence=0.7),
    ])


def musician():
    return TasteProfile([
        TasteNode("ensemble audition", kind="goal", strength=0.9, confidence=0.9, explicit=True),
        TasteNode("violin practice", strength=0.8, confidence=0.8),
        TasteNode("concert tickets", strength=0.5, confidence=0.6),
    ])


def inventory():
    return [
        Candidate("Workshop coordinator vacancy", "Applications close Friday",
                  category="opportunity", topics=("part-time community jobs",),
                  source_ids=("listing-1",), external=True, publisher="jobs.example",
                  age_hours=5, actionability=0.95, urgency=0.8, informative=0.9),
        Candidate("Allotment water charge", "Charge rises in January",
                  category="news", topics=("allotment costs", "community gardening"),
                  source_ids=("notice-1",), external=True, publisher="council.example",
                  age_hours=20, actionability=0.4, informative=0.8),
        Candidate("Ensemble audition", "Slot confirmed for Saturday",
                  category="calendar", topics=("ensemble audition",),
                  source_ids=("mail-1",), age_hours=2, actionability=0.9,
                  urgency=0.9, informative=0.9),
        Candidate("Violin practice", "Three sessions completed this week",
                  category="goal", topics=("violin practice",),
                  source_ids=("tracker-1",), age_hours=1, actionability=0.6),
        Candidate("Concert tickets", "Student tickets released",
                  category="opportunity", topics=("concert tickets",),
                  source_ids=("venue-1",), external=True, publisher="venue.example",
                  age_hours=10, actionability=0.7),
        Candidate("Seed swap evening", "Local gardeners swap seeds Thursday",
                  category="recommendation", topics=("community gardening",),
                  source_ids=("notice-2",), external=True, publisher="council.example",
                  age_hours=30, actionability=0.5, serendipity=0.4),
    ]


class FeedAlgorithmTests(unittest.TestCase):
    def test_vacancy_benchmark_ranks_current_owner_opportunity_over_obsolete_copy(self):
        vacancy = inventory()[0]
        fresh_score, fresh = score(vacancy, gardener())
        other_score, other = score(vacancy, musician())
        vacancy.age_hours = vacancy.freshness_window_hours * 2
        obsolete_score, obsolete = score(vacancy, gardener())
        self.assertGreater(fresh_score, other_score, "unrelated owner received the same boost")
        self.assertGreater(fresh["relevance"], other["relevance"])
        self.assertGreater(fresh_score, obsolete_score, "obsolete opportunity kept its rank")
        self.assertEqual(obsolete["staleness"], 1)

    def test_synthetic_profiles_get_materially_different_editions(self):
        garden_picked, _ = rerank(inventory(), gardener(), edition_size=4)
        music_picked, _ = rerank(inventory(), musician(), edition_size=4)
        garden_subjects = [c.subject for c in garden_picked]
        music_subjects = [c.subject for c in music_picked]
        self.assertNotEqual(garden_subjects, music_subjects)
        self.assertIn("Workshop coordinator vacancy", garden_subjects[:2])
        self.assertIn("Ensemble audition", music_subjects[:2])
        self.assertNotIn("Ensemble audition", garden_subjects[:2])

    def test_like_boosts_and_discuss_boosts_more(self):
        profile = gardener()
        cand = inventory()[5]  # seed swap, gardening
        before, _ = score(cand, profile)
        profile.like(["community gardening"])
        after_like, _ = score(cand, profile)
        profile.discuss(["community gardening"])
        after_discuss, _ = score(cand, profile)
        self.assertGreater(after_like, before)
        self.assertGreater(after_discuss, after_like)

    def test_delete_suppresses_topic_and_neighbours_next_edition(self):
        profile = gardener()
        profile.delete(["community gardening"])
        picked, _ = rerank(inventory(), profile, edition_size=4)
        subjects = [c.subject for c in picked]
        self.assertNotIn("Seed swap evening", subjects[:2])
        value, signals = score(inventory()[5], profile)
        self.assertGreater(signals["rejected"], 0)
        self.assertGreater(signals["delete_risk"], 0)

    def test_no_repeats_against_past_posts(self):
        past = ["Workshop coordinator vacancy Applications close Friday"]
        picked, rejected = rerank(inventory(), gardener(), edition_size=4,
                                  past_posts=past)
        self.assertNotIn("Workshop coordinator vacancy",
                         [c.subject for c in picked])
        self.assertTrue(any(reason == "near_duplicate" for _, reason in rejected))

    def test_unsourced_external_claim_is_hard_rejected(self):
        cand = Candidate("Miracle cure announced", "Doctors stunned",
                         category="news", topics=("health",), external=True)
        self.assertEqual(editorial_reject(cand), "unsourced_external_claim")
        picked, rejected = rerank([cand], gardener(), edition_size=4)
        self.assertEqual(picked, [])
        self.assertEqual(rejected[0][1], "unsourced_external_claim")

    def test_digest_and_clickbait_copy_rejected(self):
        cand = inventory()[0]
        self.assertEqual(editorial_reject(
            cand, title="Gardening",
            body="This topic appeared in 4 of your recent selected messages."),
            "technical_or_digest_copy")
        self.assertEqual(editorial_reject(
            cand, title="You won't believe this vacancy", body="Apply now."),
            "clickbait")

    def test_diversity_caps_prevent_topic_flooding(self):
        flood = [Candidate(f"Gardening update {i}", f"Development number {i}",
                           category="news", topics=("community gardening",),
                           source_ids=(f"s{i}",), external=True,
                           publisher="same.example", age_hours=i,
                           actionability=0.8)
                 for i in range(6)]
        picked, _ = rerank(flood + inventory(), gardener(), edition_size=6)
        gardening = [c for c in picked
                     if "community gardening" in c.topics]
        self.assertLessEqual(len(gardening), 2)
        publishers = [c.publisher for c in picked if c.publisher == "same.example"]
        self.assertLessEqual(len(publishers), 2)

    def test_decay_and_explicit_nodes(self):
        stale = TasteNode("old project", kind="project", strength=1.0,
                          confidence=1.0, age_days=30)
        explicit = TasteNode("stated interest", strength=1.0, confidence=1.0,
                             explicit=True, age_days=30)
        self.assertLess(stale.effective, 0.2)
        self.assertGreater(explicit.effective, 0.8)

    def test_edition_size_bounds(self):
        with self.assertRaises(ValueError):
            rerank(inventory(), gardener(), edition_size=9)

    # -- Phase 8: ranking and candidate selection -------------------------
    def test_semantic_diversity_limits_same_need(self):
        # Many posts naming the same project/need do not flood
        # the edition, even when each is otherwise strong.
        same_need = [Candidate(f"Need update {i}", f"Progress {i}",
                               category="news", topics=("community gardening",),
                               source_ids=(f"s{i}",), external=True,
                               age_hours=i, actionability=0.8,
                               matched_labels=("allotment costs",),
                               matched_kinds=("project",))
                     for i in range(6)]
        picked, _ = rerank(same_need + inventory(), gardener(), edition_size=6)
        allotment = [c for c in picked
                     if "allotment costs" in c.matched_labels]
        # The same project label may appear, but not flood the edition.
        self.assertLessEqual(len(allotment), 2)

    # -- Phase 9: novelty and change detection ----------------------------
    def test_material_state_extracts_observable_facts(self):
        # Only the facts present in the content are recorded.
        state = material_state("Ensemble audition rescheduled to 2027-03-01",
                               "new slot confirmed", "event")
        self.assertEqual(state["date"], "2027-03-01")
        self.assertEqual(state["category"], "event")
        release = material_state("Roborock 3.2 out", "", "release")
        self.assertEqual(release["version"], "3.2")

    def test_meaningful_change_detects_real_differences(self):
        # A follow-up is permitted only for a material difference.
        changed, why = meaningful_change(
            {"version": "3.1"}, {"version": "3.2"})
        self.assertTrue(changed)
        self.assertIn("3.1", why)
        moved, why2 = meaningful_change(
            {"date": "2027-01-15"}, {"date": "2027-02-01"})
        self.assertTrue(moved)
        self.assertIn("2027-02-01", why2)
        same, _ = meaningful_change({"version": "3.2"}, {"version": "3.2"})
        self.assertFalse(same)
        retell, _ = meaningful_change({}, {})
        self.assertFalse(retell)
        opened, why3 = meaningful_change({}, {"opened": "funding round"})
        self.assertTrue(opened)
        self.assertIn("opened", why3)

    # -- Phase 10: feedback improves personalization ----------------------
    def test_suppression_key_stable_across_headline_change(self):
        # A dismissed post keyed by its stable fact does not
        # return under a different headline.
        a = suppression_key("Harborlight 2.4 released", "release")
        b = suppression_key("Harborlight 2.4 adds offline sync", "release")
        self.assertEqual(a, b)
        self.assertEqual(a, "version:2.4")

    def test_rejected_key_matches_dismissed_material_fact(self):
        # Dismissing one headline of a release suppresses the
        # other headline of the same version.
        profile = TasteProfile()
        profile.delete([suppression_key("Harborlight 2.4 released", "release")])
        self.assertGreater(
            profile.rejected_key("Harborlight 2.4 adds offline sync", "release"),
            0.0)

    def test_weak_engage_weaker_than_like(self):
        # Opening the discussion composer is a weak signal,
        # weaker than a like — never the strongest preference.
        weak = TasteProfile()
        weak.weak_engage(["community gardening"])
        liked = TasteProfile()
        liked.like(["community gardening"])
        self.assertLess(weak.match(["community gardening"]),
                        liked.match(["community gardening"]))

    def test_material_trigger_requires_eligible_kind(self):
        # Only the seven eligible trigger kinds fire; a plain
        # message is not a material-change trigger.
        self.assertIsNone(material_trigger("new shoes", kind="chat"))
        self.assertIsNone(material_trigger("new shoes", kind="message"))
        self.assertIsNotNone(material_trigger("new shoes", kind="need"))

    def test_material_trigger_needs_a_stable_fact(self):
        # Empty subject is noise, not a trigger.
        self.assertIsNone(material_trigger("", kind="email"))
        self.assertIsNone(material_trigger("   ", kind="email"))

    def test_material_trigger_prefers_version_then_date(self):
        # The fact keys on the material state, so wording changes
        # do not create a new trigger.
        kind, fact = material_trigger("Harborlight 2.4 released", kind="release")
        self.assertEqual(kind, "release")
        self.assertEqual(fact, "version:2.4")
        kind, fact = material_trigger("Renewal due 2026-12-31", kind="deadline")
        self.assertEqual(fact, "date:2026-12-31")

    def test_material_trigger_rejects_unchanged_state(self):
        # Re-telling the same state is not a material change.
        prev = material_state("Ensemble audition 2026-12-30")
        trigger = material_trigger("Ensemble audition 2026-12-30", kind="appointment",
                                   previous_state=prev)
        self.assertIsNone(trigger)
        moved = material_trigger("Ensemble audition 2026-12-31", kind="appointment",
                                 previous_state=prev)
        self.assertEqual(moved, ("appointment", "date:2026-12-31"))

    def test_material_trigger_no_prior_state_is_a_new_trigger(self):
        # A new deadline/email/release/need is material on arrival.
        self.assertEqual(material_trigger("Project grant deadline 2026-12-20",
                                          kind="deadline"),
                         ("deadline", "date:2026-12-20"))
        self.assertEqual(material_trigger("Plan next garden visit", kind="need"),
                         ("need", "subject:plan next garden visit"))


    def test_amount_change_is_meaningful_rewording_is_not(self):
        prev = material_state("Grant covers 500 for tools", "", "opportunity")
        changed, _ = meaningful_change(
            prev, material_state("Grant covers 750 for tools", "", "opportunity"))
        self.assertTrue(changed)
        same, _ = meaningful_change(
            prev, material_state("Tools grant: 500 available", "", "opportunity"))
        self.assertFalse(same)

    def test_expiration_earliest_future_cutoff_wins(self):
        now = 1_000_000
        self.assertEqual(expiration_ms([now + 5000, now + 2000], now, 24),
                         now + 2000)
        # Past cutoffs never extend life; window applies instead.
        self.assertEqual(expiration_ms([now - 1, None], now, 24),
                         now + 24 * 3600000)
        self.assertEqual(expiration_ms([], now, 0), now + 3600000)

    def test_event_trigger_kind_only_material_families(self):
        self.assertEqual(event_trigger_kind("mail"), "email")
        self.assertEqual(event_trigger_kind("other", "calendar"), "appointment")
        self.assertEqual(event_trigger_kind("opportunity"), "availability")
        self.assertIsNone(event_trigger_kind("notes", "notes"))
        self.assertIsNone(event_trigger_kind("health", "health"))


if __name__ == "__main__":
    unittest.main()
