#!/bin/bash
# Run the Activity replay rig inside the REAL iOS app's HermesTests on this Mac
# ("Designed for iPad" destination). Builds once with build-for-testing into
# DerivedData next to the worktree, then reuses it.
#
# usage: qa/activity-replay/run_app.sh <input dir with *.session.json> <output dir> [--build]
# env:   COCO_REPLAY_WRITER=production|silent  COCO_REPLAY_MAX_GAP_MS=8000
#        COCO_REPLAY_RENDER=first|all|none|<session,...>  COCO_REPLAY_ONLY=<session,...>
#
# The app is sandboxed on macOS, so input is staged inside its container
# (~/Library/Containers/<bundle id>/Data/coco-replay) and the results are
# copied back out. The container only exists after the app has launched once.
#
# Known blocker: macOS can show "“Hermes” is for personal testing
# purposes by …; open Privacy & Security settings" and kills the app before
# the test connects ("Test crashed with signal kill before establishing
# connection"). The Mac's owner must allow the app once in System Settings >
# Privacy & Security. Never target the phone; no simulator is used.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
IN="$(cd "$1" && pwd)"; OUT="$2"; shift 2
DD="${COCO_REPLAY_DERIVED_DATA:-$ROOT/../DerivedData-rig}"
DEST='platform=macOS,arch=arm64,variant=Designed for iPad'
cd "$ROOT"
if [[ "${1:-}" == "--build" || ! -d "$DD/Build/Products/Debug-iphoneos/Hermes.app" ]]; then
  xcrun xcodebuild build-for-testing -project Hermes.xcodeproj -scheme Hermes -destination "$DEST" \
    -derivedDataPath "$DD" -only-testing:HermesTests -allowProvisioningUpdates | tail -3
fi
BUNDLE="$(/usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" "$DD/Build/Products/Debug-iphoneos/Hermes.app/Info.plist")"
CONTAINER="$HOME/Library/Containers/$BUNDLE/Data"
run_test() {
  xcrun xcodebuild test-without-building -project Hermes.xcodeproj -scheme Hermes -destination "$DEST" \
    -derivedDataPath "$DD" -only-testing:HermesTests/ActivityReplayRigTests "$@"
}
if [[ ! -d "$CONTAINER" ]]; then
  echo "app container missing; running the self-check once to create it" >&2
  run_test | grep -E "passed|failed|error|\*\*" || true
fi
[[ -d "$CONTAINER" ]] || { echo "app container still missing: the app did not launch (see Known blocker above)" >&2; exit 3; }
STAGE="$CONTAINER/coco-replay"
rm -rf "$STAGE/in" "$STAGE/out"; mkdir -p "$STAGE/in"
cp "$IN"/*.session.json "$STAGE/in/"
env TEST_RUNNER_COCO_REPLAY_IN="$STAGE/in" TEST_RUNNER_COCO_REPLAY_OUT="$STAGE/out" \
    TEST_RUNNER_COCO_REPLAY_WRITER="${COCO_REPLAY_WRITER:-production}" \
    TEST_RUNNER_COCO_REPLAY_MAX_GAP_MS="${COCO_REPLAY_MAX_GAP_MS:-8000}" \
    TEST_RUNNER_COCO_REPLAY_RENDER="${COCO_REPLAY_RENDER:-first}" \
    ${COCO_REPLAY_ONLY:+TEST_RUNNER_COCO_REPLAY_ONLY="$COCO_REPLAY_ONLY"} \
    bash -c "$(declare -f run_test); cd '$ROOT'; DEST='$DEST'; DD='$DD'; run_test" | grep -E "REPLAY |passed|failed|error:|\*\*" || true
mkdir -p "$OUT"; cp -R "$STAGE/out/." "$OUT/"
# Private transcripts never stay in the container.
rm -rf "$STAGE/in"
echo "results in $OUT"
