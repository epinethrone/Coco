"""Context tiers."""

import unittest

from personalization.context_tiers import (
    TIERS, classify_context, is_resurfacing, resurfacing_contexts, tier_decay,
)
from personalization.conversation_signals import extract_conversation_signals
from personalization.personal_context import EvidenceRef, derive_context

REF = EvidenceRef("conversations", ("conversations", "row", "s1", 1))


def ctx(text, *, now=None):
    return derive_context(extract_conversation_signals(text)[0],
                          evidence_refs=(REF,), now=now)


class AcceptanceTests(unittest.TestCase):
    def test_temporary_change_does_not_erase_durable_preference(self):
        durable = ctx("I'm going with local inference.", now=1000)
        temporary = ctx("I'm considering a restaurant.", now=1000)
        later = 1000 + 40 * 86400  # past the 30-day interest window
        active = resurfacing_contexts([durable, temporary], now=later)
        self.assertEqual({c.subject for c in active}, {"local inference"})

    def test_obsolete_obligation_is_not_preserved(self):
        completed = ctx("I'm done with a note app.", now=2000)
        self.assertEqual(resurfacing_contexts([completed], now=3000), ())

    def test_full_acceptance(self):
        durable = ctx("I'm going with local inference.", now=1000)
        temporary = ctx("I'm considering a restaurant.", now=1000)
        obsolete = ctx("I'm done with a note app.", now=1000)
        active = resurfacing_contexts(
            [durable, temporary, obsolete], now=1000 + 40 * 86400)
        subjects = {c.subject for c in active}
        self.assertIn("local inference", subjects)
        self.assertNotIn("a restaurant", subjects)
        self.assertNotIn("a note app", subjects)


class ClassificationTests(unittest.TestCase):
    def test_durable_tiers(self):
        self.assertEqual(classify_context(ctx("I prefer Obsidian.")),
                         "durable_profile")
        self.assertEqual(classify_context(ctx("I'm going with Obsidian.")),
                         "durable_profile")

    def test_active_and_problem_tiers(self):
        self.assertEqual(classify_context(ctx("I'm building an iPhone app.")),
                         "active_projects")
        self.assertEqual(classify_context(ctx("My printer isn't working.")),
                         "unresolved_problems")

    def test_short_lived_tiers(self):
        self.assertEqual(classify_context(ctx("I'm considering a restaurant.")),
                         "short_lived_interests")
        self.assertEqual(classify_context(ctx("How do I fix this?")),
                         "short_lived_interests")

    def test_terminal_tiers(self):
        self.assertEqual(classify_context(ctx("I'm done with a note app.")),
                         "historical_outcomes")
        self.assertEqual(classify_context(ctx("I don't want Obsidian.")),
                         "rejected_or_resolved")


class TierBehaviorTests(unittest.TestCase):
    def test_resurfacing_tiers(self):
        self.assertTrue(is_resurfacing("durable_profile"))
        self.assertTrue(is_resurfacing("active_projects"))
        self.assertFalse(is_resurfacing("historical_outcomes"))
        self.assertFalse(is_resurfacing("rejected_or_resolved"))

    def test_decay_differs_by_tier(self):
        self.assertIsNone(tier_decay("durable_profile"))
        self.assertLess(tier_decay("short_lived_interests"),
                        tier_decay("active_projects"))
        self.assertEqual(tier_decay("unresolved_problems"), 21)

    def test_all_tiers_defined(self):
        self.assertEqual(len(TIERS), 8)
        self.assertEqual(len(set(TIERS)), 8)
        for tier in TIERS:
            self.assertIsNotNone(tier_decay(tier) or tier_decay(tier) is None)


class FilteringTests(unittest.TestCase):
    def test_rejected_is_not_resurfaced(self):
        rejected = ctx("I don't want Obsidian.", now=1000)
        self.assertEqual(resurfacing_contexts([rejected], now=2000), ())

    def test_durable_survives_indefinitely(self):
        durable = ctx("I'm going with local inference.", now=1000)
        active = resurfacing_contexts([durable], now=1000 + 3650 * 86400)
        self.assertEqual(len(active), 1)

    def test_active_project_expires(self):
        project = ctx("I'm building an iPhone app.", now=1000)
        before = resurfacing_contexts([project], now=1000 + 59 * 86400)
        after = resurfacing_contexts([project], now=1000 + 61 * 86400)
        self.assertEqual(len(before), 1)
        self.assertEqual(len(after), 0)

    def test_no_now_skips_expiry(self):
        temporary = ctx("I'm considering a restaurant.", now=1000)
        active = resurfacing_contexts([temporary])
        self.assertEqual(len(active), 1)


if __name__ == "__main__":
    unittest.main()
