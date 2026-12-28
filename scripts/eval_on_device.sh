#!/bin/bash
# Opt-in local quality evaluation of the on-device activity writer.
# Not part of CI, no network. Needs a booted iOS simulator on a Mac with
# Apple Intelligence available; an explicitly requested evaluation fails if unavailable.
#   scripts/eval_on_device.sh "<simulator name or id>" [derived-data-path]
set -euo pipefail
device="${1:?usage: eval_on_device.sh <simulator name or id> [derived-data-path]}"
derived="${2:-${TMPDIR:-/tmp}/coco-eval-dd}"
out="${COCO_EVAL_OUT:-${TMPDIR:-/tmp}/coco-eval.txt}"
export TEST_RUNNER_COCO_EVAL_ON_DEVICE=1
export TEST_RUNNER_COCO_EVAL_OUT="$out"
xcodebuild test -project Hermes.xcodeproj -scheme Hermes \
  -destination "platform=iOS Simulator,name=${device}" \
  -derivedDataPath "$derived" -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO \
  -only-testing:HermesTests/ActivityOnDeviceEvaluation
cat "$out"
