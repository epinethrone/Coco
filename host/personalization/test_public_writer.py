"""The Feed writer follows the owner's Hermes model and sees public text only."""
import importlib.util
import json
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

from host.personalization import connector_cli as cli
from host.personalization import generation_pipeline as pipe
from host.personalization import public_writer as pw
from host.personalization import test_public_feed_checkpoint as checkpoint
from host.personalization.generation_runtime import InferenceFailure

ROUTE = ("anthropic", "main-model")


def request(count=1):
    return json.dumps(dict(
        protocol="coco-local-inference-v1", recipe="feed-public", instructions="Write.",
        output_language="en-GB", max_items=count, max_output_tokens=1800,
        public_sources=[dict(source_index=n, headline=f"H{n}", excerpt=f"E{n}") for n in range(count)])).encode()


def hermes(briefs, *, used=ROUTE, extra=None, seen=None):
    def call(**kwargs):
        if seen is not None:
            seen.append(kwargs)
        kwargs["route_info"].update(dict(provider=used[0], model=used[1]), **(extra or {}))
        text = briefs if type(briefs) is str else json.dumps({"briefs": briefs})
        return SimpleNamespace(choices=[SimpleNamespace(message=SimpleNamespace(content=text))])
    return lambda: (call, ROUTE)


def brief(index=0, **changes):
    return dict(dict(source_index=index, useful=True, title="A title", body="A body."), **changes)


class PublicWriterTests(unittest.TestCase):
    def test_uses_the_task_route_within_the_token_cap(self):
        seen = []
        raw, route = pw.author(request(), seconds=30, hermes=hermes([brief()], seen=seen))
        self.assertEqual(route, dict(provider=ROUTE[0], model=ROUTE[1]))
        self.assertEqual(json.loads(raw)["items"], [dict(source_index=0, title="A title", body="A body.")])
        call, = seen
        self.assertEqual((call["task"], call["max_tokens"], call["timeout"]), (pw.TASK, 1800, 30))
        self.assertNotIn("model", call)

    def test_copy_from_a_fallback_model_is_refused(self):
        for changes in (dict(used=("nous", "other:free")), dict(extra={"fallback_label": "main-agent(x)"})):
            with self.subTest(changes), self.assertRaises(InferenceFailure) as caught:
                pw.author(request(), seconds=30, hermes=hermes([brief()], **changes))
            self.assertEqual(caught.exception.reason, "writer_model_changed")

    def test_provider_errors_and_bad_output_keep_only_a_fixed_reason(self):
        def broken():
            raise RuntimeError("secret request text")
        for source, reason in ((broken, "writer_unavailable"), (hermes("no json"), "writer_malformed"),
                               (hermes(["x"]), "writer_malformed")):
            with self.assertRaises(InferenceFailure) as caught:
                pw.author(request(), seconds=30, hermes=source)
            self.assertEqual(str(caught.exception), reason)

    def test_every_source_is_accounted_for_once(self):
        raw, _ = pw.author(request(4), seconds=30, hermes=hermes(
            [brief(0), brief(1, useful=False), brief(2), brief(2), brief(9)]))
        data = json.loads(raw)
        self.assertEqual([i["source_index"] for i in data["items"]], [0])
        self.assertEqual(data["counts"], dict(abandoned=1, missing=1, wrong_language=0,
                                              duplicate_source=1, invalid_source=1))

    def test_private_evidence_is_not_an_accepted_request(self):
        data = dict(json.loads(request()), evidence=[dict(text="private")])
        with self.assertRaises(InferenceFailure):
            pw.author(json.dumps(data).encode(), seconds=30, hermes=hermes([brief()]))

    def test_unconfirmed_language_is_dropped(self):
        raw, _ = pw.author(request(2), seconds=30, hermes=hermes([brief(0), brief(1)]))
        data = json.loads(pw.keep_language(raw, b'{"matching":[1]}'))
        self.assertEqual(([i["source_index"] for i in data["items"]], data["counts"]["wrong_language"]), ([1], 1))

    def test_model_settings_entry_uses_the_same_key_and_pins_no_model(self):
        path = Path(__file__).parents[2] / "host-extension/plugins/coco-feed-writer/__init__.py"
        spec = importlib.util.spec_from_file_location("coco_feed_writer_plugin", path)
        plugin = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(plugin)
        ctx = Mock()
        plugin.register(ctx)
        call, = ctx.register_auxiliary_task.call_args_list
        self.assertEqual(call.args, (pw.TASK,))
        self.assertFalse({"defaults", "inherit_from"} & set(call.kwargs))

    def test_scheduled_feed_uses_the_hermes_writer(self):
        store = Mock()
        store.db.execute.return_value.fetchone.return_value = None
        with patch.object(pipe, "granted_sources", return_value=[]), \
                patch.object(pipe, "build_recollection", return_value=[]), \
                patch.object(cli.admin, "build_collectors", return_value=[]), \
                patch.object(pipe, "run_surface", return_value={"outcome": "replayed", "writer": {"model": "m"}}) as run:
            result = cli.scheduled(store, [], "program", "slot", "UTC", 4, registry={},
                          settings={"enabled": True, "feed_enabled": True}, topics=(), native_read=Mock())
        self.assertIs(run.call_args.kwargs["writer"], pw.author)
        self.assertEqual(result["writer"], {"model": "m"})


