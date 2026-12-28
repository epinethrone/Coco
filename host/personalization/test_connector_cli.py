from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

from host.personalization import admin, connector_cli as cli, generation_pipeline as pipe, test_collectors


class ConnectorAdminTests(unittest.TestCase):
    def setUp(self):
        fixture = test_collectors.CollectorTests()
        self.addCleanup(fixture.doCleanups)
        fixture.setUp()
        self.store = fixture.store

    def test_explicit_grant_is_idempotent_and_unsupported_stays_off(self):
        mail = admin.grant_source_spec("mail", "personal-ro")
        grant = cli.grant_connector(self.store, mail)
        self.assertEqual(cli.grant_connector(self.store, mail), grant)
        self.assertEqual(grant["allowed_sensitivity"], ["personal"])
        self.assertTrue(pipe._mcp_authorize(self.store, grant, "mail", "personal-ro")("mail", "personal-ro"))
        results = cli.provision(self.store, [{"kind": "health", "provider": "health-export"}])
        self.assertFalse(results[0]["granted"])
        self.assertEqual(results[0]["failure"], "no_bounded_native_binding")

    def test_shadow_grant_cannot_replace_live_grant(self):
        grant = cli.grant_connector(self.store, admin.grant_source_spec("notes"))
        live = Mock(return_value=False)
        native = Mock(side_effect=AssertionError("no read permitted"))
        result = pipe.collect_mcp(self.store, grant, "notes", "personal-ro", None,
                                  native_dispatch=True, native_read=native, live_authorize=live)
        self.assertEqual(result["status"], "ungranted")
        native.assert_not_called()
        live.assert_called_once_with("notes", "personal-ro")

    def test_native_client_disables_model_callbacks(self):
        original = {"sampling": {"enabled": True}, "timeout": 3600}
        scoped = cli.restricted_config("personal_ro", original, {"notes_list"})
        self.assertIsNotNone(scoped)
        self.assertEqual(scoped["tools"], {"include": ["notes_list"]})
        self.assertEqual(scoped["sampling"], {"enabled": False})
        self.assertEqual(scoped["elicitation"], {"enabled": False})
        self.assertLess(scoped["timeout"], original["timeout"])
        self.assertTrue(original["sampling"]["enabled"])

    def test_project_grant_collects_index_and_reuses_root(self):
        # An installed v1 store gets the nullable time columns appended after state.
        for column in ("occurred_at", "effective_at", "due_at", "expires_at"):
            self.store.db.execute(f"ALTER TABLE evidence_records DROP COLUMN {column}")
        with TemporaryDirectory() as path:
            index = Path(path) / "Projects index.md"
            index.write_text("| id | title | state | updated | next action | note |\n"
                             "|---|---|---|---|---|---|\n"
                             "| bench | Workshop bench | ordered | 2027-01-13 | private | link |\n")
            registry = {}
            selection = SimpleNamespace(store_root=path)

            def save(_, entries):
                registry.update(entries)

            def collect():
                return cli.grant_project(selection, self.store, Path(path).resolve(),
                                         load_sources=lambda _: registry, write_sources=save)

            self.assertEqual(collect()["inserted"], 1)
            self.assertEqual(collect()["unchanged"], 1)
            evidence = self.store.db.execute(
                "SELECT text FROM evidence_records WHERE source_id='feed-project-index'").fetchone()[0]
            self.assertIn("Workshop bench", evidence)
            self.assertNotIn("private", evidence)

    def test_scheduled_passes_granted_native_read_without_replacing_recollection(self):
        cli.grant_connector(self.store, admin.grant_source_spec("notes"))
        native = Mock()
        entries = [dict(kind=kind, provider="personal-ro", limit=20, binding=None)
                   for kind in ("notes", "calendar")]
        with patch.object(pipe, "run_surface", return_value={"outcome": "empty",
                          "reason": "insufficient_evidence", "model_attempts": 0}) as generate:
            result = cli.scheduled(self.store, entries, "program", "daily-test", "UTC", 4,
                                   registry={}, settings={"enabled": True, "feed_enabled": True},
                                   topics=(), native_read=native)
            self.assertEqual(cli.scheduled(
                self.store, entries, "program", "daily-test", "UTC", 4,
                registry={}, settings={"enabled": True, "feed_enabled": False}, topics=(),
                native_read=native)["reason"], "feed_disabled")
        # Empty retries bounded times under suffixed slots, without
        # refetching collectors on the retries.
        self.assertEqual(generate.call_count, cli.SCHEDULED_ATTEMPTS)
        self.assertEqual(result["outcome"], "empty")
        self.assertEqual(result["scheduled_attempts"], cli.SCHEDULED_ATTEMPTS)
        slots = [call.args[2] for call in generate.call_args_list]
        self.assertEqual(slots, ["daily-test", "daily-test-r2", "daily-test-r3"])
        self.assertIsNone(generate.call_args_list[1].kwargs["collectors"])
        kwargs = generate.call_args_list[0].kwargs
        self.assertIsNotNone(kwargs["recollect"])
        _, ungranted = kwargs["collectors"]
        self.assertIs(kwargs["collectors"][0]["native_read"], native)
        self.assertIsNone(ungranted["grant"])
        self.assertNotIn("native_read", ungranted)
        native.assert_not_called()


    def test_scheduled_retry_publishes_and_keeps_collection_receipt(self):
        entries = [dict(kind="notes", provider="personal-ro", limit=20, binding=None)]
        outcomes = [
            {"outcome": "empty", "reason": "insufficient_evidence", "accepted": 0, "model_attempts": 0,
             "collectors": [{"kind": "notes"}], "publisher": {"candidates": 2},
             "web_discovery": {"candidates": 1}, "recollection": []},
            {"outcome": "published", "reason": None, "accepted": 2,
             "collectors": None, "publisher": None,
             "web_discovery": None, "recollection": None},
        ]
        with patch.object(pipe, "run_surface", side_effect=outcomes) as generate:
            result = cli.scheduled(
                self.store, entries, "program", "daily-retry", "UTC", 4,
                registry={}, settings={"enabled": True, "feed_enabled": True},
                topics=(), native_read=Mock())
        self.assertEqual(generate.call_count, 2)
        self.assertEqual(result["outcome"], "published")
        self.assertEqual(result["accepted"], 2)
        self.assertEqual(result["scheduled_attempts"], 2)
        self.assertEqual(result["publisher"], {"candidates": 2})
        self.assertEqual(result["collectors"], [{"kind": "notes"}])

    def test_scheduled_does_not_spend_a_second_writer_budget(self):
        for state, reason in (("empty", "no_output"), ("failed", "output_rejected"),
                              ("failed", "runtime_failed"), ("replayed", None)):
            with self.subTest(state=state, reason=reason):
                output = dict(outcome=state, reason=reason, model_attempts=int(state != "replayed"))
                with patch.object(pipe, "run_surface", return_value=output) as generate:
                    result = cli.scheduled(
                        self.store, [], "program", "daily-writer", "UTC", 4,
                        registry={}, settings={"enabled": True, "feed_enabled": True},
                        topics=(), native_read=Mock())
                generate.assert_called_once()
                self.assertEqual((result["outcome"], result["scheduled_attempts"]), (state, 1))

    def test_scheduled_never_retries_rate_limited_or_unavailable(self):
        entries = [dict(kind="notes", provider="personal-ro", limit=20, binding=None)]
        for outcome in ({"outcome": "failed", "reason": "rate_limited"},
                        {"outcome": "unavailable", "reason": "unavailable"},
                        {"outcome": "busy", "reason": "conflict"}):
            with patch.object(pipe, "run_surface", return_value=outcome) as generate:
                result = cli.scheduled(
                    self.store, entries, "program", "daily-cap", "UTC", 4,
                    registry={}, settings={"enabled": True, "feed_enabled": True},
                    topics=(), native_read=Mock())
            generate.assert_called_once()
            self.assertEqual(result["scheduled_attempts"], 1)
