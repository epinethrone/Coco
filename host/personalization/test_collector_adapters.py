"""Read-only provider contracts exercised with fictional mail summaries."""
import json
import sys
import unittest
from datetime import datetime, timezone
from types import ModuleType, SimpleNamespace
from unittest.mock import Mock, patch

from host.personalization import collector_adapters as adapters
from personalization import mail_understanding, mcp_collectors as mc

NOW = datetime(2027, 1, 15, 8, tzinfo=timezone.utc)


def icloud_page(rows, *, offset=0, total=None, complete=True):
    return dict(folder="INBOX", uidvalidity=91, offset=offset,
                returned=len(rows), total_matches=len(rows) if total is None else total,
                messages=rows, complete=complete)


def imap_row(uid, subject="Workshop update", **fields):
    return dict(uid=uid, subject=subject, date="Thu, 14 Jan 2027 18:25:00 +0100",
                **fields)


class MailAdapterTests(unittest.TestCase):
    def run_mail(self, provider, pages, *, limit=20, permit=lambda *_: True):
        calls = []
        pending = iter(pages)

        def native_call(server, tool, args):
            calls.append((server, tool, args))
            result = next(pending)
            if isinstance(result, Exception):
                raise result
            return result

        def transport(source, tool, args):
            return adapters.collect_mail(source, tool, args, call=native_call,
                                         authorize=permit, now=NOW)

        return mc.collect("mail", provider, transport, permit, limit=limit), calls

    def test_icloud_uses_inbox_metadata_and_preserves_time(self):
        row = imap_row(12, body="private body", cc=["private recipient"])
        result, calls = self.run_mail("personal-ro", [icloud_page([row])])
        self.assertEqual(calls, [("personal_ro", "icloud__mail_search_messages",
                                 dict(folder="INBOX", since_hours=168, limit=20, offset=0))])
        self.assertEqual(result.status, "ready")
        self.assertEqual(result.records[0].source_time, "2027-01-14T17:25:00.000Z")
        self.assertEqual(result.records[0].text, "# Workshop update")
        again, _ = self.run_mail("personal-ro", [icloud_page([dict(row, subject="Changed")])])
        self.assertEqual(result.records[0].key, again.records[0].key)
        replacement, _ = self.run_mail("personal-ro", [dict(icloud_page([row]), uidvalidity=92)])
        self.assertNotEqual(result.records[0].key, replacement.records[0].key)

    def test_paged_duplicates_and_malformed_rows_are_not_evidence(self):
        first = icloud_page([imap_row(12), imap_row(12)], total=4)
        second = icloud_page([{"subject": "No stable ID"}, imap_row(13)], offset=2, total=4)
        result, calls = self.run_mail("personal-ro", [first, second])
        self.assertEqual([call[2]["offset"] for call in calls], [0, 2])
        self.assertEqual((result.status, result.fetched, result.rejected), ("partial", 4, 2))
        self.assertEqual(len(result.records), 2)

    def test_checks_authority_before_each_page(self):
        checks = iter((True, True, False))
        result, calls = self.run_mail("personal-ro", [icloud_page([imap_row(12)], total=2)],
                                       permit=lambda *_: next(checks))
        self.assertEqual(len(calls), 1)
        self.assertEqual(result.status, "unavailable")
        self.assertFalse(result.records)
        denied, calls = self.run_mail("personal-ro", [], permit=lambda *_: False)
        self.assertEqual((denied.status, calls), ("ungranted", []))

    def test_distinguishes_failure_malformed_partial_and_empty(self):
        cases = [(OSError("transport down"), "unavailable"),
                 ({"unexpected": []}, "unavailable"),
                 (icloud_page([imap_row(12)], complete=False), "partial"),
                 (icloud_page([]), "empty")]
        for page, status in cases:
            with self.subTest(status=status):
                result, calls = self.run_mail("personal-ro", [page])
                self.assertEqual(result.status, status)
                self.assertEqual(len(calls), 1)

    def test_outlook_list_uses_iso_since_and_only_summary_fields(self):
        row = {"id": "opaque-graph-id", "subject": "Workshop notice",
               "receivedDateTime": "2027-01-14T09:00:00.124Z",
               "bodyPreview": "Registration closes on 2027-01-17",
               "body": {"content": "private full body"},
               "from": {"emailAddress": {"name": "Workshop", "address": "test@example.org"}}}
        result, calls = self.run_mail("outlook-mcp", [[row]], limit=1)
        self.assertEqual(calls, [("outlook", "outlook_list_messages",
                                 dict(folder="inbox", top=1, since="2027-01-08T08:00:00Z"))])
        self.assertEqual(result.status, "partial")  # Full page; no supported cursor.
        self.assertEqual(result.records[0].source_time, "2027-01-14T09:00:00.124Z")
        self.assertIn("Registration closes", result.records[0].text)
        self.assertNotIn("private full body", result.records[0].text)
        self.assertNotIn("test@example.org", result.records[0].text)
        invalid, _ = self.run_mail("outlook-mcp", [[dict(row, receivedDateTime="yesterday")]])
        self.assertEqual((invalid.status, invalid.rejected), ("partial", 1))
        self.assertFalse(invalid.records)


