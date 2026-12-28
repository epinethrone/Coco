"""Yield funnel receipt + partial publish (2026-12-20 zero-yield).

Every run must carry per-stage counts end-to-end (never stripped by
a whitelist), an empty run must say loudly which stage yielded zero
with the counts, and accepted posts must publish even when the
model/deadline/compose stage fails around them.
Synthetic profiles only; no network, live data or real model.
"""
import json
import unittest
from unittest.mock import Mock, patch

from host.personalization import connector_cli as cli
from host.personalization import funnel as funnel_mod
from host.personalization import generation as gen
from host.personalization import generation_pipeline as pipe
from host.personalization import generation_runtime as rt
from host.personalization import publisher_feeds
from host.personalization import test_publisher_feeds as pf_tests
from host.personalization import test_synthesis_yield as yield_tests

EMPTY_FIXTURE = "import json; print(json.dumps({'items': []}))\n"
UNKNOWN_REF_FIXTURE = r'''
import json
items = [{"semanticSubject": "Ghost", "semanticUpdate": "Ghost update",
          "category": "other", "title": "Ghost post",
          "bodyMarkdown": "A post citing evidence that does not exist.",
          "why": "Ghost reason.", "previews": [],
          "sources": [{"id": "nope", "revision": "v9"}]}]
print(json.dumps({"items": items}))
'''


class FunnelUnitTests(unittest.TestCase):
    def test_empty_reason_names_guard_stage_with_counts(self):
        funnel = funnel_mod.Funnel()
        funnel.record_collectors([
            dict(kind="mail", status="ready", fetched=32, records=32,
                 rejected=0, resolved=0),
            dict(kind="calendar", status="ready", fetched=4, records=4,
                 rejected=0, resolved=0)])
        funnel.record_bucketed(
            {"available": 40, "selected": 12,
             "available_by_purpose": {"immediate": 20},
             "selected_by_purpose": {"immediate": 5},
             "withheld": {"expired": 2}})
        funnel.record_seeds(seed_records=6, by_category={"calendar": 2},
                            signals=9, derived=3)
        funnel.record_discovery("web", {
            "mode": "discovery", "queries": 6, "seed_queries": 4,
            "candidates": 0, "rejected": {"missing_date": 14},
            "trusted_dating": {"attempted": 2, "dated": 1,
                               "undated": 1}})
        funnel.record_discovery("publisher", {
            "mode": "discovery", "queries": 2, "candidates": 4,
            "rejected": {"stale": 6},
            "trusted_dating": {"attempted": 1, "dated": 0,
                               "undated": 1}})
        funnel.record_pairs(bundles=4, bundle_pairs=5)
        for _ in range(3):
            funnel.record_model_attempt(items=2, repair=True)
            funnel.record_guard_attempt(
                {"rejected_by_reason": {"restatement_of_seed": 2}})
        funnel.record_guard({"rejected_by_reason":
                             {"restatement_of_seed": 2},
                             "candidates": 6, "ranked": 4})
        snap = funnel.snapshot("empty", "no_output")
        json.dumps(snap)    # receipt must be JSON-log safe
        self.assertEqual(snap["collected"]["total_records"], 36)
        self.assertEqual(
            snap["collected"]["by_family"]["mail"]["records"], 32)
        self.assertEqual(snap["bucketed"]["withheld"], {"expired": 2})
        self.assertEqual(snap["queries"]["issued"], 8)
        self.assertEqual(snap["dating"],
                         {"attempted": 3, "dated": 1, "undated": 2})
        self.assertEqual(snap["discovery"]["candidates"], 4)
        self.assertEqual(snap["guard_attempts"]["rejected_total"], 6)
        empty = snap["empty_reason"]
        self.assertEqual((empty["stage"], empty["code"]),
                         ("guard", "all_candidates_rejected"))
        self.assertIn("EMPTY at guard", empty["detail"])
        self.assertIn("restatement_of_seed=2", empty["detail"])
        self.assertIn("missing_date=14", empty["detail"])
        self.assertEqual(empty["counts"]["model_attempts"], 3)

    def test_published_has_no_empty_reason_and_partial_flag(self):
        funnel = funnel_mod.Funnel()
        funnel.accepted = funnel.published = 2
        funnel.mark_partial("model_deadline_exceeded")
        snap = funnel.snapshot("published", None)
        self.assertIsNone(snap["empty_reason"])
        self.assertTrue(snap["partial"])
        self.assertEqual(snap["partial_reasons"],
                         ["model_deadline_exceeded"])


