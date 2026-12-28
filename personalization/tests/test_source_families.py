"""Tests for personalization.source_families."""
import unittest

from personalization import source_families as sf
from personalization.discovery_planner import DiscoveryIntention


def intent(name, *, source_types=()):
    return DiscoveryIntention(
        intention=name, context_ref="ctx:" + name, question="q", benefit="b",
        subject="s", source_types=source_types, freshness_hours=24,
        last_searched_ms=None, stop="stop", queryable=True)


class SourceFamilyTests(unittest.TestCase):
    def test_all_twelve_families_present(self):
        self.assertEqual(len(sf.SOURCE_FAMILIES), 12)
        self.assertEqual(sf.FAMILY_NAMES, tuple(sf.SOURCE_FAMILIES))
        for name in sf.FAMILY_NAMES:
            self.assertTrue(sf.SOURCE_FAMILIES[name])

    def test_select_families_aggregates_intention_source_types(self):
        intentions = [
            intent("solve_problem", source_types=("development", "open_source")),
            intent("monitor_dependency", source_types=("home_automation", "development")),
        ]
        self.assertEqual(sf.select_families(intentions),
                         ("development", "open_source", "home_automation"))

    def test_no_intentions_selects_nothing(self):
        self.assertEqual(sf.select_families([]), ())

    def test_unknown_source_type_is_dropped(self):
        intentions = [intent("x", source_types=("not_a_family", "development"))]
        self.assertEqual(sf.select_families(intentions), ("development",))

    def test_family_tags_match_planner_source_types(self):
        # Every source_type a planner can emit resolves to a real family.
        from personalization.discovery_planner import _INTENTION_SPEC
        for spec in _INTENTION_SPEC.values():
            for family in spec[2]:
                self.assertIn(family, sf.SOURCE_FAMILIES)


if __name__ == "__main__":
    unittest.main()
