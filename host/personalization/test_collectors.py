"""Collectors slice: MCP families, re-collection, admin, subscriptions.

Disposable ScopeStore, fake MCP transport, synthetic fixtures only.
No network, live data or settings are touched; verify_local /
admin_allowed are synthetic callbacks.
"""
import json
import os
import shutil
import sqlite3
import sys
import tempfile
import time
import unittest
from unittest.mock import patch
from datetime import datetime, timezone
from email.utils import format_datetime
from pathlib import Path
from types import SimpleNamespace

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

from host.personalization import admin
from host.personalization import generation as gen
from host.personalization import generation_pipeline as pipe
from host.personalization import generation_runtime as rt
from host.personalization import publication as pub
from host.personalization import publisher_feeds as pf
from host.personalization.coco_worker import (
    ScopeIdentity, ScopeStore, key_bytes)
from personalization import mcp_collectors as mc
from personalization import specificity

NOW = 1800000000000            # 2027-01-15T08:00:00Z, coherent clock
HOUR = 3600000
SYSTEM_PYTHON = os.path.realpath(sys.executable)
SANDBOX = sys.platform == "darwin" and os.path.exists(rt.SANDBOX_EXEC)

FIXTURE = r'''
import json, sys
req = json.loads(sys.stdin.buffer.read().decode("utf-8"))
items = []
for e in req.get("evidence", [])[:req["max_items"]]:
    head = [l.strip("# ").strip() for l in e["text"].splitlines() if l.strip()][0][:80]
    items.append({"semanticSubject": head, "semanticUpdate": "noted",
                  "category": "vault", "title": "Update: " + head,
                  "bodyMarkdown": "**Summary.** " + " ".join(e["text"].split())[:200],
                  "why": "Cited from an authorized note.",
                  "sources": [{"id": e["id"], "revision": e["revision"]}],
                  "previews": []})
print(json.dumps({"items": items} if req["recipe"] == "feed"
                 else {"proposals": []}))
'''

PAYLOADS = {
    "mail": {"items": [dict(
        id="m1", subject="Invoice payment due", sender="Billing Team",
        date="2027-01-14", snippet="Payment is due 2027-01-18 for the "
        "workshop invoice.", body="SECRET BODY TEXT")]},
    "calendar": {"events": [dict(
        id="c1", title="Dentist checkup", start="2027-01-17T10:00:00Z",
        location="Clinic")]},
    "reminders": {"reminders": [dict(
        id="r1", title="Renew library card", due="2027-01-16",
        list="Personal")]},
    "messages": {"threads": [dict(
        id="t1", person="Alex Example", state="awaiting_reply",
        waiting_since="2027-01-10", body="SECRET MESSAGE BODY")]},
    "contacts": {"contacts": [dict(
        id="p1", name="Sam Example", birthday="1990-01-20")]},
    "notes": {"notes": [dict(
        id="n1", title="Workshop plan",
        snippet="Order timber before the bench build starts.",
        modified_at="2027-01-12")]},
    "home": {"entities": [dict(
        id="h1", name="Hallway sensor", state="battery low",
        area="hallway", changed_at="2027-01-14")]},
    "projects": {"projects": [dict(
        id="j1", name="Bench Build", status="in progress",
        version="1.2", due="2027-01-25")]},
    "health": {"metrics": [dict(
        id="s1", metric="Sleep average", value=7.5, unit="hours",
        period="last 7 days", date="2027-01-14",
        samples=[1, 2, 3])]},
}
PROVIDERS = {"mail": "personal-ro", "calendar": "personal-ro",
             "reminders": "personal-ro", "messages": "personal-ro",
             "contacts": "personal-ro", "notes": "personal-ro",
             "home": "home-assistant-mcp", "projects": "projects-mcp",
             "health": "health-export"}


class FakeTransport:
    def __init__(self, payloads=None, fail=False):
        self.payloads = payloads if payloads is not None else PAYLOADS
        self.fail = fail
        self.calls = []

    def __call__(self, provider, tool, arguments):
        self.calls.append((provider, tool, dict(arguments)))
        if self.fail:
            raise OSError("fixture transport down")
        kind = next(k for k, p in PROVIDERS.items()
                    if mc.resolve_binding(p, k) == tool
                    and p == provider)
        return self.payloads[kind]


def conversation_read(profile="default", sessions=None, messages=None):
    """Synthetic Hermes read-only session transport for conversation tests."""
    sessions = sessions or tuple(messages or ())
    messages = messages or {}
    rows = {sid: SimpleNamespace(session_id=sid, profile_name=profile,
                                 archived=False, hidden=False)
            for sid in sessions}

    def get(path, query, budget, deadline):
        if path == "/api/sessions":
            return 200, {"sessions": [{"id": sid, "profile": profile,
                                       "archived": False, "hidden": False}
                                      for sid in sessions],
                         "total": len(sessions)}
        sid = path.split("/")[-2]  # /api/sessions/<sid>/messages
        return 200, dict(session_id=sid, profile=profile,
                         messages=[dict(m) for m in messages.get(sid, [])],
                         pagination=dict(has_more=False, next_cursor=None))

    return SimpleNamespace(
        get=get,
        lineage=SimpleNamespace(
            current_segments=lambda keys: {k: k for k in keys},
            resume_lineage_ids=lambda target: (target,)),
        sessions=SimpleNamespace(get=rows.get))


class CollectorTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        base = Path(self.tmp.name).resolve()
        self.root = base / "scope"
        self.root.mkdir(mode=0o700)
        self.vault = base / "vault"
        (self.vault / "notes").mkdir(parents=True, mode=0o700)
        (self.vault / "memories").mkdir(mode=0o700)
        self.vault.chmod(0o700)
        self.note = self.vault / "notes" / "n1.md"
        self.note.write_text("# Bench order\nTwo workbenches arrive Tuesday.")
        self.note.chmod(0o600)
        self.memory_file = self.vault / "memories" / "USER.md"
        self.memory_file.write_text("# Workshop\nThe workshop bench is oak.")
        self.memory_file.chmod(0o600)
        self.programs = base / "programs"
        self.programs.mkdir(mode=0o700)
        self.python = str(self.programs / "python")
        shutil.copyfile(SYSTEM_PYTHON, self.python)
        os.chmod(self.python, 0o700)
        (self.programs / "pyvenv.cfg").write_text(
            "home = {}\ninclude-system-site-packages = false\n"
            "version = {}.{}.{}\n".format(sys.base_prefix,
                                          *sys.version_info[:3]))
        script = self.programs / "model.py"
        script.write_text(FIXTURE)
        script.chmod(0o600)
        self.script = str(script)
        self.now = NOW
        identity = ScopeIdentity("fixture-install", "fixture-principal",
                                 "fixture-profile", "fixture-scope")
        self.store = ScopeStore(
            self.root, identity, Ed25519PrivateKey.generate(),
            verify_binding=lambda *_: True, verify_local=lambda *_: True,
            invalidate=gen.invalidate, initialize=True,
            clock=lambda: self.now)
        self.addCleanup(self.store.close)
        self.store.clock_fence()
        with self.store.host_operation(self.store.worker_scope()) as db:
            pub.migrate(db)
            gen.migrate(db)
        self.store.enroll_verified(
            key_bytes(Ed25519PrivateKey.generate().public_key()),
            ["/v1/bootstrap", "/v1/sync"], self.now + 30 * 86400000)
        self.doc_grant = self.store.grant_verified(
            source_id="source-vault", adapter_id="local-files",
            provider_id="local-documents", root_binding_id="root-vault",
            operations=["read", "index", "synthesize"],
            allowed_sensitivity=["ordinary", "personal"])
        self.doc_root = pipe.bind_root(
            self.store, self.doc_grant, str(self.vault), "document",
            admin_allowed=lambda *_: True, verify_local=lambda *_: True)
        pipe.collect_documents(
            self.store, self.current_grant(self.doc_grant["id"]),
            self.doc_root, "notes", ("n1",),
            resolve_path=lambda key: "notes/n1.md")
        digests = [rt.program_digest(self.python)[0],
                   rt.program_digest(self.script)[0]]
        with self.store.host_operation(self.store.worker_scope()) as db:
            gen.register_runtime(
                db, self.store.current_scope(db),
                provider_id="fixture-local", model_id="fixture-model",
                program_digests=digests, verify_local=lambda *_: True)

    def current_grant(self, gid):
        return self.store._grant_wire(self.store.db.execute(
            "SELECT * FROM source_grants WHERE id=?", (gid,)).fetchone())

    def mcp_grant(self, kind, provider=None):
        provider = provider or PROVIDERS[kind]
        grant = self.store.grant_verified(
            source_id="source-" + kind, adapter_id="mcp-readonly",
            provider_id=provider, root_binding_id="root-" + kind,
            operations=["read", "index", "synthesize"],
            allowed_sensitivity=["personal"])
        pipe.bind_mcp_root(self.store, grant, kind, provider,
                           verify_local=lambda *_: True)
        return self.current_grant(grant["id"])

    def evidence_text(self):
        return "\n".join(r[0] for r in self.store.db.execute(
            "SELECT text FROM evidence_records WHERE state='current'"))

    # --- framework: families, cues, bounds, privacy -------------------
    def test_fake_transport_each_family_extracts_cues(self):
        expected = {
            "mail": ("deadline", "2027-01-18"),
            "calendar": ("deadline", "2027-01-17"),
            "reminders": ("deadline", "2027-01-16"),
            "messages": ("person", None),
            "contacts": ("deadline", "2027-01-20"),
            "notes": (None, None), "home": (None, None),
            "projects": ("project", None), "health": (None, None),
        }
        for kind, (cue_kind, due) in expected.items():
            transport = FakeTransport()
            result = mc.collect(kind, PROVIDERS[kind], transport,
                                lambda *_: True, now_ms=NOW)
            self.assertEqual(result.status, "ready", kind)
            self.assertEqual(len(result.records), 1, kind)
            self.assertEqual(result.records[0].key[0], kind)
            self.assertEqual(result.records[0].sensitivity, "personal")
            # Arguments are fixed labels/limits only.
            args = transport.calls[0][2]
            self.assertEqual(set(args), {"limit", "window", "view"})
            if cue_kind:
                cues = [c for c in result.cues if c.kind == cue_kind]
                self.assertTrue(cues, (kind, result.cues))
                if due:
                    self.assertIn(due, [c.detail.get("due") for c in cues])
        # Metadata/aggregate minimization.
        messages = mc.collect("messages", "personal-ro", FakeTransport(),
                              lambda *_: True, now_ms=NOW)
        self.assertNotIn("SECRET", messages.records[0].text)
        self.assertTrue(any(c.detail.get("awaiting_reply")
                            for c in messages.cues))
        contacts = mc.collect("contacts", "personal-ro", FakeTransport(),
                              lambda *_: True, now_ms=NOW)
        self.assertNotIn("1990", contacts.records[0].text)
        mail = mc.collect("mail", "personal-ro", FakeTransport(),
                          lambda *_: True, now_ms=NOW)
        self.assertNotIn("SECRET", mail.records[0].text)

    def test_bounded_records(self):
        payload = {"items": [dict(id="m%d" % i, subject="Note %d" % i,
                                  snippet="A bounded mail snippet here.")
                             for i in range(100)]}
        transport = FakeTransport({"mail": payload})
        result = mc.collect("mail", "personal-ro", transport,
                            lambda *_: True, limit=5, now_ms=NOW)
        self.assertEqual(len(result.records), 5)
        self.assertEqual(transport.calls[0][2]["limit"], 5)

    def test_ungranted_never_calls_transport(self):
        transport = FakeTransport()
        result = mc.collect("mail", "personal-ro", transport,
                            lambda *_: False, now_ms=NOW)
        self.assertEqual(result.status, "ungranted")
        self.assertEqual(transport.calls, [])
        self.assertEqual(
            result.grant_command,
            "coco_admin grant-source --kind mail --provider personal-ro "
            "--adapter mcp-readonly "
            "--operations read,index,synthesize --sensitivity personal")
        # Configured-but-ungranted through the host collector run.
        summaries = pipe.collect_collectors(self.store, [dict(
            grant=None, kind="calendar", provider="personal-ro",
            transport=transport)])
        self.assertEqual(summaries[0]["status"], "ungranted")
        self.assertIn("--kind calendar", summaries[0]["grant_command"])
        self.assertEqual(transport.calls, [])
        # Grant bound to a different family/provider is ungranted here.
        grant = self.mcp_grant("notes")
        summary = pipe.collect_mcp(self.store, grant, "mail", "personal-ro",
                                   transport, now_ms=NOW)
        self.assertEqual(summary["status"], "ungranted")
        self.assertEqual(transport.calls, [])

    def test_write_tools_excluded_by_construction(self):
        for tool in ("mail_delete", "send_message", "mark_read",
                     "calendar_create_event", "reminders_complete",
                     "notes_update", "home_turn_on", "mail", "get"):
            self.assertFalse(mc.validate_read_tool(tool), tool)
        for tool in ("mail_search", "calendar_list_events",
                     "home_get_states", "health_get_summary"):
            self.assertTrue(mc.validate_read_tool(tool), tool)
        transport = FakeTransport()
        with self.assertRaises(ValueError):
            mc.collect("mail", "personal-ro", transport, lambda *_: True,
                       binding={"personal-ro": {"mail": "mail_delete"}})
        self.assertEqual(transport.calls, [])
        with self.assertRaises(ValueError):
            admin.validate_collector_config({"collectors": [dict(
                kind="messages", provider="personal-ro",
                tool="send_message")]})
        with self.assertRaises(ValueError):
            mc.resolve_binding("personal-ro", "home")   # unbound family

    # --- host collection + specificity audit --------------------------
    def test_collect_mcp_ingests_and_audit_counts_specific(self):
        transport = FakeTransport()
        for kind in ("mail", "calendar", "messages", "contacts"):
            summary = pipe.collect_mcp(
                self.store, self.mcp_grant(kind), kind, PROVIDERS[kind],
                transport, now_ms=NOW)
            self.assertEqual(summary["status"], "ready", summary)
            self.assertEqual(summary["counts"]["inserted"], 1)
        self.assertEqual(len(transport.calls), 4)
        rows = [dict(record_id=r[0], revision=r[1], category=r[2],
                     text=r[3], web=False, source_time=r[4])
                for r in self.store.db.execute(
                    "SELECT id,revision,category,text,source_time "
                    "FROM evidence_records WHERE state='current'")]
        signals = specificity.extract_signals(rows, now_ms=NOW)
        candidates = specificity.local_candidates(rows, signals, now_ms=NOW)
        self.assertTrue(candidates)
        audit = specificity.evaluate_edition(candidates, signals,
                                             now_ms=NOW)
        self.assertEqual(audit["specific"], audit["total"], audit)
        self.assertGreaterEqual(audit["total"], 3)
        # Failed fetch preserves last evidence, honestly reported.
        before = self.evidence_text()
        summary = pipe.collect_mcp(
            self.store, self.current_grant(
                self.store.db.execute(
                    "SELECT id FROM source_grants WHERE source_id="
                    "'source-mail'").fetchone()[0]),
            "mail", "personal-ro", FakeTransport(fail=True), now_ms=NOW)
        self.assertEqual(summary["status"], "unavailable")
        self.assertTrue(summary["preserved"])
        self.assertEqual(self.evidence_text(), before)

    def test_native_dispatch_routes_contacts_and_rejects_unsupported(self):
        # Native dispatch routes a standard-server family to its native read
        # tool, and rejects host-config families (projects/health) that
        # have no native Hermes MCP server, without touching any transport.
        # Home routes to the bounded Home Assistant live-context read.
        grant = self.mcp_grant("contacts")
        calls = []

        def fake_read(server, tool, args, authorized):
            calls.append((server, tool, dict(args)))
            return {"from": "2027-01-15", "days": 7, "count": 1,
                    "birthdays": [dict(uid="opaque-card",
                                       name="Fictional Contact",
                                       date="2027-01-16", days_until=1)]}

        with patch("host.personalization.collector_adapters.call_hermes_read",
                   side_effect=fake_read):
            summary = pipe.collect_mcp(self.store, grant, "contacts",
                                       "personal-ro", None, now_ms=NOW,
                                       native_dispatch=True)
        self.assertEqual(summary["status"], "ready", summary)
        self.assertEqual(calls, [("personal_ro",
                                  "icloud__contacts_list_birthdays",
                                  {"days": 7})])
        home_calls = []

        def fake_home_read(server, tool, args, authorized):
            home_calls.append((server, tool, dict(args)))
            return {"result": "Live context:\n- names: Weather Home\n"
                              "  domain: weather\n  state: rainy\n"}

        with patch("host.personalization.collector_adapters.call_hermes_read",
                   side_effect=fake_home_read):
            summary = pipe.collect_mcp(
                self.store, self.mcp_grant("home"), "home",
                PROVIDERS["home"], None, now_ms=NOW, native_dispatch=True)
        self.assertEqual(summary["status"], "ready", summary)
        self.assertEqual(home_calls, [("homeassistant",
                                       "homeassistant__GetLiveContext",
                                       {"domain": ["weather", "climate",
                                                   "binary_sensor",
                                                   "sensor"]})])
        for kind in ("projects", "health"):
            summary = pipe.collect_mcp(self.store, self.mcp_grant(kind), kind,
                                       PROVIDERS[kind], None, now_ms=NOW,
                                       native_dispatch=True)
            self.assertEqual(summary["status"], "unavailable", kind)

    def test_root_kind_migration_preserves_rows(self):
        db = sqlite3.connect(":memory:", isolation_level=None)
        db.execute("PRAGMA foreign_keys=ON")
        db.execute("""CREATE TABLE evidence_roots(
            root_binding_id TEXT PRIMARY KEY, grant_id TEXT NOT NULL,
            grant_revision TEXT NOT NULL,
            kind TEXT NOT NULL CHECK(kind IN ('memory','document')),
            identity_digest TEXT NOT NULL, registered_ms INTEGER NOT NULL)""")
        db.execute("INSERT INTO evidence_roots VALUES"
                   "('root-1','g1','r1','document',?,1)", ("a" * 64,))
        db.execute("BEGIN")
        gen.ensure_evidence_root_kinds(db)
        db.execute("INSERT INTO evidence_roots VALUES"
                   "('root-2','g2','r2','mail',?,2)", ("b" * 64,))
        rows = db.execute("SELECT root_binding_id,kind FROM evidence_roots"
                          " ORDER BY root_binding_id").fetchall()
        self.assertEqual(rows, [("root-1", "document"), ("root-2", "mail")])
        gen.ensure_evidence_root_kinds(db)   # idempotent
        db.execute("COMMIT")

    def test_temporal_columns_migration_is_idempotent(self):
        db = sqlite3.connect(":memory:", isolation_level=None)
        db.execute("PRAGMA foreign_keys=ON")
        # Pre-Task-4.1 shape: no distinct temporal columns.
        db.execute("""CREATE TABLE evidence_records(
            id TEXT PRIMARY KEY, revision TEXT NOT NULL, source_id TEXT NOT NULL,
            native_key TEXT NOT NULL, grant_id TEXT NOT NULL, grant_revision TEXT NOT NULL,
            adapter_id TEXT NOT NULL, provider_id TEXT NOT NULL,
            category TEXT NOT NULL, sensitivity TEXT NOT NULL,
            text TEXT NOT NULL, content_digest TEXT NOT NULL, source_time TEXT,
            sequence INTEGER NOT NULL UNIQUE, observed_ms INTEGER NOT NULL,
            authorization_epoch INTEGER NOT NULL,
            state TEXT NOT NULL CHECK(state IN ('current','withheld')),
            UNIQUE(source_id,native_key))""")
        db.execute("BEGIN")
        gen.ensure_temporal_columns(db)
        columns = {row[1] for row in db.execute("PRAGMA table_info(evidence_records)")}
        self.assertTrue({"occurred_at", "effective_at", "due_at",
                         "expires_at"} <= columns)
        gen.ensure_temporal_columns(db)   # idempotent
        db.execute("COMMIT")

    def test_timestamp_correction_revises_when_text_unchanged(self):
        grant = self.mcp_grant("calendar")
        first = pipe.collect_mcp(self.store, grant, "calendar", "personal-ro",
                                 FakeTransport(), now_ms=NOW)
        self.assertEqual(first["status"], "ready")
        self.assertEqual(first["counts"]["inserted"], 1)
        # Same meeting, same date, later time: the text is unchanged but the
        # occurred_at changes, so it must revise, not skip as "unchanged".
        moved = {"events": [dict(id="c1", title="Dentist checkup",
                                 start="2027-01-17T15:00:00Z", location="Clinic")]}
        wire = self.current_grant(self.store.db.execute(
            "SELECT id FROM source_grants WHERE source_id='source-calendar'"
        ).fetchone()[0])
        second = pipe.collect_mcp(self.store, wire, "calendar", "personal-ro",
                                  FakeTransport({"calendar": moved}), now_ms=NOW)
        self.assertEqual(second["status"], "ready")
        self.assertEqual(second["counts"]["revised"], 1)
        self.assertEqual(second["counts"]["unchanged"], 0)
        row = self.store.db.execute(
            "SELECT occurred_at,source_time FROM evidence_records "
            "WHERE category='calendar'").fetchone()
        self.assertEqual(row[0], "2027-01-17T15:00:00Z")
        self.assertIsNone(row[1])   # event date never conflated into activity

    def test_completed_reminder_withdraws_and_blocks_publication(self):
        # Issue #202 / plan 4.4: a reminder completed between candidate
        # generation and publication must not produce an outdated post.
        grant = self.mcp_grant("reminders")
        first = pipe.collect_mcp(self.store, grant, "reminders", "personal-ro",
                                 FakeTransport(), now_ms=NOW)
        self.assertEqual(first["counts"]["inserted"], 1)
        ref = self.store.db.execute(
            "SELECT id,revision,source_id,grant_id,grant_revision "
            "FROM evidence_records WHERE category='calendar' "
            "AND text LIKE '%Renew library card%'").fetchone()
        self.assertIsNotNone(ref)
        with self.store.host_operation(self.store.worker_scope()) as db:
            scope, _observed = pub._scope_row(db)
            self.assertFalse(pipe._candidate_resolved(
                db, scope, [tuple(ref)], NOW))
        done = {"reminders": [dict(id="r1", title="Renew library card",
                                   due="2027-01-16", list="Personal",
                                   completed=True)]}
        wire = self.current_grant(self.store.db.execute(
            "SELECT id FROM source_grants WHERE source_id='source-reminders'"
        ).fetchone()[0])
        second = pipe.collect_mcp(self.store, wire, "reminders", "personal-ro",
                                  FakeTransport({"reminders": done}),
                                  now_ms=NOW)
        self.assertEqual(second["counts"]["withdrawn"], 1, second)
        self.assertNotIn("Renew library card", self.evidence_text())
        with self.store.host_operation(self.store.worker_scope()) as db:
            scope, _observed = pub._scope_row(db)
            self.assertTrue(pipe._candidate_resolved(
                db, scope, [tuple(ref)], NOW))

    def test_cancelled_event_withdraws_evidence(self):
        grant = self.mcp_grant("calendar")
        first = pipe.collect_mcp(self.store, grant, "calendar", "personal-ro",
                                 FakeTransport(), now_ms=NOW)
        self.assertEqual(first["counts"]["inserted"], 1)
        cancelled = {"events": [dict(id="c1", title="Dentist checkup",
                                     start="2027-01-17T10:00:00Z",
                                     location="Clinic",
                                     status="cancelled")]}
        wire = self.current_grant(self.store.db.execute(
            "SELECT id FROM source_grants WHERE source_id='source-calendar'"
        ).fetchone()[0])
        second = pipe.collect_mcp(self.store, wire, "calendar", "personal-ro",
                                  FakeTransport({"calendar": cancelled}),
                                  now_ms=NOW)
        self.assertEqual(second["counts"]["withdrawn"], 1, second)
        self.assertNotIn("Dentist checkup", self.evidence_text())

    # --- re-collection --------------------------------------------------
    def test_selected_project_index_recollection_fences_reads_and_revises_rows(self):
        projects = self.vault / "projects"
        projects.mkdir(mode=0o700)
        index = projects / "Projects index.md"
        sibling = projects / "Workshop plan.md"
        sibling.write_text("Never read this individual project note.")
        active = ("| id | title | state | updated | next action | note |\n"
                  "|---|---|---|---|---|---|\n")
        closed = ("\n## Closed\n\n| id | title | state | closed | result | note |\n"
                  "|---|---|---|---|---|---|\n")
        row = ("| workbench | Workshop bench | ordered | 2027-01-13 | "
               "Private next action | [[Workshop plan]] |\n")
        index.write_text(active + row + closed)
        grant = self.store.grant_verified(
            source_id="source-project-index", adapter_id="local-files", provider_id="local-documents",
            root_binding_id="root-project-index", operations=["read", "index", "synthesize"],
            allowed_sensitivity=["ordinary", "personal"])
        pipe.bind_root(self.store, grant, str(projects), "document",
                       admin_allowed=lambda *_: True, verify_local=lambda *_: True)

        def refresh(files):
            registry = {"root-project-index": dict(kind="document", root=str(projects),
                                                    category="project_index", files=files)}
            with self.store.host_operation(self.store.worker_scope()) as db:
                current = self.store.current_scope(db)
                grants = gen.list_granted_sources(db, current)
            sources = pipe.build_recollection(self.store, grants, registry,
                                              live_grant=self.current_grant, enabled=lambda *_: True)
            return pipe.recollect_granted(self.store, sources)[0]

        def record():
            row = self.store.db.execute(
                "SELECT id,revision,text,source_time FROM evidence_records WHERE source_id=?",
                ("source-project-index",)).fetchone()
            return tuple(row) if row is not None else None

        selected = {"registry": index.name}
        self.assertEqual(refresh(selected)["inserted"], 1)
        before = record()
        self.assertEqual(before[2:], ("# Workshop bench\nProject: Workshop bench\nStatus: ordered\n"
                                     "Updated: 2027-01-13", "2027-01-13T00:00:00.000Z"))
        self.assertTrue(refresh({"registry": sibling.name})["preserved"])
        self.assertTrue(refresh({**selected, "other": sibling.name})["preserved"])
        index.unlink()
        self.assertTrue(refresh(selected)["preserved"])
        index.symlink_to(sibling)
        self.assertTrue(refresh(selected)["preserved"])
        index.unlink()
        index.write_text(active + row + row + closed)
        self.assertTrue(refresh(selected)["preserved"])
        self.assertEqual(record(), before)
        index.write_text(active + row.replace("ordered | 2027-01-13", "in-progress | 2027-01-14") + closed)
        self.assertEqual(refresh(selected)["revised"], 1)
        after = record()
        self.assertEqual(after[0], before[0])
        self.assertNotEqual(after[1], before[1])
        self.assertEqual(after[3], "2027-01-14T00:00:00.000Z")
        index.write_text(active + closed + row.replace("ordered", "done"))
        self.assertEqual(refresh(selected)["withdrawn"], 1)
        self.assertIsNone(record())
        self.assertIn("Two workbenches", self.evidence_text())

    def test_recollection_refresh_and_failure_preserves(self):
        self.note.write_text("# Bench order\nThree workbenches arrive Friday.")
        summaries = pipe.recollect_granted(self.store, [dict(
            kind="document", grant=self.current_grant(self.doc_grant["id"]),
            root=self.doc_root, category="notes", keys=("n1",),
            resolve_path=lambda key: "notes/n1.md")])
        self.assertEqual(summaries[0]["revised"], 1, summaries)
        self.assertIn("Three workbenches", self.evidence_text())
        # Read failure: last evidence stays current, status is honest.
        summaries = pipe.recollect_granted(self.store, [dict(
            kind="document", grant=self.current_grant(self.doc_grant["id"]),
            root=self.doc_root, category="notes", keys=("n1",),
            resolve_path=lambda key: "notes/missing.md")])
        self.assertTrue(summaries[0]["preserved"], summaries)
        self.assertIn("Three workbenches", self.evidence_text())
        state = self.store.db.execute(
            "SELECT state FROM evidence_records WHERE category='notes'"
        ).fetchone()[0]
        self.assertEqual(state, "current")

    def test_build_recollection_descriptors_for_granted_sources(self):
        mem_grant = self.store.grant_verified(
            source_id="source-memory", adapter_id="local-files",
            provider_id="local-memory", root_binding_id="root-memory",
            operations=["read", "index", "synthesize"],
            allowed_sensitivity=["ordinary", "personal"])
        pipe.bind_root(
            self.store, self.current_grant(mem_grant["id"]),
            str(self.vault), "memory",
            admin_allowed=lambda *_: True, verify_local=lambda *_: True)
        granted = pipe.granted_sources(self.store)
        registry = {
            "root-vault": {"kind": "document", "root": str(self.vault),
                           "category": "notes", "files": {"n1": "notes/n1.md"}},
            "root-memory": {"kind": "memory", "root": str(self.vault),
                            "categories": ["user_memory"]},
        }
        descriptors = pipe.build_recollection(
            self.store, granted, registry,
            live_grant=self.current_grant,
            enabled=lambda category: True)
        by_kind = {d["kind"]: d for d in descriptors}
        self.assertIn("document", by_kind)
        self.assertIn("memory", by_kind)
        doc = by_kind["document"]
        self.assertEqual(doc["category"], "notes")
        self.assertEqual(doc["keys"], ("n1",))
        self.assertEqual(doc["resolve_path"](("document", "n1")), "notes/n1.md")
        mem = by_kind["memory"]
        self.assertEqual(mem["category"], "user_memory")
        self.assertTrue(mem["enabled"]("user_memory"))
        # A granted source with no registry entry is skipped, not guessed.
        self.assertEqual(pipe.build_recollection(
            self.store, granted, {},
            live_grant=self.current_grant,
            enabled=lambda category: True), [])

    def test_scheduled_recollection_cannot_replace_or_reenroll_root(self):
        registered = tuple(self.store.db.execute(
            "SELECT identity_digest, registered_ms FROM evidence_roots WHERE root_binding_id=?",
            ("root-vault",)).fetchone())
        registry = {"root-vault": dict(kind="document", root=str(self.vault),
                                      category="notes", files={"n1": "notes/n1.md"})}

        def refresh():
            descriptors = pipe.build_recollection(
                self.store, pipe.granted_sources(self.store), registry,
                live_grant=self.current_grant, enabled=lambda _: True)
            return pipe.recollect_granted(self.store, descriptors)[0]

        self.note.write_text("# Bench order\nThe authorized delivery changed.")
        self.assertEqual(refresh()["revised"], 1)
        self.assertIn("authorized delivery changed", self.evidence_text())
        self.vault.rename(self.vault.with_name("offline-vault"))
        self.assertTrue(refresh()["preserved"])
        self.note.parent.mkdir(parents=True, mode=0o700)
        self.note.write_text("# Replacement\nUnenrolled directory must not be read.")
        outcome = refresh()
        self.assertEqual(outcome["status"], "unavailable")
        self.assertTrue(outcome["preserved"])
        self.assertIn("authorized delivery changed", self.evidence_text())
        self.assertNotIn("Unenrolled directory", self.evidence_text())
        self.assertEqual(tuple(self.store.db.execute(
            "SELECT identity_digest, registered_ms FROM evidence_roots WHERE root_binding_id=?",
            ("root-vault",)).fetchone()), registered)

    def test_build_collectors_granted_vs_ungranted(self):
        self.mcp_grant("mail")
        granted = pipe.granted_sources(self.store)
        config = admin.validate_collector_config({
            "collectors": [
                {"kind": "mail", "provider": "personal-ro", "limit": 20},
                {"kind": "calendar", "provider": "personal-ro", "limit": 20},
            ]})
        transport = FakeTransport()
        descriptors = admin.build_collectors(
            granted, config["collectors"], transport=transport,
            live_grant=self.current_grant)
        by_kind = {d["kind"]: d for d in descriptors}
        self.assertIsNotNone(by_kind["mail"]["grant"])
        self.assertEqual(by_kind["mail"]["transport"], transport)
        self.assertEqual(by_kind["mail"]["limit"], 20)
        # Configured-but-ungranted is never fetched: grant=None, no transport.
        self.assertIsNone(by_kind["calendar"]["grant"])
        self.assertNotIn("transport", by_kind["calendar"])

    def test_run_surface_recollects_and_collects_before_lease(self):
        self.note.write_text("# Bench order\nFour workbenches arrive Monday.")
        transport = FakeTransport()
        calendar_grant = self.mcp_grant("calendar")
        result = pipe.run_surface(
            self.store, "feed", "slot-collectors",
            program_paths=[self.python, self.script],
            verify_isolation=lambda runtime: True, sandbox=SANDBOX,
            timezone="Europe/Amsterdam",
            recollect=[dict(
                kind="document",
                grant=self.current_grant(self.doc_grant["id"]),
                root=self.doc_root, category="notes", keys=("n1",),
                resolve_path=lambda key: "notes/n1.md")],
            collectors=[dict(grant=calendar_grant,
                             kind="calendar", provider="personal-ro",
                             transport=transport),
                        dict(grant=None, kind="mail",
                             provider="personal-ro", transport=transport)])
        self.assertEqual(result["outcome"], "published", result)
        self.assertEqual(result["recollection"][0]["revised"], 1, result)
        self.assertEqual([c["status"] for c in result["collectors"]],
                         ["ready", "ungranted"])
        self.assertEqual(len(transport.calls), 1)   # ungranted unfetched
        self.assertIn("Four workbenches", self.evidence_text())
        self.assertIn("Dentist checkup", self.evidence_text())

    # --- publisher subscription + admin --------------------------------
    def test_publisher_topics_stored_subscription_or_signals(self):
        grant = self.store.grant_verified(
            source_id="source-publisher", adapter_id="web-discovery",
            provider_id="publisher-feeds", root_binding_id="root-publisher",
            operations=["discover", "read", "index", "synthesize"],
            allowed_sensitivity=["ordinary"])
        pipe.bind_web_discovery(self.store, grant,
                                verify_local=lambda *_: True)
        grant = self.current_grant(grant["id"])
        loads = []

        def load(endpoint):
            loads.append(endpoint)
            item = ("Studio plugin roundup for producers",
                    "https://www.musicradar.com/news/studio-plugin-roundup",
                    "A new studio plugin bundle adds mixing tools for "
                    "producers working in a DAW this week.",
                    NOW - 2 * HOUR)
            body = ("<item><title>%s</title><link>%s</link>"
                    "<description>%s</description><pubDate>%s</pubDate>"
                    "</item>" % (item[0], item[1], item[2],
                                 format_datetime(datetime.fromtimestamp(
                                     item[3] / 1000, timezone.utc))))
            return ("<?xml version='1.0'?><rss><channel>%s</channel>"
                    "</rss>" % body).encode()

        # No subscription, no matching signal: nothing fetched.
        outcome = pf.collect(self.store, grant, None, load=load)
        self.assertEqual(outcome["mode"], "local_only")
        self.assertEqual(loads, [])
        # Explicit subscription stored against the grant drives topics.
        scope = self.store.worker_scope()
        with self.store.host_operation(scope) as db:
            gen.set_publisher_subscription(
                db, self.store.current_scope(db), grant,
                ("Music production",), verify_local=lambda *_: True)
        outcome = pf.collect(self.store, grant, None, load=load)
        self.assertEqual(loads, [pf.CHANNELS["Music production"][0]])
        self.assertEqual(outcome["candidates"], 1)

    def test_admin_specs_config_status_bytes(self):
        for kind in gen.ROOT_KINDS:
            spec = admin.grant_source_spec(kind)
            self.assertIn("--kind " + kind, spec["command"])
            self.assertIn("--kind " + kind,
                          admin.collect_spec(kind)["command"])
        config = admin.validate_collector_config({"collectors": [
            dict(kind="mail", provider="outlook-mcp",
                 tool="outlook_mail_search"),
            dict(kind="home", provider="home-assistant-mcp")]})
        report = admin.describe_sources(
            pipe.granted_sources(self.store), config["collectors"])
        self.assertEqual([r["granted"] for r in report], [False, False])
        self.assertIn("--provider outlook-mcp",
                      report[0]["grant_command"])
        # Bytes in status can never crash rendering again.
        payload = admin.status_json(
            {"digest": b"abc\xff", "nested": [b"x", (b"y",)], "n": 1})
        self.assertEqual(json.loads(payload)["n"], 1)
        self.assertIn("abc", payload)

    def test_conversation_source_ingests_evidence(self):
        grant = self.store.grant_verified(
            source_id="source-conversations",
            adapter_id=mc.CONVERSATION_ADAPTER,
            provider_id="local-sessions",
            root_binding_id="root-conversations",
            operations=["read", "index", "synthesize"],
            allowed_sensitivity=["personal"])
        pipe.bind_conversations(self.store, grant, verify_local=lambda *_: True)
        grant = self.current_grant(grant["id"])
        read = conversation_read("default", messages={
            "s1": [dict(id=1, session_id="s1", role="user", active=1,
                        timestamp=time.time() - 60,
                        content="I have been getting into modular synthesis."),
                   dict(id=2, session_id="s1", role="assistant", active=1,
                        timestamp=time.time() - 30,
                        content="Modular synthesis is a rich sound-design space.")]})
        outcome = pipe.collect_conversations(
            self.store, grant, "default", read, preserve_on_failure=True)
        self.assertEqual(outcome["inserted"], 2)
        self.assertFalse(outcome["preserved"])
        self.assertIn("modular synthesis", self.evidence_text())

    def test_conversation_recollection_descriptor_ingests_new_subject(self):
        # A re-collection descriptor carries the host's native profile and
        # read transport; a newly discussed subject reaches evidence without
        # a manual memory save.
        grant = self.store.grant_verified(
            source_id="source-conversations",
            adapter_id=mc.CONVERSATION_ADAPTER,
            provider_id="local-sessions",
            root_binding_id="root-conversations",
            operations=["read", "index", "synthesize"],
            allowed_sensitivity=["personal"])
        pipe.bind_conversations(self.store, grant, verify_local=lambda *_: True)
        grant = self.current_grant(grant["id"])
        read = conversation_read("default", messages={
            "s1": [dict(id=1, session_id="s1", role="user", active=1,
                        timestamp=time.time() - 60,
                        content="I want to start beekeeping this spring.")]})
        summaries = pipe.recollect_granted(self.store, [
            dict(kind="conversations", grant=grant, profile="default", read=read)])
        self.assertEqual(summaries[0]["kind"], "conversations")
        self.assertEqual(summaries[0]["inserted"], 1)
        self.assertIn("beekeeping", self.evidence_text())


if __name__ == "__main__":
    unittest.main()
