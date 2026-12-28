#!/bin/bash
# FALLBACK, NOT THE iOS APP: run HermesTests files that need no SwiftUI view,
# with Swift Testing, against the same Foundation-only app sources run_cli.sh
# compiles. Tests that name a SwiftUI view type are left out and listed as
# SKIPPED (cli/prepare_tests.py); every other test runs unchanged.
# Usage: run_cli_tests.sh <source root> <build dir> <test file name>...
# The source root may be another checkout, to compare with a base revision.
set -uo pipefail
TOOL="$(cd "$(dirname "$0")/../.." && pwd)"
SRC="$(cd "$1" && pwd)"; mkdir -p "$2"; OUT="$(cd "$2" && pwd)"; shift 2
rm -f "$OUT"/*.swift "$OUT/tests"
mkdir -p "$OUT/shim" "$OUT/home"
DEV="$(xcode-select -p)"
FW="$DEV/Platforms/MacOSX.platform/Developer/Library/Frameworks"
LIB="$DEV/Platforms/MacOSX.platform/Developer/usr/lib"
PLUG="$DEV/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins/testing"
printf 'import Foundation\n@_exported import SwiftUI\n@_exported import AppKit\npublic typealias UIImage = NSImage\n' > "$OUT/shim/UIKit.swift.txt"
cp "$OUT/shim/UIKit.swift.txt" "$OUT/shim/UIKit.swift"
xcrun swiftc -emit-module -module-name UIKit -target arm64-apple-macos27.0 "$OUT/shim/UIKit.swift" -o "$OUT/shim/UIKit.swiftmodule" || exit 2
python3 "$TOOL/qa/activity-replay/cli/extract_decls.py" "$OUT/Copied.swift" \
  "$SRC/Hermes/HermesApp.swift:HermesDate,HermesFormat,String" \
  "$SRC/Hermes/Chat.swift:ChatMessage,IdeaQuote,PendingRequest,Reaction,Source,StreamPulse" \
  "$SRC/Hermes/ComposerAttachments.swift:AttachmentImportBudget,ComposerAttachment,ComposerAttachmentDrafts,ComposerDraftHandle,ComposerDraftPolicy,ComposerDraftScope" \
  "$SRC/Hermes/MessageAttachments.swift:MessageAttachment" \
  "$SRC/Hermes/SettingsCore.swift:CocoSettingsScope" \
  "$SRC/Hermes/IdeasTab.swift:IdeaExecution" \
  "$SRC/Hermes/AttachmentImages.swift:AttachmentKey,AttachmentReadResult,AttachmentScope,MessageAttachment" || exit 2
printf 'import Foundation\nimport Testing\n@main struct TestMain { static func main() async { let code: CInt = await Testing.__swiftPMEntryPoint(); exit(code) } }\n' > "$OUT/main.swift"
FILES=("$OUT/main.swift")
python3 "$TOOL/qa/activity-replay/cli/prepare_tests.py" "$SRC/HermesTests" "$OUT" "$@" || exit 2
for t in "$@"; do FILES+=("$OUT/$t"); done
# The stand-in host the chat tests drive, and the saved-state fixture.
if [[ " $* " != *" HermesTests.swift "* ]]; then
  python3 "$TOOL/qa/activity-replay/cli/extract_decls.py" "$OUT/Harness.swift" "$SRC/HermesTests/HermesTests.swift:FakeGateway,ChatHarness" || exit 2
  FILES+=("$OUT/Harness.swift")
fi
cp "$SRC/HermesTests/ActivityCheckpointFixture.swift" "$OUT/" && FILES+=("$OUT/ActivityCheckpointFixture.swift")
[ -n "${COCO_TEST_EXTRA:-}" ] && FILES+=("$COCO_TEST_EXTRA")
EXCLUDE="LibraryArtifactIndex.swift LibraryMediaCache.swift DataControls.swift"
for f in "$SRC"/Hermes/*.swift "$SRC"/Hermes/Backend/*.swift; do
  base="$(basename "$f")"
  [[ " $EXCLUDE " == *" $base "* ]] && continue
  if ! grep -q -E '^import (SwiftUI|UIKit|PDFKit|AVKit|PhotosUI|LocalAuthentication|UserNotifications)' "$f"; then FILES+=("$f"); fi
done
FILES+=("$SRC/Hermes/ProfileModels.swift" "$OUT/Copied.swift" "$TOOL/qa/activity-replay/cli/Shims.swift")
xcrun swiftc -parse-as-library -enable-bare-slash-regex -target arm64-apple-macos27.0 -swift-version 5 -Onone \
  -D DEBUG -D COCO_REPLAY_CLI -I "$OUT/shim" -F "$FW" -framework Testing -L "$LIB" -plugin-path "$PLUG" \
  -Xlinker -rpath -Xlinker "$FW" -Xlinker -rpath -Xlinker "$LIB" -module-name HermesCLITests "${FILES[@]}" -o "$OUT/tests" > "$OUT/compile.log" 2>&1
[ -x "$OUT/tests" ] || { grep -E 'error:' "$OUT/compile.log" | grep -E '^/' | sort -u | cut -c1-260 | head -40; echo COMPILE_FAILED; exit 2; }
CFFIXED_USER_HOME="$OUT/home" "$OUT/tests" > "$OUT/result.txt" 2>&1; code=$?
grep -E '^✘ Test .*recorded|Test run with' "$OUT/result.txt"
exit $code