class NativeDispatchTests(unittest.TestCase):
    def test_scoped_discovery_checks_ownership_and_rechecks_grant(self):
        name = "mcp__personal_ro__icloud__contacts_list_birthdays"
        discover = Mock(return_value={name: {}})
        registry = Mock()
        registry.get_entry.return_value = SimpleNamespace(toolset="mcp-personal_ro")
        registry.dispatch.return_value = json.dumps({"result": {"birthdays": []}})
        schema = Mock(return_value=name)
        modules = {}
        for path, attributes in (
            ("tools", {}), ("tools.mcp", {}),
            ("tools.mcp.manager", {"discover_mcp_tools": discover}),
            ("tools.mcp.schema", {"mcp_prefixed_tool_name": schema}),
            ("tools.registry", {"registry": registry}),
        ):
            module = modules[path] = ModuleType(path)
            module.__dict__.update(attributes)
        with patch.dict(sys.modules, modules):
            def read(authorized):
                return adapters.call_hermes_read("personal_ro", "icloud__contacts_list_birthdays",
                                                 {"days": 7}, authorized=authorized)

            with self.assertRaises(PermissionError):
                read(lambda: False)
            discover.assert_not_called()
            with self.assertRaises(PermissionError):
                read(Mock(side_effect=[True, False]))
            registry.dispatch.assert_not_called()
            registry.get_entry.return_value = SimpleNamespace(toolset="mcp-other")
            with self.assertRaises(RuntimeError):
                read(lambda: True)
            registry.dispatch.assert_not_called()
            registry.get_entry.return_value = SimpleNamespace(toolset="mcp-personal_ro")
            self.assertEqual(read(lambda: True), {"birthdays": []})
            discover.assert_called_with(allowed_mcp_names=["personal_ro"])
            registry.dispatch.assert_called_once_with(name, {"days": 7})

    def test_envelope_rejects_errors_and_truncation(self):
        for payload in ({"error": "unavailable"}, {"result": [], "truncated": True},
                        {"result": {"error": "failed"}}, {"result": "not JSON"}):
            with self.subTest(payload=payload), self.assertRaises(ValueError):
                adapters._native_payload(json.dumps(payload))
        self.assertEqual(adapters._native_payload(json.dumps({
            "result": "summary", "structuredContent": {"result": [{"id": "fixture"}]},
        })), [{"id": "fixture"}])


