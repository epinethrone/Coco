"""Tests for personalization.discovery_budget."""
import unittest

from personalization.discovery_budget import (
    allocate, is_due, priority, recheck_hours)
from personalization.discovery_planner import DiscoveryIntention


def intent(name, *, subject="s", last=None, intention=None):
    return DiscoveryIntention(
        intention=intention or name, context_ref="ctx:" + name,
        question="q", benefit="b", subject=subject, source_types=(),
        freshness_hours=24, last_searched_ms=last, stop="stop", queryable=True)


class DiscoveryBudgetTests(unittest.TestCase):
    HOUR = 3600000
    NOW = 1800000000000

    def test_priority_tiers(self):
        self.assertEqual(priority(intent("solve_problem")), 1)
        self.assertEqual(priority(intent("monitor_dependency")), 2)
        self.assertEqual(priority(intent("monitor_development")), 3)
        self.assertEqual(priority(intent("find_opportunity")), 4)

    def test_recheck_hours_configurable(self):
        self.assertEqual(recheck_hours(intent("contextual_forecast")), 6)
        self.assertEqual(recheck_hours(intent("solve_problem")), 48)
        self.assertEqual(recheck_hours(intent("adjacent_interest")), 7 * 24)

    def test_never_searched_is_due(self):
        self.assertTrue(is_due(intent("solve_problem"), self.NOW))

    def test_recently_searched_is_not_due(self):
        # solve_problem rechecks every 48h; searched 1h ago -> not due.
        self.assertFalse(is_due(intent("solve_problem", last=self.NOW - self.HOUR),
                                self.NOW))
        # 49h ago -> due again.
        self.assertTrue(is_due(intent("solve_problem", last=self.NOW - 49 * self.HOUR),
                               self.NOW))

    def test_repeated_editions_do_not_research_unchanged_subjects(self):
        intentions = [
            intent("solve_problem", subject="robot vacuum", last=self.NOW - self.HOUR),
            intent("find_opportunity", subject="job", last=None),
        ]
        allocated = allocate(intentions, now_ms=self.NOW, max_queries=4)
        self.assertEqual([i.intention for i in allocated], ["find_opportunity"])

    def test_priority_fills_budget_first(self):
        intentions = [
            intent("adjacent_interest", subject="a"),   # tier 4
            intent("solve_problem", subject="p"),       # tier 1
            intent("monitor_development", subject="d"),  # tier 3
            intent("prepare_decision", subject="x"),    # tier 2
        ]
        allocated = allocate(intentions, now_ms=self.NOW, max_queries=4)
        self.assertEqual([i.intention for i in allocated],
                         ["solve_problem", "prepare_decision",
                          "monitor_development", "adjacent_interest"])

    def test_unused_capacity_reassigns_to_exploration(self):
        # Only one tier-1..3 intention; exploration fills the rest.
        intentions = [
            intent("solve_problem", subject="p"),
            intent("adjacent_interest", subject="a1"),
            intent("find_opportunity", subject="o"),
        ]
        allocated = allocate(intentions, now_ms=self.NOW, max_queries=4)
        self.assertEqual(len(allocated), 3)
        self.assertEqual(allocated[0].intention, "solve_problem")
        self.assertIn(allocated[1].intention, ("find_opportunity", "adjacent_interest"))

    def test_resolved_needs_never_reach_budget(self):
        # The planner produces no intention for resolved/rejected context, so
        # an empty intention list allocates nothing (budget is not consumed).
        self.assertEqual(allocate([], now_ms=self.NOW), ())


if __name__ == "__main__":
    unittest.main()
