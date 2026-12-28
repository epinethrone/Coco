"""Model-join yield: seed+development pairing before the model call.

Regression suite for the 2026-12-20 live zero-yield runs. Root
cause: the model received one bundle per seed entry (calendar/
reminder/mail as "primary", unrelated context as "supporting"), the
native adapter never decoded seeds/repair, and greedy repair
retries were identical calls -- so restatements dominated and the
guard rejected everything. Dry/fixture runs published because the
fixture model reads the whole request and writes joins.

Synthetic profiles only; no network, live data or real model.
"""
import json
import unittest
from types import SimpleNamespace

from host.personalization import generation_pipeline as pipe
from personalization import feed_semantics, specificity

NOW = 1_800_000_000_000


def record(record_id, category, text, **extra):
    base = dict(record_id=record_id, revision="v1", category=category,
                text=text, web=False, source_time=None)
    base.update(extra)
    return base


SEED = record("c1", "calendar", "Pay Acme instalment due Friday",
              timely_agenda=True)
NOTE = record("n1", "notes",
              "Acme hardship pause covers two instalments for "
              "customers who ask before the due date, with no fee "
              "and no credit mark.")
NOTE2 = record("n2", "notes",
               "Acme instalment customers can move the payment date "
               "once a year; the new date applies from the next "
               "cycle and the amount stays the same.")
UNRELATED = record("n3", "notes",
                   "Workshop bench layout: joinery corner by the "
                   "window, finishing bench away from sawdust.")
MAIL = record("m1", "email",
              "Acme confirms your instalment plan: the hardship "
              "team can pause payments for two months if you reply "
              "to this message before Friday.")


class JoinPairTests(unittest.TestCase):
    def pairs(self, records, **kw):
        signals = specificity.extract_signals(records, now_ms=NOW)
        signals += feed_semantics.derived_entity_signals(signals)
        return feed_semantics.join_pairs(records, signals, **kw)

    def test_seed_paired_with_topical_development(self):
        pairs = self.pairs([SEED, UNRELATED, NOTE])
        self.assertEqual(len(pairs), 1)
        self.assertEqual(pairs[0]["seed"]["record_id"], "c1")
        self.assertEqual(pairs[0]["development"]["record_id"], "n1")
        self.assertIn("acme", pairs[0]["shared_topics"])

    def test_unpaired_seed_produces_no_pair(self):
        # Nothing adds information: no pair, never the entry alone.
        self.assertEqual(self.pairs([SEED, UNRELATED]), [])

    def test_reminder_twin_is_not_a_development(self):
        twin = record("r1", "calendar",
                      "Reminder: pay the Acme instalment on Friday")
        self.assertEqual(self.pairs([SEED, twin]), [])

    def test_cross_seed_mail_can_be_development(self):
        pairs = self.pairs([SEED, MAIL])
        self.assertEqual(len(pairs), 1)
        self.assertEqual(pairs[0]["development"]["record_id"], "m1")

    def test_alternate_rotates_development(self):
        records = [SEED, NOTE, NOTE2]
        first = self.pairs(records)
        rotated = self.pairs(records, alternate=True)
        self.assertEqual(len(first), 1)
        self.assertEqual(len(rotated), 1)
        self.assertNotEqual(first[0]["development"]["record_id"],
                            rotated[0]["development"]["record_id"])

    def test_web_records_never_paired(self):
        web = record("w1", "programme",
                     "Acme hardship pause covers two instalments for "
                     "customers who ask before the due date.",
                     web=True)
        self.assertEqual(self.pairs([SEED, web]), [])


    def test_weak_pair_declined_pre_model(self):
        # Two incidental shared words, no shared topic: the pair
        # that used to reach the model and be declined there.
        seed = record("c9", "calendar", "Workshop bench cleanup Saturday",
                      timely_agenda=True)
        note = record("n9", "notes",
                      "Bench hooks and workshop shelves hold clamps, "
                      "saws, planes, chisels, squares, levels, mallets "
                      "and marking gauges for joinery.")
        self.assertEqual(self.pairs([seed, note]), [])

    def test_retrospective_development_ranked_last(self):
        vault = record("v1", "vault",
                       "Acme instalment hardship pause diary entry "
                       "with many extra words about the phone call "
                       "and the letter and the waiting room.")
        pairs = self.pairs([SEED, vault, NOTE])
        self.assertEqual(pairs[0]["development"]["record_id"], "n1")

class RestatementJoinTests(unittest.TestCase):
    def test_honest_join_citing_both_is_not_restatement(self):
        # Paraphrasing seed+development has few tokens outside the
        # union; that used to score as a restatement.
        self.assertFalse(feed_semantics.is_restatement(
            "Acme hardship pause could cover this instalment",
            "Acme offers a hardship pause covering two instalments "
            "for customers who ask before the due date, with no "
            "fee. That connects to the instalment due Friday.",
            [SEED, NOTE]))

    def test_reworded_copy_with_twin_still_restatement(self):
        twin = record("r1", "calendar",
                      "Reminder: pay the Acme instalment on Friday")
        self.assertTrue(feed_semantics.is_restatement(
            "Acme instalment payment coming up",
            "Coming up: pay the Acme instalment due Friday.",
            [SEED, twin]))

    def test_seed_alone_still_restatement(self):
        self.assertTrue(feed_semantics.is_restatement(
            "Pay Acme instalment",
            "Your Acme instalment is due Friday.", [SEED]))