class FunnelEndToEndTests(unittest.TestCase):
    def setUp(self):
        self.fixture = pf_tests.PublisherFeedTests()
        self.addCleanup(self.fixture.doCleanups)
        self.fixture.setUp()
        self.store = self.fixture.store

    def register(self, source, name):
        script = self.fixture.programs / name
        script.write_text(source)
        script.chmod(0o600)
        digests = [rt.program_digest(self.fixture.python)[0],
                   rt.program_digest(str(script))[0]]
        with self.store.host_operation(self.store.worker_scope()) as db:
            gen.register_runtime(
                db, self.store.current_scope(db),
                provider_id="fixture-local", model_id="fixture-model",
                program_digests=digests, verify_local=lambda *_: True)
        return str(script)

    def run_yield(self, slot, script, **kw):
        return pipe.run_surface(
            self.store, "feed", slot,
            program_paths=[self.fixture.python, script],
            verify_isolation=lambda runtime: True,
            sandbox=pf_tests.SANDBOX,
            timezone="Europe/Amsterdam", **kw)

    def publisher_wiring(self):
        return dict(
            grant=self.fixture.current_grant(self.fixture.grant["id"]),
            topics=("Apple development",), load=self.fixture.load)

    def test_empty_run_is_loud_and_specific(self):
        script = self.register(EMPTY_FIXTURE, "empty_model.py")
        result = self.run_yield("funnel-empty", script)
        self.assertEqual(result["outcome"], "empty", result)
        funnel = result["funnel"]
        self.assertGreater(funnel["bucketed"]["selected"], 0)
        self.assertTrue(funnel["bucketed"]["selected_by_family"])
        self.assertEqual(funnel["model"]["attempts"],
                         result["model_attempts"])
        self.assertEqual(funnel["published"], 0)
        self.assertIn("model", funnel["timings_ms"])
        self.assertIn("total", funnel["timings_ms"])
        empty = result["empty_reason"]
        self.assertIsNotNone(empty)
        self.assertIn(empty["stage"], ("model", "guard", "seeds"))
        self.assertIn("EMPTY at", empty["detail"])
        self.assertIn("published=0", empty["detail"])

    def test_guard_repair_funnel_counts_attempt_rejections(self):
        script = self.register(yield_tests.REPAIR_FIXTURE,
                               "repair_model.py")
        result = self.run_yield("funnel-repair", script)
        self.assertEqual(result["outcome"], "published", result)
        funnel = result["funnel"]
        self.assertEqual(funnel["model"]["attempts"], 3)
        self.assertEqual(funnel["model"]["repair_attempts"], 2)
        self.assertGreaterEqual(
            funnel["guard_attempts"]["rejected_total"], 1)
        self.assertGreaterEqual(funnel["published"], 1)
        self.assertIsNone(result["empty_reason"])

    def test_model_crash_publishes_articles_partial_with_funnel(self):
        script = self.register(yield_tests.CRASH_FIXTURE,
                               "crash_model.py")
        result = self.run_yield("funnel-crash", script,
                                publisher=self.publisher_wiring())
        self.assertEqual(result["outcome"], "published", result)
        self.assertTrue(result["partial"])
        funnel = result["funnel"]
        self.assertEqual(funnel["model"]["failures_by_reason"],
                         {"runtime_failed": 1})
        self.assertIsNotNone(funnel["discovery"]["publisher"])
        self.assertIn("trusted_dating",
                      funnel["discovery"]["publisher"])
        self.assertGreaterEqual(funnel["published"], 1)
        self.assertIn("publisher", funnel["timings_ms"])

    def test_rejected_payload_still_publishes_articles(self):
        # Partial publish: compose rejects the model payload whole;
        # deterministic article posts must not die with it.
        script = self.register(UNKNOWN_REF_FIXTURE, "unknown_model.py")
        result = self.run_yield("funnel-unknown", script,
                                publisher=self.publisher_wiring())
        self.assertEqual(result["outcome"], "published", result)
        self.assertTrue(result["partial"], result)
        self.assertEqual(len(self.fixture.articles()), 1)
        self.assertGreaterEqual(result["funnel"]["published"], 1)


class NeverStrippedTests(unittest.TestCase):
    def test_collect_publisher_preserves_queries_and_dating(self):
        outcome = dict(mode="discovery", candidates=3, queries=2,
                       seed_queries=0, unavailable_sources=1,
                       rejected={"stale": 5}, rejected_candidates=[],
                       trusted_dating={"attempted": 2, "dated": 1,
                                       "undated": 1},
                       counts={"inserted": 3}, backfill_candidates=1)
        with patch.object(publisher_feeds, "collect",
                          return_value=outcome):
            summary = pipe._collect_publisher(
                Mock(), {"grant": {}, "topics": ("x",)})
        self.assertEqual(summary["queries"], 2)
        self.assertEqual(summary["trusted_dating"]["dated"], 1)
        self.assertEqual(summary["counts"], {"inserted": 3})

    def test_scheduled_returns_funnel_whole(self):
        funnel = funnel_mod.empty_snapshot("empty", "insufficient_evidence")
        outcome = {"outcome": "empty", "reason": "insufficient_evidence",
                   "accepted": 0, "rejected": 7, "funnel": funnel, "model_attempts": 0,
                   "empty_reason": funnel["empty_reason"],
                   "partial": False}
        store = Mock()
        store.db.execute.return_value.fetchone.return_value = None
        with patch.object(pipe, "granted_sources", return_value=[]), \
                patch.object(pipe, "build_recollection",
                             return_value=[]), \
                patch.object(cli.admin, "build_collectors",
                             return_value=[]), \
                patch.object(pipe, "run_surface", return_value=outcome):
            result = cli.scheduled(
                store, [], "program", "slot", "UTC", 4, registry={},
                settings={"enabled": True, "feed_enabled": True},
                topics=(), native_read=Mock())
        # Retry attempts merge into one receipt: attempt-1
        # queries/discovery survive instead of the retry's zeros
        # replacing them (the mock returns the same funnel for
        # every attempt, so the merge records all three).
        self.assertEqual(result["funnel"]["attempts_merged"], 3)
        self.assertEqual(result["scheduled_attempts"], 3)
        self.assertIsNotNone(result["empty_reason"])

    def test_scheduled_disabled_still_carries_funnel(self):
        result = cli.scheduled(
            Mock(), [], "program", "slot", "UTC", 4, registry={},
            settings={"enabled": False, "feed_enabled": True},
            topics=(), native_read=Mock())
        self.assertEqual(result["funnel"]["empty_reason"]["code"],
                         "feed_disabled")


if __name__ == "__main__":
    unittest.main()
