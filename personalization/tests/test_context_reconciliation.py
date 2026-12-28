"""Context reconciliation."""

import unittest

from personalization.conversation_signals import extract_conversation_signals
from personalization.context_reconciliation import (
    Reconciliation, reconcile_contexts,
)
from personalization.personal_context import EvidenceRef, derive_context

REF = EvidenceRef("conversations", ("conversations", "row", "s1", 1))
REF2 = EvidenceRef("conversations", ("conversations", "row", "s1", 2))


def ctx(text, *, now=None, ref=REF):
    return derive_context(extract_conversation_signals(text)[0],
                          evidence_refs=(ref,), now=now)


class AcceptanceTests(unittest.TestCase):
    def test_completed_project_does_not_recommend_restart(self):
        active = ctx("I'm building a note app.", now=1000)
        completed = ctx("I'm done with a note app.", now=2000, ref=REF2)
        self.assertEqual(active.state, "active")
        self.assertEqual(completed.state, "resolved")
        result = reconcile_contexts([active, completed])[0]
        self.assertEqual(result.context.state, "resolved")
        self.assertEqual(result.context.kind, "project")
        # The completion supersedes the earlier open record.
        self.assertIn(active, result.superseded)


class PrecedenceTests(unittest.TestCase):
    def test_newer_correction_supersedes_older(self):
        old = ctx("I'm considering a note app.", now=1000)
        new = ctx("I'm building a note app.", now=2000, ref=REF2)
        result = reconcile_contexts([old, new])[0]
        self.assertEqual(result.context.state, "active")
        self.assertEqual(result.context.kind, "project")

    def test_ownership_overrides_research(self):
        research = ctx("I'm considering a note app.", now=1000)
        owned = ctx("I'm going with a note app.", now=2000, ref=REF2)
        result = reconcile_contexts([research, owned])[0]
        self.assertEqual(result.context.kind, "decision")

    def test_rejection_blocks_renewed_suggestion(self):
        considering = ctx("I'm considering a note app.", now=1000)
        rejected = ctx("I don't want a note app.", now=2000, ref=REF2)
        result = reconcile_contexts([considering, rejected])[0]
        self.assertEqual(result.context.state, "rejected")

    def test_rejection_can_be_overridden_by_newer_material_change(self):
        # A material change (newer active use) overrides an older rejection.
        rejected = ctx("I don't want Obsidian.", now=1000)
        using = ctx("I use Obsidian.", now=2000, ref=REF2)
        result = reconcile_contexts([rejected, using])[0]
        self.assertEqual(result.context.state, "active")


class PreservationTests(unittest.TestCase):
    def test_superseded_records_are_preserved(self):
        active = ctx("I'm building a note app.", now=1000)
        completed = ctx("I'm done with a note app.", now=2000, ref=REF2)
        result = reconcile_contexts([active, completed])[0]
        self.assertEqual(result.superseded, (active,))
        # The evidence trail combines both records' references.
        refs = result.context.evidence_refs
        self.assertEqual({r.key for r in refs}, {REF.key, REF2.key})

    def test_single_record_is_unchanged(self):
        active = ctx("I'm building a note app.", now=1000)
        result = reconcile_contexts([active])[0]
        self.assertEqual(result.context, active)
        self.assertEqual(result.superseded, ())


class ContradictionTests(unittest.TestCase):
    def test_equal_recency_conflict_reduces_confidence(self):
        # Same recency, conflicting states: the terminal state wins but the
        # confidence is reduced (rule 6).
        active = ctx("I'm building a note app.", now=1000)
        rejected = ctx("I don't want a note app.", now=1000, ref=REF2)
        result = reconcile_contexts([active, rejected])[0]
        self.assertEqual(result.context.state, "rejected")
        self.assertLess(result.context.confidence, 1.0)

    def test_distinct_recency_no_confidence_reduction(self):
        active = ctx("I'm building a note app.", now=1000)
        completed = ctx("I'm done with a note app.", now=2000, ref=REF2)
        result = reconcile_contexts([active, completed])[0]
        self.assertEqual(result.context.confidence, 1.0)


class GroupingTests(unittest.TestCase):
    def test_different_subjects_stay_separate(self):
        spotify = ctx("I use Spotify.", now=1000)
        notion = ctx("I use Notion.", now=1000, ref=REF2)
        results = reconcile_contexts([spotify, notion])
        self.assertEqual(len(results), 2)

    def test_grouping_is_case_insensitive(self):
        a = ctx("I use Spotify.", now=1000)
        b = ctx("I use spotify.", now=2000, ref=REF2)
        results = reconcile_contexts([a, b])
        self.assertEqual(len(results), 1)
        self.assertEqual(results[0].context.state, "active")

    def test_empty_input(self):
        self.assertEqual(reconcile_contexts([]), ())

    def test_result_is_typed(self):
        active = ctx("I'm building a note app.", now=1000)
        result = reconcile_contexts([active])[0]
        self.assertIsInstance(result, Reconciliation)


if __name__ == "__main__":
    unittest.main()
