"""Temporal field separation."""

import unittest
from unittest.mock import patch

from personalization.mcp_collectors import _event_time, _temporal_fields, extract_records


class EventTimeTests(unittest.TestCase):
    def test_full_timestamp_is_preserved(self):
        self.assertEqual(_event_time("2027-01-17T10:00:00Z"),
                         "2027-01-17T10:00:00Z")
        self.assertEqual(_event_time("2027-01-17T13:00:00+01:00"),
                         "2027-01-17T13:00:00+01:00")

    @patch.dict("os.environ", {"TZ": "Europe/Amsterdam"})
    def test_bare_date_is_owner_local_not_utc(self):
        result = _event_time("2027-01-17")
        self.assertEqual(result, "2027-01-17T00:00:00+01:00")
        self.assertNotIn("Z", result)

    def test_invalid_values_return_none(self):
        for value in ("", "not a date", None, 12, "2027-02-30"):
            self.assertIsNone(_event_time(value))


class TemporalSeparationTests(unittest.TestCase):
    def test_calendar_event_date_is_occurred_not_activity(self):
        records, _, rejected = extract_records(
            "calendar", "personal-ro",
            {"events": [{"id": "e1", "title": "Review",
                         "start": "2027-10-01T10:00:00Z"}]})
        self.assertEqual(rejected, 0)
        record = records[0]
        # A meeting months away carries its date in occurred_at, never in the
        # activity time that drives recency.
        self.assertIsNone(record.source_time)
        self.assertEqual(record.occurred_at, "2027-10-01T10:00:00Z")
        self.assertEqual(record.due_at, "2027-10-01T10:00:00Z")

    @patch.dict("os.environ", {"TZ": "Europe/Amsterdam"})
    def test_reminder_due_is_due_not_activity(self):
        records, _, rejected = extract_records(
            "reminders", "personal-ro",
            {"reminders": [{"id": "r1", "title": "Bring adapter",
                            "due": "2027-01-17"}]})
        self.assertEqual(rejected, 0)
        record = records[0]
        self.assertIsNone(record.source_time)
        self.assertEqual(record.due_at, "2027-01-17T00:00:00+01:00")
        self.assertIsNone(record.occurred_at)

    def test_mail_date_is_activity(self):
        records, _, rejected = extract_records(
            "mail", "personal-ro",
            {"messages": [{"id": "m1", "subject": "Invoice",
                           "date": "2027-01-14T09:00:00Z"}]})
        self.assertEqual(rejected, 0)
        record = records[0]
        self.assertEqual(record.source_time, "2027-01-14T09:00:00Z")
        self.assertEqual(record.occurred_at, "2027-01-14T09:00:00Z")

    def test_calendar_does_not_crowd_out_mail_by_event_date(self):
        # The acceptance: a meeting ten months away must not crowd out a fresh
        # email simply because its event date is later. The email keeps a
        # recent activity time; the meeting has no activity time at all.
        meeting, _, _ = extract_records(
            "calendar", "personal-ro",
            {"events": [{"id": "e1", "title": "Review",
                         "start": "2027-10-01T10:00:00Z"}]})
        email, _, _ = extract_records(
            "mail", "personal-ro",
            {"messages": [{"id": "m1", "subject": "Invoice",
                           "date": "2027-01-14T09:00:00Z"}]})
        self.assertIsNone(meeting[0].source_time)
        self.assertEqual(email[0].source_time, "2027-01-14T09:00:00Z")


class TemporalFieldsHelperTests(unittest.TestCase):
    def test_calendar_normalized_row(self):
        raw = {"occurred_at": "2027-10-01T10:00:00Z", "source_time": None}
        activity, occurred, due, effective, expires = _temporal_fields("calendar", raw)
        self.assertIsNone(activity)
        self.assertEqual(occurred, "2027-10-01T10:00:00Z")
        self.assertEqual(due, "2027-10-01T10:00:00Z")

    def test_mail_uses_date_as_activity(self):
        activity, occurred, due, _, _ = _temporal_fields(
            "mail", {"date": "2027-01-14T09:00:00Z"})
        self.assertEqual(activity, "2027-01-14T09:00:00Z")
        self.assertEqual(occurred, "2027-01-14T09:00:00Z")
        self.assertIsNone(due)


if __name__ == "__main__":
    unittest.main()
