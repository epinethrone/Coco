"""Portable architectural regression guards and negative controls.

Runs in fast preflight (no Xcode/macOS needed) to catch systemic failures
before they reach the dedicated iOS 27 simulator queue:
  1. Offline UI fixture isolation (no UserDefaults activation, no saved
     Keychain/host leaks, unique per-launch fixture caches).
  2. Finite sidebar settlement and native TabView accessibility labels.
  3. Disposable simulator lifecycle, ad-hoc Keychain signing, uppercase UUIDs,
     and iOS 27 appearance priming across runner scripts.
  4. Quality-contract, unit/UI test registration, and CI preflight wiring.
"""
import json
from pathlib import Path
import re
import unittest

import verify_hermes

ROOT = Path(__file__).resolve().parents[1]


def check_ci_and_runner_architecture(root, *, files=None):
    """Report architectural violations in CI workflows and native runners."""
    overrides = files or {}
    issues = []

    def read(rel):
        if rel in overrides:
            return overrides[rel]
        return (root / rel).read_text(encoding="utf-8")

    def require(ok, rule, detail):
        if not ok:
            issues.append(f"{rule}: {detail}")

    # 1. No production or harness Swift file may read uiHarness from UserDefaults.
    userdefaults_ui_harness = []
    for path in sorted((root / "Hermes").rglob("*.swift")):
        rel = path.relative_to(root).as_posix()
        stripped = verify_hermes.strip_swift_comments(read(rel))
        if re.search(r'UserDefaults[^\n]*\(\s*forKey:\s*"uiHarness"', stripped):
            userdefaults_ui_harness.append(rel)
    require(
        not userdefaults_ui_harness,
        "ARCH-HARNESS-01",
        f"uiHarness must be gated by explicit -uiHarness YES launch arguments, not UserDefaults: {userdefaults_ui_harness}",
    )

    # 2. Native runner scripts must use simulator ad-hoc signing (base entitlements
    #    for Keychain) and never CODE_SIGNING_ALLOWED=NO.
    for rel in ("scripts/validate_ios.py", "scripts/verify_hermes.py"):
        src = read(rel)
        require(
            "CODE_SIGNING_ALLOWED=NO" not in src
            and "CODE_SIGNING_ALLOWED=YES" in src
            and "CODE_SIGN_IDENTITY=-" in src
            and "CODE_SIGN_INJECT_BASE_ENTITLEMENTS=YES" in src,
            "ARCH-SIGN-01",
            f"{rel} must use simulator ad-hoc signing with base entitlements, never CODE_SIGNING_ALLOWED=NO.",
        )

    # 3. validate_ios.py must create/prime/delete a disposable simulator with
    #    uppercase UUID normalization and never clone or erase existing devices.
    validate_src = read("scripts/validate_ios.py")
    require(
        "def create_validation_simulator(" in validate_src
        and '"xcrun", "simctl", "create"' in validate_src
        and ".upper()" in validate_src
        and '"xcrun", "simctl", "clone"' not in validate_src
        and '"xcrun", "simctl", "erase"' not in validate_src,
        "ARCH-SIM-01",
        "validate_ios.py must create a fresh disposable simulator with an uppercase UUID (never clone or erase).",
    )
    require(
        "def prime_validation_simulator(" in validate_src
        and '"appearance", "dark"' in validate_src
        and '"appearance", "light"' in validate_src
        and "def delete_validation_simulator(" in validate_src
        and "delete_validation_simulator(udid, env)" in validate_src,
        "ARCH-SIM-02",
        "validate_ios.py must prime iOS 27 appearance (dark then light) and delete the owned simulator in finally.",
    )

    # 4. CI preflight workflow must watch and execute every guard suite.
    workflow = read(".github/workflows/ios-validation.yml")
    for required_path in (
        "'scripts/validate_ios.py'",
        "'scripts/test_validate_ios.py'",
        "'scripts/test_profile_design.py'",
        "'scripts/test_architectural_guards.py'",
        "'scripts/quality-contract.json'",
        "'scripts/verify_hermes.py'",
    ):
        require(
            required_path in workflow,
            "ARCH-CI-01",
            f"ios-validation.yml must watch {required_path} in pull_request.paths.",
        )
    for required_cmd in (
        "python3 -m unittest discover -s scripts -p test_validate_ios.py -v",
        "python3 -m unittest discover -s scripts -p test_profile_design.py -v",
        "python3 -m unittest discover -s scripts -p test_architectural_guards.py -v",
        "python3 scripts/verify_hermes.py --static-only",
        "swiftc -frontend -parse",
    ):
        require(
            required_cmd in workflow,
            "ARCH-CI-02",
            f"ios-validation.yml preflight must execute: {required_cmd}",
        )

    return issues


