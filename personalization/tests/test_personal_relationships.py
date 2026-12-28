"""Typed relationships between personal contexts."""

import unittest

from personalization.conversation_signals import extract_conversation_signals
from personalization.personal_context import EvidenceRef, derive_context
from personalization.personal_relationships import (
    CHANGES, DEPENDENCY_RELATIONS, INFERRED_TYPES, MAY_AFFECT,
    RELATIONSHIP_TYPES, Relationship, derive_relationships, infer_may_affect,
)

REF = EvidenceRef("conversations", ("conversations", "row", "s1", 1))


def ctx(text):
    return derive_context(extract_conversation_signals(text)[0],
                          evidence_refs=(REF,))


class AcceptanceTests(unittest.TestCase):
    def test_change_connects_to_dependent_project(self):
        # A platform change reaches a dependent project even though the
        # project is not named in the article.
        rels = (
            Relationship("Note app", "DEPENDS_ON", "local inference",
                         evidence_refs=(REF,)),
            Relationship("iOS 18 update", CHANGES, "local inference",
                         evidence_refs=(REF,)),
        )
        inferred = infer_may_affect(rels)
        self.assertEqual(len(inferred), 1)
        edge = inferred[0]
        self.assertEqual(edge.source, "iOS 18 update")
        self.assertEqual(edge.relation, MAY_AFFECT)
        self.assertEqual(edge.target, "Note app")
        self.assertTrue(edge.inferred)
        self.assertEqual(edge.evidence_refs, ())


class DerivationTests(unittest.TestCase):
    def test_project_derives_owner_works_on(self):
        project = ctx("I'm building an iPhone app.")
        rels = derive_relationships((project,))
        self.assertEqual(len(rels), 1)
        self.assertEqual(rels[0].relation, "WORKS_ON")
        self.assertEqual(rels[0].target, "an iPhone app")
        self.assertFalse(rels[0].inferred)
        self.assertEqual(rels[0].evidence_refs, (REF,))

    def test_project_derives_depends_on_entities(self):
        # A project context with associated entities yields DEPENDS_ON edges.
        from personalization.personal_context import PersonalContext
        project = PersonalContext(
            context_id="ctx:project", kind="project", subject="Note app",
            entities=("local inference", "SwiftUI"), intent="",
            desired_outcome="", constraints=(), state="active",
            confidence=1.0, importance=0.8, first_observed_at=None,
            last_confirmed_at=None, effective_at=None, expires_at=None,
            evidence_refs=(REF,), sensitivity="personal",
            discovery_policy="allowed")
        rels = derive_relationships((project,))
        depends = [r for r in rels if r.relation == "DEPENDS_ON"]
        self.assertEqual(
            {r.target for r in depends},
            {"local inference", "SwiftUI"})
        for r in depends:
            self.assertEqual(r.source, "Note app")
            self.assertFalse(r.inferred)

    def test_rejected_preference_derives_no_edge(self):
        rejected = ctx("I don't want that provider.")
        self.assertEqual(rejected.state, "rejected")
        rels = derive_relationships((rejected,))
        self.assertEqual(rels, ())


class InferenceTests(unittest.TestCase):
    def test_no_inference_without_a_change_edge(self):
        rels = (Relationship("Note app", "DEPENDS_ON", "local inference",
                             evidence_refs=(REF,)),)
        self.assertEqual(infer_may_affect(rels), ())

    def test_inference_marks_possibility_not_fact(self):
        rels = (
            Relationship("Note app", "DEPENDS_ON", "local inference",
                         evidence_refs=(REF,)),
            Relationship("iOS 18 update", CHANGES, "local inference",
                         evidence_refs=(REF,)),
        )
        edge = infer_may_affect(rels)[0]
        self.assertTrue(edge.inferred)
        self.assertFalse(edge.verified)
        self.assertIn(edge.relation, INFERRED_TYPES)

    def test_traversal_is_limited_to_two_edges(self):
        # A -> B (depends), C -> B (changes) gives one inferred edge; a third
        # hop (D -> C) is never followed.
        rels = (
            Relationship("Project", "DEPENDS_ON", "Capability",
                         evidence_refs=(REF,)),
            Relationship("Update", CHANGES, "Capability",
                         evidence_refs=(REF,)),
            Relationship("Downstream", CHANGES, "Update",
                         evidence_refs=(REF,)),
        )
        inferred = infer_may_affect(rels)
        # Only the two-edge Project/Capability/Update connection is inferred.
        targets = {e.target for e in inferred}
        self.assertIn("Project", targets)
        self.assertNotIn("Update", targets)
        self.assertEqual(len(inferred), 1)

    def test_max_edges_guard(self):
        rels = (
            Relationship("Project", "DEPENDS_ON", "Capability",
                         evidence_refs=(REF,)),
            Relationship("Update", CHANGES, "Capability",
                         evidence_refs=(REF,)),
        )
        self.assertEqual(infer_may_affect(rels, max_edges=1), ())


class VocabularyTests(unittest.TestCase):
    def test_relationship_types_are_defined(self):
        self.assertEqual(len(RELATIONSHIP_TYPES), 15)
        self.assertEqual(len(set(RELATIONSHIP_TYPES)), 15)
        for relation in RELATIONSHIP_TYPES:
            self.assertTrue(relation.isupper())

    def test_dependency_and_change_sets(self):
        self.assertIn("DEPENDS_ON", DEPENDENCY_RELATIONS)
        self.assertIn("USES", DEPENDENCY_RELATIONS)
        # CHANGES is a change relation, not a listed evidence type.
        self.assertNotIn(CHANGES, RELATIONSHIP_TYPES)

    def test_relationship_shape(self):
        rel = Relationship("A", "USES", "B", evidence_refs=(REF,))
        self.assertIsInstance(rel, Relationship)
        self.assertFalse(rel.inferred)
        self.assertTrue(rel.verified)


if __name__ == "__main__":
    unittest.main()
