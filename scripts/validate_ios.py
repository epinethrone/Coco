#!/usr/bin/env python3
"""Run the same real iOS 27 native validation on a Mac or in GitHub Actions."""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import uuid

from verify_hermes import result_issues

ROOT = Path(__file__).resolve().parents[1]
# Simulator-only ad-hoc signing retains the app identifier/base entitlements
# needed by the real iOS Keychain. No device provisioning or certificates.
SIMULATOR_SIGNING_ARGS = (
    "CODE_SIGNING_ALLOWED=YES", "CODE_SIGN_IDENTITY=-",
    "CODE_SIGN_INJECT_BASE_ENTITLEMENTS=YES",
)
UI_TESTS = (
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
    "FeedHostProjectionUITests/testCalendarPreviewUsesNonlocalSourceZone",
    "FeedHostProjectionUITests/testHostProjectionAuthorizationRequiredDoesNotDisplayCachedRows",
    "FeedHostProjectionUITests/testHostProjectionRendersContentAndLoadsEarlierEditions",
    "FeedHostProjectionUITests/testHostProjectionReportsFailureInsteadOfShowingSampleContent",
    "FeedHostProjectionUITests/testHostProjectionReportsOfflineAndCanRetry",
    "FeedHostProjectionUITests/testPublisherHeroIsFullColumnWithPlainSourceLine",
    "FeedHostProjectionUITests/testPublisherHeroIsFullColumnWithPlainSourceLineDark",
    "FeedHostProjectionUITests/testWhyThisPostSlidesInfoIconAndRevealsExplanation",
    "SemanticActivityUITests/testSemanticActivityDetailsLightAndDark",
    "SemanticActivityUITests/testSemanticActivityHistoryGeometryLightAndDark",
)


def native_contract(kind, full_contract):
    """Require named results, not just a successful xcodebuild exit code."""
    if kind == "unit":
        prefixes = ("FeedStorageTests/", "FeedEditorLayoutTests/", "FeedContextTests/",
                    "FeedGenerationTests/", "FeedEditionScheduleTests/", "FeedFeedbackTests/",
                    "IdeaStorageTests/", "GoalStorageTests/",
                    "LibraryUsageTests/", "ArchitecturalGuardTests/")
        required = [name for name in full_contract["requiredTests"] if name.startswith(prefixes)]
        if not all(any(name.startswith(prefix) for name in required) for prefix in prefixes):
            raise ValueError("Feed, Ideas, Goals, Library or ArchitecturalGuard unit-test contract is missing.")
        allowed = full_contract["allowedSkips"]
    elif kind == "ui":
        required = [f"HermesUITests/{test}" if "/" not in test else test for test in UI_TESTS]
        allowed = []
    else:
        raise ValueError(f"Unknown native suite: {kind}")
    return {"requiredTests": required, "allowedSkips": allowed}


def version(value):
    match = re.fullmatch(r"(\d+)(?:\.(\d+))?(?:\.(\d+))?", value.strip())
    if not match:
        raise ValueError(f"Unrecognized version: {value}")
    return tuple(int(part or 0) for part in match.groups())


def runtime_candidates(devices, sdk):
    """Only available iPhones on iOS 27+, no deployment-target downgrade."""
    for key, entries in devices.items():
        match = re.search(r"\.iOS-(\d+(?:-\d+){0,2})$", key)
        if not match:
            continue
        runtime = version(match.group(1).replace("-", "."))
        if runtime[0] < 27 or runtime[:2] > sdk[:2]:
            continue
        for device in entries:
            name = device.get("name", "")
            udid = device.get("udid", "")
            if device.get("isAvailable") is True and name.startswith("iPhone") and udid:
                yield (runtime, device.get("state") == "Booted", name, udid)


def capture(args, env):
    return subprocess.check_output(args, env=env, text=True, stderr=subprocess.STDOUT).strip()


