import os
from pathlib import Path
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import patch

from personalization.collector_primitives import (
    ReadFailure, bounded_catalog, granted_text, http_failure,
    memory_entries, transcript_slice, CollectionAccess, enroll_root, read_bound_text,
    verify_file_receipt, collect_memory, collect_documents, known_unsafe_withdrawals,
    verified_lineage, next_transcript_checkpoint, collect_conversations,
)


def row(i, role="tool", text="fixture", sid="s"):
    return dict(id=i, session_id=sid, role=role, timestamp=100+i, content=text, active=1, compacted=0)


def page(rows, cursor=None, sid="s", profile="p"):
    return dict(session_id=sid, profile=profile, messages=rows,
                pagination=dict(has_more=cursor is not None, next_cursor=cursor))


class Collectors(unittest.TestCase):
    def test_tool_heavy_window_and_no_repetition(self):
        calls = []
        rows = [row(i) for i in range(24)]
        rows += [row(25, "user", "I want to learn pottery."), row(26, "assistant",
                 "The local studio offers a beginner ceramics class.")]
        def get(path, query, budget, deadline):
            self.assertNotIn("offset", query)
            calls.append(query.get("before_cursor"))
            return 200, page(rows[:24], "older") if len(calls) == 1 else page(rows[24:])
        result = transcript_slice(get, lambda: True, lambda _: {"s"}, "p", "s")
        self.assertEqual(calls, [None, "older"])
        self.assertEqual(result.scanned, 26)
        self.assertEqual(result.excluded, 24)
        self.assertEqual([r[2] for r in result.messages], ["user", "assistant"])
        self.assertFalse(result.has_more)

    def test_unkeyed_rows_are_excluded_without_fabricated_withdrawal(self):
        rows = [row(0), row(-1, "user", "Invalid identity"),
                dict(row(3, "user", "Invalid uid"), message_uid="bad uid"),
                row(4, "user", "A valid user message")]
        result = transcript_slice(lambda *args: (200, page(rows)), lambda: True,
                                  lambda _: {"s"}, "p", "s")
        self.assertEqual(result.scanned, 4)
        self.assertEqual(result.excluded, 3)
        self.assertEqual(result.unkeyed_excluded, 3)
        self.assertEqual(result.observed_keys, (("row", "s", 4),))
        self.assertEqual(result.rejected, ())
        self.assertEqual([r[1] for r in result.messages], [4])

    def test_pinned_overflow(self):
        rows = [dict(id=str(i), profile="p", pinned=i >= 24, archived=False) for i in range(30)]
        ids, partial = bounded_catalog(dict(sessions=rows + [rows[-1]]), "p")
        self.assertEqual(len(ids), 30)
        self.assertFalse(partial)
        with self.assertRaises(ReadFailure):
            bounded_catalog(dict(sessions=rows + [dict(id="bad", profile="q")]), "p")

    def test_opaque_cursor_append_and_resume(self):
        data = [row(i, "user", f"Interest {i}") for i in range(1, 5)]
        def get(path, query, budget, deadline):
            before = int(query.get("before_cursor", "100"))
            limit = int(query["limit"])
            eligible = [r for r in reversed(data) if r["id"] < before]
            selected = eligible[:limit]
            return 200, page(selected, str(selected[-1]["id"]) if len(eligible) > limit else None)
        first = transcript_slice(get, lambda: True, lambda _: {"s"}, "p", "s", max_records=2)
        data.append(row(5, "user", "New message"))
        second = transcript_slice(get, lambda: True, lambda _: {"s"}, "p", "s",
                                  before_cursor=first.before_cursor, max_records=2)
        self.assertEqual([r[1] for r in first.messages + second.messages], [4, 3, 2, 1])

    def test_lineage_and_cross_profile(self):
        def get(*args):
            return 200, page([row(1, "user", "A continued conversation", "child")], sid="child")
        result = transcript_slice(get, lambda: True, lambda _: {"s", "child"}, "p", "s")
        self.assertEqual(result.messages[0][0], "child")
        with self.assertRaises(ReadFailure):
            transcript_slice(get, lambda: True, lambda _: {"s"}, "p", "s")
        with self.assertRaises(ReadFailure):
            transcript_slice(get, lambda: True, lambda _: {"s", "child"}, "other", "s")

    def test_cursor_cycle_and_revocation(self):
        def get(*args):
            return 200, page([row(1)], "same")
        with self.assertRaisesRegex(ReadFailure, "nonadvancing_cursor"):
            transcript_slice(get, lambda: True, lambda _: {"s"}, "p", "s", before_cursor="same")
        alive = True
        def revoke(*args):
            nonlocal alive
            alive = False
            return 200, page([row(1, "user", "A private fixture")])
        with self.assertRaisesRegex(ReadFailure, "authorization_revoked"):
            transcript_slice(revoke, lambda: alive, lambda _: {"s"}, "p", "s")

    def test_memory_preserves_paragraphs_and_excludes_individual_secret(self):
        self.assertEqual(memory_entries("First\n\nSecond\n§\npassword: fake-example\n§\nThird", enabled=True),
                         (("First\n\nSecond", "Third"), 1))
        self.assertEqual(memory_entries(" \n ", enabled=True), ((), 0))
        with self.assertRaisesRegex(ReadFailure, "memory_disabled"):
            memory_entries("fixture", enabled=False)

    def test_granted_text_formats_and_revocation(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "note.md").write_text("fictional note", encoding="utf-8")
            (root / "empty.md").touch()
            (root / "bad.md").write_bytes(b"\xff")
            (root / "binary.pdf").write_bytes(b"%PDF")
            (root / "credentials.md").write_text("not read")
            (root / "link.md").symlink_to(root / "note.md")
            fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
            try:
                self.assertEqual(granted_text(fd, "note.md", lambda: True)[0], "fictional note")
                self.assertEqual(granted_text(fd, "empty.md", lambda: True)[0], "")
                for name, reason in (("bad.md", "invalid_encoding"), ("binary.pdf", "unsupported_format"),
                                     ("credentials.md", "excluded_path"), ("link.md", "file_access_refused"),
                                     ("missing.md", "not_found")):
                    with self.assertRaisesRegex(ReadFailure, reason):
                        granted_text(fd, name, lambda: True)
                calls = iter((True, True, True, False))
                with self.assertRaisesRegex(ReadFailure, "authorization_revoked"):
                    granted_text(fd, "note.md", lambda: next(calls))
            finally:
                os.close(fd)

    def test_wire_visibility_and_identity(self):
        rows = [row(1, "user", "Active user text"),
                dict(row(2, "user", "Rewound text"), active=0),
                dict(row(3, "user", "Hidden summary"), display_content="Projected text"),
                dict(row(4, "assistant", "Substantive but truncated response that must not be used."), content_truncated=True)]
        result = transcript_slice(lambda *args: (200, page(rows)), lambda: True,
                                  lambda _: {"s"}, "p", "s")
        self.assertEqual([r[1] for r in result.messages], [1])
        self.assertEqual(result.excluded, 3)

    def test_total_page_budget_and_strict_authorization(self):
        calls = []
        def get(*args):
            calls.append(1)
            return 200, page([row(len(calls))], str(len(calls)))
        result = transcript_slice(get, lambda: True, lambda _: {"s"}, "p", "s", max_records=1)
        self.assertEqual(len(calls), 16)
        self.assertEqual(result.before_cursor, "16")
        self.assertTrue(result.has_more)
        with self.assertRaisesRegex(ReadFailure, "authorization_revoked"):
            transcript_slice(get, lambda: "yes", lambda _: {"s"}, "p", "s")
        self.assertEqual(len(calls), 16)

    def test_error_classification(self):
        self.assertTrue(http_failure(503).retryable)
        for status in (400, 401, 403, 404, 405, 501):
            self.assertFalse(http_failure(status).retryable)


