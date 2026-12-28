"""Issue #197: conversation signals + personal context wired into generation.

Synthetic leased evidence only. Covers the real collector category
("conversation") bucket, resolved/rejected suppression in the generated
request/edition candidates, and assistant suggestions never becoming a
user preference.
"""
import json
import unittest
from types import SimpleNamespace

from host.personalization import generation as gen
from host.personalization import generation_pipeline as pipe


def record(record_id, category, text, *, web=False):
    return dict(record_id=record_id, revision="r" + record_id,
                source_id="s1", grant_id="g1", grant_revision="gr1",
                category=category, sensitivity="personal", text=text,
                source_time=None, web=web)


EVIDENCE = [
    record("1", "conversation", "User: I use Notion."),
    record("2", "conversation", "User: I've stopped using Notion."),
    record("3", "conversation", "User: I don't want Spotify."),
    record("4", "conversation", "Assistant: I prefer Spotify for you."),
    record("5", "conversation",
           "User: I want to learn more about woodworking."),
    record("6", "notes", "Workshop notes about woodworking tools."),
]


class EvidencePurposeTests(unittest.TestCase):
    def test_real_conversation_category_uses_conversation_bucket(self):
        # collector_primitives.collect_conversations emits "conversation",
        # not "messaging"; it must get the conversation cap (5), not
        # explore (3). External holds the largest share (8) so the
        # composition pool is not exactly five generic articles.
        self.assertEqual(
            gen._evidence_purpose("conversation", web=False), "conversation")
        self.assertEqual(gen._PURPOSE_LIMITS["conversation"], 5)
        self.assertEqual(gen._PURPOSE_LIMITS["external"], 8)
        self.assertEqual(sum(gen._PURPOSE_LIMITS.values()),
                         gen.MAX_RUN_RECORDS)
        self.assertEqual(
            gen._evidence_purpose("messaging", web=False), "conversation")
        self.assertEqual(
            gen._evidence_purpose("conversation", web=True), "external")


class PersonalContextWiringTests(unittest.TestCase):
    def test_resolved_and_rejected_are_suppressed(self):
        contexts, _rels, suppressed = pipe.personal_context_for_evidence(
            EVIDENCE)
        self.assertIn("Notion", suppressed)
        self.assertIn("Spotify", suppressed)
        subjects = [c["subject"] for c in contexts]
        self.assertNotIn("Notion", subjects)
        self.assertIn("woodworking", subjects)

    def test_assistant_suggestion_is_not_a_user_preference(self):
        contexts, relationships, _suppressed = \
            pipe.personal_context_for_evidence([
                record("4", "conversation",
                       "Assistant: I prefer Spotify for you."),
                record("7", "conversation",
                       "Assistant: You suggested a particular service."),
            ])
        self.assertEqual(contexts, [])
        self.assertEqual(relationships, [])

    def test_generated_request_carries_context_not_settled_topics(self):
        plan = SimpleNamespace(surface="feed", evidence=list(EVIDENCE))
        body = json.loads(pipe.build_request(plan))
        self.assertEqual(body["max_output_tokens"], 1800)
        subjects = [c["subject"]
                    for c in body["personal_context"]["contexts"]]
        self.assertIn("woodworking", subjects)
        self.assertNotIn("Notion", subjects)
        self.assertNotIn("Spotify", subjects)
        evidence_text = " ".join(e["text"] for e in body["evidence"])
        self.assertNotIn("Notion", evidence_text)
        self.assertNotIn("Spotify", evidence_text)
        self.assertIn("woodworking", evidence_text)

    def test_edition_candidates_naming_settled_topics_are_dropped(self):
        # The same predicate compose_feed/compose_ideas apply to every
        # ranked candidate before publication.
        _contexts, _rels, suppressed = pipe.personal_context_for_evidence(
            EVIDENCE)
        candidates = [
            dict(semanticSubject="Notion tips", title="Notion tips",
                 bodyMarkdown="Try this Notion workflow."),
            dict(semanticSubject="Spotify playlist", title="Spotify",
                 bodyMarkdown="A playlist for you."),
            dict(semanticSubject="woodworking", title="Woodworking",
                 bodyMarkdown="A local woodworking class."),
        ]
        kept = [c for c in candidates if not pipe._is_suppressed(
            " ".join(c.values()), suppressed)]
        self.assertEqual([c["semanticSubject"] for c in kept],
                         ["woodworking"])


if __name__ == "__main__":
    unittest.main()
