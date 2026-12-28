"""Authority rules for conversation intent."""

import unittest

from personalization.conversation_authority import (
    INTERPRETATIONS, SOURCES, Interpretation, interpret, interpret_signal,
    personal_signals,
)
from personalization.conversation_signals import (
    SIGNAL_TYPES, extract_conversation_signals,
)


class AcceptanceTests(unittest.TestCase):
    def test_assistant_five_alternatives_are_not_adopted(self):
        # The assistant mentions five product alternatives; none may become
        # a user-owned fact or preference.
        text = ("You could use Notion, Obsidian, Evernote, Craft or Bear "
                "for your notes.")
        signals = extract_conversation_signals(text, author="assistant")
        self.assertEqual(personal_signals(signals), ())

    def test_assistant_usage_is_not_a_user_fact(self):
        # Even an intent-shaped assistant sentence ("I use X") must not be
        # read as the user's own usage.
        signals = extract_conversation_signals(
            "I use Notion for my own notes.", author="assistant")
        self.assertEqual([s.type for s in signals], ["active_project"])
        self.assertFalse(interpret_signal(signals[0]).personal)
        self.assertEqual(personal_signals(signals), ())


class AuthorityTableTests(unittest.TestCase):
    def test_user_statements_are_personal(self):
        for kind in ("explicit_interest", "active_project", "preference",
                     "constraint", "commitment", "rejected_option",
                     "active_problem", "resolution"):
            interp = interpret(kind, "user")
            self.assertTrue(interp.personal, kind)
            self.assertEqual(interp.kind, "direct", kind)

    def test_user_decision_is_strong(self):
        interp = interpret("decision", "user")
        self.assertTrue(interp.personal)
        self.assertEqual(interp.kind, "strong")

    def test_user_investigation_is_reinforcing(self):
        for kind in ("research_request", "comparison"):
            interp = interpret(kind, "user")
            self.assertTrue(interp.personal, kind)
            self.assertEqual(interp.kind, "reinforcing", kind)

    def test_recounted_suggestion_is_not_personal(self):
        # The user saying "you suggested X" is not adoption.
        interp = interpret("recommendation_received", "user")
        self.assertFalse(interp.personal)
        self.assertEqual(interp.kind, "proposed")

    def test_assistant_signals_are_never_personal(self):
        for kind in SIGNAL_TYPES:
            interp = interpret(kind, "assistant")
            self.assertFalse(interp.personal, kind)

    def test_assistant_completion_needs_support(self):
        interp = interpret("resolution", "assistant")
        self.assertFalse(interp.personal)
        self.assertEqual(interp.kind, "needs_support")

    def test_publisher_and_feed_are_non_personal(self):
        for source in ("publisher", "feed"):
            for kind in SIGNAL_TYPES:
                interp = interpret(kind, source)
                self.assertFalse(interp.personal, (source, kind))
                self.assertEqual(interp.kind, "non_personal")


class RobustnessTests(unittest.TestCase):
    def test_unknown_source_raises(self):
        with self.assertRaises(ValueError):
            interpret("decision", "stranger")

    def test_unknown_signal_type_is_conservative(self):
        interp = interpret("not_a_real_signal", "user")
        self.assertFalse(interp.personal)
        self.assertEqual(interp.kind, "non_personal")

    def test_interpretation_constants_are_exhaustive(self):
        self.assertEqual(len(INTERPRETATIONS), 6)
        self.assertEqual(len(set(INTERPRETATIONS)), 6)

    def test_sources_constant_lists_all_sources(self):
        self.assertEqual(len(SOURCES), 4)
        self.assertEqual(len(set(SOURCES)), 4)

    def test_interpret_signal_defaults_unknown_author_to_user(self):
        # An unattributed signal from the extractor is treated as the user's
        # own (the extractor's patterns are first-person by design).
        signals = extract_conversation_signals("I use Spotify.")
        self.assertEqual(signals[0].author, "")
        self.assertTrue(interpret_signal(signals[0]).personal)

    def test_author_is_copied_onto_signals(self):
        signals = extract_conversation_signals("I use Spotify.",
                                               author="assistant")
        self.assertEqual(signals[0].author, "assistant")

    def test_interpretation_shape(self):
        interp = interpret("decision", "user")
        self.assertIsInstance(interp, Interpretation)
        self.assertEqual(interp.note, "user-confirmed decision of current state")


if __name__ == "__main__":
    unittest.main()
