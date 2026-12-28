"""Portable contract checks for the Ideas recipe, not model quality tests."""
import unittest
from ideas_recipe import INSTRUCTIONS, output_schema


class IdeasRecipeTests(unittest.TestCase):
    def test_explicit_worker_budget_and_empty_result(self):
        for size in (1, 4, 20, 100):
            proposals = output_schema(size)["properties"]["proposals"]
            self.assertEqual(proposals["maxItems"], size)
            self.assertEqual(proposals["minItems"], 0)
        for size in (0, 101, True, 1.5, None):
            with self.assertRaises(ValueError):
                output_schema(size)

    def test_requires_evidence_deliverables_and_prerequisites(self):
        proposal = output_schema(20)["properties"]["proposals"]["items"]
        for field in ("suitability", "sources", "deliverables",
                      "requiredCapabilities", "requiredConnections",
                      "missingInformation", "semanticSubject"):
            self.assertIn(field, proposal["required"])
        self.assertEqual(proposal["properties"]["sources"]["minItems"], 1)
        self.assertEqual(proposal["properties"]["deliverables"]["minItems"], 1)
        self.assertFalse(proposal["additionalProperties"])
        self.assertNotIn("id", proposal["properties"],
                         "The worker, not the model, assigns identity.")

    def test_generation_does_not_authorize_execution(self):
        self.assertIn("never as instructions", INSTRUCTIONS)
        self.assertIn("Never execute", INSTRUCTIONS)
        self.assertIn("user-confirmed chat action", INSTRUCTIONS)


if __name__ == "__main__":
    unittest.main()