def fixture_access(*, scope_changes=None, grant_changes=None, authorize=None, classify=None):
    scope = dict(installation_id="install", principal_id="account", profile_id="profile",
                 scope_id="scope", authorization_epoch=1)
    scope.update(scope_changes or {})
    grant = dict(id="grant", revision="r1", source_id="source", authorization_epoch=1,
                 operations=["read", "index"], state="active", expires_at=None,
                 adapter_id="adapter", provider_id="provider", purpose="personalization",
                 root_binding_id="root", allowed_sensitivity=["ordinary", "personal"])
    grant.update(grant_changes or {})
    return CollectionAccess(scope, grant, authorize or (lambda *a: True),
                            classify or (lambda *a: "personal"))


def fixture_root(access, root, kind):
    return enroll_root(access, str(root), kind, lambda *a: True)


class WorkerCollectorSeams(unittest.TestCase):
    def test_root_enrollment_grant_and_replacement(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve() / ".profile"
            root.mkdir(mode=0o700)
            (root / "note.md").write_text("fictional note", encoding="utf-8")
            access = fixture_access()
            with self.assertRaisesRegex(ReadFailure, "root_enrollment_denied"):
                enroll_root(access, str(root), "document", lambda *a: False)
            binding = fixture_root(access, root, "document")
            key = ("document", "note")
            resolve = lambda k: "note.md" if k == key else None
            body, receipt = read_bound_text(access, binding, key, resolve, kind="document")
            self.assertEqual(body, "fictional note")
            with self.assertRaisesRegex(ReadFailure, "root_grant_mismatch"):
                read_bound_text(fixture_access(grant_changes={"revision": "r2"}),
                                binding, key, resolve, kind="document")
            with self.assertRaisesRegex(ReadFailure, "root_grant_mismatch"):
                read_bound_text(fixture_access(scope_changes={"profile_id": "other"}),
                                binding, key, resolve, kind="document")
            with self.assertRaisesRegex(ReadFailure, "file_selection_changed"):
                verify_file_receipt(access, receipt, lambda _: "other.md")
            replacement = root / "new.md"
            replacement.write_text("changed", encoding="utf-8")
            replacement.replace(root / "note.md")
            with self.assertRaisesRegex(ReadFailure, "file_identity_changed"):
                verify_file_receipt(access, receipt, resolve)
            root.rename(root.with_name("old"))
            root.mkdir(mode=0o700)
            (root / "note.md").write_text("wrong root", encoding="utf-8")
            with self.assertRaisesRegex(ReadFailure, "root_replaced"):
                read_bound_text(access, binding, key, resolve, kind="document")

    def test_canonical_grant_fences(self):
        for changes in ({"purpose": "other"}, {"operations": ["read"]},
                        {"allowed_sensitivity": ["restricted"]}, {"state": "revoked"},
                        {"expires_at": "2000-01-01T00:00:00.000Z"}):
            with self.assertRaisesRegex(ReadFailure, "authorization_revoked"):
                fixture_access(grant_changes=changes)
        with self.assertRaisesRegex(ReadFailure, "scope_epoch_mismatch"):
            fixture_access(scope_changes={"authorization_epoch": 2})
        with self.assertRaisesRegex(ReadFailure, "authorization_revoked"):
            fixture_access(authorize=lambda *a: "yes")
        access = fixture_access(grant_changes={"allowed_sensitivity": ["ordinary"]})
        self.assertIsNone(access.permit(("document", "note"), "personal fixture"))

    def test_memory_occurrences_withdrawal_and_disabled(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            (root / "memories").mkdir()
            source = root / "memories" / "USER.md"
            source.write_text("same\n§\nsame\n§\nold record", encoding="utf-8")
            access = fixture_access()
            binding = fixture_root(access, root, "memory")
            first = collect_memory(access, binding, "user_memory", enabled=lambda _: True)
            self.assertEqual(first.status, "ready")
            self.assertEqual([r.text for r in first.records], ["same", "same", "old record"])
            self.assertNotEqual(first.records[0].key, first.records[1].key)
            known = tuple(r.key for r in first.records)
            source.write_text("same\n§\npassword: fake-example\n§\nnew record", encoding="utf-8")
            second = collect_memory(access, binding, "user_memory",
                                    enabled=lambda _: True, previous_keys=known)
            self.assertEqual(second.status, "partial")
            self.assertEqual(second.retrieved_count, 2)
            self.assertEqual([r.text for r in second.records], ["new record"])
            self.assertEqual(set(second.withdrawals), set(known[1:]))
            self.assertEqual(second.excluded, 1)
            with patch("personalization.collector_primitives.granted_text") as reader:
                disabled = collect_memory(access, binding, "user_memory",
                                          enabled=lambda _: False, previous_keys=known)
                reader.assert_not_called()
            self.assertEqual(disabled.status, "excluded")
            self.assertEqual(set(disabled.withdrawals), set(known))

    def test_mixed_vault_partial_and_known_unsafe_withdrawal(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            for name, body in (("good.md", "relevant note"), ("unsafe.md", "password: fake-example"),
                               ("denied.md", "should not be read"), ("empty.md", "")):
                (root / name).write_text(body, encoding="utf-8")
            (root / "bad.md").write_bytes(b"\xff")
            (root / "binary.pdf").write_bytes(b"%PDF")
            access = fixture_access(authorize=lambda scope, grant, op, key, sensitivity:
                                    key != ("document", "denied"))
            binding = fixture_root(access, root, "document")
            keys = ("good", "unsafe", "denied", "empty", "bad", "binary", "missing")
            paths = {("document", name): name+(".pdf" if name == "binary" else ".md") for name in keys}
            resolved = []
            def resolve(key):
                resolved.append(key)
                return paths[key]
            result = collect_documents(access, binding, "vault", keys, resolve_path=resolve,
                                       previous_keys=tuple(paths))
            self.assertEqual(result.status, "partial")
            self.assertEqual(result.retrieved_count, 1)
            self.assertEqual(result.excluded, 6)
            self.assertEqual([r.text for r in result.records], ["relevant note"])
            self.assertEqual(set(result.withdrawals), {("document", name) for name in
                             ("unsafe", "denied", "empty", "bad")})
            self.assertEqual(set(result.withheld), {("document", "binary"), ("document", "missing")})
            self.assertNotIn(("document", "denied"), resolved)
            self.assertIsNone(result.coverage_fields()["indexed_count"])
            self.assertIsNone(result.coverage_fields()["contributed_count"])

    def test_retryable_failure_preserves_last_good(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            access = fixture_access()
            binding = fixture_root(access, root, "document")
            key = ("document", "note")
            with patch("personalization.collector_primitives.read_bound_text",
                       side_effect=ReadFailure("temporary_file_failure", True)):
                result = collect_documents(access, binding, "vault", ("note",),
                                           resolve_path=lambda _: "note.md", previous_keys=(key,))
            self.assertEqual(result.status, "transient_error")
            self.assertTrue(result.retryable)
            self.assertIsNone(result.retrieved_count)
            self.assertEqual(result.withdrawals, ())
            self.assertEqual(result.withheld, ())

    def test_authorized_lineage_and_unsafe_record_resolution(self):
        chain = ("s", "child")
        rows = {sid: SimpleNamespace(session_id=sid, profile_name="p", archived=False, hidden=False)
                for sid in chain}
        store = SimpleNamespace(lineage=SimpleNamespace(
            current_segments=lambda _: {"s": "child"}, resume_lineage_ids=lambda _: chain),
            sessions=SimpleNamespace(get=rows.get))
        self.assertEqual(verified_lineage(store, "s", "p", lambda _: True), chain)
        with self.assertRaisesRegex(ReadFailure, "record_excluded"):
            verified_lineage(store, "s", "p", lambda sid: sid == "s")
        rows["child"].profile_name = "other"
        with self.assertRaisesRegex(ReadFailure, "profile_or_lineage_mismatch"):
            verified_lineage(store, "s", "p", lambda _: True)
        values = [row(1, "user", "password: fake-example"), row(2, "user", "permitted"),
                  dict(row(3, "user", "truncated"), content_truncated=True),
                  row(4, "user", "explicitly excluded")]
        result = transcript_slice(lambda *a: (200, page(values)), lambda: True, lambda _: {"s"},
                                  "p", "s", record_authorize=lambda key, _: key[-1] != 4)
        self.assertEqual([r[1] for r in result.messages], [2])
        self.assertEqual(known_unsafe_withdrawals(result.rejected,
                         (("row", "s", 1), ("row", "s", 3), ("row", "s", 4))),
                         (("row", "s", 1), ("row", "s", 4)))

    def test_head_and_backfill_checkpoints_are_independent(self):
        def window(ids, cursor=None):
            return transcript_slice(lambda *a: (200, page([row(i, "user", "fixture") for i in ids], cursor)),
                                    lambda: True, lambda _: {"s"}, "p", "s", max_records=len(ids))
        state = next_transcript_checkpoint(None, window([3, 4], "older"), lane="head",
                                           incarnation="inc", root="s")
        self.assertEqual(state.anchor, ("row", "s", 4))
        self.assertEqual(state.backfill_cursor, "older")
        pending = next_transcript_checkpoint(state, window([7, 8], "head-next"), lane="head",
                                             incarnation="inc", root="s")
        self.assertEqual(pending.anchor, state.anchor)
        self.assertEqual(pending.pending_head, ("row", "s", 8))
        finished = next_transcript_checkpoint(pending, window([4, 5, 6]), lane="head",
                                              incarnation="inc", root="s")
        self.assertEqual(finished.anchor, ("row", "s", 8))
        self.assertEqual(finished.backfill_cursor, "older")
        backfill = next_transcript_checkpoint(finished, window([1, 2]), lane="backfill",
                                              incarnation="inc", root="s")
        self.assertTrue(backfill.backfill_done)
        self.assertEqual(backfill.anchor, finished.anchor)
        missing = next_transcript_checkpoint(finished, window([9]), lane="head",
                                             incarnation="inc", root="s")
        self.assertTrue(missing.reconcile_required)
        self.assertEqual(missing.anchor, finished.anchor)
        with self.assertRaisesRegex(ReadFailure, "checkpoint_reconcile_required"):
            next_transcript_checkpoint(finished, window([9]), lane="head",
                                       incarnation="replacement", root="s")


class ConversationCollectionTests(unittest.TestCase):
    def _read(self, sessions, messages):
        rows = {sid: SimpleNamespace(session_id=sid, profile_name="p",
                                     archived=False, hidden=False)
                for sid in sessions}

        def get(path, query, budget, deadline):
            if path == "/api/sessions":
                return 200, {"sessions": [{"id": sid, "profile": "p",
                                           "archived": False, "hidden": False}
                                          for sid in sessions],
                             "total": len(sessions)}
            sid = path.split("/")[-2]  # /api/sessions/<sid>/messages
            return 200, page(messages.get(sid, []), None, sid=sid, profile="p")

        return SimpleNamespace(
            get=get,
            lineage=SimpleNamespace(
                current_segments=lambda keys: {k: k for k in keys},
                resume_lineage_ids=lambda target: (target,)),
            sessions=SimpleNamespace(get=rows.get))

    def test_messages_become_records_and_unsafe_rows_are_excluded(self):
        messages = {"s": [
            row(1, "tool", "tool call"),
            row(2, "user", "I am getting into modular synthesis lately."),
            row(3, "assistant", "Modular synthesis is a rich space for sound design."),
            row(4, "system", "system instruction"),
        ]}
        observation = collect_conversations(fixture_access(), self._read(["s"], messages), "p")
        self.assertEqual(observation.status, "ready")
        self.assertEqual(observation.reason, "conversation_retrieved")
        self.assertEqual(observation.scanned, 4)
        self.assertEqual(observation.excluded, 2)
        self.assertEqual([r.text.split(": ", 1)[0] for r in observation.records],
                         ["User", "Assistant"])
        self.assertTrue(any("modular synthesis" in r.text for r in observation.records))

    def test_record_keys_preserve_stable_source_identity(self):
        messages = {"s": [row(5, "user", "A newly discussed subject.")]}
        observation = collect_conversations(fixture_access(), self._read(["s"], messages), "p")
        self.assertEqual(len(observation.records), 1)
        self.assertEqual(observation.records[0].key, ("conversations", "row", "s", 5))
        self.assertEqual(observation.records[0].category, "conversation")
        self.assertEqual(observation.records[0].sensitivity, "personal")
        self.assertIsNotNone(observation.records[0].source_time)

    def test_no_sessions_yields_verified_empty(self):
        observation = collect_conversations(fixture_access(), self._read([], {}), "p")
        self.assertEqual(observation.status, "empty")
        self.assertEqual(observation.reason, "verified_empty")
        self.assertEqual(observation.records, ())

    def test_revoked_grant_fails_closed(self):
        alive = [True]

        def authorize(*args):
            return alive[0]

        messages = {"s": [row(6, "user", "A private fixture message.")]}
        read = self._read(["s"], messages)

        def revoke_get(path, query, budget, deadline):
            if path == "/api/sessions":
                alive[0] = False
                return 200, {"sessions": [{"id": "s", "profile": "p",
                                           "archived": False, "hidden": False}], "total": 1}
            return 200, page(messages.get("s", []), None, sid="s", profile="p")
        read.get = revoke_get
        with self.assertRaisesRegex(ReadFailure, "authorization_revoked"):
            collect_conversations(fixture_access(authorize=authorize), read, "p")


if __name__ == "__main__":
    unittest.main()