class ArchitecturalGuardsTests(unittest.TestCase):
    def test_ci_and_runner_architecture_passes_on_repository(self):
        self.assertEqual(check_ci_and_runner_architecture(ROOT), [])

    def test_source_and_contract_guards_pass_on_repository(self):
        contract = json.loads((ROOT / "scripts/quality-contract.json").read_text(encoding="utf-8"))
        self.assertEqual(verify_hermes.source_issues(ROOT), [])
        self.assertEqual(verify_hermes.contract_issues(ROOT, contract), [])

    def test_swift_lex_handles_extended_string_literals_without_swallowing_code(self):
        sample = r'''
        func helper() {
            let pattern = #"token\s*=\s*"([^"\\]+)""#
        }
        func probe() throws {
            guard !offlineFixture else { throw HermesFailure.failure("nope") }
        }
        '''
        compacted = verify_hermes.compact_swift(sample)
        self.assertIn("guard!offlineFixtureelse{throwHermesFailure.failure()}", compacted)
        self.assertNotIn("__HERMES_SESSION_TOKEN__", compacted)

    def test_architectural_swift_guards_are_registered_in_contract_and_native_unit_gate(self):
        contract = json.loads((ROOT / "scripts/quality-contract.json").read_text(encoding="utf-8"))
        required = set(contract["requiredTests"])
        discovered = verify_hermes.collect_swift_tests(ROOT)["HermesTests"]
        arch_swift_tests = sorted(name for name in discovered if name.startswith("ArchitecturalGuardTests/"))
        self.assertGreaterEqual(len(arch_swift_tests), 6)
        for test_name in arch_swift_tests:
            self.assertIn(test_name, required, f"Uncontracted architectural Swift test: {test_name}")

    def test_negative_mutations_fail_ci_and_runner_architecture(self):
        validate_src = (ROOT / "scripts/validate_ios.py").read_text(encoding="utf-8")
        verify_src = (ROOT / "scripts/verify_hermes.py").read_text(encoding="utf-8")
        workflow_src = (ROOT / ".github/workflows/ios-validation.yml").read_text(encoding="utf-8")
        harness_src = (ROOT / "Hermes/DebugHarness.swift").read_text(encoding="utf-8")

        mutations = [
            (
                "ARCH-HARNESS-01",
                {"Hermes/DebugHarness.swift": harness_src.replace(
                    "let uiHarnessActive: Bool = isUIHarnessLaunch(ProcessInfo.processInfo.arguments)",
                    'let uiHarnessActive: Bool = UserDefaults.standard.bool(forKey: "uiHarness")',
                )},
            ),
            (
                "ARCH-SIGN-01",
                {"scripts/validate_ios.py": validate_src.replace(
                    "CODE_SIGNING_ALLOWED=YES", "CODE_SIGNING_ALLOWED=NO"
                )},
            ),
            (
                "ARCH-SIGN-01",
                {"scripts/verify_hermes.py": verify_src.replace(
                    "CODE_SIGN_INJECT_BASE_ENTITLEMENTS=YES", "CODE_SIGNING_ALLOWED=NO"
                )},
            ),
            (
                "ARCH-SIM-01",
                {"scripts/validate_ios.py": validate_src.replace(".upper()", "")},
            ),
            (
                "ARCH-SIM-02",
                {"scripts/validate_ios.py": validate_src.replace('"appearance", "dark"', '"appearance", "noop"')},
            ),
            (
                "ARCH-CI-01",
                {".github/workflows/ios-validation.yml": workflow_src.replace(
                    "'scripts/test_architectural_guards.py'", "'scripts/removed.py'"
                )},
            ),
            (
                "ARCH-CI-02",
                {".github/workflows/ios-validation.yml": workflow_src.replace(
                    "python3 scripts/verify_hermes.py --static-only", "echo skipped"
                )},
            ),
        ]
        for expected_rule, overrides in mutations:
            issues = check_ci_and_runner_architecture(ROOT, files=overrides)
            self.assertTrue(
                any(issue.startswith(expected_rule + ":") for issue in issues),
                f"Mutation failed to trigger {expected_rule}: got {issues}",
            )


if __name__ == "__main__":
    unittest.main()