class MetadataAdapterTests(unittest.TestCase):
    def collect(self, kind, page, *, limit=20, permit=lambda *_: True):
        calls = []
        pages = list(page) if type(page) is tuple else None

        def call(server, tool, args):
            calls.append((server, tool, args))
            result = pages.pop(0) if pages is not None else page
            if isinstance(result, Exception):
                raise result
            return result

        def transport(source, tool, args):
            common = dict(call=call, authorize=permit)
            if kind in ("calendar", "reminders"):
                return adapters.collect_agenda(kind, source, tool, args, now=NOW, **common)
            if kind == "messages":
                return adapters.collect_messages(source, tool, args, now=NOW, **common)
            read = {"contacts": adapters.collect_contacts, "notes": adapters.collect_notes}[kind]
            return read(source, tool, args, **common)

        return mc.collect(kind, "personal-ro", transport, permit, limit=limit), calls

    @patch.dict("os.environ", {"TZ": "Europe/Amsterdam"})
    def test_calendar_keeps_distinct_recurrence_occurrences(self):
        row = dict(uid="series", calendar="Work", summary="Review", recurring=True,
                   start="2027-01-16", recurrence_id="2027-01-16")
        later = dict(row, start="2027-01-19T13:00:00+01:00", recurrence_id="2027-01-18")
        result, calls = self.collect("calendar", dict(events=[row, later], total=2,
                                                       complete=True, series_not_expanded=1))
        self.assertEqual(calls, [("personal_ro", "icloud__calendar_list_events", dict(
            start="2027-01-15T08:00:00+00:00", end="2027-01-22T08:00:00+00:00",
            fields="summary", limit=20))])
        self.assertEqual(result.status, "partial")
        self.assertEqual([r.source_time for r in result.records], [None, None])
        self.assertEqual([r.occurred_at for r in result.records],
                         ["2027-01-16T00:00:00+01:00", "2027-01-19T13:00:00+01:00"])
        self.assertNotEqual(result.records[0].key, result.records[1].key)

    def test_reminders_omit_completed_and_private_notes(self):
        # Issue #202: a completed reminder is a resolution, not a reject.
        # The active read stays metadata-bounded; a second completed read
        # (grant re-checked) supplies explicit completions to withdraw.
        row = dict(id="r1", title="Bring adapter", due="2027-01-16T11:00:00+01:00",
                   notes="private detail")
        done = dict(id="r2", title="Old task", completed=True,
                    notes="private detail")
        result, calls = self.collect("reminders", (
            dict(count=1, complete=True, reminders=[row]),
            dict(count=1, complete=True, reminders=[done])))
        self.assertEqual(calls, [("personal_ro", "icloud__reminders_list_reminders",
                                  dict(limit=20, completed="no")),
                                 ("personal_ro", "icloud__reminders_list_reminders",
                                  dict(limit=20, completed="only"))])
        self.assertEqual((result.status, result.rejected), ("ready", 0))
        self.assertEqual(len(result.records), 1)
        self.assertEqual(len(result.resolved_keys), 1)
        self.assertNotEqual(result.resolved_keys[0], result.records[0].key)
        self.assertNotIn("private detail", result.records[0].text)

    def test_completed_reminder_resolves_same_record_key(self):
        row = dict(id="r1", title="Bring adapter", due="2027-01-16T11:00:00+01:00")
        active, _ = self.collect("reminders", (
            dict(count=1, complete=True, reminders=[row]),
            dict(count=0, complete=True, reminders=[])))
        done, _ = self.collect("reminders", (
            dict(count=0, complete=True, reminders=[]),
            dict(count=1, complete=True,
                 reminders=[dict(row, completed=True)])))
        self.assertEqual(done.records, ())
        self.assertEqual(done.resolved_keys, (active.records[0].key,))

    def test_completed_read_failure_keeps_active_and_is_partial(self):
        row = dict(id="r1", title="Bring adapter", due="2027-01-16T11:00:00+01:00")
        result, calls = self.collect("reminders", (
            dict(count=1, complete=True, reminders=[row]),
            OSError("completed view unavailable")))
        self.assertEqual(len(calls), 2)
        self.assertEqual(result.status, "partial")
        self.assertEqual(len(result.records), 1)
        self.assertEqual(result.resolved_keys, ())

    def test_cancelled_calendar_event_resolves_not_rejected(self):
        row = dict(uid="e1", calendar="Work", summary="Review",
                   start="2027-01-16T13:00:00+01:00")
        active, _ = self.collect("calendar", dict(
            events=[row], total=1, complete=True))
        cancelled, _ = self.collect("calendar", dict(
            events=[dict(row, status="cancelled")], total=1, complete=True))
        self.assertEqual(cancelled.records, ())
        self.assertEqual(cancelled.rejected, 0)
        self.assertEqual(cancelled.resolved_keys, (active.records[0].key,))

    def test_whatsapp_follow_up_descoped_no_waiting_state(self):
        # Issue #202 decision: the metadata-only WhatsApp transport cannot
        # confirm a waiting state (direction is bundled with the message
        # body and direction alone never confirms waiting), so messaging
        # follow-up generation is descoped for this adapter. Evidence is
        # neutral recent-thread only; no artificial waiting post.
        row = dict(jid="example@lid", name="Workshop contact",
                   last_message_time="2027-01-14T10:00:00Z")
        result, _ = self.collect("messages", [row])
        self.assertIn("Recent thread", result.records[0].text)
        self.assertNotIn("waiting", result.records[0].text.casefold())
        self.assertNotIn("awaiting", result.records[0].text.casefold())
        self.assertFalse(any(c.detail.get("awaiting_reply")
                             for c in result.cues))

    def test_notes_do_not_search_bodies_or_persist_other_fields(self):
        row = dict(id="n1", title="Bench plan", modified="2027-01-14T11:00:00+01:00",
                   body="private body", folder="private folder")
        result, calls = self.collect("notes", dict(count=1, notes=[row]), limit=1)
        self.assertEqual(calls, [("personal_ro", "icloud__notes_list_notes",
                                 dict(limit=1, search_body=False))])
        self.assertEqual(result.status, "partial")
        self.assertEqual(result.records[0].text, "# Bench plan")
        self.assertEqual(result.records[0].source_time, "2027-01-14T10:00:00.000Z")

    def test_whatsapp_has_no_text_or_groups_and_empty_is_ambiguous(self):
        row = dict(jid="example@lid", name="Workshop contact",
                   last_message_time="2027-01-14T10:00:00Z")
        result, calls = self.collect("messages", [row, dict(row, jid="group@g.us")])
        self.assertEqual(calls, [("personal_ro", "whatsapp__list_chats", dict(
            limit=20, page=0, sort_by="last_active", include_groups=False,
            include_last_message=False))])
        self.assertEqual((result.status, result.rejected), ("partial", 1))
        self.assertNotIn("waiting", result.records[0].text)
        self.assertEqual(self.collect("messages", [])[0].status, "partial")
        self.assertEqual(self.collect("messages", [dict(row, last_message="unexpected")])[0].status,
                         "unavailable")

    def test_birthdays_keep_month_day_only_and_are_grant_gated(self):
        row = dict(uid="opaque-card", name="Fictional Contact", date="2027-01-16",
                   days_until=1, turns=23, has_email=True)
        page = {"from": "2027-01-15", "days": 7, "count": 2, "birthdays": [row, row]}
        result, calls = self.collect("contacts", page, limit=1)
        self.assertEqual(calls, [("personal_ro", "icloud__contacts_list_birthdays", dict(days=7))])
        self.assertEqual(result.status, "partial")
        self.assertEqual(len(result.records), 1)
        self.assertIn("Fictional Contact 01-16", result.records[0].text)
        self.assertNotIn("2027", result.records[0].text)
        self.assertNotIn("opaque-card", result.records[0].text)
        self.assertIsNone(result.records[0].source_time)
        self.assertEqual(self.collect("contacts", page, permit=lambda *_: False)[1], [])
        self.assertEqual(self.collect("contacts", dict(page, count=3))[0].status, "unavailable")