class BuildRequestTests(unittest.TestCase):
    def plan(self, records):
        return SimpleNamespace(surface="feed", evidence=records)

    def request(self, records, repair=None):
        raw = pipe.build_request(self.plan(records), 4, repair=repair)
        return json.loads(raw.decode("utf-8"))

    def test_pairs_present_and_bundle_leads_with_development(self):
        body = self.request([SEED, UNRELATED, NOTE])
        self.assertEqual(body["max_output_tokens"], 1800)
        self.assertEqual(len(body["join_pairs"]), 1)
        pair = body["join_pairs"][0]
        self.assertEqual(pair["seed"]["role"], "seed_not_a_post")
        self.assertEqual(pair["development"]["record_id"], "n1")
        primaries = [b["primary"]["record_id"] for b in body["bundles"]
                     if b["primary"]]
        self.assertIn("n1", primaries)
        self.assertNotIn("c1", primaries)   # seed never anchors

    def test_no_pair_no_seed_bundle(self):
        body = self.request([SEED, UNRELATED])
        self.assertEqual(body["join_pairs"], [])
        primaries = [b["primary"]["record_id"] for b in body["bundles"]
                     if b["primary"]]
        self.assertNotIn("c1", primaries)

    def test_repair_request_rotates_pairs(self):
        records = [SEED, NOTE, NOTE2]
        first = self.request(records)
        repair = dict(attempt_reason="guard_rejected_all_items",
                      rejected=[], rotate_pairs=True,
                      rejected_seed_ids=["c1"], instruction="join")
        second = self.request(records, repair=repair)
        self.assertNotEqual(
            first["join_pairs"][0]["development"]["record_id"],
            second["join_pairs"][0]["development"]["record_id"])
        self.assertEqual(second["repair"]["rejected_seed_ids"], ["c1"])


class GuardFeedbackTests(unittest.TestCase):
    def test_rejection_carries_seed_ids_and_rotation(self):
        plan = SimpleNamespace(evidence=[SEED, NOTE])
        payload = {"items": [dict(
            semanticSubject="Pay Acme instalment",
            semanticUpdate="Instalment due Friday",
            category="calendar", title="Pay Acme instalment",
            bodyMarkdown="Your Acme instalment is due Friday.",
            why="Acme instalment deadline in your calendar.",
            sources=[{"id": "c1", "revision": "v1"}], previews=[])]}
        accepted, repair = pipe._guard_feedback(plan, payload, 4)
        self.assertEqual(accepted, 0)
        self.assertTrue(repair["rotate_pairs"])
        self.assertEqual(repair["rejected_seed_ids"], ["c1"])


class GuardEnvelopeRepairTests(unittest.TestCase):
    def test_invalid_item_repairs_instead_of_dying(self):
        plan = SimpleNamespace(evidence=[SEED, NOTE])
        payload = {"items": [dict(
            semanticSubject="x", semanticUpdate="y", category="other",
            title="t", bodyMarkdown="b", why="w",
            sources=[{"id": "missing", "revision": "v1"}],
            previews=[])]}
        accepted, repair = pipe._guard_feedback(plan, payload, 4)
        self.assertEqual(accepted, 0)
        self.assertIsNotNone(repair)
        self.assertTrue(repair["rotate_pairs"])


class DeterministicJoinTests(unittest.TestCase):
    def items(self, records, covered=()):
        signals = specificity.extract_signals(records, now_ms=NOW)
        signals += feed_semantics.derived_entity_signals(signals)
        plan = SimpleNamespace(evidence=records)
        return pipe._deterministic_join_items(
            plan, signals, set(covered), now=NOW)

    def test_fallback_composes_join_citing_both(self):
        items = self.items([SEED, NOTE])
        self.assertEqual(len(items), 1)
        item = items[0]
        self.assertIn("hardship pause", item["bodyMarkdown"])
        self.assertIn("connects to", item["bodyMarkdown"])
        self.assertEqual({s["id"] for s in item["sources"]},
                         {"c1", "n1"})
        self.assertFalse(feed_semantics.is_restatement(
            item["title"], item["bodyMarkdown"], [SEED, NOTE]))

    def test_fallback_skips_covered_seed_and_cross_seed(self):
        self.assertEqual(self.items([SEED, NOTE], covered={"c1"}), [])
        # Mail excerpt as a post would hand the inbox back.
        self.assertEqual(self.items([SEED, MAIL]), [])

    def test_fallback_never_seed_alone(self):
        self.assertEqual(self.items([SEED, UNRELATED]), [])

    def test_fallback_never_excerpts_retrospective_record(self):
        diary = record("d1", "vault",
                       "--- created: 2026-12-13 room: diary --- "
                       "# Acme choice. Acme hardship pause covers two "
                       "instalments for customers who ask before the "
                       "due date, with no fee and no credit mark.")
        self.assertEqual(self.items([SEED, diary]), [])

    def test_fallback_strips_frontmatter_from_note(self):
        note = record("n9", "notes",
                      "---\ncreated: 2026-12-13\nroom: diary\n---\n"
                      "Acme hardship pause covers two instalments for "
                      "customers who ask before the due date, with no "
                      "fee and no credit mark.")
        items = self.items([SEED, note])
        self.assertEqual(len(items), 1)
        self.assertNotIn("created:", items[0]["title"])
        self.assertNotIn("room:", items[0]["bodyMarkdown"])


if __name__ == "__main__":
    unittest.main()
