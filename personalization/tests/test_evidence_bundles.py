"""Tests for personalization.evidence_bundles."""
import unittest

from personalization import evidence_bundles as eb


def rec(rid, category, *, text="", source="s", source_time=None, **fields):
    record = dict(record_id=rid, revision="r-" + rid, category=category,
                  text=text, source_time=source_time, occurred_at=None,
                  effective_at=None, due_at=None, expires_at=None,
                  source_id=source, grant_id="g", grant_revision="gr")
    record.update(fields)
    return record


class BundleTests(unittest.TestCase):
    def test_primary_is_most_recent_development(self):
        records = [
            rec("e2", "email", text="Fresh email", source_time="2027-01-16T09:00:00Z"),
            rec("e1", "email", text="Invoice due", source_time="2027-01-15T09:00:00Z"),
        ]
        bundle = eb.build_bundle(records)
        self.assertEqual(bundle["primary"]["record_id"], "e2")

    def test_single_record_candidate_stays_valid(self):
        records = [rec("e1", "email", text="One email")]
        bundle = eb.build_bundle(records)
        self.assertEqual(bundle["primary"]["record_id"], "e1")
        self.assertEqual(bundle["context"], [])
        self.assertEqual(bundle["references"], [dict(
            record_id="e1", revision="r-e1", source_id="s", grant_id="g",
            grant_revision="gr")])

    def test_context_relationship_constraint_classified(self):
        records = [
            rec("e1", "email", text="Meet on Friday"),
            rec("n1", "notes", text="I prefer quiet places."),
            rec("c1", "contacts", text="Alex, mentor"),
            rec("k1", "calendar", text="Deadline", due_at="2027-02-01T09:00:00Z"),
        ]
        bundle = eb.build_bundle(records)
        self.assertEqual(bundle["primary"]["record_id"], "e1")
        self.assertEqual([r["record_id"] for r in bundle["context"]], ["n1"])
        self.assertEqual([r["record_id"] for r in bundle["relationship"]], ["c1"])
        self.assertEqual([r["record_id"] for r in bundle["constraint"]], ["k1"])

    def test_max_supporting_bounded(self):
        records = [
            rec("e1", "email", text="Dev"),
            rec("n1", "notes"), rec("n2", "notes"), rec("n3", "notes"),
            rec("n4", "notes"), rec("n5", "notes"),
        ]
        bundle = eb.build_bundle(records, max_supporting=3)
        self.assertEqual(len(bundle["context"]), 3)

    def test_resolving_marker_detected(self):
        records = [
            rec("e1", "email", text="Waiting for reply"),
            rec("e2", "email", text="Reminder completed, all done."),
        ]
        bundle = eb.build_bundle(records)
        self.assertEqual([r["record_id"] for r in bundle["resolving"]], ["e2"])

    def test_time_window_from_primary_temporal_fields(self):
        records = [rec("e1", "email", text="Offer", effective_at="2027-03-01T00:00:00Z",
                       due_at="2027-03-10T00:00:00Z")]
        bundle = eb.build_bundle(records)
        self.assertEqual(bundle["time_window"],
                         dict(start="2027-03-01T00:00:00Z", end="2027-03-10T00:00:00Z"))

    def test_no_development_folds_context_into_single_bundle(self):
        records = [rec("n1", "notes", text="A note")]
        bundles = eb.build_bundles(records)
        self.assertEqual(len(bundles), 1)
        self.assertEqual(bundles[0]["primary"]["record_id"], "n1")

    def test_one_bundle_per_development(self):
        records = [
            rec("e1", "email"), rec("e2", "email"), rec("m1", "messaging"),
            rec("n1", "notes", text="context"),
        ]
        bundles = eb.build_bundles(records)
        self.assertEqual(len(bundles), 3)
        self.assertEqual([b["primary"]["record_id"] for b in bundles],
                         ["e1", "e2", "m1"])


if __name__ == "__main__":
    unittest.main()