class MailUnderstandingTests(unittest.TestCase):
    def run_mail(self, provider, pages, *, limit=20, permit=lambda *_: True):
        calls = []
        pending = iter(pages)

        def native_call(server, tool, args):
            calls.append((server, tool, args))
            result = next(pending)
            if isinstance(result, Exception):
                raise result
            return result

        def transport(source, tool, args):
            return adapters.collect_mail(source, tool, args, call=native_call,
                                         authorize=permit, now=NOW)

        return mc.collect("mail", provider, transport, permit, limit=limit), calls

    def test_classify_distinguishes_vacancy_from_promotional(self):
        self.assertEqual(mail_understanding.classify_mail(
            "Vacancy: Senior Software Engineer", "", "We are hiring in Utrecht."),
            "vacancy")
        self.assertIsNone(mail_understanding.classify_mail(
            "Weekly Newsletter", "", "50% off everything this week."))
        self.assertIsNone(mail_understanding.classify_mail(
            "Quick question", "", "Just checking in about the project."))

    def test_vacancy_facts_are_extracted_and_rendered(self):
        body = ("Role: Senior Software Engineer\nLocation: Utrecht\n"
                "Hours: 32 hours per week\nApply by 2027-01-20")
        facts = mail_understanding.extract_facts(
            "vacancy", body, subject="Vacancy: Senior Software Engineer")
        self.assertEqual(facts["role"], "Senior Software Engineer")
        self.assertEqual(facts["location"], "Utrecht")
        self.assertEqual(facts["hours"], "32 hours per week")
        self.assertEqual(facts["deadline"], "2027-01-20")
        rendered = mail_understanding.render_facts(
            "vacancy", facts, "Vacancy: Senior Software Engineer")
        self.assertIn("Role: Senior Software Engineer", rendered)
        self.assertIn("Application deadline: 2027-01-20", rendered)

    def test_collect_mail_reads_candidate_body_and_keeps_promotional_summary(self):
        vacancy_row = imap_row(12, subject="Vacancy: Senior Software Engineer")
        body_page = {"uid": 12, "folder": "INBOX", "uidvalidity": 91,
                     "text": "Role: Senior Software Engineer\nLocation: Utrecht\n"
                             "Hours: 32 hours per week\nApply by 2027-01-20"}
        result, calls = self.run_mail("personal-ro", [icloud_page([vacancy_row]), body_page])
        self.assertEqual(len(calls), 2)
        self.assertEqual(calls[1][:2], ("personal_ro", "icloud__mail_get_message"))
        self.assertEqual(calls[1][2], dict(folder="INBOX", uid=12, uidvalidity=91))
        self.assertIn("Role: Senior Software Engineer", result.records[0].text)
        self.assertIn("Application deadline: 2027-01-20", result.records[0].text)
        self.assertNotIn("Apply by", result.records[0].text)

        promo_row = imap_row(13, subject="Weekly Newsletter")
        promo_result, promo_calls = self.run_mail("personal-ro", [icloud_page([promo_row])])
        self.assertEqual(len(promo_calls), 1)
        self.assertEqual(promo_result.records[0].text, "# Weekly Newsletter")

    def test_candidate_body_failure_keeps_summary(self):
        row = imap_row(12, subject="Vacancy: Senior Software Engineer")
        result, calls = self.run_mail("personal-ro", [icloud_page([row]), OSError("down")])
        self.assertEqual(len(calls), 2)
        self.assertEqual(result.records[0].text, "# Vacancy: Senior Software Engineer")


