import copy
import unittest

from personalization.feed_recipe import (ARTWORK, CATEGORIES, EvidencePolicy, output_schema,
                                         suggest_action, validate_items, validate_output)


class FeedRecipeTests(unittest.TestCase):
    def item(self, index=0, category="email"):
        return {
            "semanticSubject": f"Workshop {index}",
            "semanticUpdate": f"Confirmed reservation {index}",
            "category": category,
            "title": f"Room {index + 1} reservation confirmed",
            "bodyMarkdown": f"The organizer confirmed Room {index + 1}.\n\n**Bring:** the revised outline.",
            "why": "The confirmed event is relevant to the workshop preparation.",
            "sources": [{"id": f"record-{index}", "revision": "r1"}],
            "previews": [{"sourceId": f"record-{index}", "previewId": f"preview-{index}"}],
        }

    def policy(self, count=1):
        return {(f"record-{i}", "r1"): EvidencePolicy(frozenset({f"preview-{i}"}))
                for i in range(count)}

    def test_single_authorized_record_is_sufficient_and_multiple_categories_are_unbounded_by_three(self):
        one = self.item()
        self.assertEqual(validate_output({"items": [one]}, evidence=self.policy(), max_items=8), [one])
        items = [self.item(i, category) for i, category in enumerate(CATEGORIES)]
        self.assertEqual(validate_output({"items": items}, evidence=self.policy(len(items)),
                                         max_items=24), items)
        self.assertEqual(output_schema(24)["properties"]["items"]["maxItems"], 24)
        self.assertEqual(validate_output({"items": []}, evidence={}, max_items=8), [])

    def test_different_authorized_contexts_cannot_reuse_each_others_references(self):
        item_a = self.item(0)
        item_b = self.item(1, "vault")
        a = {("record-0", "r1"): EvidencePolicy(frozenset({"preview-0"}))}
        b = {("record-1", "r1"): EvidencePolicy(frozenset({"preview-1"}))}
        self.assertEqual(validate_output({"items": [item_a]}, evidence=a, max_items=2), [item_a])
        self.assertEqual(validate_output({"items": [item_b]}, evidence=b, max_items=2), [item_b])
        with self.assertRaises(ValueError):
            validate_output({"items": [item_a]}, evidence=b, max_items=2)

    def test_unknown_stale_missing_and_duplicate_source_references_fail_atomically(self):
        for sources in (
            [], [{"id": "unknown", "revision": "r1"}],
            [{"id": "record-0", "revision": "old"}],
            [{"id": "record-0", "revision": "r1"}] * 2,
        ):
            item = self.item()
            item["sources"] = sources
            with self.assertRaises(ValueError):
                validate_output({"items": [item]}, evidence=self.policy(), max_items=8)

    def test_preview_must_belong_to_a_cited_authorized_record(self):
        for preview in (
            {"sourceId": "record-1", "previewId": "preview-1"},
            {"sourceId": "record-0", "previewId": "invented"},
        ):
            item = self.item()
            item["previews"] = [preview]
            with self.assertRaises(ValueError):
                validate_output({"items": [item]}, evidence=self.policy(2), max_items=8)

    def test_model_cannot_supply_links_or_active_markup_or_unknown_fields(self):
        for body in (
            "[fake](https://unknown.invalid)", "<img src='x'>",
            "![photo](data:image/png;base64,abc)", "[file](file:///tmp/private)",
            "https://unknown.invalid",
        ):
            item = self.item()
            item["bodyMarkdown"] = body
            with self.assertRaises(ValueError):
                validate_output({"items": [item]}, evidence=self.policy(), max_items=8)
        item = self.item()
        item["sourceURL"] = "https://unknown.invalid"
        with self.assertRaises(ValueError):
            validate_output({"items": [item]}, evidence=self.policy(), max_items=8)

    def test_question_and_duplicate_semantic_update_are_not_an_edition(self):
        item = self.item()
        item["title"] = "What would you like to explore?"
        with self.assertRaises(ValueError):
            validate_output({"items": [item]}, evidence=self.policy(), max_items=8)
        first = self.item()
        other = copy.deepcopy(first)
        other["semanticSubject"] = "  WORKSHOP 0 "
        other["title"] = "The booking is confirmed"
        with self.assertRaises(ValueError):
            validate_output({"items": [first, other]}, evidence=self.policy(), max_items=8)

    def test_non_english_source_content_is_not_keyword_filtered(self):
        item = self.item()
        item["title"] = "Vergadering bevestigd"
        item["bodyMarkdown"] = "De organisator heeft zaal 1 bevestigd.\n\nNeem het bijgewerkte plan mee."
        item["why"] = "De afspraak staat in de agenda."
        self.assertEqual(validate_output({"items": [item]}, evidence=self.policy(), max_items=8), [item])

    def test_benign_prose_is_not_active_markup(self):
        for body in (
            "Hotel: Room 4 is confirmed.",
            "Profile: the work outline was updated.",
            "The organizer [Alice] confirmed the event.",
            "The condition a < b holds.",
            "The condition a <b remains unchanged.",
            "Data: the measurement was updated.",
        ):
            item = self.item()
            item["bodyMarkdown"] = body
            self.assertEqual(validate_output({"items": [item]}, evidence=self.policy(),
                                             max_items=8), [item])

    def test_active_markup_urls_and_credential_material_still_fail(self):
        for body in (
            "<script>alert(1)</script>", "<iframe src='x'>",
            "<!-- hidden -->", "<?xml version='1.0'?>",
            "[label](https://unknown.invalid)", "[label][id]\n[id]: https://unknown.invalid",
            "Visit https://unknown.invalid", "file:/tmp/private",
            "javascript:alert(1)", "data:text/html,example",
            "Authorization: Bearer synthetic-token-123456789",
            "password=synthetic-secret",
            "-----BEGIN PRIVATE KEY-----",
        ):
            item = self.item()
            item["bodyMarkdown"] = body
            with self.assertRaises(ValueError):
                validate_output({"items": [item]}, evidence=self.policy(), max_items=8)

    def test_partial_validation_does_not_poison_valid_items_or_accept_all_rejected(self):
        valid = self.item()
        malformed = copy.deepcopy(valid)
        malformed["sources"] = [{"id": "stale", "revision": "r1"}]
        duplicate = copy.deepcopy(valid)
        duplicate["title"] = "The reservation is confirmed"
        unrelated = self.item(1, "vault")
        result = validate_items({"items": [malformed, valid, duplicate, unrelated]},
                                evidence=self.policy(2), max_items=8)
        self.assertEqual(result.items, (valid, unrelated))
        self.assertEqual(result.rejected_count, 2)
        with self.assertRaises(ValueError):
            validate_items({"items": [malformed]}, evidence=self.policy(), max_items=8)
        with self.assertRaises(ValueError):
            validate_items({"items": [], "unexpected": True}, evidence={}, max_items=8)
        self.assertEqual(validate_items({"items": []}, evidence={}, max_items=8).items, ())

    def test_worker_budget_is_enforced(self):
        with self.assertRaises(ValueError):
            output_schema(0)
        with self.assertRaises(ValueError):
            output_schema(True)
        with self.assertRaises(ValueError):
            validate_output({"items": [self.item(), self.item(1)]},
                            evidence=self.policy(2), max_items=1)


    def test_emoji_artwork_action_and_blocks_survive_validation(self):
        item = self.item()
        item.update({
            "emoji": "\U0001F4BC", "artwork": "briefcase",
            "action": {"kind": "apply", "label": "Help me apply",
                       "objective": "Draft an application for the confirmed role."},
            "blocks": [{"kind": "job", "title": "Workshop coordinator",
                        "rows": [{"label": "Place", "value": "Exampletown"}]},
                       {"kind": "chart", "title": "Applications",
                        "points": [{"label": "Oct", "value": 3},
                                   {"label": "Nov", "value": 7}]}],
        })
        checked = validate_output({"items": [item]}, evidence=self.policy(), max_items=8)[0]
        self.assertEqual(checked["emoji"], "\U0001F4BC")
        self.assertEqual(checked["artwork"], "briefcase")
        self.assertEqual(checked["action"]["kind"], "apply")
        self.assertEqual(len(checked["blocks"]), 2)
        schema = output_schema(8)["properties"]["items"]["items"]
        self.assertEqual(set(schema["properties"]["artwork"]["enum"]), set(ARTWORK))

    def test_digest_shape_and_bare_topic_headline_are_rejected(self):
        for title, body in (
            ("Gardening", "This topic appeared in 4 of your recent selected messages."),
            ("Gardening update", "Suggested question: What about gardening?"),
            ("Gardening", "A substantive body about a confirmed workshop."),
        ):
            item = self.item()
            item["title"] = title
            item["bodyMarkdown"] = body
            with self.assertRaises(ValueError):
                validate_output({"items": [item]}, evidence=self.policy(), max_items=8)

    def test_unknown_artwork_action_and_block_kind_are_rejected(self):
        for patch in ({"artwork": "rocket"},
                      {"action": {"kind": "buy", "label": "Buy it", "objective": "Buy it now."}},
                      {"blocks": [{"kind": "html", "title": "Raw"}]},
                      {"blocks": [{"kind": "chart", "title": "One point",
                                   "points": [{"label": "Oct", "value": 3}]}]},
                      {"emoji": "abc"}):
            item = self.item()
            item.update(patch)
            with self.assertRaises(ValueError):
                validate_output({"items": [item]}, evidence=self.policy(), max_items=8)

    def test_suggest_action_follows_situation_not_blanket_review(self):
        # The action kind follows the situation; a generic news
        # item is "discuss", never a blanket "review".
        signal = lambda kind: type("S", (), {"kind": kind})()
        self.assertEqual(suggest_action("news", [])["kind"], "discuss")
        self.assertEqual(
            suggest_action("news", [signal("deadline")])["kind"], "remind")
        self.assertEqual(
            suggest_action("news", [signal("person")])["kind"], "draft")
        self.assertEqual(
            suggest_action("news", [signal("project")])["kind"], "review")
        self.assertEqual(
            suggest_action("opportunity", [])["kind"], "research")
        self.assertEqual(
            suggest_action("release", [])["kind"], "plan")
        self.assertEqual(
            suggest_action("event", [])["kind"], "remind")


if __name__ == "__main__":
    unittest.main()
