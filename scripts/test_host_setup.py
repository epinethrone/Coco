"""Exercise public setup in a disposable HOME, never the installed host."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
INSTALL = ROOT / "host-extension/install_feed.sh"
RUN = ROOT / "host-extension/run_feed.sh"


class HostSetupTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name)
        self.env = dict(os.environ, HOME=str(self.home), HERMES_HOME=str(self.home / "hermes"))

    def call(self, script, *args, **env):
        return subprocess.run(["bash", str(script), *args], env=dict(self.env, **env),
                              capture_output=True, text=True, timeout=30)

    def test_missing_option_values_fail_before_installation(self):
        for args in (("--user",), ("--profile",), ("--user", "--skip-writer")):
            with self.subTest(args=args):
                result = self.call(INSTALL, *args)
                self.assertEqual(result.returncode, 2)
                self.assertFalse((self.home / "hermes").exists())

    def test_install_without_runtime_preserves_collector_state(self):
        result = self.call(INSTALL, "--user", "fixture", "--skip-writer")
        self.assertEqual(result.returncode, 0, result.stderr)
        root = self.home / "hermes/coco-personalization"
        self.assertTrue((root / "code/host/personalization/connector_cli.py").is_file())
        marker = root / "store/fixture.txt"
        marker.write_text("preserve me")
        collectors = root / "collectors.json"
        collectors.write_text('{"collectors": []}\n')
        result = self.call(INSTALL, "--user", "fixture", "--skip-writer")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(marker.read_text(), "preserve me")
        self.assertEqual(collectors.read_text(), '{"collectors": []}\n')
        result = self.call(RUN, COCO_HOST=str(self.home / "host"))
        self.assertEqual(result.returncode, 1)
        self.assertIn("runtime is missing", result.stderr)


if __name__ == "__main__":
    unittest.main()
