#!/bin/bash
# FALLBACK, NOT THE iOS APP: build and run the Activity replay rig as a macOS
# command-line tool. It compiles the UNMODIFIED Foundation-only app sources
# (HermesChat, HermesConnection, HermesGateway, PresenceStore/ProfileModels,
# ActivityWork, WorkNarration, SemanticActivity, LiveStatus, ...) plus:
#   - a module named UIKit that re-exports SwiftUI/AppKit and aliases UIImage
#     (ProfileModels.swift and a few copied model types import UIKit);
#   - model types that live in SwiftUI/UIKit files, copied VERBATIM at build
#     time by cli/extract_decls.py (ChatMessage, PendingRequest, ...);
#   - cli/Shims.swift: minimal stand-ins for attachment, idea/goal/feed
#     storage, personalization and notification helpers that are not on the
#     replay path.
# Excluded backend files (Library/data-controls only): see EXCLUDE below.
# No SwiftUI view is compiled, so nothing is rendered by this path.
# Usage: qa/activity-replay/run_cli.sh <input dir> <output dir>
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BUILD="${COCO_REPLAY_CLI_BUILD:-$ROOT/../replay-cli-build}"
mkdir -p "$BUILD/shim" "$BUILD/home"
cat > "$BUILD/shim/UIKit.swift" <<'EOF'
import Foundation
@_exported import SwiftUI
@_exported import AppKit
public typealias UIImage = NSImage
EOF
xcrun swiftc -emit-module -module-name UIKit -target arm64-apple-macos27.0 \
  "$BUILD/shim/UIKit.swift" -o "$BUILD/shim/UIKit.swiftmodule"
python3 "$ROOT/qa/activity-replay/cli/extract_decls.py" "$BUILD/Copied.swift" \
  "$ROOT/Hermes/HermesApp.swift:HermesDate,HermesFormat,String" \
  "$ROOT/Hermes/Chat.swift:ChatMessage,IdeaQuote,PendingRequest,Reaction,Source,StreamPulse" \
  "$ROOT/Hermes/ComposerAttachments.swift:AttachmentImportBudget,ComposerAttachment,ComposerAttachmentDrafts,ComposerDraftHandle,ComposerDraftPolicy,ComposerDraftScope" \
  "$ROOT/Hermes/MessageAttachments.swift:MessageAttachment" \
  "$ROOT/Hermes/SettingsCore.swift:CocoSettingsScope" \
  "$ROOT/Hermes/IdeasTab.swift:IdeaExecution" \
  "$ROOT/Hermes/AttachmentImages.swift:AttachmentKey,AttachmentReadResult,AttachmentScope,MessageAttachment"
EXCLUDE="LibraryArtifactIndex.swift LibraryMediaCache.swift DataControls.swift"
FILES=()
for f in "$ROOT"/Hermes/*.swift "$ROOT"/Hermes/Backend/*.swift; do
  base="$(basename "$f")"
  [[ " $EXCLUDE " == *" $base "* ]] && continue
  if ! grep -q -E '^import (SwiftUI|UIKit|PDFKit|AVKit|PhotosUI|LocalAuthentication|UserNotifications)' "$f"; then FILES+=("$f"); fi
done
FILES+=("$ROOT/Hermes/ProfileModels.swift" "$BUILD/Copied.swift" "$ROOT/qa/activity-replay/cli/Shims.swift"
        "$ROOT/HermesTests/ActivityReplay/ActivityReplayRig.swift" "$ROOT/qa/activity-replay/cli/main.swift")
echo "compiling ${#FILES[@]} files (app sources unmodified)" >&2
xcrun swiftc -parse-as-library -enable-bare-slash-regex -target arm64-apple-macos27.0 -swift-version 5 -Onone \
  -D DEBUG -D COCO_REPLAY_CLI -I "$BUILD/shim" -module-name HermesReplay "${FILES[@]}" -o "$BUILD/activity-replay"
# Keep Documents/Preferences writes (debug recorders, UserDefaults) out of the real home.
CFFIXED_USER_HOME="$BUILD/home" "$BUILD/activity-replay" "$@"
