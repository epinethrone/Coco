#!/bin/sh
# Build and run the offline pairing probe: the app's own device-side core
# (FeedHostProjection.swift, extracted between its markers) against the host's
# Python ceremony (host/personalization/pairing.py). Synthetic keys, temporary
# private store, no host, no network, no Keychain.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
PY=${PY:-}
work=$(mktemp -d "${TMPDIR:-/tmp}/coco-pairing.XXXXXXXX")
trap 'rm -rf "$work"' EXIT

# Wire core (all request/response + envelope logic), enrollment record and the
# pairing core, verbatim from their markers, plus minimal scope stubs.
{
  echo 'import Foundation'
  echo 'import CryptoKit'
  sed -n '/^\/\/ BEGIN PersonalizationWireCore/,/^\/\/ END PersonalizationWireCore/p' \
    "$root/Hermes/FeedHostProjection.swift"
  sed -n '/^\/\/ BEGIN PersonalizationEnrollmentRecordCore/,/^\/\/ END PersonalizationEnrollmentRecordCore/p' \
    "$root/Hermes/FeedHostProjection.swift"
  sed -n '/^\/\/ BEGIN PersonalizationPairingCore/,/^\/\/ END PersonalizationPairingCore/p' \
    "$root/Hermes/FeedHostProjection.swift"
} > "$work/core.swift"
cp "$here/stubs.swift" "$work/stubs.swift"
cp "$here/main.swift" "$work/main.swift"
echo 'building pairing probe...'
swiftc -swift-version 5 "$work/stubs.swift" "$work/core.swift" "$work/main.swift" \
  -o "$work/probe" || exit 1
"$work/probe" unit || exit 1

if [ -n "$PY" ]; then
  echo "cross-language exchange (host pairing.py <-> Swift device)..."
  COCO_PROBE="$work/probe" "$PY" "$here/exchange.py" "$@"
else
  echo "no PY set: skipped host/device exchange (set PY to a python with cryptography)"
fi