class MessageInferenceTests(unittest.TestCase):
    def test_direction_alone_does_not_infer_waiting(self):
        # A final outgoing thank-you must not create a waiting-for-reply post.
        outbound = mc._extract_messages(dict(person="Workshop contact",
                                             last_direction="outbound",
                                             last_at="2027-01-14T10:00:00Z"))
        self.assertIn("Recent outbound", outbound[0])
        self.assertNotIn("waiting", outbound[0].casefold())
        self.assertNotIn("hasn't replied", outbound[0].casefold())
        # An inbound message is not a waiting-for-answer either.
        inbound = mc._extract_messages(dict(person="Workshop contact",
                                            direction="inbound",
                                            last_at="2027-01-14T10:00:00Z"))
        self.assertIn("Recent inbound", inbound[0])
        self.assertNotIn("waiting", inbound[0].casefold())

    def test_follow_up_only_from_confirmed_waiting_state(self):
        awaiting = mc._extract_messages(dict(person="Workshop contact",
                                             state="awaiting_reply",
                                             waiting_since="2027-01-14T10:00:00Z"))
        self.assertIn("Awaiting reply", awaiting[0])
        self.assertIn("no follow-up", mc._extract_messages(
            dict(person="Workshop contact", state="response_received"))[0])
        self.assertIn("no follow-up", mc._extract_messages(
            dict(person="Workshop contact", state="resolved"))[0])

    def test_unknown_state_stays_neutral(self):
        unknown = mc._extract_messages(dict(person="Workshop contact",
                                            last_at="2027-01-14T10:00:00Z"))
        self.assertIn("Recent thread", unknown[0])
        self.assertNotIn("waiting", unknown[0].casefold())
