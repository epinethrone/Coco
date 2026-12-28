"""Run the patched scheduled CLI against a disposable store and model.

Usage: python check_scheduled_recollection.py /path/to/hermes_cli/coco_admin.py
No Hermes configuration, live storage, credentials, or network are needed.
"""

import argparse
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import sys
from types import ModuleType, SimpleNamespace
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT), str(ROOT / "host" / "personalization")]
from host.personalization import admin, generation_pipeline as pipeline
from host.personalization.test_collectors import CollectorTests, SANDBOX


def load_cli(path):
    profile = ModuleType("hermes_cli.coco_profile_service")
    vars(profile).update(ADMIN_ACTIONS=(), CONFIG_KEY="fixture",
                         load_selection=forbidden, load_settings=forbidden,
                         write_settings=forbidden)
    spec = importlib.util.spec_from_file_location("fixture_coco_admin", path)
    if spec is None or spec.loader is None:
        raise ValueError("a Python CLI source file is required")
    cli = importlib.util.module_from_spec(spec)
    with patch.dict(sys.modules, {profile.__name__: profile}):
        spec.loader.exec_module(cli)
    return cli


def forbidden(*_args, **_kwargs):
    raise AssertionError("unexpected live operation")


def check_schedule(path):
    cli = load_cli(path)
    fixture = CollectorTests()
    try:
        fixture.setUp()
        check = unittest.TestCase()
        session = SimpleNamespace(
            store=fixture.store, pipeline=pipeline, admin=admin,
            selection=SimpleNamespace(store_root=fixture.root),
            settings=lambda: {"enabled": True}, live_grant=fixture.current_grant,
            bind_root=lambda *_: fixture.doc_root,
        )
        # Seed the exact same mappings through the admin command that operators use.
        expected = "The workshop delivery changed to Thursday."
        unavailable = "A replacement directory must never be collected."
        with patch.object(cli, "_Session", lambda: contextlib.nullcontext(session)):
            with contextlib.redirect_stdout(io.StringIO()):
                check.assertEqual(cli.main([
                    "collect-documents", "--grant-id", fixture.doc_grant["id"],
                    "--root", str(fixture.vault), "--category", "notes",
                    "--file", "n1", "notes/n1.md",
                ]), 0)
            (fixture.root / "collectors.json").write_text(json.dumps({
                "collectors": [{"kind": "mail", "provider": "personal-ro"}],
            }))
            fixture.note.write_text("# Workshop delivery\n" + expected)
            run_surface = pipeline.run_surface

            def fixture_runtime(store, surface, slot, **kwargs):
                check.assertEqual(kwargs["program_paths"], ["/fixture/model"])
                verify = kwargs["verify_isolation"]
                check.assertTrue(verify({"provider_id": "apple-foundation", "model_id": "foundation"}))
                check.assertFalse(verify({"provider_id": "external", "model_id": "foundation"}))
                check.assertIs(kwargs["sandbox"], True)
                check.assertIsNone(kwargs["publisher"])
                kwargs.update(program_paths=[fixture.python, fixture.script],
                              verify_isolation=lambda _: True, sandbox=SANDBOX)
                return run_surface(store, surface, slot, **kwargs)

            def fire(slot):
                output = io.StringIO()
                with contextlib.redirect_stdout(output):
                    code = cli.main(["run", "--surface", "feed", "--slot", slot,
                                     "--program", "/fixture/model", "--timezone",
                                     "Europe/Amsterdam", "--max-items", "4"])
                return code, json.loads(output.getvalue())

            with patch.object(pipeline, "run_surface", fixture_runtime), \
                    patch.object(cli, "_mcp_transport", forbidden):
                code, result = fire("daily-fixture-first")
                check.assertEqual(code, 0)
                check.assertEqual(result["outcome"], "published")
                check.assertEqual(result["recollection"][0]["revised"], 1)
                check.assertEqual(result["collectors"][0]["status"], "ungranted")
                rows = fixture.store.db.execute("""SELECT r.payload
                    FROM publication_artifacts a JOIN publication_revisions r
                      USING(entity_kind,id,revision) WHERE a.entity_kind='feed_post'""")
                check.assertTrue(any(expected in row[0] for row in rows),
                                 "updated evidence did not reach committed publication")
                code, result = fire("daily-fixture-first")
                check.assertEqual(code, 0)
                check.assertEqual(result["outcome"], "replayed")
                check.assertIsNone(result["recollection"])
                fixture.vault.rename(fixture.vault.with_name("offline-vault"))
                fixture.note.parent.mkdir(parents=True, mode=0o700)
                fixture.note.write_text(unavailable)
                _, result = fire("daily-fixture-next")
                check.assertTrue(result["recollection"][0]["preserved"])
                check.assertIn(expected, fixture.evidence_text())
                check.assertNotIn(unavailable, fixture.evidence_text())
    finally:
        fixture.doCleanups()
    print("Scheduled CLI verified: changed evidence published; replay skipped refresh; replacement root preserved evidence; ungranted connector off.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=Path)
    check_schedule(parser.parse_args().cli)
