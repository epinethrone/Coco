"""Feed semantics: seeds are not posts.

Synthetic owners only. A calendar/reminder/mail entry must never come
back as a post; the same fact from two sources is one post at most
(and zero when it is only the entry); a seed joined to an external
development is a synthesised post with the join stated; seed queries
are privacy-screened and localised from the owner's own place signal.
"""
import unittest
from unittest.mock import patch

from personalization import feed_discovery, feed_semantics, specificity

NOW = 1800000000000          # 2027-01-15T08:00:00Z
HOUR = 3600000


def record(rid, category, text):
    return dict(record_id=rid, revision="v1", category=category,
                web=False, text=text, source_time=None)


CALENDAR = record("cal1", "calendar",
                  "# Pay Acme instalment\n"
                  "Pay Acme instalment due 2027-01-20.")
REMINDER = record("rem1", "calendar",
                  "# Acme instalment\n"
                  "Reminder: Acme instalment due Friday.")
MAIL = record("mail1", "email",
              "Acme: your instalment payment is due 2027-01-20.")


class RestatementGuardTests(unittest.TestCase):
    def test_calendar_and_reminder_copies_rejected(self):
        self.assertTrue(feed_semantics.is_restatement(
            "Pay Acme instalment",
            "Your Acme instalment is due 2027-01-20.", [CALENDAR]))
        self.assertTrue(feed_semantics.is_restatement(
            "Acme instalment due Friday",
            "Reminder: pay the Acme instalment.", [REMINDER]))
        self.assertTrue(feed_semantics.is_restatement(
            "Acme instalment payment due",
            "Acme says your instalment payment is due 2027-01-20.",
            [MAIL]))

    def test_reworded_copy_still_rejected(self):
        # Synonyms and boilerplate are not new information.
        self.assertTrue(feed_semantics.is_restatement(
            "Acme payment coming up",
            "Coming up soon: the Acme instalment payment.",
            [CALENDAR, REMINDER]))

    def test_external_development_join_is_not_restatement(self):
        self.assertFalse(feed_semantics.is_restatement(
            "Acme lowers late fees for instalment customers",
            "Acme announced lower late fees and a hardship pause "
            "option, which changes the cost of missing a payment.",
            [CALENDAR], external=True))

    def test_cross_record_synthesis_with_new_content_passes(self):
        notes = record("n1", "notes",
                       "Comparing dental insurance policies before "
                       "choosing. Cheapest premium matters most.")
        self.assertFalse(feed_semantics.is_restatement(
            "Dental cover compared: premium gap is the deciding factor",
            "Of the policies in your notes, the cheaper premium "
            "excludes hygienist visits, so the saving disappears if "
            "you keep twice-yearly cleanings; the mid-priced policy "
            "covers both and costs less over a year of treatment.",
            [notes, CALENDAR]))


class DedupTests(unittest.TestCase):
    def test_same_fact_calendar_and_reminder_one_post_max(self):
        items = [
            dict(title="Acme changes instalment terms",
                 semanticSubject="Acme instalment"),
            dict(title="Pay Acme instalment",
                 semanticSubject="Acme instalment payment"),
            dict(title="Harborlight editor gains offline sync",
                 semanticSubject="Harborlight release"),
        ]
        kept, dropped = feed_semantics.dedupe_items(items)
        self.assertEqual(dropped, 1)
        self.assertEqual([i["title"] for i in kept],
                         ["Acme changes instalment terms",
                          "Harborlight editor gains offline sync"])


