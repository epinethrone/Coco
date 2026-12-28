"""Conversation relevance windows."""

import unittest

from personalization.conversation_relevance import (
    WINDOW_DAYS, RelevanceWindow, is_eligible, relevance_window,
)


class AcceptanceTests(unittest.TestCase):
    def test_one_off_question_decays_but_project_stays(self):
        # A one-off factual question decays without continued coverage, while
        # an actively investigated project remains eligible.
        self.assertFalse(is_eligible("research_request", age_days=4))
        self.assertTrue(is_eligible("active_project", age_days=4))
        self.assertTrue(is_eligible("active_project", age_days=60))
        self.assertFalse(is_eligible("active_project", age_days=61))

    def test_single_question_is_not_a_permanent_interest(self):
        window = relevance_window("research_request")
        self.assertEqual(window.days, 3)
        self.assertFalse(window.durable)


class WindowDefaultsTests(unittest.TestCase):
    def test_each_row_of_the_plan_maps_to_its_days(self):
        self.assertEqual(relevance_window("research_request").days, 3)
        self.assertEqual(relevance_window("comparison").days, 14)
        self.assertEqual(relevance_window("active_problem").days, 21)
        self.assertEqual(relevance_window("explicit_interest").days, 30)
        self.assertEqual(relevance_window("active_project").days, 60)
        self.assertEqual(relevance_window("preference").days, 180)

    def test_durable_facts_never_expire(self):
        for kind in ("decision", "constraint", "commitment",
                     "rejected_option"):
            window = relevance_window(kind)
            self.assertTrue(window.durable, kind)
            self.assertIsNone(window.days, kind)
            self.assertTrue(is_eligible(kind, age_days=10000), kind)

    def test_windows_are_starting_parameters(self):
        # The window names and day counts are exposed for evaluation.
        self.assertIn("one_off_question", WINDOW_DAYS)
        self.assertIn("durable_fact", WINDOW_DAYS)
        self.assertIsNone(WINDOW_DAYS["durable_fact"])
        self.assertEqual(len(WINDOW_DAYS), 8)


class ResearchFlavorTests(unittest.TestCase):
    def test_news_research_gets_seven_days(self):
        window = relevance_window("research_request",
                                  subject="news about local rail strikes")
        self.assertEqual(window.name, "news_research")
        self.assertEqual(window.days, 7)

    def test_active_research_gets_thirty_days(self):
        window = relevance_window("research_request",
                                  subject="a free alternative to Photoshop")
        self.assertEqual(window.name, "active_research")
        self.assertEqual(window.days, 30)

    def test_plain_question_stays_three_days(self):
        window = relevance_window("research_request",
                                  subject="what is a zettelkasten")
        self.assertEqual(window.name, "one_off_question")
        self.assertEqual(window.days, 3)


class OverrideTests(unittest.TestCase):
    def test_resolution_overrides_remaining_window(self):
        window = relevance_window("resolution")
        self.assertEqual(window.name, "resolved")
        self.assertEqual(window.days, 0)
        self.assertTrue(window.resolved)
        self.assertFalse(is_eligible("resolution", age_days=0))


class AuthorityIntegrationTests(unittest.TestCase):
    def test_assistant_signal_has_no_window(self):
        window = relevance_window("active_project", source="assistant")
        self.assertEqual(window.name, "non_personal")
        self.assertEqual(window.days, 0)
        self.assertFalse(is_eligible("active_project", source="assistant"))

    def test_publisher_signal_has_no_window(self):
        window = relevance_window("preference", source="publisher")
        self.assertEqual(window.name, "non_personal")
        self.assertFalse(is_eligible("preference", source="publisher"))


class ShapeTests(unittest.TestCase):
    def test_relevance_window_shape(self):
        window = relevance_window("active_project")
        self.assertIsInstance(window, RelevanceWindow)
        self.assertEqual(window.name, "active_project")
        self.assertEqual(window.days, 60)
        self.assertFalse(window.durable)
        self.assertFalse(window.resolved)

    def test_expires_at(self):
        window = relevance_window("active_project")
        self.assertEqual(window.expires_at(0), 60 * 86400)
        durable = relevance_window("decision")
        self.assertIsNone(durable.expires_at(0))
        resolved = relevance_window("resolution")
        self.assertEqual(resolved.expires_at(1000), 0)


if __name__ == "__main__":
    unittest.main()
