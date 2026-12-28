import importlib.util
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location(
    "check_privacy", Path(__file__).with_name("check_privacy.py"))
privacy = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(privacy)


def rules(text, terms=()):
    return {rule for _, rule in privacy.findings(text, terms)}


class PrivacyCheckTests(unittest.TestCase):
    # Built from parts, so this file passes its own check.
    def test_every_rule_catches_its_kind(self):
        for expected, parts in (
            ("home folder", ("/Users/", "janedoe/Documents")),
            ("private network name", ("https://mac.", "tail1a2b3c", ".ts.net")),
            ("Apple team", ("DEVELOPMENT_TEAM = ", "Z9Y8X7W6V5")),
            ("device identifier", ("00008", "150-", "0011223344556677")),
            ("private key", ("-----BEGIN ", "PRIVATE KEY-----\n", "MC4CAQAwBQYDK2VwBCIE")),
            ("access token", ("gh", "p_", "a1" * 18)),
            ("signed token", ("eyJ", "a" * 20, ".eyJ", "b" * 20, ".", "c" * 20)),
            ("e-mail address", ("jane.doe@", "gmail", ".com")),
            ("e-mail address", ("user@", "gmail", ".com")),
        ):
            with self.subTest(expected):
                self.assertEqual(rules("x " + "".join(parts)), {expected})

    def test_placeholders_pass(self):
        for text in ("/Users/someone/notes", "/home/you/.hermes", "https://a.example.ts.net",
                     "DEVELOPMENT_TEAM = ABCDE12345", "jane@example.org", "icon@2x.png",
                     "1+name@users.noreply.github.com", "https://user.example", "your-mac.ts.net",
                     "https://user:pass@example.org/a", "https://user@swift.org/a",
                     "https://user:secret@swift.org/a"):
            with self.subTest(text):
                self.assertEqual(rules(text), set())

    def test_private_words_match_whole_words_without_being_printed(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "terms.txt"
            path.write_text("# comment\n\nMaple Lane\nzed\n")
            terms = privacy.owner_terms(path)
        self.assertEqual(rules("at maple lane 4", terms), {"owner's private word"})
        self.assertEqual(rules("com.zed.app", terms), {"owner's private word"})
        self.assertEqual(rules("amazed", terms), set())
        self.assertNotIn("maple", repr(privacy.findings("maple lane", terms)).lower())

    def test_history_checks_all_names_for_the_same_blob(self):
        with tempfile.TemporaryDirectory() as folder:
            repo = Path(folder)
            env = dict(os.environ, GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull,
                       GIT_AUTHOR_NAME="Fixture", GIT_COMMITTER_NAME="Fixture",
                       GIT_AUTHOR_EMAIL="fixture@users.noreply.github.com",
                       GIT_COMMITTER_EMAIL="fixture@users.noreply.github.com")
            env.pop("GIT_INDEX_FILE", None)
            def git(*args):
                subprocess.run(("git", *args), cwd=repo, env=env, check=True,
                               stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
            git("init", "-q")
            (repo / "ordinary.txt").write_text("identical synthetic content\n")
            (repo / "maple-lane.txt").write_text("identical synthetic content\n")
            git("add", ".")
            git("-c", "core.hooksPath=/dev/null", "commit", "-qm", "fixture")
            terms_file = repo / "terms.txt"
            terms_file.write_text("maple-lane\n")
            with patch.object(privacy, "ROOT", repo), patch.dict(os.environ, env, clear=True):
                paths = list(privacy.history_names())
                terms = privacy.owner_terms(terms_file)
                self.assertTrue(any(privacy.findings(name, terms) for _, name in paths))
                self.assertEqual(len(list(privacy.history())), 1)

    def test_neutral_identity_only_for_unique_initial_commit(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(privacy, "ROOT", Path(tmp)):
            env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
            for role in ("AUTHOR", "COMMITTER"):
                env[f"GIT_{role}_NAME"] = "Coco Contributors"
                env[f"GIT_{role}_EMAIL"] = "contributors@example.invalid"
            with patch.dict(os.environ, env, clear=True):
                privacy.git("init", "-q")
                commit = ("commit", "-q", "--allow-empty", "-m", "Initial Coco source release")
                privacy.git(*commit)
                self.assertFalse(list(privacy.commits(())))
                with patch.dict(os.environ, GIT_COMMITTER_NAME="Other"):
                    privacy.git(*commit, "--amend")
                self.assertTrue(list(privacy.commits(())))
                privacy.git(*commit, "--amend")
                privacy.git(*commit)
                self.assertEqual(len(list(privacy.commits(()))), 1)

    def test_only_noreply_authors_are_accepted(self):
        self.assertTrue(privacy.AUTHOR.match("1+name@users.noreply.github.com"))
        self.assertIsNone(privacy.AUTHOR.match("name@example.org"))


if __name__ == "__main__":
    unittest.main()
