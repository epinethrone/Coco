"""Run Python schema validation and a standalone Swift consumer against synthetic output."""
import copy
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from jsonschema import Draft202012Validator, FormatChecker
from produce import produce

HERE = Path(__file__).resolve().parent
SCHEMA = json.loads((HERE / "schema.json").read_text())
VALIDATOR = Draft202012Validator(SCHEMA, format_checker=FormatChecker())

class Contract(unittest.TestCase):
    def test_schema_and_golden(self):
        Draft202012Validator.check_schema(SCHEMA)
        page = produce()
        VALIDATOR.validate(page)
        self.assertEqual(page, json.loads((HERE / "golden-sync.json").read_text()))
        registry = json.loads((HERE / "registry.json").read_text())
        self.assertEqual(len(set(registry["categories"])), len(registry["categories"]))

    def test_auxiliary_envelopes(self):
        fixtures = json.loads((HERE / "golden-auxiliary.json").read_text())
        self.assertEqual(len(fixtures), 7)
        for envelope in fixtures:
            with self.subTest(kind=envelope["kind"]):
                VALIDATOR.validate(envelope)
        effect = fixtures[0]
        self.assertEqual(effect["data"]["run_state"], "failed")
        self.assertEqual(effect["data"]["effect_class"], "confirmed_effect")
        for field, value in (("authority_sequence", -1), ("effect_class", "model_says_success"),
                             ("revision", "bad revision"), ("effect_state", "invented"), ("operation_id", None),
                             ("execution_id", None), ("artifacts", [])):
            invalid = copy.deepcopy(effect)
            invalid["data"][field] = value
            self.assertFalse(VALIDATOR.is_valid(invalid))
        for index, field, value in ((1, "mode", "unknown"), (2, "kind", "html"),
                                    (4, "visible_ms", 999), (4, "visible_fraction", 0.49)):
            invalid = copy.deepcopy(fixtures[index])
            invalid["data"][field] = value
            self.assertFalse(VALIDATOR.is_valid(invalid))

    def test_python_to_swift(self):
        page = produce()
        with tempfile.TemporaryDirectory() as tmp:
            executable = Path(tmp) / "decode"
            subprocess.run(["swiftc", str(HERE / "Decode.swift"), "-o", str(executable)], check=True)
            def run(obj, ok):
                result = subprocess.run([str(executable)], input=json.dumps(obj).encode(),
                                        capture_output=True)
                self.assertEqual(result.returncode == 0, ok, result.stderr.decode())
            run(page, True)
            for readiness in ("needs_info", "needs_authorization", "blocked"):
                variant = copy.deepcopy(page)
                variant["data"]["changes"][2]["entity"]["readiness"] = readiness
                VALIDATOR.validate(variant)
                run(variant, True)
            cases = [
                (["scope", "principal_id"], "principal-b", True),
                (["scope", "profile_id"], "profile-b", True),
                (["scope", "authorization_epoch"], 2, True),
                (["schema_version"], 2, False),
                (["data", "changes", 1, "entity", "revision"], "bad rev", False),
                (["data", "changes", 1, "entity", "revision"], "opaque-r\n", False),
                (["data", "changes", 1, "entity", "title"], 42, False),
                (["data", "changes", 1, "entity", "body"], "x"*8001, False),
                (["data", "changes", 1, "sequence"], 1, True),
                (["data", "changes", 1, "transaction_end_sequence"], 1, True),
                (["data", "changes", 1, "transaction_id"], "bad transaction", False),
                (["data", "changes", 1, "transaction_id"], "other-transaction", True),
                (["data", "changes", 1, "transaction_end_sequence"], 6, True),
                (["data", "complete_watermark"], 4, True),
                (["data", "changes", 2, "entity", "readiness"], "unknown", False),
                (["data", "changes", 2, "entity", "execution_offer", "mode"], "model_generated", False),
                (["data", "base_watermark"], 1, True),
            ]
            for path, value, structurally_valid in cases:
                with self.subTest(path=path):
                    bad = copy.deepcopy(page)
                    node = bad
                    for segment in path[:-1]:
                        node = node[segment]
                    node[path[-1]] = value
                    self.assertEqual(VALIDATOR.is_valid(bad), structurally_valid)
                    run(bad, False)

if __name__ == "__main__":
    unittest.main(verbosity=2)
