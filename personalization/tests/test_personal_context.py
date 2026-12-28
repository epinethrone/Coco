"""Typed personal-context record."""

import unittest

from personalization.conversation_signals import extract_conversation_signals
from personalization.personal_context import (
    DISCOVERY_ALLOWED, DISCOVERY_POLICIES, EvidenceRef, PersonalContext,
    context_id, derive_context, derive_contexts,
)


def signal(text, **kwargs):
    return extract_conversation_signals(text, **kwargs)[0]


REF = EvidenceRef("conversations", ("conversations", "row", "s1", 1))


class AcceptanceTests(unittest.TestCase):
    def test_same_evidence_is_reproducible(self):
        sig = signal("I use Spotify.")
        first = derive_context(sig, evidence_refs=(REF,), now=1000)
        second = derive_context(sig, evidence_refs=(REF,), now=1000)
        self.assertEqual(first, second)
        self.assertEqual(first.context_id, second.context_id)

    def test_factual_fields_are_traceable(self):
        sig = signal("I use Spotify.")
        ctx = derive_context(sig, evidence_refs=(REF,), now=1000)
        # Every factual assertion points back to its supporting record.
        self.assertEqual(ctx.evidence_refs, (REF,))
        self.assertEqual(ctx.evidence_refs[0].source, "conversations")


class FieldTests(unittest.TestCase):
    def test_all_sixteen_fields_present(self):
        sig = signal("I'm building an iPhone app.")
        ctx = derive_context(sig, evidence_refs=(REF,), now=1000)
        for field in ("context_id", "kind", "subject", "entities", "intent",
                      "desired_outcome", "constraints", "state", "confidence",
                      "importance", "first_observed_at", "last_confirmed_at",
                      "effective_at", "expires_at", "evidence_refs",
                      "sensitivity", "discovery_policy"):
            self.assertTrue(hasattr(ctx, field), field)

    def test_active_project_maps_to_project_kind_and_active_state(self):
        ctx = derive_context(signal("I'm building an iPhone app."),
                             evidence_refs=(REF,), now=1000)
        self.assertEqual(ctx.kind, "project")
        self.assertEqual(ctx.state, "active")
        self.assertEqual(ctx.subject, "an iPhone app")

    def test_preference_and_decision_mapping(self):
        pref = derive_context(signal("I prefer quiet local events."),
                              evidence_refs=(REF,))
        self.assertEqual(pref.kind, "preference")
        self.assertEqual(pref.state, "active")
        dec = derive_context(signal("I've decided to use local inference."),
                             evidence_refs=(REF,))
        self.assertEqual(dec.kind, "decision")
        self.assertEqual(dec.state, "resolved")

    def test_rejected_and_resolved_states(self):
        rej = derive_context(signal("I don't want that provider."),
                             evidence_refs=(REF,))
        self.assertEqual(rej.state, "rejected")
        res = derive_context(signal("This has now been fixed."),
                             evidence_refs=(REF,))
        self.assertEqual(res.state, "resolved")

    def test_expires_at_from_relevance_window(self):
        # Active project -> 60 days.
        ctx = derive_context(signal("I'm building an iPhone app."),
                             evidence_refs=(REF,), now=0)
        self.assertEqual(ctx.expires_at, 60 * 86400)
        # Durable preference -> no expiry.
        durable = derive_context(signal("I've decided to use local inference."),
                                 evidence_refs=(REF,), now=0)
        self.assertIsNone(durable.expires_at)


class IdentityTests(unittest.TestCase):
    def test_context_id_is_deterministic(self):
        self.assertEqual(context_id("project", "an iPhone app"),
                         context_id("project", "an iPhone app"))

    def test_context_id_is_owner_scoped(self):
        self.assertNotEqual(context_id("project", "X", owner="alice"),
                            context_id("project", "X", owner="bob"))

    def test_context_id_differs_by_kind_and_subject(self):
        a = context_id("project", "X")
        b = context_id("goal", "X")
        c = context_id("project", "Y")
        self.assertEqual(len({a, b, c}), 3)


class AuthorityIntegrationTests(unittest.TestCase):
    def test_non_personal_signal_yields_no_context(self):
        sig = signal("I use Notion.", author="assistant")
        self.assertIsNone(derive_context(sig, evidence_refs=(REF,)))

    def test_derive_contexts_skips_non_personal(self):
        user_sig = signal("I use Spotify.", author="user")
        assistant_sig = signal("I use Notion.", author="assistant")
        records = derive_contexts([user_sig, assistant_sig],
                                  evidence_refs=(REF,), now=1000)
        self.assertEqual(len(records), 1)
        self.assertEqual(records[0].subject, "Spotify")


class ShapeTests(unittest.TestCase):
    def test_personal_context_is_typed(self):
        ctx = derive_context(signal("I use Spotify."), evidence_refs=(REF,))
        self.assertIsInstance(ctx, PersonalContext)
        self.assertEqual(ctx.confidence, 1.0)
        self.assertEqual(ctx.sensitivity, "personal")
        self.assertEqual(ctx.discovery_policy, DISCOVERY_ALLOWED)
        self.assertIn(ctx.discovery_policy, DISCOVERY_POLICIES)

    def test_constraints_capture_constraint_subject(self):
        ctx = derive_context(signal("It needs to work without a subscription."),
                             evidence_refs=(REF,))
        self.assertEqual(ctx.constraints, ("a subscription",))

    def test_entities_split_commas(self):
        ctx = derive_context(signal("I use Notion, Obsidian."),
                             evidence_refs=(REF,))
        self.assertEqual(ctx.entities, ("Notion", "Obsidian"))

    def test_single_subject_is_not_its_own_entity(self):
        ctx = derive_context(signal("I'm building an iPhone app."),
                             evidence_refs=(REF,))
        self.assertEqual(ctx.entities, ())


if __name__ == "__main__":
    unittest.main()
