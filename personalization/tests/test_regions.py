"""The feed follows the host's country, never a built-in one."""

import re
import unittest
from unittest.mock import patch

from host.personalization import publisher_feeds, trusted_dating
from personalization import (feed_discovery, feed_semantics, regions,
                             specificity)

NOW = 1_800_000_000_000


def at(**env):
    return patch.dict("os.environ", {"COCO_FEED_REGION": "", **env})


def queries():
    signals = [specificity.Signal("dental insurance", "need", 0.9, 0.9),
               specificity.Signal("Lisbon", "place", 0.9, 0.9)]
    return feed_semantics.seed_queries(signals, limit=8)


class RegionTests(unittest.TestCase):
    def test_country_comes_from_the_time_zone(self):
        for zone, country in (("Europe/Amsterdam", "NL"),
                              ("America/Chicago", "US"), ("UTC", "")):
            with at(TZ=zone):
                self.assertEqual(regions.code(), country)
                self.assertEqual(regions.timezone_name(), zone)

    def test_setting_overrides_the_time_zone(self):
        with at(TZ="America/Chicago", COCO_FEED_REGION="nl"):
            self.assertIs(regions.current(), regions.REGIONS["NL"])
        with at(TZ="Europe/Amsterdam", COCO_FEED_REGION="none"):
            self.assertIsNone(regions.current())

    def test_no_dutch_query_or_outlet_outside_the_netherlands(self):
        with at(TZ="America/Chicago"):
            found = queries() + [feed_discovery.site_scope_for("anything")]
            self.assertTrue(queries())
            for query in found:
                self.assertIsNone(re.search(
                    r"\.nl\b|nederland|evenementen|vergelijken|laatste",
                    query.lower()), query)
            self.assertNotIn("Health insurance", publisher_feeds.select_channels(
                [], evidence_texts=["health insurance premium health insurance"]))

    def test_every_query_outlet_can_be_dated(self):
        for site in sorted(regions.QUERY_SITES):
            self.assertIsNotNone(
                trusted_dating.outlet_for_host("www." + site)
                or trusted_dating.outlet_for_host(site), site)


if __name__ == "__main__":
    unittest.main()
