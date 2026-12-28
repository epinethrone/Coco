"""Deterministic conversation-intent extraction."""

import unittest

from personalization.conversation_signals import (
    SIGNAL_TYPES, ConversationSignal, extract_conversation_signals,
)


def types_of(text, *, language=None):
    return [s.type for s in extract_conversation_signals(text, language=language)]


def first_of(text, *, language=None):
    signals = extract_conversation_signals(text, language=language)
    return signals[0] if signals else None


class AcceptanceTests(unittest.TestCase):
    def test_four_intent_states_are_distinct(self):
        # "use", "considering", "don't want", "stopped using" must never
        # collapse into one keyword bucket.
        active = first_of("I use this.")
        considering = first_of("I'm considering this.")
        rejected = first_of("I don't want this.")
        stopped = first_of("I've stopped using this.")
        self.assertEqual(active.type, "active_project")
        self.assertEqual(considering.type, "explicit_interest")
        self.assertEqual(rejected.type, "rejected_option")
        self.assertEqual(stopped.type, "resolution")
        self.assertEqual(len({active.type, considering.type,
                              rejected.type, stopped.type}), 4)

    def test_subject_is_captured(self):
        self.assertEqual(first_of("I use Spotify.").subject, "Spotify")
        self.assertEqual(first_of("I don't want that provider.").subject,
                         "that provider")
        self.assertEqual(first_of("I've stopped using Notion.").subject,
                         "Notion")


class CategoryCoverageTests(unittest.TestCase):
    def test_every_category_has_a_deterministic_trigger(self):
        examples = {
            "explicit_interest": "I want to learn more about woodworking.",
            "research_request": "Find me a free alternative to Photoshop.",
            "active_problem": "This command isn't working at all.",
            "active_project": "I'm building an iPhone app for my notes.",
            "decision": "I've decided to use local inference.",
            "comparison": "Which of these services should I use?",
            "constraint": "It needs to work without a subscription.",
            "preference": "I prefer quiet local events.",
            "commitment": "I have an appointment next week.",
            "recommendation_received": "You suggested a particular service.",
            "rejected_option": "I don't want to use that provider.",
            "resolution": "This has now been fixed.",
        }
        for kind, text in examples.items():
            self.assertIn(kind, types_of(text), (kind, text))

    def test_signal_types_constant_lists_all_categories(self):
        self.assertEqual(len(SIGNAL_TYPES), 12)
        self.assertEqual(len(set(SIGNAL_TYPES)), 12)
        for kind in SIGNAL_TYPES:
            self.assertIsInstance(kind, str)


class LanguageTests(unittest.TestCase):
    def test_dutch_examples(self):
        self.assertIn("active_project",
                      types_of("Ik gebruik Obsidian.", language="nl"))
        self.assertIn("rejected_option",
                      types_of("Ik wil die provider niet.", language="nl"))
        self.assertIn("resolution",
                      types_of("Ik ben gestopt met Notion.", language="nl"))
        self.assertIn("explicit_interest",
                      types_of("Ik wil meer leren over houtbewerking.",
                               language="nl"))
        self.assertIn("commitment",
                      types_of("Ik heb een afspraak volgende week.",
                               language="nl"))

    def test_auto_detect_dutch(self):
        self.assertIn("active_project",
                      types_of("Ik gebruik Obsidian."))

    def test_auto_detect_defaults_to_english(self):
        self.assertIn("active_project", types_of("I use Obsidian."))


class RobustnessTests(unittest.TestCase):
    def test_empty_and_whitespace(self):
        self.assertEqual(extract_conversation_signals(""), ())
        self.assertEqual(extract_conversation_signals("   \n\t "), ())

    def test_invalid_language_raises(self):
        with self.assertRaises(ValueError):
            extract_conversation_signals("I use X.", language="de")

    def test_deterministic_confidence_is_one(self):
        signal = first_of("I use Spotify.")
        self.assertIsInstance(signal, ConversationSignal)
        self.assertEqual(signal.confidence, 1.0)
        self.assertEqual(signal.sentence, "I use Spotify.")

    def test_no_false_positive_on_plain_text(self):
        self.assertEqual(types_of("The weather is nice today."), [])

    def test_duplicate_signal_is_deduplicated(self):
        signals = extract_conversation_signals(
            "I use Spotify. I use Spotify.")
        self.assertEqual([s.type for s in signals], ["active_project"])
        self.assertEqual(len(signals), 1)


if __name__ == "__main__":
    unittest.main()