def select_xcode():
    if os.environ.get("DEVELOPER_DIR"):
        roots = [Path(os.environ["DEVELOPER_DIR"])]
    else:
        roots = sorted(Path("/Applications").glob("Xcode*.app"))
        try:
            roots.append(Path(capture(["xcode-select", "-p"], os.environ)))
        except (OSError, subprocess.CalledProcessError):
            pass
    candidates = []
    visited = set()
    for root in roots:
        dev = (root / "Contents/Developer" if root.suffix == ".app" else root).resolve()
        if dev in visited:
            continue
        visited.add(dev)
        env = dict(os.environ, DEVELOPER_DIR=str(dev))
        try:
            xcode = capture(["xcodebuild", "-version"], env)
            match = re.search(r"^Xcode\s+(\d+(?:\.\d+){0,2})", xcode)
            if not match or version(match.group(1))[0] < 27:
                continue
            sdk = version(capture(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-version"], env))
            if sdk[0] < 27:
                continue
            devices = json.loads(capture(["xcrun", "simctl", "list", "devices", "available", "-j"], env))["devices"]
            for runtime, booted, name, udid in runtime_candidates(devices, sdk):
                candidates.append((runtime, sdk, version(match.group(1)), booted, name, udid, str(dev), xcode))
        except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
            print(f"Skipping {dev}: {error}", file=sys.stderr)
    if not candidates:
        raise RuntimeError("No Xcode 27+ SDK with an available iOS 27+ iPhone simulator. Install the iOS simulator in Xcode Settings > Components.")
    return max(candidates)


def create_validation_simulator(template, env):
    """Create, never clone or reuse, a disposable device of the selected type."""
    devices = json.loads(capture(["xcrun", "simctl", "list", "devices", "available", "-j"], env))["devices"]
    matches = [(runtime_id, item["deviceTypeIdentifier"])
               for runtime_id, rows in devices.items()
               for item in rows if item.get("udid") == template
               and item.get("isAvailable") is True]
    if len(matches) != 1:
        raise RuntimeError("Selected simulator template is no longer available.")
    runtime_id, model = matches[0]
    created = capture(["xcrun", "simctl", "create", f"Coco validation {uuid.uuid4()}",
                       model, runtime_id], env)
    udid = str(uuid.UUID(created)).upper()
    existing = {str(item.get("udid", "")).lower()
                for rows in devices.values() for item in rows}
    if udid.lower() in existing:
        raise RuntimeError("Simulator creation returned an existing device; refusing to use it.")
    return udid


def prime_validation_simulator(udid, env):
    """Boot and prime a fresh iOS 27 simulator's appearance preference domain."""
    subprocess.run(["xcrun", "simctl", "boot", udid], env=env, check=True)
    subprocess.run(["xcrun", "simctl", "bootstatus", udid, "-b"], env=env, check=True)
    subprocess.run(["xcrun", "simctl", "ui", udid, "appearance", "dark"], env=env, check=True)
    subprocess.run(["xcrun", "simctl", "ui", udid, "appearance", "light"], env=env, check=True)


def delete_validation_simulator(udid, env):
    """Never erase another simulator; only shut down and delete the owned UDID."""
    subprocess.run(["xcrun", "simctl", "shutdown", udid], env=env, check=False)
    return subprocess.run(["xcrun", "simctl", "delete", udid], env=env, check=False).returncode == 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--results-dir", type=Path, help="Fresh output directory (default: a new temporary directory)")
    args = parser.parse_args()
    if sys.platform != "darwin":
        parser.error("Native iOS validation requires macOS and Xcode 27+.")
    out = args.results_dir.resolve() if args.results_dir else Path(tempfile.mkdtemp(prefix="coco-native-"))
    out.mkdir(parents=True, exist_ok=True)
    for name in ("CocoTests.xcresult", "CocoPermissionSpaceUITests.xcresult", "validation.json"):
        if (out / name).exists():
            parser.error(f"Existing result {out / name}; use a fresh directory.")
    runtime, sdk, xcode_version, _, device, template, dev, xcode = select_xcode()
    env = dict(os.environ, DEVELOPER_DIR=dev)
    full_contract = json.loads((ROOT / "scripts" / "quality-contract.json").read_text())
    metadata = {
        "commit": capture(["git", "-C", str(ROOT), "rev-parse", "HEAD"], env),
        "working_tree_clean": not bool(capture(["git", "-C", str(ROOT), "status", "--porcelain"], env)),
        "xcode": xcode, "sdk": sdk, "runtime": runtime, "device": device,
        "udid": None, "simulator_deleted": None,
        "signing": "simulator-ad-hoc", "unit": "not_run", "ui": "not_run",
    }
    udid = None
    try:
        udid = create_validation_simulator(template, env)
        metadata["udid"] = udid
        print(json.dumps(metadata, indent=2), flush=True)
        print(f"Result bundles: {out}", flush=True)
        prime_validation_simulator(udid, env)
        common = [
            "xcodebuild", "-project", str(ROOT / "Hermes.xcodeproj"), "-scheme", "Hermes",
            "-configuration", "Debug", "-destination", f"platform=iOS Simulator,id={udid}",
            "-derivedDataPath", str(out / "DerivedData"), "-parallel-testing-enabled", "NO",
            *SIMULATOR_SIGNING_ARGS,
        ]
        for name, bundle, selected in (
            ("unit", "CocoTests.xcresult", ["-only-testing:HermesTests"]),
            ("ui", "CocoPermissionSpaceUITests.xcresult",
             [f"-only-testing:HermesUITests/{'HermesUITests/' + test if '/' not in test else test}"
              for test in UI_TESTS]),
        ):
            metadata[name] = "running"
            result = subprocess.run(common + ["-resultBundlePath", str(out / bundle)] + selected + ["test"],
                                    cwd=ROOT, env=env, check=False)
            if result.returncode != 0:
                metadata[name] = "failed"
                return result.returncode
            try:
                raw = capture(["xcrun", "xcresulttool", "get", "test-results", "tests",
                               "--path", str(out / bundle)], env)
                issues = result_issues(json.loads(raw), native_contract(name, full_contract))
            except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
                issues = [f"Cannot verify executed test results: {error}"]
            if issues:
                metadata[name] = "failed"
                metadata[f"{name}_issues"] = issues
                print("\n".join(issues), file=sys.stderr)
                return 1
            metadata[name] = "passed"
        return 0
    finally:
        if udid is not None:
            try:
                metadata["simulator_deleted"] = delete_validation_simulator(udid, env)
            except OSError as error:
                print(f"Simulator cleanup failed: {error}", file=sys.stderr)
                metadata["simulator_deleted"] = False
        (out / "validation.json").write_text(json.dumps(metadata, indent=2) + "\n")
        if summary := os.environ.get("GITHUB_STEP_SUMMARY"):
            with open(summary, "a") as stream:
                stream.write(f"Commit: {metadata['commit']}\n\nXcode: {xcode.splitlines()[0]}; iOS simulator: {'.'.join(map(str, runtime))}; SDK: {'.'.join(map(str, sdk))}.\n\nUnit: {metadata['unit']}; UI: {metadata['ui']}; disposable simulator deleted: {metadata['simulator_deleted']}.\n")
        if metadata["simulator_deleted"] is False:
            raise RuntimeError(f"Unable to delete owned validation simulator {udid}.")


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (RuntimeError, OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        print(f"Native validation setup failed: {error}", file=sys.stderr)
        sys.exit(1)
