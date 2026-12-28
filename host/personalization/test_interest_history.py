"""Interest inference: closed subjects, recurrence, live grants, no stored text."""
from datetime import datetime, timedelta, timezone
import json
import sqlite3
import unittest

from host.personalization import interest_history as history
from personalization.interest_topics import TOPICS

NOW = datetime(2027, 1, 15, tzinfo=timezone.utc)
NOW_MS = int(NOW.timestamp() * 1000)
WEEK = NOW_MS // history.WEEK_MS


def database():
    db = sqlite3.connect(":memory:")
    db.execute("CREATE TABLE source_grants(id,revision,state,expires_ms)")
    db.executemany("INSERT INTO source_grants VALUES(?,?,?,?)",
                   [("a", "1", "active", None), ("b", "1", "active", None),
                    ("gone", "1", "revoked", None), ("old", "1", "active", NOW_MS - 1)])
    history.ensure(db)
    return db


def add(db, topic, weeks_ago, grant="a", family="notes", text=None):
    for ago in weeks_ago:
        history._add(db, (grant, "1"), topic, family,
                     text or "%s-%s-%d" % (topic, family, ago), WEEK - ago)


class Interests(unittest.TestCase):
    def topics(self, db, now_ms=NOW_MS):
        return [row[0] for row in history.interests(db, now_ms)]

    def test_one_busy_week_is_not_an_interest(self):
        db = database()
        for index in range(30):
            add(db, "cycling", [0], text="ride %d" % index)
        add(db, "football", [0, 1])
        self.assertEqual(self.topics(db), [])

    def test_recurrence_across_weeks_or_sources_is(self):
        db = database()
        add(db, "cycling", [0, 3, 6, 9])
        add(db, "football", [0, 2])
        add(db, "football", [4], grant="b", family="calendar")
        self.assertEqual(set(self.topics(db)), {"cycling", "football"})

    def test_one_entry_on_repeat_is_not_an_interest(self):
        db = database()
        add(db, "business and startups", range(40), family="calendar", text="Shift")
        self.assertEqual(self.topics(db), [])

    def test_a_repeating_hobby_entry_stays_recent(self):
        db = database()
        add(db, "cycling", [60, 70, 80])
        before = history.interests(db, NOW_MS)
        add(db, "cycling", range(80, -1, -1), family="calendar", text="Club ride")
        after = history.interests(db, NOW_MS)
        self.assertEqual(before, [])
        self.assertEqual([row[0] for row in after], ["cycling"])

    def test_others_words_support_but_never_establish(self):
        db = database()
        add(db, "software development", range(60), family="document")
        add(db, "travel", range(20), family="received")
        add(db, "travel", range(20), family="document")
        self.assertEqual(self.topics(db), [])
        add(db, "cycling", [1], family="notes")
        self.assertEqual(self.topics(db), [])
        add(db, "cycling", [2, 5], family="document")
        self.assertEqual(self.topics(db), ["cycling"])

    def test_what_the_owner_did_outranks_a_pile_of_documents(self):
        db = database()
        add(db, "software development", range(60), family="document")
        add(db, "software development", [3], family="notes")
        add(db, "cycling", range(4), family="messages")
        self.assertEqual(self.topics(db), ["cycling", "software development"])

    def test_a_burst_in_one_week_is_one_sign(self):
        db = database()
        for index in range(12):
            add(db, "video games", [1], text="n%d" % index)
        add(db, "video games", [4, 8, 30])
        add(db, "cycling", [1, 4, 8, 9])
        self.assertEqual(self.topics(db), ["cycling", "video games"])

    def test_sent_mail_is_kept_apart_from_received(self):
        db = database()
        add(db, "cycling", [1], family="received", text="same subject")
        add(db, "cycling", [2], family="sent", text="same subject")
        add(db, "cycling", [3], family="received", text="same subject")
        self.assertEqual(db.execute("SELECT family FROM interest_evidence").fetchall(), [("sent",)])

    def test_ordinary_life_is_offered_but_never_an_interest(self):
        asked = []

        def run(request):
            asked.append(json.loads(request))
            return json.dumps(dict(labels=[
                dict(index=0, topic=history.ASIDE[0], role=history.ENGAGED[1]),
                dict(index=1, topic="cycling", role=history.ENGAGED[0])])).encode()
        found = history.classify([("calendar event", "Shift"), ("note", "Rode 80 km")], run=run)
        self.assertEqual(found, [None, "cycling"])
        self.assertLessEqual(set(history.ASIDE), set(asked[0]["topics"]))
        self.assertLessEqual(len(asked[0]["topics"]), 60)    # the model program's bound

    def test_revoked_or_expired_grants_stop_counting(self):
        db = database()
        add(db, "cycling", range(8), grant="gone")
        add(db, "football", range(8), grant="old")
        self.assertEqual(self.topics(db), [])

    def test_an_abandoned_interest_fades(self):
        db = database()
        add(db, "cycling", range(6))
        self.assertEqual(self.topics(db), ["cycling"])
        self.assertEqual(self.topics(db, NOW_MS + 700 * 86400000), [])

    def test_unknown_subjects_never_surface(self):
        db = database()
        add(db, "All", range(8))
        self.assertEqual(self.topics(db), [])