class WriterPipelineTests(unittest.TestCase):
    """The authored edition, with the language check in the local runtime."""
    setUp = checkpoint.StrictPublicFeedTests.setUp
    private_match = checkpoint.StrictPublicFeedTests.private_match

    def run_with(self, matching):
        self.private_match()
        script = Path(self.site.script)
        script.write_text("import json, sys\nr = json.load(sys.stdin)\n"
                          "assert r['recipe'] == 'feed-language' and 'evidence' not in r\n"
                          f"print(json.dumps({{'matching': {matching!r}}}))\n")
        with self.store.host_operation(self.store.worker_scope()) as db:
            checkpoint.gen.register_runtime(
                db, self.store.current_scope(db), provider_id="apple-foundation", model_id="foundation",
                program_digests=[checkpoint.rt.program_digest(p)[0] for p in (self.site.python, str(script))],
                verify_local=lambda *_: True)
        requests = []

        def writer(body, *, seconds):
            requests.append(body.decode())
            return pw.author(body, seconds=seconds, hermes=hermes(
                [brief(title=checkpoint.TITLE, body=checkpoint.BODY)]))
        with patch.object(pipe.feed_instructions, "generation_language", return_value="en-GB"):
            result = pipe.run_surface(
                self.store, "feed", "writer-slot", program_paths=[self.site.python, str(script)],
                verify_isolation=lambda _: True, sandbox=checkpoint.fixtures.SANDBOX, edition_kind="morning",
                publisher=dict(grant=self.site.current_grant(self.site.grant["id"]),
                               topics=("Apple development",), load=self.site.load),
                user_instructions="private standing marker", writer=writer)
        return result, requests

    def test_authored_copy_publishes_and_private_text_never_leaves(self):
        result, (sent,) = self.run_with([0])
        self.assertEqual((result["outcome"], result["accepted"]), ("published", 1), result)
        self.assertEqual(result["writer"], dict(provider=ROUTE[0], model=ROUTE[1]))
        self.assertNotIn(checkpoint.PRIVATE, sent)
        self.assertNotIn("private standing marker", sent)
        self.assertEqual([p["title"] for p in self.site.posts()], [checkpoint.TITLE])

    def test_wrong_language_copy_does_not_publish(self):
        result, _ = self.run_with([])
        self.assertNotEqual(result["outcome"], "published")
        self.assertEqual(self.site.posts(), [])


if __name__ == "__main__":
    unittest.main()