class SeedDiscoveryTests(unittest.TestCase):
    def signals(self):
        records = [
            record("n1", "notes",
                   "Ana lives in Lisbon. Choosing health insurance "
                   "before year end."),
            CALENDAR,
        ]
        signals = specificity.extract_signals(records, now_ms=NOW)
        return signals + feed_semantics.derived_entity_signals(signals)

    def test_deadline_seed_derives_entity_and_queries(self):
        signals = self.signals()
        self.assertIn("Acme", [s.label for s in signals
                               if s.kind == "entity"])
        queries = feed_semantics.seed_queries(signals)
        self.assertIn("latest developments: Acme", queries)
        self.assertTrue(any("in Lisbon" in q for q in queries), queries)
        blob = " ".join(queries)
        self.assertNotIn("2027", blob)       # no dates leave the host
        self.assertNotIn("instalment due", blob)

    def test_private_seed_never_queries(self):
        signals = [specificity.Signal(
            "bijstand uitkering deadline", "deadline", 0.9, 0.9,
            {"due": "2027-01-20"}, ("x1", "v1"), "")]
        self.assertEqual(feed_semantics.seed_queries(signals), [])

    def test_seed_queries_drive_discovery_and_join(self):
        signals = self.signals()
        queries_seen = []

        def retriever(query, limit):
            queries_seen.append(query)
            return [feed_discovery.DiscoveryCandidate(
                "Acme lowers late fees for instalment customers",
                "Acme announced lower late fees and a hardship pause "
                "option for instalment customers this week.",
                "https://example.org/acme-fees", "Example News",
                NOW - 2 * HOUR)]

        profile = specificity.profile_from_signals(signals)
        mode, picked, _rejected = feed_discovery.discovery_candidates(
            profile, "", retriever, now_ms=NOW, signals=signals,
            seed_queries=feed_semantics.seed_queries(signals))
        self.assertEqual(mode, "discovery")
        self.assertTrue(any("health insurance" in q for q in queries_seen), queries_seen)
        self.assertFalse(any("Acme" in q or "Lisbon" in q for q in queries_seen))
        self.assertEqual(len(picked), 1)
        assessed = specificity.assess(
            picked[0].headline + " " + picked[0].summary, signals,
            now_ms=NOW)
        self.assertFalse(assessed["generic"])
        join = feed_semantics.join_sentence(assessed["matched"])
        self.assertIn("Acme instalment", join)
        self.assertIn("2027-01-20", join)

    @patch.dict("os.environ", {"COCO_FEED_REGION": "NL"})
    def test_seed_queries_include_trusted_site_scope(self):
        signals = [specificity.Signal(
            "zorgverzekering", "situation", 0.9, 0.9, {},
            ("x1", "v1"), "")]
        queries = feed_semantics.seed_queries(signals, limit=6)
        scoped = [q for q in queries if "site:" in q]
        self.assertTrue(scoped, queries)
        self.assertTrue(any("site:zorgwijzer.nl" in q
                            for q in scoped), scoped)
        for query in scoped:
            # Reviewed scopes strip cleanly for the privacy screen;
            # the remainder is the screened public topic only.
            self.assertFalse(feed_discovery.subject_is_private(
                feed_discovery.strip_site_scopes(query)), query)
        # An unreviewed site: token is never stripped and fails.
        self.assertTrue(feed_discovery.subject_is_private(
            feed_discovery.strip_site_scopes(
                "zorgverzekering site:evil.example.com")))

    def test_no_seed_queries_no_filler(self):
        # Nothing to discover from: local-only, zero candidates, and
        # composition publishes fewer/no posts rather than copies.
        mode, picked, _ = feed_discovery.discovery_candidates(
            specificity.profile_from_signals([]), "",
            lambda q, limit: [], now_ms=NOW, seed_queries=[])
        self.assertEqual((mode, picked), ("local_only", []))



class InternalDigestTests(unittest.TestCase):
    """Diary/vault/agent-memory summaries are not Feed posts."""

    DIARY = record("diary1", "vault",
                   "# Curator log 2026-11-24\n"
                   "Three new communication rules were enforced, the job "
                   "search timeline moved, and a repayment line was added.")
    DIARY2 = record("diary2", "vault",
                    "# Workshop log\nBenches were rearranged and the "
                    "session titles became readable.")

    def test_single_diary_record_digest_rejected_however_paraphrased(self):
        self.assertTrue(feed_semantics.is_internal_digest(
            "Curator log: rules, job search and repayment lines",
            "Professional communication protocols now apply, meeting "
            "preferences are tracked, and the application timeline "
            "shifted after the internship phase.", [self.DIARY]))

    def test_multi_diary_digest_rejected(self):
        self.assertTrue(feed_semantics.is_internal_digest(
            "Curator log and workshop log",
            "Three communication rules were enforced, the job search "
            "timeline moved, benches were rearranged and session "
            "titles became readable.", [self.DIARY, self.DIARY2]))

    def test_external_join_and_cross_record_synthesis_allowed(self):
        self.assertFalse(feed_semantics.is_internal_digest(
            "New studio opens nearby",
            "A studio opened two streets away.",
            [self.DIARY], external=True))
        # Diary joined to a live seed is a join, not a digest.
        self.assertFalse(feed_semantics.is_internal_digest(
            "Instalment meets the new rules",
            "The Acme instalment lands under the communication rules "
            "you set in November.", [self.DIARY, CALENDAR]))
        # Substantial content in none of the cited records: synthesis.
        self.assertFalse(feed_semantics.is_internal_digest(
            "A pattern across your logs",
            "Comparing both logs shows every rearrangement followed a "
            "missed professional message, which suggests scheduling "
            "reviews before applications rather than after them, "
            "especially on weekday mornings near the studio.",
            [self.DIARY, self.DIARY2]))

    def test_seed_only_is_not_internal_digest(self):
        self.assertFalse(feed_semantics.is_internal_digest(
            "Pay Acme instalment", "Due 2027-01-20.", [CALENDAR]))
        self.assertFalse(feed_semantics.is_internal_digest(
            "Anything", "Ungrounded.", []))

if __name__ == "__main__":
    unittest.main()
