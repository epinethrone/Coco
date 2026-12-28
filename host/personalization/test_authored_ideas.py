"""Ideas end to end: learned subjects in, offered work out. Synthetic people only."""
import json
from pathlib import Path
import unittest
from unittest.mock import patch

from host.personalization import connector_cli, feedback as fb, generation as gen
from host.personalization import generation_pipeline as pipe, generation_runtime as rt
from host.personalization import interest_history, public_writer
from host.personalization import test_publisher_feeds as fixtures
from host.personalization.coco_worker import stamp

PRIVATE = "Rehearsal with Imaginary Person at the harbour"
LANGUAGE = """import json, sys
request = json.load(sys.stdin)
assert request['recipe'] == 'feed-language'
print(json.dumps(dict(matching=[s['source_index'] for s in request['public_sources']
                                if 'verkeerd' not in s['headline']])))
"""


def idea(title, subject=0, **changes):
    return dict(dict(subjects=[subject], uses=["web research"], kind="creative", title=title,
                     summary="A finished pack you can open tonight.",
                     detail="The agent asks which one to start with, then builds it.",
                     parts=[dict(title="The pack", description="Ready to use"),
                            dict(title="A short guide", description="How to change it")],
                     why="Echoed reason"), **changes)


class AuthoredIdeas(unittest.TestCase):
    def setUp(self):
        self.site = fixtures.PublisherFeedTests()
        self.site.setUp()
        self.addCleanup(self.site.doCleanups)
        self.store, self.requests = self.site.store, []
        self.grant = self.site.current_grant(self.site.local_grant["id"])
        # One binary, as installed: the fixture interpreter runs this script itself.
        self.program = Path(self.site.script).with_name("language-check")
        self.program.write_text("#!%s\n%s" % (self.site.python, LANGUAGE))
        self.program.chmod(0o700)
        note = self.site.vault / "notes" / "n1.md"
        note.write_text("# Plan\n" + PRIVATE)
        bound = pipe.bind_root(self.store, self.grant, str(self.site.vault), "document",
                               admin_allowed=lambda *_: True, verify_local=lambda *_: True)
        pipe.collect_documents(self.store, self.grant, bound, "notes", ("n1",),
                               resolve_path=lambda _: "notes/n1.md")
        with self.store.host_operation(self.store.worker_scope()) as db:
            gen.register_runtime(db, self.store.current_scope(db), provider_id="apple-foundation",
                                 model_id="foundation", program_digests=[rt.program_digest(str(self.program))[0]],
                                 verify_local=lambda *_: True)
        for topic in ("music making", "cooking and food", "photography"):
            self.learn(topic)

    def learn(self, topic):
        with self.store.host_operation(self.store.worker_scope()) as db:
            interest_history.ensure(db)
            week = pipe.pub._scope_row(db)[1] // interest_history.WEEK_MS
            for back in range(6):
                interest_history._add(db, (self.grant["id"], self.grant["revision"]), topic, "notes",
                                      "%s-%d" % (topic, back), week - back)

    def run_ideas(self, items, slot="daily-1", language="en-GB", writer=None):
        def write(request, *, seconds):
            self.requests.append(json.loads(request))
            return json.dumps(dict(items=items, counts=dict(wrong_language=0))).encode(), dict(
                provider="chosen", model="model")
        with patch.object(pipe.feed_instructions, "generation_language", return_value=language):
            return pipe.run_surface(self.store, "ideas", slot, program_paths=[str(self.program)],
                                    verify_isolation=lambda _: True, sandbox=False,
                                    max_items=4, writer=writer or write)

    def live(self):
        return [json.loads(row[0]) for row in self.store.db.execute(
            """SELECT r.payload FROM publication_artifacts a JOIN publication_revisions r
               ON r.entity_kind=a.entity_kind AND r.id=a.id AND r.revision=a.revision
               WHERE a.entity_kind='idea_proposal' ORDER BY a.sequence""")]

    def answer(self, proposal, action):
        with self.store.host_operation(self.store.worker_scope()) as db:
            scope = self.store.current_scope(db)
            now = pipe.pub._scope_row(db)[1]
            fb.apply_feedback(db, scope, dict(schema_version=1, kind="feedback", scope=scope, data=dict(
                event_id="e-%s-%s" % (proposal["id"][3:20], action), artifact_kind="idea_proposal",
                artifact_id=proposal["id"], revision=proposal["revision"], occurred_at=stamp(now),
                action=action, previous_feedback_revision=None)))

    def test_offers_work_from_subjects_without_any_private_text(self):
        result = self.run_ideas([idea("Build a drum pack from your sketches"), idea("Cook through one region", 1)])
        self.assertEqual((result["outcome"], result["accepted"], result["model_attempts"]), ("published", 2, 1), result)
        request, = self.requests
        self.assertEqual(request["max_output_tokens"], 1800)
        self.assertNotIn("Imaginary", json.dumps(request))
        self.assertEqual({s["subject"] for s in request["subjects"]},
                         {"music making", "cooking and food", "photography"})
        first = self.live()[0]
        self.assertEqual(first["readiness"], "ready")
        self.assertRegex(first["suitability"], r"^[A-Z].* keeps coming up in your notes\.$")
        self.assertEqual(first["execution_offer"], dict(mode="user_authored"))
        self.assertNotIn("Imaginary", json.dumps(self.live()))

    def test_withdrawing_the_permission_removes_the_idea(self):
        self.run_ideas([idea("Build a drum pack from your sketches")])
        self.assertEqual(len(self.live()), 1)
        self.store.revoke_grant_verified(self.grant["id"], self.grant["revision"])
        self.assertEqual(self.live(), [])

    def test_no_learned_subjects_means_no_ideas_and_no_model_call(self):
        with self.store.host_operation(self.store.worker_scope()) as db:
            db.execute("DELETE FROM interest_evidence")
        result = self.run_ideas([idea("Anything")])
        self.assertEqual((result["outcome"], result["reason"]), ("empty", "no_learned_subjects"), result)
        self.assertEqual((self.requests, self.live()), ([], []))

    def test_feed_never_sees_a_learned_subject_record(self):
        self.run_ideas([idea("Build a drum pack from your sketches")])
        with self.store.host_operation(self.store.worker_scope()) as db:
            rows = gen._select_evidence(db, self.store.current_scope(db), pipe.pub._scope_row(db)[1], surface="feed")
        self.assertTrue(rows)
        self.assertNotIn("interest", {row["category"] for row in rows})

    def test_each_bad_draft_is_dropped_for_its_own_reason(self):
        result = self.run_ideas([
            idea("Build a drum pack from your sketches"),
            idea("Order it with your bank app", 1, uses=["bank"]),
            idea("Watch the 2027 releases", 1),
            idea("Nieuw verkeerd plan", 2)])
        self.assertEqual((result["outcome"], result["accepted"], result["rejected"]), ("published", 1, 3), result)
        self.assertEqual(result["funnel"]["guard"]["rejected_by_reason"],
                         dict(unavailable_tool=1, unsupported_fact=1, wrong_language=1))

    def test_ideas_stay_and_a_repeat_is_refused(self):
        self.run_ideas([idea("Build a drum pack from your sketches")])
        again = self.run_ideas([idea("Build a drum pack from your sketches")], slot="daily-2")
        self.assertEqual(again["reason"], "output_rejected", again)
        self.assertIn("Build a drum pack from your sketches", self.requests[1]["already_offered"])
        self.run_ideas([idea("Cook through one region", 1)], slot="daily-3")
        self.assertEqual({p["title"] for p in self.live()},
                         {"Build a drum pack from your sketches", "Cook through one region"})

    def test_the_same_job_in_other_words_is_a_repeat(self):
        from personalization.ideas_recipe import reworded
        offered = ["Program a five-film season on press freedom", "Audit dependencies in your Swift projects",
                   "Build a warranty and manual binder for your devices"]
        for title in ("Curate a six-film season on press freedom and photography",
                      "Assemble a manual and warranty binder for your devices"):
            self.assertTrue(reworded(title, offered), title)
        for title in ("Track one press freedom case in a sourced timeline",
                      "Design a film-location walking route for one city",
                      "Build a twelve-recipe cookbook around your growing plants"):
            self.assertFalse(reworded(title, offered), title)

    def test_accepting_an_idea_is_recorded(self):
        self.run_ideas([idea("Build a drum pack from your sketches")])
        self.answer(self.live()[0], "accept")
        self.assertEqual(self.store.db.execute("SELECT interest FROM feedback_state").fetchall()[0][0], "accepted")

    def test_dismissal_is_learned(self):
        subjects = []
        for n, title in enumerate(("Build a drum pack from sketches", "Score a silent harbour film")):
            index = next((s["index"] for s in (self.requests or [{"subjects": []}])[-1]["subjects"]
                          if s["subject"] == subjects[0]), 0) if subjects else 0

            def write(request, *, seconds, title=title):
                data = json.loads(request)
                self.requests.append(data)
                want = subjects[0] if subjects else data["subjects"][0]["subject"]
                at = next(s["index"] for s in data["subjects"] if s["subject"] == want)
                subjects.append(want)
                return json.dumps(dict(items=[idea(title, at)], counts={})).encode(), {}
            self.run_ideas([], slot="d-%d" % n, writer=write)
            self.answer(next(p for p in self.live() if p["title"] == title), "dismiss")
        self.run_ideas([idea("Photograph one street for a month")], slot="d-9")
        self.assertNotIn(subjects[0], {s["subject"] for s in self.requests[-1]["subjects"]})
        # The refusals are still on record, so neither title can come back.
        self.assertLessEqual({"Build a drum pack from sketches", "Score a silent harbour film"},
                        set(self.requests[-1]["already_offered"]))

    def test_old_style_ideas_are_replaced(self):
        self.run_ideas([idea("Build a drum pack from your sketches")])
        self.assertEqual(len(self.live()), 1)
        with self.store.host_operation(self.store.worker_scope()) as db:
            db.execute("UPDATE publication_revisions SET payload=replace(payload,?,'gone-record')",
                       (self.live()[0]["sources"][0]["record_id"],))
            db.execute("UPDATE publication_revisions SET payload=replace(payload,'Build a drum pack from your sketches',?)",
                       (PRIVATE,))
            db.execute("DELETE FROM feedback_associations")     # as an idea from before this writer
        self.run_ideas([idea("Cook through one region", 1)], slot="daily-2")
        self.assertNotIn("Imaginary", json.dumps(self.requests[1]), "its title came from a private record")
        self.assertEqual([p["title"] for p in self.live()], ["Cook through one region"])

    def test_schedule_makes_one_set_a_day_and_contains_failure(self):
        settings = dict(enabled=True, ideas_enabled=True)

        def fail(_request, *, seconds):
            raise rt.InferenceFailure("writer_unavailable")

        def good(_request, *, seconds):
            return json.dumps(dict(items=[idea("Build a drum pack from your sketches")], counts={})).encode(), {}

        def go(slot, writer, **extra):
            with patch.object(pipe.feed_instructions, "generation_language", return_value="en"):
                return connector_cli.scheduled_ideas(
                    self.store, str(self.program), slot, settings=dict(settings, **extra), writer=writer,
                    verify_isolation=lambda _: True, sandbox=False)
        self.assertEqual(go("a", good, ideas_enabled=False)["reason"], "ideas_disabled")
        self.assertEqual(go("a", fail)["reason"], "writer_unavailable")
        self.assertEqual(go("b", good)["outcome"], "published")
        self.assertEqual(go("c", good)["reason"], "recent_set")

    def test_writer_refuses_a_request_with_anything_extra(self):
        self.run_ideas([idea("Build a drum pack from your sketches")])
        request = dict(self.requests[0], evidence=[PRIVATE])
        with self.assertRaises(rt.InferenceFailure):
            public_writer.author_ideas(json.dumps(request).encode(), seconds=1, hermes=lambda: self.fail("called"))


if __name__ == "__main__":
    unittest.main()
