"""Model-join novelty/dedup: repeats die before acceptance.

Live shape (2026-12-20): one post published, then five runs of model
joins re-telling published material deduped to zero at composition
(material_repeat) -- after the guard had accepted them, so repair
never saw the reason and greedy retries repeated. The repeat check
now runs in the guard (pre-acceptance), published titles ride every
request/repair as exclusions, and repair varies by attempt.
Synthetic only; no network, live data or real model.
"""
import json
import unittest
from types import SimpleNamespace

from host.personalization import generation_pipeline as pipe
from personalization import feed_semantics

HISTORY = [dict(
    title="Acme hardship pause could cover this instalment",
    body="Acme offers a hardship pause covering two instalments for "
         "customers who ask before the due date, with no fee and no "
         "credit mark. That connects to the instalment due Friday.")]

SEED = dict(record_id="c1", revision="v1", category="calendar",
            web=False, text="Pay Acme instalment due Friday",
            timely_agenda=True, source_time=None)
NOTE = dict(record_id="n1", revision="v1", category="notes", web=False,
            text="Acme hardship pause covers two instalments for "
                 "customers who ask before the due date, with no fee "
                 "and no credit mark.", source_time=None)
NOTE2 = dict(record_id="n2", revision="v1", category="notes", web=False,
             text="Workshop bench layout: joinery corner by the window, "
                  "finishing bench away from sawdust, tool wall for "
                  "chisels and marking gauges.", source_time=None)


def item(title, subject, update, body, sources=("c1", "n1")):
    return dict(semanticSubject=subject, semanticUpdate=update,
                category="briefing", title=title, bodyMarkdown=body,
                why="Acme instalment deadline in your calendar.",
                sources=[{"id": s, "revision": "v1"} for s in sources],
                previews=[])


REPEAT = item(
    "Hardship pause at Acme may cover your instalment",
    "Acme hardship pause instalment",
    "Pause covers two instalments before the due date",
    "Acme hardship pause covers two instalments for customers who "
    "ask before the due date, with no fee. That connects to the "
    "instalment due Friday.")
NOVEL = item(
    "Joinery corner frees the workshop bench",
    "Workshop bench joinery layout",
    "Tool wall and finishing bench away from sawdust",
    "A joinery corner by the window with a tool wall for chisels "
    "and marking gauges keeps the finishing bench away from "
    "sawdust, which connects to the bench layout in your notes.",
    sources=("c1", "n2"))


class PublishedRepeatTests(unittest.TestCase):
    def repeat(self, it, history=HISTORY):
        return feed_semantics.published_repeat(
            it["title"], it["semanticSubject"], it["semanticUpdate"],
            it["bodyMarkdown"], history)

    def test_near_duplicate_join_is_repeat(self):
        self.assertEqual(self.repeat(REPEAT), HISTORY[0]["title"])

    def test_novel_join_passes(self):
        self.assertIsNone(self.repeat(NOVEL))

    def test_same_topic_new_figure_is_development(self):
        changed = item(
            "Acme hardship pause now covers three instalments",
            "Acme hardship pause instalment",
            "Pause extended to 3 instalments from 2027",
            "Acme hardship pause now covers 3 instalments, up from "
            "two, for customers asking before the due date.")
        self.assertIsNone(self.repeat(changed))

    def test_empty_history_never_repeats(self):
        self.assertIsNone(self.repeat(REPEAT, history=()))


class GuardNoveltyTests(unittest.TestCase):
    def plan(self):
        return SimpleNamespace(surface="feed",
                               evidence=[SEED, NOTE, NOTE2])

    def test_repeat_rejected_pre_acceptance_with_exclusions(self):
        stats = {}
        accepted, repair = pipe._guard_feedback(
            self.plan(), {"items": [REPEAT]}, 4, stats=stats,
            published_history=HISTORY, attempt=1)
        self.assertEqual(accepted, 0)
        self.assertEqual(stats["rejected_by_reason"],
                         {"material_repeat": 1})
        self.assertEqual(repair["rejected"][0]["reason"],
                         "material_repeat")
        self.assertIn(HISTORY[0]["title"],
                      repair["rejected"][0]["directive"])
        self.assertEqual(repair["published_exclusions"],
                         [HISTORY[0]["title"]])
        self.assertIn(HISTORY[0]["title"], repair["instruction"])
        self.assertEqual(repair["attempt"], 1)
        self.assertTrue(repair["rotate_pairs"])

    def test_novel_join_accepted_despite_history(self):
        accepted, repair = pipe._guard_feedback(
            self.plan(), {"items": [NOVEL]}, 1,
            published_history=HISTORY)
        self.assertEqual((accepted, repair), (1, None))

    def test_second_tell_in_same_payload_rejected(self):
        accepted, repair = pipe._guard_feedback(
            self.plan(), {"items": [NOVEL, dict(NOVEL)]}, 4,
            published_history=HISTORY)
        self.assertEqual(accepted, 1)
        self.assertEqual(repair["attempt_reason"], "fill_edition")
        self.assertEqual(repair["published_exclusions"],
                         [HISTORY[0]["title"]])

    def test_prune_drops_repeat_keeps_novel(self):
        kept = pipe._prune_repeat_items([REPEAT, NOVEL], HISTORY)
        self.assertEqual([k["title"] for k in kept], [NOVEL["title"]])


class RequestExclusionTests(unittest.TestCase):
    def test_exclusions_in_request_and_token_cap_kept(self):
        plan = SimpleNamespace(surface="feed",
                               evidence=[SEED, NOTE, NOTE2])
        body = json.loads(pipe.build_request(
            plan, 4, published_history=HISTORY).decode("utf-8"))
        self.assertEqual(body["max_output_tokens"], 1800)
        self.assertEqual(body["published_exclusions"][0]["title"],
                         HISTORY[0]["title"])
        self.assertIn("hardship pause",
                      body["published_exclusions"][0]["excerpt"])

    def test_no_history_no_exclusion_key(self):
        plan = SimpleNamespace(surface="feed", evidence=[SEED, NOTE])
        body = json.loads(pipe.build_request(plan, 4).decode("utf-8"))
        self.assertNotIn("published_exclusions", body)


if __name__ == "__main__":
    unittest.main()
