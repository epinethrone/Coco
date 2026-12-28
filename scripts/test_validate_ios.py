import json
from pathlib import Path
import unittest
from types import SimpleNamespace
from unittest import mock
from unittest.mock import patch

from validate_ios import (
    SIMULATOR_SIGNING_ARGS,
    UI_TESTS,
    create_validation_simulator,
    delete_validation_simulator,
    native_contract,
    prime_validation_simulator,
    runtime_candidates,
    version,
)
from verify_hermes import result_issues


class IOSValidationTests(unittest.TestCase):
    def test_requires_available_iphone_on_supported_runtime(self):
        def device(name, udid, available=True):
            return {"name": name, "udid": udid, "isAvailable": available, "state": "Shutdown"}

        prefix = "com.apple.CoreSimulator.SimRuntime.iOS-"
        devices = {
            prefix + "26-9": [device("iPhone 17", "old")],
            prefix + "27-0": [device("iPhone 17", "valid"), device("iPad", "tablet"),
                                device("iPhone 18", "unavailable", False)],
            prefix + "27-2": [device("iPhone 18", "newer")],
            "com.apple.CoreSimulator.SimRuntime.tvOS-27-0": [device("iPhone", "wrong")],
        }
        self.assertEqual(list(runtime_candidates(devices, (27, 1, 0))),
                         [((27, 0, 0), False, "iPhone 17", "valid")])

    def test_simulator_signing_retains_base_entitlements_without_a_certificate(self):
        self.assertIn("CODE_SIGNING_ALLOWED=YES", SIMULATOR_SIGNING_ARGS)
        self.assertIn("CODE_SIGN_IDENTITY=-", SIMULATOR_SIGNING_ARGS)
        self.assertIn("CODE_SIGN_INJECT_BASE_ENTITLEMENTS=YES", SIMULATOR_SIGNING_ARGS)
        self.assertNotIn("CODE_SIGNING_ALLOWED=NO", SIMULATOR_SIGNING_ARGS)

    def test_disposable_device_is_created_not_reused(self):
        template = "11111111-1111-1111-1111-111111111111"
        created = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
        runtime = "com.apple.CoreSimulator.SimRuntime.iOS-27-0"
        model = "com.apple.CoreSimulator.SimDeviceType.iPhone-18"
        inventory = json.dumps({"devices": {runtime: [
            {"udid": template, "deviceTypeIdentifier": model, "isAvailable": True},
            {"udid": "22222222-2222-2222-2222-222222222222", "deviceTypeIdentifier": model, "isAvailable": True},
        ]}})
        with patch("validate_ios.capture", side_effect=[inventory, created]) as capture:
            self.assertEqual(create_validation_simulator(template, {}), created)
            commands = [call.args[0] for call in capture.call_args_list]
            self.assertEqual(commands[0], ["xcrun", "simctl", "list", "devices", "available", "-j"])
            self.assertEqual(commands[1][:3], ["xcrun", "simctl", "create"])
            self.assertEqual(commands[1][-2:], [model, runtime])
            self.assertNotIn(template, commands[1])
        for existing in (template, "22222222-2222-2222-2222-222222222222"):
            with patch("validate_ios.capture", side_effect=[inventory, existing]):
                with self.assertRaises(RuntimeError):
                    create_validation_simulator(template, {})
        with patch("validate_ios.capture", return_value=json.dumps({"devices": {}})) as capture:
            with self.assertRaises(RuntimeError):
                create_validation_simulator(template, {})
            self.assertEqual(capture.call_count, 1)
        with patch("validate_ios.subprocess.run", side_effect=[SimpleNamespace(returncode=1),
                                                               SimpleNamespace(returncode=0)]) as run:
            self.assertTrue(delete_validation_simulator(created, {}))
            self.assertEqual([call.args[0] for call in run.call_args_list], [
                ["xcrun", "simctl", "shutdown", created],
                ["xcrun", "simctl", "delete", created],
            ])
        with patch("validate_ios.subprocess.run", return_value=SimpleNamespace(returncode=1)):
            self.assertFalse(delete_validation_simulator(created, {}))

    def test_version_parsing(self):
        self.assertEqual(version("27.2"), (27, 2, 0))
        self.assertEqual(version("27.0.1"), (27, 0, 1))
        with self.assertRaises(ValueError):
            version("unknown")

    def test_feed_and_ideas_native_contract_requires_executed_passes(self):
        names = [
            "FeedStorageTests/testExample",
            "FeedEditorLayoutTests/testExample",
            "FeedContextTests/testExample",
            "FeedGenerationTests/testExample",
            "FeedEditionScheduleTests/testExample",
            "FeedFeedbackTests/testExample",
            "IdeaStorageTests/testExample",
            "GoalStorageTests/testExample",
            "LibraryUsageTests/testExample",
            "ArchitecturalGuardTests/testExample",
        ]
        full = {"requiredTests": names + ["ConversationUITests/testOther"],
                "allowedSkips": ["SocketTests/optional"]}
        contract = native_contract("unit", full)
        self.assertEqual(contract["requiredTests"], names)
        for index in range(len(names)):
            incomplete = [name for i, name in enumerate(names) if i != index]
            with self.assertRaises(ValueError):
                native_contract("unit", {"requiredTests": incomplete, "allowedSkips": []})
        with self.assertRaises(ValueError):
            native_contract("unit", {"requiredTests": [], "allowedSkips": []})

        def tree(statuses=None):
            statuses = statuses or ["Passed"] * len(names)
            return {"testNodes": [{"nodeType": "Test Case",
                                   "nodeIdentifier": name + "()",
                                   "result": status}
                                  for name, status in zip(names, statuses)]}

        self.assertEqual(result_issues(tree(), contract), [])
        for status in ("Skipped", "Failed"):
            for index in range(len(names)):
                statuses = ["Passed"] * len(names)
                statuses[index] = status
                self.assertTrue(result_issues(tree(statuses), contract))
        for index in range(len(names)):
            without_one = tree()["testNodes"]
            del without_one[index]
            self.assertTrue(result_issues({"testNodes": without_one}, contract))
        for index in range(len(names)):
            self.assertTrue(result_issues({"testNodes": [tree()["testNodes"][index]]}, contract))
        self.assertTrue(result_issues({"testNodes": []}, contract))
        ui = native_contract("ui", full)
        self.assertIn("HermesUITests/testFeedInstructionsKeyboardAndPersistence", ui["requiredTests"])
        self.assertIn("HermesUITests/testFeedEmptyStateAndReversibleFeedback", ui["requiredTests"])
        self.assertIn("HermesUITests/testGoalsCreateCancelCompleteAndReopen", ui["requiredTests"])
        self.assertIn("HermesUITests/testLibraryBrowsePreviewAndMediaGallery", ui["requiredTests"])
        self.assertEqual(ui["allowedSkips"], [])

    def test_conditional_socket_fixture_skip_is_exact_and_failure_still_blocks(self):
        full = json.loads((Path(__file__).resolve().parent / "quality-contract.json").read_text())
        contract = native_contract("unit", full)
        feed_cases = [{"nodeType": "Test Case", "nodeIdentifier": name + "()", "result": "Passed"}
                      for name in contract["requiredTests"]]
        fixture = {"nodeType": "Test Case",
                   "nodeIdentifier": "SwitchSocketFixtureTests/sidebarLoadsIndependentlyOfGateway()",
                   "result": "Skipped"}
        self.assertEqual(result_issues({"testNodes": feed_cases + [fixture]}, contract), [])
        fixture["result"] = "Failed"
        self.assertTrue(result_issues({"testNodes": feed_cases + [fixture]}, contract))
        fixture["result"] = "Skipped"
        fixture["nodeIdentifier"] = "SwitchSocketFixtureTests/unlistedTest()"
        self.assertTrue(result_issues({"testNodes": feed_cases + [fixture]}, contract))

    def test_ui_gate_retains_existing_tests(self):
        required = {
            "testPermissionSpaceNavigationAndScreenshots",
            "testApprovalSurfacesStaySynchronized",
            "testActivityRequestShowsBusyState",
            "testPendingCardOffersEveryChoice",
            "testAllowSubmitsOnceAndDenySubmitsDeny",
            "testProfileTabsShareActivityChrome",
            "testUnifiedProfileDetailSheetGeometry",
            "testFeedInstructionsKeyboardAndPersistence",
            "testFeedEmptyStateAndReversibleFeedback",
            "testIdeasDetailAndFeedbackPersistence",
            "testIdeasConsentAndSourceExplanation",
            "testIdeasExecutionHistoryAndRepeatProtection",
            "testGoalsCreateCancelCompleteAndReopen",
            "testLibraryBrowsePreviewAndMediaGallery",
        }
        self.assertTrue(required.issubset(UI_TESTS))
        self.assertEqual(len(UI_TESTS), len(set(UI_TESTS)))

    def test_simulator_signing_uses_adhoc_base_entitlements(self):
        self.assertIn("CODE_SIGNING_ALLOWED=YES", SIMULATOR_SIGNING_ARGS)
        self.assertIn("CODE_SIGN_IDENTITY=-", SIMULATOR_SIGNING_ARGS)
        self.assertIn("CODE_SIGN_INJECT_BASE_ENTITLEMENTS=YES", SIMULATOR_SIGNING_ARGS)
        self.assertNotIn("CODE_SIGNING_ALLOWED=NO", SIMULATOR_SIGNING_ARGS)

    def test_create_validation_simulator_creates_fresh_uppercase_device(self):
        template_udid = "11111111-1111-1111-1111-111111111111"
        fresh_lower = "22222222-2222-4222-8222-22222222222a"
        listing = json.dumps({
            "devices": {
                "com.apple.CoreSimulator.SimRuntime.iOS-27-0": [{
                    "udid": template_udid,
                    "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17",
                    "isAvailable": True,
                }]
            }
        })
        calls = []

        def fake_capture(args, env=None):
            calls.append(args)
            if args[:4] == ["xcrun", "simctl", "list", "devices"]:
                return listing
            if args[:3] == ["xcrun", "simctl", "create"]:
                return fresh_lower
            raise AssertionError(f"Unexpected command: {args}")

        with mock.patch("validate_ios.capture", side_effect=fake_capture):
            udid = create_validation_simulator(template_udid, {})

        self.assertEqual(udid, fresh_lower.upper())
        self.assertEqual(calls[1][:3], ["xcrun", "simctl", "create"])
        self.assertNotIn("clone", calls[1])

    def test_create_validation_simulator_refuses_existing_device_and_missing_template(self):
        template_udid = "11111111-1111-1111-1111-111111111111"
        listing = json.dumps({
            "devices": {
                "com.apple.CoreSimulator.SimRuntime.iOS-27-0": [{
                    "udid": template_udid,
                    "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17",
                    "isAvailable": True,
                }]
            }
        })

        with mock.patch("validate_ios.capture", side_effect=[listing, template_udid.lower()]):
            with self.assertRaises(RuntimeError):
                create_validation_simulator(template_udid, {})

        with mock.patch("validate_ios.capture", return_value=json.dumps({"devices": {}})):
            with self.assertRaises(RuntimeError):
                create_validation_simulator(template_udid, {})

    def test_prime_and_delete_validation_simulator_order(self):
        udid = "33333333-3333-4333-8333-333333333333"
        seen = []

        def fake_run(args, env=None, check=False):
            seen.append((args, check))
            return mock.Mock(returncode=0)

        with mock.patch("validate_ios.subprocess.run", side_effect=fake_run):
            prime_validation_simulator(udid, {})
            deleted = delete_validation_simulator(udid, {})

        self.assertTrue(deleted)
        self.assertEqual([cmd for cmd, _ in seen], [
            ["xcrun", "simctl", "boot", udid],
            ["xcrun", "simctl", "bootstatus", udid, "-b"],
            ["xcrun", "simctl", "ui", udid, "appearance", "dark"],
            ["xcrun", "simctl", "ui", udid, "appearance", "light"],
            ["xcrun", "simctl", "shutdown", udid],
            ["xcrun", "simctl", "delete", udid],
        ])
        self.assertFalse(any("erase" in cmd for cmd, _ in seen))


if __name__ == "__main__":
    unittest.main()