class Labels(unittest.TestCase):
    def classify(self, rows, count=3):
        return history.classify([("note", "x")] * count,
                                run=lambda request: json.dumps(dict(labels=rows)).encode())

    def test_only_engaged_roles_and_listed_subjects_count(self):
        own = history.ENGAGED[0]
        self.assertEqual(self.classify([
            dict(index=0, topic="cycling", role=own),
            dict(index=1, topic="cycling", role="errand, chore, shopping or appointment"),
            dict(index=2, topic="Water", role=own),
            dict(index=9, topic="cycling", role=own)]), ["cycling", None, None])

    def test_health_and_religion_are_not_subjects(self):
        self.assertFalse([t for t in TOPICS if any(
            word in t for word in ("health", "medic", "religio", "faith"))])


class Readers(unittest.TestCase):
    def test_messages_keep_only_what_the_owner_wrote(self):
        pages = ["[2027-01-10 10:00:02] Chat: Club From: Me: rode 90 km today\n"
                 "[2027-01-10 10:00:01] Chat: Club From: 31600000000: PRIVATE OTHER\n"
                 "[2027-01-10 10:00:00] Chat: Club From: Me: [sticker]", ""]
        entries = list(history._messages(lambda *_: pages.pop(0), NOW - timedelta(days=30)))
        self.assertEqual([entry[3] for entry in entries], ["rode 90 km today"])

    def test_documents_use_their_own_summary_and_date(self):
        about, written, body = history._document_parts(
            '---\ntags: [x]\ncreated: 2026-03-04\nsummary: "Choir notes"\n---\n# Log\n')
        self.assertEqual((about, body), ("Choir notes", "# Log\n"))
        self.assertEqual(datetime.fromtimestamp(written / 1000).date().isoformat(), "2026-03-04")
        self.assertEqual(history._document_parts("plain"), ("", None, "plain"))

    def test_bare_list_items_are_not_evidence(self):
        rows = [dict(id="1", title="Tomatoes"), dict(id="2", title="Cat litter"),
                dict(id="3", title="Finish the chapter twelve rewrite")]
        now = datetime.now(timezone.utc)

        def call(_server, _tool, args):
            return dict(reminders=rows if args["completed"] == "no" else [])
        entries = [e for e in history._reminders(call, now - timedelta(days=20)) if e]
        self.assertEqual([entry[3] for entry in entries], ["Finish the chapter twelve rewrite."])

    def test_bulk_mail_is_skipped(self):
        page = dict(total_matches=2, uidvalidity=1, messages=[
            dict(uid=1, date="2027-01-10T10:00:00+00:00", subject="SALE", unsubscribe=True),
            dict(uid=2, date="2027-01-10T10:00:00+00:00", subject="Choir rehearsal")])
        entries = list(history._icloud_mail(lambda *_: page, NOW - timedelta(days=30)))
        self.assertEqual({entry[3] for entry in entries}, {"Choir rehearsal"})

    def test_outlook_steps_forward_without_repeats(self):
        rows = [dict(id=str(i), subject="s%d" % i, bodyPreview="",
                     receivedDateTime="2026-%02d-%02dT00:00:00Z" % (1 + i // 28, 1 + i % 28))
                for i in range(300)]

        def call(_server, _tool, args):
            return [r for r in rows if r["receivedDateTime"] >= args["since"]][:200]
        entries = list(history._outlook_mail(call, datetime(2025, 12, 1, tzinfo=timezone.utc)))
        self.assertEqual(len(entries), 600)    # both folders, each row once
        self.assertEqual(len({entry[0] for entry in entries}), 600)

    def test_store_has_no_column_for_text(self):
        db = database()
        columns = {row[1] for table in ("interest_evidence", "interest_seen")
                   for row in db.execute("PRAGMA table_info(%s)" % table)}
        self.assertEqual(columns, {"topic", "grant_id", "grant_revision", "family",
                                   "text_key", "first_week", "last_week", "digest"})


if __name__ == "__main__":
    unittest.main()
